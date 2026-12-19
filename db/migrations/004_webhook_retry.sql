ALTER TABLE simulated_authorizations
    ADD COLUMN webhook_event_id text UNIQUE,
    ADD COLUMN webhook_delivered_at timestamptz;