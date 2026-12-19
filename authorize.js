const { Pool } = require("pg");

const pool = new Pool({ connectionString: process.env.DATABASE_URL });
const webhookUrl =
  process.env.PAYMENT_WEBHOOK_URL ??
  "http://127.0.0.1:3000/webhooks/payment";

async function sendAuthorizationWebhook(authorization) {
  const { auth_id: authId, reservation_id: reservationId,
          webhook_event_id: eventId } = authorization;

  const response = await fetch(webhookUrl, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      type: "authorization.succeeded",
      eventId,
      reservationId,
      authId,
    }),
    signal: AbortSignal.timeout(3000),
  });

  if (!response.ok) {
    throw new Error(`Authorization webhook returned HTTP ${response.status}`);
  }

  const { result } = await response.json();

  await pool.query(
    `UPDATE simulated_authorizations
     SET webhook_delivered_at = now()
     WHERE auth_id = $1 AND webhook_delivered_at IS NULL`,
    [authId],
  );

  console.log(`Authorization webhook for reservation ${reservationId}: ${result}`);
}

async function authorize(reservationId) {
  const authId = `fake-auth-${reservationId}`;
  const eventId = `authorization-succeeded-${reservationId}`;

  const { rows } = await pool.query(
    `INSERT INTO simulated_authorizations (auth_id, reservation_id, webhook_event_id)
     SELECT $2, r.id, $3
     FROM reservations r
     JOIN sagas s ON s.reservation_id = r.id
     WHERE r.id = $1
       AND r.state = 'PAYMENT_PENDING'
       AND r.payment_deadline > statement_timestamp()
       AND s.next_step = 'AUTHORIZE'
     ON CONFLICT (auth_id) DO NOTHING
     RETURNING auth_id, reservation_id, webhook_event_id`,
    [reservationId, authId, eventId],
  );

  if (rows.length) {
    await sendAuthorizationWebhook(rows[0]);
  }
}

async function retryAuthorizationWebhooks() {
  const { rows } = await pool.query(`
    SELECT auth_id, reservation_id, webhook_event_id
    FROM simulated_authorizations
    WHERE webhook_event_id IS NOT NULL
      AND webhook_delivered_at IS NULL
    ORDER BY reservation_id
    LIMIT 10
  `);

  for (const authorization of rows) {
    try {
      await sendAuthorizationWebhook(authorization);
    } catch (error) {
      console.error(`Webhook retry for ${authorization.auth_id}: ${error.message}`);
    }
  }
}

module.exports = { authorize, retryAuthorizationWebhooks };

if (require.main === module) {
  authorize(process.argv[2])
    .catch((error) => {
      console.error(error.message);
      process.exitCode = 1;
    })
    .finally(() => pool.end());
}