CREATE TABLE refund_jobs (
    capture_id text PRIMARY KEY REFERENCES simulated_captures(capture_id),
    completed_at timestamptz
);

CREATE TABLE simulated_refunds (
    capture_id text PRIMARY KEY REFERENCES simulated_captures(capture_id),
    refund_id text NOT NULL UNIQUE,
    refunded_at timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION receive_capture(
    p_event_id text,
    p_reservation_id integer,
    p_capture_id text
)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
    reservation_state text;
BEGIN
    PERFORM 1
    FROM simulated_captures
    WHERE capture_id = p_capture_id AND reservation_id = p_reservation_id;

    IF NOT FOUND THEN
        RETURN 'unknown_capture';
    END IF;

    INSERT INTO webhook_dedup (event_id)
    VALUES (p_event_id)
    ON CONFLICT DO NOTHING;

    IF NOT FOUND THEN
        RETURN 'duplicate';
    END IF;

    SELECT state INTO STRICT reservation_state
    FROM reservations
    WHERE id = p_reservation_id
    FOR UPDATE;

    IF reservation_state IN ('FAILED', 'EXPIRED', 'CANCELLED') THEN
        INSERT INTO refund_jobs (capture_id)
        VALUES (p_capture_id)
        ON CONFLICT DO NOTHING;

        IF FOUND THEN
            RETURN 'refund_queued';
        END IF;

        RETURN 'refund_already_queued';
    END IF;

    IF reservation_state IN ('HELD', 'PAYMENT_PENDING') THEN
        -- Let the same event be retried once checkout state is resolved.
        DELETE FROM webhook_dedup WHERE event_id = p_event_id;
        RETURN 'retry_later';
    END IF;

    -- The capture reconciliation path handles AUTHORIZED reservations.
    RETURN 'ignored';
END;
$$;