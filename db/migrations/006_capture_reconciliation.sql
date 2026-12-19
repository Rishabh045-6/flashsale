CREATE TABLE IF NOT EXISTS simulated_capture_response_losses (
    reservation_id integer PRIMARY KEY REFERENCES reservations(id)
);