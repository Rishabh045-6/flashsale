ALTER TABLE sagas
    ADD COLUMN step_started_at timestamptz NOT NULL DEFAULT statement_timestamp();

CREATE FUNCTION track_saga_step_start()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.step_started_at := statement_timestamp();
    RETURN NEW;
END;
$$;

CREATE TRIGGER saga_step_changed
BEFORE UPDATE OF next_step ON sagas
FOR EACH ROW
WHEN (OLD.next_step IS DISTINCT FROM NEW.next_step)
EXECUTE FUNCTION track_saga_step_start();

CREATE TABLE saga_stuck_alerts (
    reservation_id integer NOT NULL REFERENCES sagas(reservation_id),
    step text NOT NULL,
    step_started_at timestamptz NOT NULL,
    detected_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    PRIMARY KEY (reservation_id, step, step_started_at)
);