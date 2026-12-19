$projectRoot = Split-Path -Parent $PSScriptRoot
Set-Location $projectRoot
$ErrorActionPreference = 'Stop'

function Invoke-Db {
    param([string]$Sql)

    $output = $Sql | docker compose exec -T postgres psql `
        -U flashsale -d flashsale -qAt -v ON_ERROR_STOP=1

    if ($LASTEXITCODE -ne 0) {
        throw "Postgres command failed with exit code $LASTEXITCODE."
    }

    return ($output -join "`n").Trim()
}

function New-TestReservation {
    param(
        [ValidateSet('normal', 'declined', 'lost_response')]
        [string]$Mode
    )

    $reservationId = Invoke-Db @"
WITH new_item AS (
    INSERT INTO inventory (sale_id, item_id, total, available)
    SELECT 1, COALESCE(MAX(item_id), 0) + 1, 1, 0
    FROM inventory
    WHERE sale_id = 1
    RETURNING sale_id, item_id
),
new_reservation AS (
    INSERT INTO reservations (id, sale_id, item_id, state, expires_at)
    SELECT (SELECT COALESCE(MAX(id), 0) + 1 FROM reservations),
           sale_id, item_id, 'HELD', now() + interval '30 minutes'
    FROM new_item
    RETURNING id
),
decline_fixture AS (
    INSERT INTO simulated_capture_declines (reservation_id)
    SELECT id FROM new_reservation WHERE '$Mode' = 'declined'
),
lost_response_fixture AS (
    INSERT INTO simulated_capture_response_losses (reservation_id)
    SELECT id FROM new_reservation WHERE '$Mode' = 'lost_response'
)
SELECT id FROM new_reservation;
"@

    if ($reservationId -notmatch '^\d+$') {
        throw "Could not create a reservation for $Mode."
    }

    return [int]$reservationId
}

function Wait-ForCheckout {
    param(
        [int]$ReservationId,
        [string]$Expected
    )

    $stopAt = (Get-Date).AddSeconds(30)

    do {
        $actual = Invoke-Db @"
SELECT r.state, o.state, s.next_step, i.available,
       COALESCE(a.state, '-'),
       (SELECT count(*) FROM orders o2 WHERE o2.reservation_id = r.id),
       (SELECT count(*) FROM simulated_captures c WHERE c.reservation_id = r.id),
       (SELECT count(*) FROM outbox x WHERE x.event_key = 'order.paid:' || o.id),
       (SELECT count(*) FROM processed_paid_orders p
        WHERE p.event_key = 'order.paid:' || o.id)
FROM reservations r
JOIN orders o ON o.reservation_id = r.id
JOIN sagas s ON s.reservation_id = r.id
JOIN inventory i ON i.sale_id = r.sale_id AND i.item_id = r.item_id
LEFT JOIN simulated_authorizations a ON a.auth_id = o.psp_auth_id
WHERE r.id = $ReservationId;
"@

        if ($actual -eq $Expected) {
            return
        }

        Start-Sleep -Seconds 1
    } while ((Get-Date) -lt $stopAt)

    throw "Reservation $ReservationId timed out. Expected [$Expected], got [$actual]."
}

$paid = 'CONFIRMED|PAID|DONE|0|AUTHORIZED|1|1|1|1'
$declined = 'FAILED|CANCELLED|DONE|1|VOIDED|1|0|0|0'

$cases = @(
    @{ Name = 'Checkout retry'; Mode = 'normal'; Expected = $paid },
    @{ Name = 'Capture declined'; Mode = 'declined'; Expected = $declined },
    @{ Name = 'Capture response lost'; Mode = 'lost_response'; Expected = $paid }
)

foreach ($case in $cases) {
    $reservationId = New-TestReservation -Mode $case.Mode
    $uri = "http://127.0.0.1:3000/reservations/$reservationId/checkout"

    $first = Invoke-RestMethod -Method Post -Uri $uri
    $retry = Invoke-RestMethod -Method Post -Uri $uri

    if (-not $first.id -or $first.id -ne $retry.id) {
        throw "Reservation $reservationId returned different order IDs on retry."
    }

    Wait-ForCheckout -ReservationId $reservationId -Expected $case.Expected
    Write-Host "PASS $($case.Name) (reservation $reservationId, order $($first.id))"
}

function Test-LateRefund {
    $reservationId = New-TestReservation -Mode 'normal'
    $captureId = "late-capture-$reservationId"
    $eventId = "late-capture-event-$reservationId"

    # Expire checkout and return the held unit before simulating a late capture.
    $recordedCapture = Invoke-Db @"
BEGIN;

UPDATE reservations
SET state = 'PAYMENT_PENDING',
    payment_deadline = statement_timestamp() - interval '1 second'
WHERE id = $reservationId AND state = 'HELD';

INSERT INTO orders (reservation_id, state)
VALUES ($reservationId, 'PENDING');

INSERT INTO sagas (reservation_id, next_step)
VALUES ($reservationId, 'AUTHORIZE');

WITH expired AS MATERIALIZED (
    SELECT expire_payment($reservationId) AS did_expire
)
INSERT INTO simulated_captures (reservation_id, capture_id)
SELECT $reservationId, '$captureId'
FROM expired
WHERE did_expire
RETURNING capture_id;

COMMIT;
"@

    if ($recordedCapture -ne $captureId) {
        throw "Late-refund setup failed for reservation $reservationId."
    }

    $body = @{
        type = 'capture.succeeded'
        eventId = $eventId
        reservationId = $reservationId
        captureId = $captureId
    } | ConvertTo-Json -Compress

    $uri = 'http://127.0.0.1:3000/webhooks/payment'

    $first = Invoke-RestMethod -Method Post -Uri $uri `
        -ContentType 'application/json' -Body $body

    $retry = Invoke-RestMethod -Method Post -Uri $uri `
        -ContentType 'application/json' -Body $body

    if ($first.result -ne 'refund_queued' -or $retry.result -ne 'duplicate') {
        throw "Expected refund_queued then duplicate. Got $($first.result) then $($retry.result)."
    }

    # Reservation, order, saga, available stock, refund job done,
    # refund count, paid event count.
    $expected = 'FAILED|CANCELLED|DONE|1|t|1|0'
    $stopAt = (Get-Date).AddSeconds(30)

    do {
        $actual = Invoke-Db @"
SELECT r.state,
       o.state,
       s.next_step,
       i.available,
       j.completed_at IS NOT NULL,
       (SELECT count(*) FROM simulated_refunds f
        WHERE f.capture_id = c.capture_id),
       (SELECT count(*) FROM outbox x
        WHERE x.event_key = 'order.paid:' || o.id)
FROM reservations r
JOIN orders o ON o.reservation_id = r.id
JOIN sagas s ON s.reservation_id = r.id
JOIN inventory i ON i.sale_id = r.sale_id AND i.item_id = r.item_id
JOIN simulated_captures c ON c.reservation_id = r.id
LEFT JOIN refund_jobs j ON j.capture_id = c.capture_id
WHERE r.id = $reservationId;
"@

        if ($actual -eq $expected) {
            Write-Host "PASS Late capture refund (reservation $reservationId, capture $captureId)"
            return
        }

        Start-Sleep -Seconds 1
    } while ((Get-Date) -lt $stopAt)

    throw "Late refund for reservation $reservationId timed out. Expected [$expected], got [$actual]."
}

Test-LateRefund