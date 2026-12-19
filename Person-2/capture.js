const { Client } = require("pg");

async function capture(reservationId, { reconcileOnly = false } = {}) {
  const expectedStep = reconcileOnly ? "RECONCILE_CAPTURE" : "CAPTURE";
  const db = new Client({ connectionString: process.env.DATABASE_URL });
  await db.connect();

  try {
    const ready = await db.query(
      `SELECT o.psp_auth_id
       FROM orders o
       JOIN reservations r ON r.id = o.reservation_id
       JOIN sagas s ON s.reservation_id = r.id
       WHERE r.id = $1 AND r.state = 'AUTHORIZED'
         AND o.state = 'PENDING' AND o.psp_auth_id IS NOT NULL
         AND s.next_step = $2`,
      [reservationId, expectedStep],
    );

    if (!ready.rowCount) {
      console.log("Skipped. No checkout waiting at this capture step.");
      return;
    }

    // Look up a prior capture before trying a new provider operation.
    const recorded = await db.query(
      "SELECT capture_id FROM simulated_captures WHERE reservation_id = $1",
      [reservationId],
    );
    let captureId = recorded.rows[0]?.capture_id;

    if (!captureId && reconcileOnly) {
      return; // The outcome is still unknown. Check again on the next poll.
    }

    if (!captureId) {
      const decline = await db.query(
        `SELECT 1 FROM simulated_capture_declines
         WHERE reservation_id = $1`,
        [reservationId],
      );

      if (decline.rowCount) {
        const { rows } = await db.query(
          "SELECT fail_declined_capture($1) AS compensated",
          [reservationId],
        );

        if (rows[0].compensated) {
          console.log(`Capture declined for reservation ${reservationId}. Void queued.`);
        }
        return;
      }

      const response = await db.query(
        `WITH recorded_capture AS (
           INSERT INTO simulated_captures (reservation_id, capture_id)
           VALUES ($1, $2)
           ON CONFLICT (reservation_id) DO NOTHING
           RETURNING capture_id
         )
         SELECT CASE
           WHEN EXISTS (
             SELECT 1 FROM simulated_capture_response_losses
             WHERE reservation_id = $1
           ) THEN NULL
           ELSE capture_id
         END AS capture_id
         FROM recorded_capture`,
        [reservationId, `fake-capture-${reservationId}`],
      );

      captureId = response.rows[0]?.capture_id;
    }

    if (process.argv.includes("--stop-after-capture")) {
      throw new Error("Simulated crash after capture and before confirmation.");
    }

    if (!captureId) {
      const changed = await db.query(
        `UPDATE sagas SET next_step = 'RECONCILE_CAPTURE'
         WHERE reservation_id = $1 AND next_step = 'CAPTURE'`,
        [reservationId],
      );

      if (changed.rowCount) {
        console.log(`Capture response unknown for reservation ${reservationId}. Reconciling.`);
      }
      return;
    }

    await db.query("BEGIN");

    const reservation = await db.query(
      `UPDATE reservations SET state = 'CONFIRMED'
       WHERE id = $1 AND state = 'AUTHORIZED'`,
      [reservationId],
    );

    if (!reservation.rowCount) {
      await db.query("ROLLBACK");
      console.log("Reservation already advanced.");
      return;
    }

    const order = await db.query(
      `UPDATE orders SET state = 'PAID', psp_capture_id = $2
       WHERE reservation_id = $1 AND state = 'PENDING'
       RETURNING id`,
      [reservationId, captureId],
    );

    const saga = await db.query(
      `UPDATE sagas SET next_step = 'DONE'
       WHERE reservation_id = $1
         AND next_step IN ('CAPTURE', 'RECONCILE_CAPTURE')`,
      [reservationId],
    );

    if (order.rowCount !== 1 || saga.rowCount !== 1) {
      throw new Error("Expected one pending order and one capture saga.");
    }

    const orderId = order.rows[0].id;
    await db.query(
      `INSERT INTO outbox (event_key, topic, payload)
       VALUES ($1, 'order.paid', $2::jsonb)`,
      [
        `order.paid:${orderId}`,
        JSON.stringify({
          orderId,
          reservationId: Number(reservationId),
          captureId,
        }),
      ],
    );

    await db.query("COMMIT");

    console.log(
      reconcileOnly
        ? `Reconciled capture ${captureId} and confirmed reservation ${reservationId}.`
        : `Confirmed reservation ${reservationId} with ${captureId}.`,
    );
  } catch (error) {
    await db.query("ROLLBACK").catch(() => {});
    throw error;
  } finally {
    await db.end();
  }
}

module.exports = { capture };

if (require.main === module) {
  capture(process.argv[2]).catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}