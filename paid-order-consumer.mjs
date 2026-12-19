import pg from "pg";
import { connect } from "@nats-io/transport-node";
import {
  AckPolicy,
  jetstream,
  jetstreamManager,
} from "@nats-io/jetstream";

const db = new pg.Pool({ connectionString: process.env.DATABASE_URL });
const nc = await connect({
  servers: process.env.NATS_URL ?? "nats://127.0.0.1:4222",
});

try {
  const manager = await jetstreamManager(nc);
  await manager.consumers.add("ORDER_EVENTS", {
    durable_name: "paid_order_consumer",
    ack_policy: AckPolicy.Explicit,
  });

  const consumer = await jetstream(nc).consumers.get(
    "ORDER_EVENTS",
    "paid_order_consumer",
  );

  console.log("Paid-order consumer started.");

  for await (const msg of await consumer.consume({ max_messages: 1 })) {
    try {
      const { eventKey, payload } = JSON.parse(
        Buffer.from(msg.data).toString("utf8"),
      );

      const result = await db.query(
        `INSERT INTO processed_paid_orders (event_key, order_id, payload)
         VALUES ($1, $2, $3::jsonb)
         ON CONFLICT (event_key) DO NOTHING`,
        [eventKey, payload.orderId, JSON.stringify(payload)],
      );

      msg.ack();
      console.log(`${result.rowCount ? "Processed" : "Ignored duplicate"} ${eventKey}`);
    } catch (error) {
      console.error(`Consumer failed: ${error.message}`);
      msg.nak(1000);
    }
  }
} finally {
  await nc.close();
  await db.end();
}