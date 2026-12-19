CREATE TABLE inventory (
    sale_id integer NOT NULL,
    item_id integer NOT NULL,
    total integer NOT NULL CHECK (total >= 0),
    available integer NOT NULL CHECK (available >= 0 AND available <= total),
    PRIMARY KEY (sale_id, item_id)
);

ALTER TABLE reservations
    ADD COLUMN sale_id integer,
    ADD COLUMN item_id integer,
    ADD FOREIGN KEY (sale_id, item_id)
        REFERENCES inventory (sale_id, item_id);

CREATE FUNCTION expire_payment(p_reservation_id integer)
RETURNS boolean
LANGUAGE plpgsql
AS $$
DECLARE
    expired reservations%ROWTYPE;
BEGIN
    UPDATE reservations
    SET state = 'FAILED'
    WHERE id = p_reservation_id
      AND state = 'PAYMENT_PENDING'
      AND payment_deadline <= statement_timestamp()
    RETURNING * INTO expired;

    IF NOT FOUND THEN
        RETURN false;
    END IF;

    UPDATE orders
    SET state = 'CANCELLED'
    WHERE reservation_id = expired.id AND state = 'PENDING';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Missing pending order for reservation %', expired.id;
    END IF;

    UPDATE sagas
    SET next_step = 'DONE'
    WHERE reservation_id = expired.id AND next_step = 'AUTHORIZE';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Missing AUTHORIZE saga for reservation %', expired.id;
    END IF;

    UPDATE inventory
    SET available = available + 1
    WHERE sale_id = expired.sale_id
      AND item_id = expired.item_id
      AND available < total;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cannot release inventory for reservation %', expired.id;
    END IF;

    RETURN true;
END;
$$;