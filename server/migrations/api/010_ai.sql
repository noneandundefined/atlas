CREATE TABLE models (
    model text PRIMARY KEY,
    capability text NOT NULL CHECK (capability IN ('text','image','unknown')),
    verified boolean NOT NULL DEFAULT false
);

CREATE TABLE assignments (
    task text PRIMARY KEY CHECK (task IN ('chat','analysis','news','signal','post','image','studio','course')),
    model text NOT NULL REFERENCES models ON DELETE CASCADE
);

CREATE TABLE ai_usage (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    at timestamptz NOT NULL DEFAULT now(),
    task text NOT NULL,
    model text NOT NULL,
    input_tokens bigint,
    output_tokens bigint,
    estimated_rub numeric(18,8),
    duration_ms bigint,
    status text NOT NULL,
    reserved integer NOT NULL
);

CREATE INDEX ai_usage_time ON ai_usage(at);

CREATE TABLE chat (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    request_id uuid UNIQUE NOT NULL,
    message text NOT NULL,
    reply text,
    status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','running','succeeded','failed','cancelled','unknown')),
    created_at timestamptz NOT NULL DEFAULT now(),
    started_at timestamptz,
    finished_at timestamptz
);

CREATE INDEX chat_queue ON chat(id) WHERE status IN ('queued','running');

CREATE FUNCTION reserve_ai(p_task text,p_units integer,p_limit bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    selected text;
    attempt bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(41525802);
    SELECT model INTO selected FROM assignments JOIN models USING(model)
      WHERE task=p_task AND capability=CASE WHEN p_task='image' THEN 'image' ELSE 'text' END;
    IF selected IS NULL OR NOT EXISTS(SELECT FROM credentials WHERE name='tooken' AND available) OR
       (SELECT coalesce(sum(reserved),0) FROM ai_usage WHERE at>=current_date)+p_units>p_limit OR
       (SELECT count(*) FROM ai_usage WHERE status='running' AND at>now()-interval '10 minutes')>=3 THEN
        RETURN NULL;
    END IF;
    INSERT INTO ai_usage(task,model,status,reserved) VALUES(p_task,selected,'running',p_units)
      RETURNING id INTO attempt;
    RETURN jsonb_build_object('id',attempt::text,'model',selected);
END $$;
