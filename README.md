# Flash Sale Checkout

This is the checkout implementation for the flash-sale project. It takes a stock reservation through simulated authorization and capture, handles payment expiry and compensation, and publishes paid orders from a PostgreSQL outbox to NATS JetStream. The checkout API listens on `127.0.0.1:3000`.

## Fresh local setup

Install Node.js with npm and start Docker Desktop. Run the commands below from this `Person-2` folder, which contains `package.json` and `compose.yaml`.

```powershell
npm ci
docker compose -f .\compose.yaml -f .\compose.nats.yaml up -d postgres nats
```

Before applying the migrations, confirm PostgreSQL is ready. If it is still starting, rerun this check.

```powershell
docker compose exec -T postgres pg_isready -h 127.0.0.1 -U flashsale -d flashsale
```

Apply the migrations **once to a fresh local database**. The numbered SQL files assume an empty database. For team integration, use the team's inventory and reservation schema and adapt the checkout migrations to it.

```powershell
Get-ChildItem .\db\migrations\*.sql | Sort-Object Name | ForEach-Object {
    Get-Content -Raw $_.FullName |
        docker compose exec -T postgres psql -U flashsale -d flashsale `
            -v ON_ERROR_STOP=1 --single-transaction

    if ($LASTEXITCODE -ne 0) {
        throw "Migration failed: $($_.Name)"
    }
}
```

Initialize the consumer's read model. The consumer writes one row per event key, which lets it process broker retries idempotently.

```powershell
@'
CREATE TABLE IF NOT EXISTS processed_paid_orders (
    event_key text PRIMARY KEY,
    order_id integer NOT NULL,
    payload jsonb NOT NULL,
    processed_at timestamptz NOT NULL DEFAULT now()
);
'@ | docker compose exec -T postgres psql -U flashsale -d flashsale -v ON_ERROR_STOP=1

if ($LASTEXITCODE -ne 0) {
    throw "Consumer table setup failed."
}
```

## Run the services

Set the connection variables in PowerShell. These values match the local Docker setup. If your Compose ports or database credentials differ, update the URLs before launching the processes.

```powershell
$env:DATABASE_URL = "postgresql://flashsale:localdev@127.0.0.1:5433/flashsale"
$env:NATS_URL = "nats://127.0.0.1:4222"
$env:PAYMENT_WEBHOOK_URL = "http://127.0.0.1:3000/webhooks/payment"
```

Initialize the NATS stream once before starting the consumer. The one-shot relay creates the stream and looks for the placeholder event key. The expected output is `No unpublished row for setup:stream.`

```powershell
node .\outbox-relay.mjs setup:stream
```

Run these commands from the same PowerShell session to open four separate windows that inherit the connection settings:

```powershell
Start-Process powershell.exe -WorkingDirectory (Get-Location).Path -ArgumentList '-NoExit', '-Command', 'node server.js'
Start-Process powershell.exe -WorkingDirectory (Get-Location).Path -ArgumentList '-NoExit', '-Command', 'node worker.js'
Start-Process powershell.exe -WorkingDirectory (Get-Location).Path -ArgumentList '-NoExit', '-Command', 'node outbox-relay.mjs'
Start-Process powershell.exe -WorkingDirectory (Get-Location).Path -ArgumentList '-NoExit', '-Command', 'node paid-order-consumer.mjs'
```

| Process | Job |
|---|---|
| `server.js` | Starts checkout and receives simulated payment callbacks |
| `worker.js` | Drives the saga, retries webhooks, handles expiry, reconciles capture, and processes voids and refunds |
| `outbox-relay.mjs` | Publishes pending `order.paid` events and marks them published after the broker acknowledges |
| `paid-order-consumer.mjs` | Records one paid-order projection per event key |

## Run the tests

### Checkout regressions

Leave all four processes running. The script creates fresh fixtures and checks checkout retries, capture declines, lost capture responses, and late refunds.

```powershell
.\tests\test-checkout.ps1
```

Expect four `PASS` lines. The paid paths should produce one capture, one paid event, and one consumer record. The decline and late-refund paths verify stock and compensation without producing a paid event.

### Relay crash after broker acknowledgment

Stop the **continuous outbox relay and paid-order consumer** with Ctrl+C. Keep Docker, the API, and the checkout worker running. Use the same PowerShell session where you set the connection variables.

```powershell
.\tests\test-broker-crash.ps1
```

The script creates an order and stops its first relay after the broker acknowledges the publish. It checks that PostgreSQL still shows the event as unpublished, starts a consumer, and retries the publish. A passing result shows two broker sequence numbers for one event key and a single consumer record. The script stops its test consumer on exit. Restart the normal relay and consumer before rerunning the checkout regressions.

## Team handoff

Include the SQL migrations, both Compose files, `package-lock.json`, and the test scripts in Git. Keep `node_modules`, local environment files, and logs out of the commit. During integration, agree on reservation and order IDs, status transitions, and the shared outbox schema. Run the payment tests alongside the inventory conservation check, then share the output for the final report.
