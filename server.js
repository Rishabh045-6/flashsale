const express = require("express");
const { Pool } = require("pg");

const app = express();
const pool = new Pool({
  connectionString: process.env.DATABASE_URL,
});

app.post("/reservations/:id/checkout", async (req, res, next) => {
  const id = Number(req.params.id);
  if (!Number.isInteger(id) || id < 1 || id > 2147483647) {
    return res.status(400).json({ error: "Invalid reservation ID" });
  }

  let db;
  try {
    db = await pool.connect();
    await db.query("BEGIN");

    // Serialize checkout attempts for this reservation.
    const reservation = await db.query(
      "SELECT id FROM reservations WHERE id = $1 FOR UPDATE",
      [id],
    );
    if (!reservation.rowCount) {
      await db.query("ROLLBACK");
      return res.status(404).json({ error: "Reservation not found" });
    }

    const existing = await db.query(
      "SELECT id, state FROM orders WHERE reservation_id = $1",
      [id],
    );
    if (existing.rowCount) {
      await db.query("COMMIT");
      return res.json(existing.rows[0]);
    }

    const transition = await db.query(
      `UPDATE reservations
       SET state = 'PAYMENT_PENDING',
           payment_deadline = statement_timestamp() + interval '2 minutes'
       WHERE id = $1 AND state = 'HELD'
         AND expires_at > statement_timestamp()`,
      [id],
    );
    if (!transition.rowCount) {
      await db.query("ROLLBACK");
      return res.status(409).json({ error: "Reservation cannot start checkout" });
    }

    const order = await db.query(
      `INSERT INTO orders (reservation_id, state)
       VALUES ($1, 'PENDING') RETURNING id, state`,
      [id],
    );
    await db.query(
      "INSERT INTO sagas (reservation_id, next_step) VALUES ($1, 'AUTHORIZE')",
      [id],
    );

    await db.query("COMMIT");
    return res.status(201).json(order.rows[0]);
  } catch (error) {
    if (db) await db.query("ROLLBACK").catch(() => {});
    return next(error);
  } finally {
    if (db) db.release();
  }
});

app.post("/webhooks/payment", express.json(), async (req, res, next) => {
  const { type, eventId, reservationId, authId, captureId } = req.body ?? {};
  const isAuthorization = type === "authorization.succeeded";
  const isCapture = type === "capture.succeeded";
  const providerId = isAuthorization ? authId : captureId;

  if (
    (!isAuthorization && !isCapture) ||
    typeof eventId !== "string" || !eventId.trim() ||
    typeof providerId !== "string" || !providerId.trim() ||
    !Number.isInteger(reservationId) ||
    reservationId < 1 || reservationId > 2147483647
  ) {
    return res.status(400).json({ error: "Invalid payment event" });
  }

  try {
    const sql = isAuthorization
      ? "SELECT receive_authorization($1, $2, $3) AS result"
      : "SELECT receive_capture($1, $2, $3) AS result";

    const { rows } = await pool.query(sql, [eventId, reservationId, providerId]);
    const { result } = rows[0];

    if (result === "unknown_authorization" || result === "unknown_capture") {
      return res.status(404).json({ error: result });
    }

    if (result === "retry_later") {
      return res.status(503).set("Retry-After", "1").json({ result });
    }

    if (result === "refund_queued") {
      console.warn(`Late capture ${captureId} for reservation ${reservationId}. Refund queued.`);
    }

    return res.json({ result });
  } catch (error) {
    return next(error);
  }
});

app.listen(3000, "127.0.0.1", () => {
  console.log("Checkout API listening on http://127.0.0.1:3000");
});