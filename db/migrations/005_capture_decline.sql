CREATE TABLE simulated_capture_declines (
    reservation_id integer PRIMARY KEY REFERENCES reservations(id)
);

CREATE FUNCTION fail_declined_capture(p_reservation_id integer)
RETURNS boolean
LANGUAGE plpgsql
AS $$
DECLARE
    failed reservations%ROWTYPE;
    auth_id_to_void text;
BEGIN
    UPDATE reservations r
    SET state = 'FAILED'
    WHERE r.id = p_reservation_id
      AND r.state = 'AUTHORIZED'
      AND EXISTS (
          SELECT 1 FROM simulated_capture_declines d
          WHERE d.reservation_id = r.id
      )
      AND NOT EXISTS (
          SELECT 1 FROM simulated_captures c
          WHERE c.reservation_id = r.id
      )
    RETURNING r.* INTO failed;

    IF NOT FOUND THEN
        RETURN false;
    END IF;

    UPDATE orders
    SET state = 'CANCELLED'
    WHERE reservation_id = failed.id AND state = 'PENDING'
    RETURNING psp_auth_id INTO auth_id_to_void;

    IF NOT FOUND OR auth_id_to_void IS NULL THEN
        RAISE EXCEPTION 'Missing pending authorized order for reservation %', failed.id;
    END IF;

    UPDATE sagas
    SET next_step = 'DONE'
    WHERE reservation_id = failed.id AND next_step = 'CAPTURE';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Missing CAPTURE saga for reservation %', failed.id;
    END IF;

    UPDATE inventory
    SET available = available + 1
    WHERE sale_id = failed.sale_id
      AND item_id = failed.item_id
      AND available < total;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cannot release inventory for reservation %', failed.id;
    END IF;

    INSERT INTO void_jobs (auth_id)
    VALUES (auth_id_to_void)
    ON CONFLICT DO NOTHING;

    RETURN true;
END;
$$;