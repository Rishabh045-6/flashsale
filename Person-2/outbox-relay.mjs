import { writeSync } from "node:fs";
import { setTimeout as delay } from "node:timers/promises";
import pg from "pg";
import { connect } from "@nats-io/transport-node";
import { jetstream, jetstreamManager } from "@nats-io/jetstream";

const args = process.argv.slice(2);
const eventKey = args.find((arg) => !arg.startsWith("--")) ?? null;
const crashAfterAck = args.includes("--crash-after-ack");

if (crashAfterAck && !eventKey) {
  throw new Error("--crash-after-ack requires a specific event key");
}

const db = new pg.Pool({ connectionString: process.env.DATABASE_URL });
const nc = await connect({
  servers: process.env.NATS_URL ?? "nats://127.0.0.1:4222",
});

try {
  const manager = await jetstreamManager(nc);
  await manager.streams.add({
    name: "ORDER_EVENTS",
    subjects: ["order.paid"],
    storage: "file",
    retention: "limits",
  });

  const js = jetstream(nc);

  do {
    try {
      const { rows } = await db.query(
        `SELECT id, event_key, topic, payload
         FROM outbox
         WHERE published_at IS NULL
           AND topic = 'order.paid'
           AND ($1::text IS NULL OR event_key = $1)
         ORDER BY id
         LIMIT 1`,
        [eventKey],
      );

      if (!rows.length) {
        if (eventKey) console.log(`No unpublished row for ${eventKey}.`);
        else await delay(1000);
        continue;
      }

      const event = rows[0];
      const ack = await js.publish(
        event.topic,
        Buffer.from(JSON.stringify({
          eventKey: event.event_key,
          payload: event.payload,
        })),
      );

      if (crashAfterAck) {
        writeSync(2, `Broker acknowledged ${event.event_key} at sequence ${ack.seq}. Simulating crash.\n`);
        process.exit(86);
      }

      await db.query(
        `UPDATE outbox SET published_at = now()
         WHERE id = $1 AND published_at IS NULL`,
        [event.id],
      );

      console.log(`Published ${event.event_key} at sequence ${ack.seq}.`);
    } catch (error) {
      if (eventKey) throw error;
      console.error(`Outbox relay failed: ${error.message}`);
      await delay(1000);
    }
  } while (!eventKey);
} finally {
  await nc.close();
  await db.end();
}