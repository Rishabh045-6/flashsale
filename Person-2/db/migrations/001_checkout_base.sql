CREATE TABLE reservations (
    id integer PRIMARY KEY,
    state text NOT NULL,
    expires_at timestamptz NOT NULL,
    payment_deadline timestamptz
);

CREATE TABLE orders (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reservation_id integer NOT NULL UNIQUE REFERENCES reservations(id),
    state text NOT NULL,
    psp_auth_id text,
    psp_capture_id text
);

CREATE TABLE sagas (
    reservation_id integer PRIMARY KEY REFERENCES reservations(id),
    next_step text NOT NULL
);

CREATE TABLE simulated_captures (
    reservation_id integer PRIMARY KEY REFERENCES reservations(id),
    capture_id text NOT NULL UNIQUE
);