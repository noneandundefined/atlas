CREATE TABLE installation (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    owner_id bigint NOT NULL CHECK (owner_id > 0),
    bot_id bigint NOT NULL CHECK (bot_id > 0),
    demo boolean NOT NULL,
    nickname text,
    avatar text,
    description text NOT NULL DEFAULT '',
    telegram_name text,
    telegram_avatar text,
    telegram_username text
);

CREATE TABLE sessions (
    digest text PRIMARY KEY,
    proof text NOT NULL UNIQUE,
    mini boolean NOT NULL,
    expires_at timestamptz NOT NULL,
    revoked boolean NOT NULL DEFAULT false
);

CREATE INDEX sessions_expiry ON sessions(expires_at);

CREATE TABLE credentials (
    name text PRIMARY KEY,
    sealed bytea NOT NULL,
    checked_at timestamptz DEFAULT now(),
    available boolean NOT NULL DEFAULT true
);

CREATE TABLE activity (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    at timestamptz NOT NULL DEFAULT now(),
    actor text NOT NULL CHECK (actor IN ('owner','atlas')),
    action text NOT NULL,
    status int NOT NULL
);

CREATE INDEX activity_time ON activity(at);

CREATE TABLE notes (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    request_id uuid NOT NULL UNIQUE,
    kind text NOT NULL CHECK (kind IN ('note','diary')),
    title text NOT NULL,
    body text NOT NULL,
    version integer NOT NULL DEFAULT 1,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE notifications (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    kind text NOT NULL,
    summary text NOT NULL,
    target text NOT NULL CHECK (target ~ '^[A-Za-z0-9_-]{1,64}$'),
    created_at timestamptz NOT NULL DEFAULT now(),
    read_at timestamptz,
    delivery text NOT NULL DEFAULT 'pending'
        CHECK (delivery IN ('pending','internal','sending','sent','failed','unknown','demo')),
    attempted_at timestamptz,
    receipt bigint,
    UNIQUE(kind,target)
);

CREATE INDEX notification_queue ON notifications(id) WHERE delivery='pending';

CREATE TABLE audience (
    platform text NOT NULL,
    day date NOT NULL DEFAULT current_date,
    measured_at timestamptz NOT NULL DEFAULT now(),
    subscribers bigint CHECK (subscribers>=0),
    views bigint CHECK (views>=0),
    engagement bigint CHECK (engagement>=0),
    PRIMARY KEY (platform, day)
);

CREATE TABLE workers (
    role text PRIMARY KEY,
    checked_at timestamptz NOT NULL DEFAULT now()
);
