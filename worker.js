const { Pool } = require("pg");
const { setTimeout: delay } = require("node:timers/promises");
const { authorize, retryAuthorizationWebhooks } = require("./authorize");
const { capture } = require("./capture");

const pool = new Pool({ connectionString: process.env.DATABASE_URL });
const handlers = { AUTHORIZE: authorize, CAPTURE: capture ,RECONCILE_CAPTURE: (id) => capture(id, { reconcileOnly: true }),};

async function run() {
  console.log("Checkout worker started.");

  while (true) {
        try {
            await processRefundJobs();
            await expireOverduePayments();
            await retryAuthorizationWebhooks();
            await processVoidJobs();
            await detectStuckCaptureSagas();

        // Keep your existing query for AUTHORIZE and CAPTURE below.
      const { rows } = await pool.query(`
        SELECT s.reservation_id, s.next_step
        FROM sagas s
        JOIN reservations r ON r.id = s.reservation_id
        WHERE (s.next_step = 'AUTHORIZE'
               AND r.state = 'PAYMENT_PENDING'
               AND r.payment_deadline > statement_timestamp())
           OR (s.next_step IN ('CAPTURE', 'RECONCILE_CAPTURE') AND r.state = 'AUTHORIZED')
        ORDER BY s.reservation_id
        LIMIT 10
      `);

      for (const { reservation_id, next_step } of rows) {
        try {
          await handlers[next_step](reservation_id);
        } catch (error) {
          console.error(`Reservation ${reservation_id}, ${next_step}: ${error.message}`);
        }
      }
    } catch (error) {
      console.error(`Could not load saga steps: ${error.message}`);
    }

    await delay(1000);
  }
}

async function expireOverduePayments() {
  const { rows } = await pool.query(`
    SELECT id
    FROM reservations
    WHERE state = 'PAYMENT_PENDING'
      AND payment_deadline <= statement_timestamp()
      AND sale_id IS NOT NULL
      AND item_id IS NOT NULL
    ORDER BY payment_deadline, id
    LIMIT 10
  `);

  for (const { id } of rows) {
    try {
      const result = await pool.query(
        "SELECT expire_payment($1) AS expired",
        [id],
      );

      if (result.rows[0].expired) {
        console.log(`Expired payment for reservation ${id}. Stock released.`);
      }
    } catch (error) {
      console.error(`Expiry failed for reservation ${id}: ${error.message}`);
    }
  }
}

async function processVoidJobs() {
  const { rows } = await pool.query(`
    SELECT auth_id
    FROM void_jobs
    WHERE completed_at IS NULL
    ORDER BY auth_id
    LIMIT 10
  `);

  for (const { auth_id: authId } of rows) {
    try {
      // Simulated provider operation. A retry keeps the original void time.
      await pool.query(
        `UPDATE simulated_authorizations
         SET state = 'VOIDED', voided_at = COALESCE(voided_at, now())
         WHERE auth_id = $1`,
        [authId],
      );

      const completed = await pool.query(
        `UPDATE void_jobs SET completed_at = now()
         WHERE auth_id = $1 AND completed_at IS NULL`,
        [authId],
      );

      if (completed.rowCount === 1) {
        console.log(`Voided authorization ${authId}.`);
      }
    } catch (error) {
      console.error(`Void failed for ${authId}: ${error.message}`);
    }
  }
}

const reconcileAlertSeconds = 120;

async function detectStuckCaptureSagas() {
  const { rows } = await pool.query(
    `WITH overdue AS (
       SELECT s.reservation_id, s.next_step, s.step_started_at
       FROM sagas s
       JOIN reservations r ON r.id = s.reservation_id
       WHERE s.next_step = 'RECONCILE_CAPTURE'
         AND r.state = 'AUTHORIZED'
         AND s.step_started_at <=
             statement_timestamp() - ($1::integer * interval '1 second')
         AND NOT EXISTS (
           SELECT 1
           FROM saga_stuck_alerts a
           WHERE a.reservation_id = s.reservation_id
             AND a.step = s.next_step
             AND a.step_started_at = s.step_started_at
         )
       FOR NO KEY UPDATE OF s SKIP LOCKED
     )
     INSERT INTO saga_stuck_alerts (reservation_id, step, step_started_at)
     SELECT reservation_id, next_step, step_started_at
     FROM overdue
     ON CONFLICT DO NOTHING
     RETURNING reservation_id, step, step_started_at`,
    [reconcileAlertSeconds],
  );

  for (const alert of rows) {
    console.warn(
      `Stuck saga ${alert.reservation_id}: ${alert.step} since ` +
      `${alert.step_started_at.toISOString()}. Capture outcome is still unknown.`,
    );
  }
}

async function processRefundJobs() {
  const { rows } = await pool.query(`
    SELECT capture_id
    FROM refund_jobs
    WHERE completed_at IS NULL
    ORDER BY capture_id
    LIMIT 10
  `);

  for (const { capture_id: captureId } of rows) {
    try {
      const refundId = `fake-refund-${captureId}`;

      // Commit the simulated provider refund first.
      await pool.query(
        `INSERT INTO simulated_refunds (capture_id, refund_id)
         VALUES ($1, $2)
         ON CONFLICT (capture_id) DO NOTHING`,
        [captureId, refundId],
      );

      const completed = await pool.query(
        `UPDATE refund_jobs SET completed_at = now()
         WHERE capture_id = $1 AND completed_at IS NULL`,
        [captureId],
      );

      if (completed.rowCount === 1) {
        console.log(`Refunded capture ${captureId} with ${refundId}.`);
      }
    } catch (error) {
      console.error(`Refund failed for ${captureId}: ${error.message}`);
    }
  }
}

run();