CREATE TABLE IF NOT EXISTS media_settings (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    courses_enabled boolean NOT NULL DEFAULT false,
    daily integer NOT NULL DEFAULT 0 CHECK (daily BETWEEN 0 AND 12),
    auto_release boolean NOT NULL DEFAULT false,
    youtube text NOT NULL DEFAULT '' CHECK (youtube = '' OR youtube ~ '^UC[A-Za-z0-9_-]{22}$'),
    revision bigint NOT NULL DEFAULT 1
);
INSERT INTO media_settings DEFAULT VALUES ON CONFLICT DO NOTHING;

-- Only studio jobs have a publication lifecycle. A course cannot enter it even by mistake.
CREATE TABLE IF NOT EXISTS media_jobs (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    request_key text NOT NULL UNIQUE,
    kind text NOT NULL CHECK (kind IN ('studio','course')),
    spec jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    state text NOT NULL DEFAULT 'queued',
    CHECK (state IN ('queued','rendering','cancelled','failed')
        OR kind = 'course' AND state = 'ready'
        OR kind = 'studio' AND state IN ('review','approved','sending','published','unknown','export_only','blocked')),
    attempt integer NOT NULL DEFAULT 0,
    lease_until timestamptz,
    artifact uuid UNIQUE,
    progress jsonb,
    issue text,
    result jsonb,
    ready_at timestamptz,
    destination text NOT NULL DEFAULT '',
    revision bigint,
    auto_release boolean NOT NULL DEFAULT false CHECK (NOT auto_release OR kind = 'studio'),
    receipt jsonb
);
CREATE INDEX IF NOT EXISTS media_queue ON media_jobs(state, id);

CREATE TABLE IF NOT EXISTS courses (
    id bigint PRIMARY KEY,
    job bigint UNIQUE NOT NULL REFERENCES media_jobs,
    day date NOT NULL UNIQUE,
    status text NOT NULL DEFAULT 'ready' CHECK (status = 'ready'),
    title text NOT NULL,
    body text NOT NULL,
    sources jsonb NOT NULL,
    artifact uuid NOT NULL UNIQUE,
    metadata jsonb NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS unique_course_topic ON courses(lower(title));

CREATE OR REPLACE FUNCTION media_transition() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    status_text text;
BEGIN
    IF NEW.state=OLD.state THEN RETURN NEW; END IF;
    INSERT INTO activity(actor,action,status)
    VALUES('atlas',NEW.kind || '.' || NEW.state,
        CASE WHEN NEW.state IN ('failed','unknown','blocked') THEN 502 ELSE 200 END);
    IF NEW.kind='studio' AND NEW.state IN ('review','failed','cancelled') THEN
        UPDATE automation_runs r SET
            status=CASE WHEN NEW.state='review' THEN 'review' ELSE 'failed' END,
            error=CASE WHEN NEW.state='review' THEN NULL ELSE coalesce(NEW.issue,NEW.state) END
        FROM automations a WHERE r.rule=a.id AND a.output='video'
            AND r.output_id=NEW.id AND r.status IN ('rendering','review');
    END IF;

    status_text := CASE NEW.state
        WHEN 'published' THEN 'Публикация подтверждена площадкой'
        WHEN 'unknown' THEN 'Статус отправки не подтверждён. Не отправляйте ролик повторно'
        WHEN 'export_only' THEN 'Внешняя отправка недоступна. Скачайте MP4 и описание'
        WHEN 'blocked' THEN 'Площадка отклонила отправку'
        WHEN 'failed' THEN 'Не удалось подготовить материал'
        ELSE NULL END;
    IF status_text IS NOT NULL THEN
        INSERT INTO notifications(kind,summary,target)
        VALUES(CASE WHEN NEW.state='failed' THEN 'material_error' ELSE 'publication' END,
            status_text,CASE WHEN NEW.kind='course' THEN 'courses' ELSE 'studio_' || NEW.id END)
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN NEW;
END;
$$;
CREATE OR REPLACE TRIGGER media_transition AFTER UPDATE OF state ON media_jobs
    FOR EACH ROW EXECUTE FUNCTION media_transition();

CREATE OR REPLACE FUNCTION media_enqueue(k text, p jsonb) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    result_id bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(41525850);
    SELECT id INTO result_id FROM media_jobs WHERE request_key=k AND spec=p;
    IF FOUND THEN RETURN result_id; END IF;
    IF (SELECT count(*) FROM media_jobs WHERE state IN ('queued','rendering')) >= 32 THEN RETURN NULL; END IF;

    INSERT INTO media_jobs(request_key,kind,spec,destination,revision,auto_release)
    SELECT k,'studio',p,youtube,revision,auto_release AND p->>'kind' = 'atlas'
    FROM media_settings
    ON CONFLICT(request_key) DO UPDATE SET request_key=k WHERE media_jobs.spec=p
    RETURNING id INTO result_id;
    RETURN result_id;
END;
$$;

CREATE OR REPLACE FUNCTION media_news(n bigint, k text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    p jsonb;
BEGIN
    IF k IS NULL OR length(k) NOT BETWEEN 1 AND 100 THEN RETURN NULL; END IF;
    SELECT jsonb_build_object('kind','news','news_id',id,'idea',left(title || '. ' || summary,900),
                              'source',url,'published_at',published_at,'demo',demo)
    INTO p FROM news WHERE id=n AND NOT withdrawn;
    IF NOT FOUND THEN RETURN NULL; END IF;
    RETURN media_enqueue(CASE WHEN k LIKE 'user:%' THEN k ELSE 'news:' || k END,p);
END;
$$;

CREATE OR REPLACE FUNCTION media_schedule(zone_name text, tick_at timestamptz DEFAULT now()) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    today date := (tick_at AT TIME ZONE zone_name)::date;
    cfg media_settings;
    slot integer;
BEGIN
    SELECT * INTO cfg FROM media_settings FOR UPDATE;
    IF cfg.courses_enabled AND NOT EXISTS (SELECT FROM courses WHERE day=today)
       AND NOT EXISTS (SELECT FROM media_jobs WHERE kind='course' AND state IN ('queued','rendering')) THEN
        INSERT INTO media_jobs(request_key,kind,spec)
        SELECT 'course:' || today::text,'course',jsonb_build_object('day',today,'number',coalesce(max(id),0)+1)
        FROM courses ON CONFLICT(request_key) DO NOTHING;
    END IF;
    FOR slot IN 1..cfg.daily LOOP
        PERFORM media_enqueue('daily:' || today::text || ':' || slot,
            jsonb_build_object('kind','atlas','audio','music','seconds',16));
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION media_claim() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    j media_jobs;
    history jsonb;
BEGIN
    UPDATE media_jobs SET state='unknown',issue='delivery_interrupted'
    WHERE state='sending' AND lease_until < now();
    UPDATE media_jobs SET state=CASE WHEN attempt>=3 THEN 'failed' ELSE 'queued' END,issue='render_interrupted'
    WHERE state='rendering' AND lease_until < now();

    SELECT * INTO j FROM media_jobs WHERE state='queued'
    ORDER BY kind='course' DESC,id LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN NULL; END IF;

    UPDATE media_jobs SET state='rendering',artifact=gen_random_uuid(),attempt=attempt+1,
        lease_until=now()+interval '2 minutes',progress=NULL,issue=NULL
    WHERE id=j.id RETURNING * INTO j;

    SELECT jsonb_agg(fingerprint) INTO history FROM (
        SELECT result->>'fingerprint' AS fingerprint FROM media_jobs
        WHERE kind='studio' AND result ? 'fingerprint' ORDER BY id DESC LIMIT 30
    ) recent;
    RETURN jsonb_build_object('id',j.id,'kind',j.kind,'spec',j.spec,'artifact',j.artifact,'auto',j.auto_release,
        'history',coalesce(history,'[]'),'recent',coalesce((SELECT jsonb_agg(mechanic) FROM
            (SELECT result->>'mechanic' AS mechanic FROM media_jobs WHERE kind='studio'
             AND result ? 'mechanic' ORDER BY id DESC LIMIT 3) v),'[]'));
END;
$$;

CREATE OR REPLACE FUNCTION media_complete(job_token uuid, payload jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    j media_jobs;
    lesson_no bigint;
BEGIN
    SELECT * INTO j FROM media_jobs WHERE artifact=job_token AND state='rendering'
        AND lease_until > now() FOR UPDATE;
    IF NOT FOUND THEN RETURN NULL; END IF;

    IF j.kind='course' THEN
        lesson_no := (j.spec->>'number')::bigint;
        IF EXISTS(SELECT FROM courses WHERE lower(title)=lower(payload->>'title') OR body=payload->>'body') THEN
            UPDATE media_jobs SET state='failed',issue='repeated_topic' WHERE id=j.id;
            RETURN NULL;
        END IF;
        INSERT INTO courses(id,day,job,title,body,sources,artifact,metadata)
        VALUES(lesson_no,(j.spec->>'day')::date,j.id,payload->>'title',payload->>'body',
               payload->'sources',job_token,payload-'body'-'sources'-'title');
    END IF;

    UPDATE media_jobs SET state=CASE WHEN kind='course' THEN 'ready' ELSE 'review' END,
        result=CASE WHEN kind='studio' THEN payload END, ready_at=now(),lease_until=NULL
    WHERE id=j.id;
    INSERT INTO notifications(kind,summary,target) VALUES('material',
        CASE WHEN j.kind='course' THEN 'В библиотеке новый урок' ELSE 'Ролик готов к проверке' END,
        CASE WHEN j.kind='course' THEN 'course_' || lesson_no ELSE 'studio_' || j.id END)
    ON CONFLICT DO NOTHING;
    RETURN CASE WHEN j.kind='course' THEN 'course_' || lesson_no ELSE 'studio_' || j.id END;
END;
$$;

-- Reserve exactly one delivery before crossing the HTTP boundary. Reclaiming a
-- renderer is safe. Reclaiming an uncertain upload could publish it twice.
CREATE OR REPLACE FUNCTION media_reserve() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    j media_jobs;
    cfg media_settings;
    automatic boolean;
BEGIN
    SELECT * INTO cfg FROM media_settings FOR UPDATE;
    SELECT * INTO j FROM media_jobs WHERE kind='studio' AND
      (state='approved' OR (state='review' AND auto_release AND cfg.auto_release
                            AND ready_at <= now()-interval '48 hours'))
    ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN NULL; END IF;
    automatic := j.state='review';
    IF j.destination='' OR cfg.revision IS DISTINCT FROM j.revision OR cfg.youtube<>j.destination
       OR j.result#>>'{quality,ok}' IS DISTINCT FROM 'true'
       OR (automatic AND (j.spec->>'kind' IS DISTINCT FROM 'atlas'
           OR j.result#>>'{facts,kind}' IS DISTINCT FROM 'simulation'))
       OR j.spec->>'kind'='news' AND NOT EXISTS (
           SELECT FROM news WHERE id=(j.spec->>'news_id')::bigint AND NOT withdrawn AND NOT demo
           AND url=j.spec->>'source' AND published_at>now()-interval '48 hours'
           AND left(title || '. ' || summary,900)=j.spec->>'idea'
       ) THEN
        UPDATE media_jobs SET state='export_only',issue='check_destination_or_policy' WHERE id=j.id;
        RETURN NULL;
    END IF;
    UPDATE media_jobs SET state='sending',lease_until=now()+interval '12 minutes' WHERE id=j.id;
    RETURN jsonb_build_object('artifact',j.artifact,'destination',j.destination,'data',j.result,
                              'id',j.id,'auto',automatic,'revision',j.revision);
END;
$$;
