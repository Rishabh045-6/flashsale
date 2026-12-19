$projectRoot = Split-Path -Parent $PSScriptRoot
Set-Location $projectRoot
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

function Invoke-Db {
    param([string]$Sql)

    $output = $Sql | docker compose exec -T postgres psql `
        -U flashsale -d flashsale -qAt -v ON_ERROR_STOP=1

    if ($LASTEXITCODE -ne 0) {
        throw "Postgres command failed with exit code $LASTEXITCODE."
    }

    return ($output -join "`n").Trim()
}

function Wait-Until {
    param(
        [string]$Description,
        [scriptblock]$Check
    )

    $deadline = (Get-Date).AddSeconds(30)

    do {
        if (& $Check) {
            return
        }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)

    throw "Timed out waiting for $Description. Logs: $logDir"
}

$logDir = Join-Path ([System.IO.Path]::GetTempPath()) `
    ("flash-sale-broker-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $logDir | Out-Null

$consumer = $null

try {
    $reservationId = Invoke-Db @'
WITH new_item AS (
    INSERT INTO inventory (sale_id, item_id, total, available)
    SELECT 1, COALESCE(MAX(item_id), 0) + 1, 1, 0
    FROM inventory
    WHERE sale_id = 1
    RETURNING sale_id, item_id
)
INSERT INTO reservations (id, sale_id, item_id, state, expires_at)
SELECT (SELECT COALESCE(MAX(id), 0) + 1 FROM reservations),
       sale_id, item_id, 'HELD', now() + interval '30 minutes'
FROM new_item
RETURNING id;
'@

    if ($reservationId -notmatch '^\d+$') {
        throw 'Could not create a test reservation.'
    }

    $checkout = Invoke-RestMethod -Method Post `
        -Uri "http://127.0.0.1:3000/reservations/$reservationId/checkout"

    if ("$($checkout.id)" -notmatch '^\d+$') {
        throw 'Checkout did not return an order ID.'
    }

    $eventKey = "order.paid:$($checkout.id)"
    $eventPattern = [regex]::Escape($eventKey)
    $publishedSql = "SELECT published_at IS NOT NULL FROM outbox WHERE event_key = '$eventKey';"

    Wait-Until "the unpublished outbox row for $eventKey" {
        (Invoke-Db $publishedSql) -eq 'f'
    }

    # The crash message is written to stderr. Capture it in its own file.
    $crashLog = Join-Path $logDir 'relay-crash.stderr.log'
    $firstRelay = Start-Process -FilePath 'node.exe' `
        -ArgumentList @('.\outbox-relay.mjs', $eventKey, '--crash-after-ack') `
        -WorkingDirectory $projectRoot `
        -RedirectStandardOutput (Join-Path $logDir 'relay-crash.stdout.log') `
        -RedirectStandardError $crashLog `
        -NoNewWindow -Wait -PassThru

    $firstAck = [regex]::Match(
        [string](Get-Content -Raw $crashLog),
        "Broker acknowledged $eventPattern at sequence (\d+)\."
    )

    if ($firstRelay.ExitCode -ne 86 -or -not $firstAck.Success) {
        throw "Expected a broker ACK followed by crash exit code 86. Logs: $logDir"
    }

    if ((Invoke-Db $publishedSql) -ne 'f') {
        throw "Expected $eventKey to remain unpublished in Postgres after the crash."
    }

    $firstSequence = [long]$firstAck.Groups[1].Value
    Write-Host "PASS First broker ACK at sequence $firstSequence. Postgres still shows unpublished."

    $consumerLog = Join-Path $logDir 'consumer.stdout.log'
    $consumer = Start-Process -FilePath 'node.exe' `
        -ArgumentList '.\paid-order-consumer.mjs' `
        -WorkingDirectory $projectRoot `
        -RedirectStandardOutput $consumerLog `
        -RedirectStandardError (Join-Path $logDir 'consumer.stderr.log') `
        -NoNewWindow -PassThru

    Wait-Until "the consumer to process the first copy of $eventKey" {
        $log = [string](Get-Content -Raw $consumerLog)
        $log -match "(?m)^Processed $eventPattern\r?$"
    }

    $retryLog = Join-Path $logDir 'relay-retry.stdout.log'
    $retryRelay = Start-Process -FilePath 'node.exe' `
        -ArgumentList @('.\outbox-relay.mjs', $eventKey) `
        -WorkingDirectory $projectRoot `
        -RedirectStandardOutput $retryLog `
        -RedirectStandardError (Join-Path $logDir 'relay-retry.stderr.log') `
        -NoNewWindow -Wait -PassThru

    $secondAck = [regex]::Match(
        [string](Get-Content -Raw $retryLog),
        "Published $eventPattern at sequence (\d+)\."
    )

    if ($retryRelay.ExitCode -ne 0 -or -not $secondAck.Success) {
        throw "The relay retry did not publish $eventKey. Logs: $logDir"
    }

    $secondSequence = [long]$secondAck.Groups[1].Value
    if ($secondSequence -le $firstSequence) {
        throw "Expected a new broker sequence. Got $firstSequence and $secondSequence."
    }

    Wait-Until "the consumer to ignore the second copy of $eventKey" {
        $log = [string](Get-Content -Raw $consumerLog)
        $log -match "(?m)^Ignored duplicate $eventPattern\r?$"
    }

    $actual = Invoke-Db @"
SELECT x.published_at IS NOT NULL,
       (SELECT count(*) FROM processed_paid_orders p WHERE p.event_key = x.event_key)
FROM outbox x
WHERE x.event_key = '$eventKey';
"@

    if ($actual -ne 't|1') {
        throw "Expected marked_published=true and one consumer row. Got [$actual]."
    }

    Write-Host "PASS $eventKey published at sequences $firstSequence and $secondSequence."
    Write-Host "PASS Consumer processed one copy and ignored the duplicate. Database result: $actual."
} finally {
    if ($null -ne $consumer -and -not $consumer.HasExited) {
        Stop-Process -Id $consumer.Id -ErrorAction SilentlyContinue
    }
    Write-Host "Test logs: $logDir"
}