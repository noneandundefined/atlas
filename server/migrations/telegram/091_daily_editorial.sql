BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=91) AS installed \gset
\if :installed
\else

ALTER TABLE channel_policies ADD COLUMN official_source_checked boolean NOT NULL DEFAULT false;

-- A deliberately removed source must not come back on the next tick.
CREATE FUNCTION seed_editorial_source(cfg channel_policies,run_id bigint,stamp timestamptz)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    address constant text := 'https://www.federalreserve.gov/feeds/press_monetary.xml';
BEGIN
    IF cfg.official_source_checked OR cfg.paused OR cfg.mode='auto'
       OR NOT EXISTS (SELECT FROM channel_bindings c WHERE (c.space_id,c.channel_id)=(cfg.space_id,cfg.channel_id)
                       AND c.direct AND c.bound_by<run_id)
       OR NOT EXISTS (SELECT FROM schedules s JOIN schedule_runs r ON r.schedule_id=s.id
                      WHERE s.id=cfg.schedule_id AND s.enabled AND s.purpose='edition' AND r.job_id=run_id
                        AND r.origin='clock' AND active_space(s) AND stamp-r.planned_at BETWEEN interval '0' AND s.late_limit) THEN
        RETURN false;
    END IF;
    UPDATE channel_policies SET official_source_checked=true
      WHERE (space_id,channel_id)=(cfg.space_id,cfg.channel_id) AND NOT official_source_checked;
    IF NOT FOUND OR EXISTS (SELECT FROM editorial_materials m WHERE m.space_id=cfg.space_id AND m.kind='source') THEN
        RETURN false;
    END IF;
    INSERT INTO editorial_profiles(space_id) VALUES(cfg.space_id) ON CONFLICT DO NOTHING;
    INSERT INTO editorial_materials(space_id,kind,content,feed_kind,terms) VALUES(
        cfg.space_id,'source',address,'rss','Совет управляющих ФРС США. Официальное заявление, источник указываем.');
    RETURN true;
END $$;

ALTER FUNCTION news_request(channel_policies,timestamptz,text,text,bigint) RENAME TO request_before_daily_editorial;
CREATE FUNCTION news_request(cfg channel_policies,at_time timestamptz,zone_name text,operation text,
                             version_id bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT request_before_daily_editorial(cfg,at_time,zone_name,operation,version_id)
        ||jsonb_build_object('snapshot_time',at_time)
$$;

ALTER FUNCTION supported_text(text,news_observations) RENAME TO supported_before_daily_editorial;
CREATE FUNCTION supported_text(article text,n news_observations) RETURNS boolean LANGUAGE plpgsql STABLE AS $$
DECLARE
    facts text;
BEGIN
    IF n.kind NOT IN ('api','rss','search') THEN
        RETURN supported_before_daily_editorial(article,n);
    END IF;
    facts := regexp_replace(article,E'^\\*\\*Важное на рынке\\*\\*\\n+','');
    facts := regexp_replace(facts,E'(?m)^\\*\\*([^*\\n]+)\\*\\*$','\1','g');
    RETURN supported_before_daily_editorial(btrim(facts),n);
END $$;

ALTER FUNCTION prepare_edition(channel_policies,editorial_profiles,bigint,date,jsonb) RENAME TO prepare_before_daily_editorial;
CREATE FUNCTION prepare_edition(cfg channel_policies,profile editorial_profiles,run_id bigint,
        local_day date,failed jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb := prepare_before_daily_editorial(cfg,profile,run_id,local_day,failed);
    style jsonb := channel_style_profile(cfg.space_id);
    source news_observations;
    article text;
BEGIN
    IF plan->>'op' IS DISTINCT FROM 'render' OR cfg.mode='auto' OR NOT EXISTS (
        SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN channel_bindings c ON c.space_id=u.memory_id AND c.channel_id=cfg.channel_id AND c.bound_by<j.id
          WHERE j.id=run_id AND u.event->>'kind'='edition' AND u.memory_id=cfg.space_id
    ) THEN
        RETURN plan;
    END IF;
    SELECT * INTO STRICT source FROM news_observations WHERE id=(plan->>'observation')::bigint AND job_id=run_id;

    -- Style contributes formatting only. Scheduled public drafts don't pass
    -- private examples or a channel transcript to a model.
    IF style IS NULL THEN
        RETURN plan-'context';
    END IF;
    article := CASE WHEN style->>'heading'='market' THEN '**Важное на рынке**'
                    WHEN style->>'heading'='topic' AND source.title<>source.fact THEN source.title END;
    article := COALESCE(article||CASE WHEN style->>'paragraphs'='separate' THEN E'\n\n' ELSE E'\n' END,'')||
               CASE WHEN style->>'emphasis'='selective' AND strpos(source.fact,'*')=0 THEN '**'||source.fact||'**'
                    ELSE source.fact END;
    IF NOT supported_text(article,source) OR length(article||source.primary_url)>750 THEN
        RETURN plan-'context';
    END IF;
    RETURN (plan-'context')||jsonb_build_object('body',article,'theme',
        CASE WHEN style->>'cover' IN ('illustration','chart') THEN 'illustration' ELSE 'cover' END);
END $$;

ALTER FUNCTION store_edition(channel_policies,updates,bigint,jsonb,timestamptz,text) RENAME TO store_before_daily_editorial;
CREATE FUNCTION store_edition(cfg channel_policies,src updates,run_id bigint,req jsonb,
                              at_time timestamptz,zone_name text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    result jsonb := store_before_daily_editorial(cfg,src,run_id,req,at_time,zone_name);
    v post_versions;
    n news_observations;
BEGIN
    IF src.event->>'kind' IS DISTINCT FROM 'edition' OR cfg.mode='auto' OR NOT EXISTS (
        SELECT FROM channel_bindings c WHERE (c.space_id,c.channel_id)=(cfg.space_id,cfg.channel_id) AND c.bound_by<run_id
    ) THEN
        RETURN result;
    END IF;
    SELECT * INTO v FROM post_versions WHERE id=run_id AND origin='daily' AND state='draft';
    IF NOT FOUND THEN
        RETURN result;
    END IF;
    SELECT * INTO STRICT n FROM news_observations WHERE id=v.observation_id;
    RETURN jsonb_build_object('text',format(E'📝 Рыночный черновик · #%s v%s\nИсточник опубликовал · %s UTC\nПроверено · %s UTC\n%s\n\n%s',
        v.root_id,v.version,
        to_char(n.published_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI'),to_char(n.checked_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI'),
        COALESCE(v.note,'Открой версию в редакции, чтобы сверить выпуск.'),v.caption),
        'buttons',jsonb_build_array(jsonb_build_object('text','В редакцию','action','post_editorial_review',
            'selection',jsonb_build_object('id',v.id))));
END $$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_daily_editorial;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v post_versions;
    reviewed bigint;
    answer jsonb;
BEGIN
    IF src.event->>'kind'='edition' THEN
        PERFORM seed_editorial_source(cfg,run_id,at_time);
    ELSIF src.event->>'kind'='callback' THEN
        SELECT b.job_id INTO reviewed FROM buttons b JOIN topics t ON t.current_menu=b.job_id
          JOIN jobs j ON j.id=b.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
          WHERE b.action='post_editorial_review' AND b.token::text=src.event->>'button' AND b.reserved_by=run_id
            AND b.used_at IS NULL AND b.expires_at>now() AND b.selection->>'id'=b.job_id::text
            AND b.job_id=(src.event->>'message_id')::bigint
            AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
            AND (u.memory_id,u.memory_generation)=(src.memory_id,src.memory_generation);
        IF FOUND THEN
            SELECT * INTO v FROM post_versions WHERE id=reviewed AND origin='daily'
              AND state='draft' AND revision=cfg.revision AND (space_id,channel_id)=(cfg.space_id,cfg.channel_id)
              AND zone=COALESCE(zone_name,'UTC') AND NOT EXISTS (
                  SELECT FROM post_versions p WHERE p.space_id=cfg.space_id AND p.channel_id=cfg.channel_id
                    AND p.id>reviewed AND p.state IN ('draft','blocked','approved'));
            IF NOT FOUND THEN
                RETURN '{"text":"Версия устарела. Открой актуальный выпуск через /post."}';
            END IF;
            answer := post_preview(v,cfg.mode<>'draft' AND NOT cfg.paused AND publication_enabled(cfg.space_id,src.received_at)
                AND at_time<=v.release_at+interval '15 minutes');
            IF at_time>v.release_at+interval '15 minutes' AND telegram_units(answer->>'text')<=910 THEN
                answer := jsonb_set(answer,'{text}',to_jsonb((answer->>'text')||
                    E'\n\nВремя выпуска прошло. Назначь новое через /post at ГГГГ-ММ-ДД ЧЧ:ММ.'));
            END IF;
            RETURN answer;
        END IF;
    END IF;
    RETURN start_before_daily_editorial(src,cfg,run_id,at_time,zone_name);
END $$;

INSERT INTO atlas_migrations(version) VALUES(91);
\endif
COMMIT;
