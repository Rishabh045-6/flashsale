CREATE TABLE simulated_authorizations (
    auth_id text PRIMARY KEY,
    reservation_id integer NOT NULL REFERENCES reservations(id),
    state text NOT NULL DEFAULT 'AUTHORIZED'
        CHECK (state IN ('AUTHORIZED', 'VOIDED')),
    voided_at timestamptz
);

CREATE TABLE webhook_dedup (
    event_id text PRIMARY KEY,
    received_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE void_jobs (
    auth_id text PRIMARY KEY REFERENCES simulated_authorizations(auth_id),
    completed_at timestamptz
);

CREATE FUNCTION receive_authorization(
    p_event_id text,
    p_reservation_id integer,
    p_auth_id text
)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
    reservation reservations%ROWTYPE;
BEGIN
    PERFORM 1
    FROM simulated_authorizations
    WHERE auth_id = p_auth_id AND reservation_id = p_reservation_id;

    IF NOT FOUND THEN
        RETURN 'unknown_authorization';
    END IF;

    INSERT INTO webhook_dedup (event_id)
    VALUES (p_event_id)
    ON CONFLICT DO NOTHING;

    IF NOT FOUND THEN
        RETURN 'duplicate';
    END IF;

    SELECT * INTO STRICT reservation
    FROM reservations
    WHERE id = p_reservation_id
    FOR UPDATE;

    IF reservation.state = 'PAYMENT_PENDING' THEN
        IF reservation.payment_deadline IS NULL THEN
            RAISE EXCEPTION 'Missing payment deadline for reservation %', p_reservation_id;
        END IF;

        IF reservation.payment_deadline > statement_timestamp() THEN
            UPDATE reservations SET state = 'AUTHORIZED'
            WHERE id = p_reservation_id;

            UPDATE orders SET psp_auth_id = p_auth_id
            WHERE reservation_id = p_reservation_id AND state = 'PENDING';

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Missing pending order for reservation %', p_reservation_id;
            END IF;

            UPDATE sagas SET next_step = 'CAPTURE'
            WHERE reservation_id = p_reservation_id AND next_step = 'AUTHORIZE';

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Missing AUTHORIZE saga for reservation %', p_reservation_id;
            END IF;

            RETURN 'accepted';
        END IF;

        -- The callback can arrive after the deadline but before the expiry poll.
        PERFORM expire_payment(p_reservation_id);
        reservation.state := 'FAILED';
    END IF;

    IF reservation.state IN ('FAILED', 'EXPIRED', 'CANCELLED') THEN
        INSERT INTO void_jobs (auth_id)
        VALUES (p_auth_id)
        ON CONFLICT DO NOTHING;

        IF FOUND THEN
            RETURN 'void_queued';
        END IF;

        RETURN 'void_already_queued';
    END IF;

    RETURN 'ignored';
END;
$$;