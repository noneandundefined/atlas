BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=17) AS installed \gset
\if :installed
\else

-- Production uses the database clock. The disposable acceptance database can
-- replace this function to drive the scheduler and the worker through a week.
CREATE FUNCTION publication_clock() RETURNS timestamptz LANGUAGE sql STABLE AS $$ SELECT now() $$;

ALTER TABLE schedules DROP CONSTRAINT schedules_purpose_check,
    ADD CONSTRAINT schedules_purpose_check CHECK (purpose IN
        ('reminder','goal','digest','automation','report','edition','release'));
ALTER TABLE editorial_materials
    ADD COLUMN feed_kind text CHECK (feed_kind IN ('api','rss','search')),
    ADD COLUMN terms text CHECK (length(terms) BETWEEN 1 AND 300);

CREATE TABLE channel_policies (
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    channel_id bigint NOT NULL CHECK (channel_id<0),
    mode text NOT NULL DEFAULT 'draft' CHECK (mode IN ('draft','approval','auto')),
    paused boolean NOT NULL DEFAULT false,
    history_days int NOT NULL DEFAULT 30 CHECK (history_days BETWEEN 1 AND 365),
    search_query text,
    schedule_id bigint REFERENCES schedules,
    revision bigint NOT NULL DEFAULT 1,
    PRIMARY KEY (space_id,channel_id)
);

CREATE TABLE news_observations (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id bigint NOT NULL REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    source_id bigint NOT NULL,
    recheck boolean NOT NULL,
    address text NOT NULL,
    kind text NOT NULL,
    terms text NOT NULL,
    event_key text NOT NULL,
    primary_url text NOT NULL,
    title text NOT NULL,
    fact text NOT NULL,
    lexemes text[] NOT NULL,
    published_at timestamptz NOT NULL,
    checked_at timestamptz NOT NULL,
    UNIQUE (job_id,recheck,source_id,primary_url,fact)
);
CREATE INDEX recent_news ON news_observations(space_id,checked_at);

CREATE TABLE post_versions (
    id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL,
    channel_id bigint NOT NULL,
    revision bigint NOT NULL,
    topic text NOT NULL,
    root_id bigint NOT NULL REFERENCES jobs,
    version integer NOT NULL,
    origin text NOT NULL CHECK (origin IN ('daily','manual')),
    zone text NOT NULL,
    release_at timestamptz NOT NULL,
    observation_id bigint NOT NULL REFERENCES news_observations ON DELETE CASCADE,
    body text NOT NULL,
    caption text NOT NULL CHECK (char_length(caption) BETWEEN 1 AND 1024),
    theme text NOT NULL CHECK (theme IN ('cover','illustration')),
    image bytea NOT NULL CHECK (octet_length(image) BETWEEN 8 AND 4194304),
    note text,
    state text NOT NULL DEFAULT 'draft' CHECK (state IN
        ('draft','approved','replaced','cancelled','rejected','unknown','sent','blocked')),
    reason text,
    created_at timestamptz NOT NULL DEFAULT publication_clock(),
    UNIQUE(root_id,version),
    FOREIGN KEY(space_id,channel_id) REFERENCES channel_policies ON DELETE CASCADE
);
CREATE INDEX post_history ON post_versions(space_id,channel_id,id DESC);

CREATE TABLE post_decisions (
    version_id bigint PRIMARY KEY REFERENCES post_versions ON DELETE CASCADE,
    job_id bigint NOT NULL REFERENCES jobs,
    automatic boolean NOT NULL,
    channel_id bigint NOT NULL,
    release_at timestamptz NOT NULL,
    caption_hash bytea NOT NULL,
    image_hash bytea NOT NULL,
    approved_at timestamptz NOT NULL DEFAULT publication_clock()
);

-- Keep a compact receipt even if the owner clears a project. A forgotten or
-- timed-out daily delivery must not reopen that channel's local date.
CREATE TABLE channel_deliveries (
    version_id bigint PRIMARY KEY REFERENCES jobs,
    job_id bigint UNIQUE NOT NULL REFERENCES jobs,
    channel_id bigint NOT NULL,
    local_day date NOT NULL,
    origin text NOT NULL CHECK (origin IN ('daily','manual')),
    state text NOT NULL DEFAULT 'unknown' CHECK (state IN ('unknown','sent')),
    checked_at timestamptz NOT NULL,
    caption_hash bytea NOT NULL,
    image_hash bytea NOT NULL,
    message_id bigint,
    link text,
    cost_microusd bigint NOT NULL DEFAULT 0,
    UNIQUE(channel_id,message_id)
);
CREATE UNIQUE INDEX one_daily_post ON channel_deliveries(channel_id,local_day) WHERE origin='daily';

CREATE FUNCTION forget_news() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM channel_policies WHERE space_id=NEW.id;
    DELETE FROM news_observations WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER clear_news AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION forget_news();

CREATE FUNCTION news_similar(a news_observations,b news_observations) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$
    SELECT a.primary_url=b.primary_url OR a.event_key=b.event_key OR
        (cardinality(a.lexemes)>=3 AND cardinality(b.lexemes)>=3 AND
         (SELECT count(*) FROM unnest(a.lexemes) x WHERE x=ANY(b.lexemes))*10 >=
            8*greatest(cardinality(a.lexemes),cardinality(b.lexemes)))
$$;

CREATE FUNCTION news_feeds(scope bigint,policy channel_policies) RETURNS jsonb
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object('id',id,'address',content,'kind',feed_kind,
        'terms',terms,'query',CASE WHEN feed_kind='search' THEN policy.search_query END) ORDER BY id),'[]')
    FROM editorial_materials WHERE space_id=scope AND kind='source' AND terms IS NOT NULL
       AND (feed_kind<>'search' OR policy.search_query IS NOT NULL)
$$;

CREATE FUNCTION news_request(cfg channel_policies,at_time timestamptz,zone_name text,operation text,
                             version_id bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('op',operation,'feeds',news_feeds(cfg.space_id,cfg),
        'revision',cfg.revision,'id',version_id,'day',(at_time AT TIME ZONE zone_name)::date)
$$;

CREATE FUNCTION record_news(cfg channel_policies,p_job bigint,items jsonb,at_time timestamptz,is_check boolean)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                  title,fact,lexemes,published_at,checked_at)
    SELECT p_job,cfg.space_id,is_check,m.id,m.content,m.feed_kind,m.terms,r.event,r.url,r.title,r.fact,
           tsvector_to_array(to_tsvector('russian',r.fact)),r.published,at_time
    FROM jsonb_to_recordset(items) r(feed bigint,title text,url text,fact text,event text,published timestamptz)
      JOIN editorial_materials m ON m.id=r.feed AND m.kind='source' AND m.space_id=cfg.space_id
    WHERE r.published BETWEEN at_time-interval '24 hours' AND at_time AND m.terms IS NOT NULL
      AND EXISTS (SELECT FROM editorial_materials permitted WHERE permitted.space_id=cfg.space_id
          AND permitted.kind='source' AND split_part(permitted.content,'/',3)=split_part(r.url,'/',3))
    ON CONFLICT DO NOTHING
$$;

CREATE FUNCTION post_preview(v post_versions,can_approve boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    choices jsonb := '[]';
    selection jsonb := jsonb_build_object('id',v.id);
    summary text;
BEGIN
    IF v.state='draft' THEN
        IF can_approve AND v.note IS NULL THEN
            choices := jsonb_build_array(jsonb_build_object('text','Одобрить','action','post_approve','selection',selection));
        END IF;
        choices := choices||jsonb_build_array(jsonb_build_object('text','Отменить','action','post_cancel','selection',selection));
    END IF;
    summary := format(E'Демо · канал %s · #%s v%s · %s\n%s %s\n%s\n\n%s',v.channel_id,v.root_id,v.version,
        CASE WHEN v.origin='daily' THEN 'по расписанию' ELSE 'ручной выпуск' END,
        to_char(v.release_at AT TIME ZONE v.zone,'YYYY-MM-DD HH24:MI'),v.zone,
        COALESCE(v.note,CASE WHEN NOT can_approve THEN 'Черновик. Для согласования — /channel approval и /post.'
                 ELSE 'Правки — /post edit, /post cover, /post at' END),v.caption);
    RETURN jsonb_build_object('text',summary,'buttons',choices,
        'material',jsonb_build_object('kind','photo','name','atlas.png','caption',v.caption,
                                     'facts','[]'::jsonb,'data',encode(v.image,'base64')));
END $$;

CREATE FUNCTION channel_config(src updates,cfg channel_policies,args text,at_time timestamptz,zone_name text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    slot bigint;
    local_hour time;
BEGIN
    IF args IN ('auto','draft','approval') THEN
        cfg.mode := args;
    ELSIF args IN ('pause','resume') THEN
        cfg.paused := args='pause';
    ELSIF args ~ '^time ([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
        IF zone_name IS NULL THEN
            RETURN 'Сначала выбери /timezone, например /timezone Asia/Yekaterinburg.';
        END IF;
        local_hour := substr(args,6)::time;
        UPDATE schedules SET enabled=false WHERE id=cfg.schedule_id;
        slot := daily_personal(src,'edition',local_hour,'Редакция '||cfg.channel_id,at_time);
        IF slot IS NULL THEN
            RETURN 'Нет места для расписания. Проверь /schedule.';
        END IF;
        cfg.schedule_id := slot;
    ELSIF args ~ '^window [1-9][0-9]{0,2}$' THEN
        cfg.history_days := substr(args,8)::int;
        IF cfg.history_days>365 THEN
            RETURN 'Период повторов от 1 до 365 дней.';
        END IF;
    ELSIF args ~ '^query [^[:cntrl:]]{1,100}$' THEN
        cfg.search_query := substr(args,7);
    ELSIF args<>'' THEN
        RETURN 'Используй /channel draft, approval, auto, pause, resume, time ЧЧ:ММ, window ДНИ или query ТЕМА.';
    END IF;

    IF args<>'' THEN
        UPDATE channel_policies SET mode=cfg.mode,paused=cfg.paused,history_days=cfg.history_days,
            search_query=cfg.search_query,schedule_id=cfg.schedule_id,revision=revision+1
          WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id;
        UPDATE schedules SET enabled=false WHERE purpose='release' AND active_version IN
            (SELECT id FROM post_versions WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id AND state='approved');
        UPDATE post_versions SET state='blocked',reason='Настройки канала изменились'
          WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id AND state='approved';
    END IF;
    SELECT local_time INTO local_hour FROM schedules WHERE id=cfg.schedule_id AND enabled;
    RETURN format(E'Демо · канал %s · %s · %s\nРасписание %s %s · окно повторов %s дн.\n/channel time 09:00 · /channel draft|approval|auto · /channel pause|resume\n/post new · /post · /archive',
        cfg.channel_id,cfg.mode,CASE WHEN cfg.paused THEN 'пауза' ELSE 'активен' END,
        COALESCE(to_char(local_hour,'HH24:MI'),'выкл'),COALESCE(zone_name,'UTC'),cfg.history_days);
END $$;

CREATE FUNCTION news_conflict(candidate news_observations,run_id bigint)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM news_observations other WHERE other.job_id=run_id
        AND (candidate.event_key=other.event_key OR candidate.primary_url=other.primary_url)
        AND (other.fact<>candidate.fact OR other.title<>candidate.title))
$$;

CREATE FUNCTION prepare_edition(cfg channel_policies,profile editorial_profiles,run_id bigint,
        local_day date,failed jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    selected news_observations;
    rubric text := profile.rubrics[extract(isodow FROM local_day)::integer];
    note text;
    article text;
BEGIN
    SELECT n.* INTO selected FROM news_observations n
      WHERE n.job_id=run_id AND NOT EXISTS (
          SELECT FROM post_versions v JOIN news_observations old ON old.id=v.observation_id
          WHERE v.channel_id=cfg.channel_id AND v.note IS NULL AND v.created_at>=n.checked_at-make_interval(days=>cfg.history_days)
              AND news_similar(n,old))
      ORDER BY ts_rank(to_tsvector('russian',n.title||' '||n.fact),plainto_tsquery('russian',rubric)) DESC,
               n.published_at DESC,n.id LIMIT 1;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text',CASE
            WHEN EXISTS (SELECT FROM news_observations WHERE job_id=run_id) THEN 'Выпуск пропущен. Все события уже использованы.'
            WHEN jsonb_array_length(failed)>0 THEN 'Выпуск пропущен. Сбой источников или нет пригодных данных.'
            ELSE 'Выпуск пропущен. Нет проверенных событий за последние 24 часа.' END);
    END IF;
    article := selected.title||E'\n\n'||selected.fact;
    IF news_conflict(selected,run_id) THEN
        note := 'Источники расходятся. Выпуск заблокирован.';
    ELSIF jsonb_array_length(failed)>0 THEN
        note := 'Часть источников недоступна. Собери выпуск заново после проверки.';
    ELSIF char_length(article)>profile.target_length THEN
        note := 'Текст длиннее цели. Сократи его через /post edit.';
    END IF;
    RETURN jsonb_build_object('op','render','observation',selected.id,'theme','cover','body',article,
        'title',selected.title,'topic',rubric,'note',note,'revision',cfg.revision);
END $$;

CREATE FUNCTION version_request(v post_versions,cfg channel_policies,args text,at_time timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    original news_observations;
    moment timestamp;
BEGIN
    SELECT * INTO STRICT original FROM news_observations WHERE id=v.observation_id;
    IF args LIKE 'edit %' THEN
        v.body := btrim(substr(args,6));
        IF length(v.body) NOT BETWEEN 1 AND 510 THEN
            RETURN jsonb_build_object('text','Укажи новый текст длиной от 1 до 510 знаков.');
        END IF;
    ELSIF args IN ('cover cover','cover illustration') THEN
        v.theme := split_part(args,' ',2);
    ELSIF args ~ '^at [0-9]{4}-[0-9]{2}-[0-9]{2} ([01][0-9]|2[0-3]):[0-5][0-9]$'
            AND pg_input_is_valid(substr(args,4),'timestamp') THEN
        moment := substr(args,4)::timestamp;
        v.release_at := moment AT TIME ZONE v.zone;
        IF v.release_at<=at_time OR v.release_at AT TIME ZONE v.zone<>moment
           OR v.release_at>original.published_at+interval '24 hours' THEN
            RETURN jsonb_build_object('text','Выбери будущее время в пределах суток с момента новости.');
        END IF;
    ELSIF args<>'' THEN
        RETURN jsonb_build_object('text','/post edit Текст · /post cover cover|illustration · /post at ГГГГ-ММ-ДД ЧЧ:ММ · /post cancel · /post reject Причина');
    END IF;
    RETURN jsonb_build_object('op','render','parent',v.id,'observation',original.id,'theme',v.theme,
        'body',v.body,'title',original.title,'topic',v.topic,'release_at',v.release_at,
        'note',CASE WHEN v.note LIKE 'Источники%' OR v.note LIKE 'Часть%' THEN v.note END,'revision',cfg.revision);
END $$;

-- Only an exact source excerpt may reach the channel. The owner can reorder or
-- omit sentences, but a new number, prediction or claim requires new evidence.
CREATE FUNCTION supported_text(article text,n news_observations) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT EXISTS (SELECT FROM regexp_split_to_table(article,E'\n+') line
                      WHERE line=n.fact OR line=ANY(regexp_split_to_array(n.fact,'(?<=[.!?]) +')))
        AND NOT EXISTS (SELECT FROM regexp_split_to_table(article,E'\n+') line
            WHERE line<>n.title AND line<>n.fact AND NOT line=ANY(regexp_split_to_array(n.fact,'(?<=[.!?]) +')))
$$;

CREATE FUNCTION store_edition(cfg channel_policies,src updates,run_id bigint,req jsonb,
                              at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    spec jsonb := req->'spec';
    parent post_versions;
    v post_versions;
    n news_observations;
    note text := spec->>'note';
    title text := spec->>'body';
    automatic boolean;
    goal integer;
BEGIN
    SELECT * INTO n FROM news_observations WHERE id=(spec->>'observation')::bigint AND space_id=cfg.space_id;
    IF NOT FOUND OR cfg.revision<>(spec->>'revision')::bigint THEN
        RETURN jsonb_build_object('text','Контекст изменился. Повтори команду.');
    END IF;
    IF length(title||n.primary_url)>750 THEN
        RETURN jsonb_build_object('text','Сократи текст вместе со ссылкой до 750 символов.');
    END IF;
    IF spec ? 'parent' THEN
        SELECT * INTO parent FROM post_versions WHERE id=(spec->>'parent')::bigint AND space_id=cfg.space_id
           AND channel_id=cfg.channel_id AND state IN ('draft','approved','blocked') FOR UPDATE;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Эта версия уже неактуальна.');
        END IF;
        UPDATE schedules SET enabled=false WHERE purpose='release' AND active_version=parent.id;
        UPDATE post_versions SET state='replaced',reason='Новая версия' WHERE id=parent.id;
    END IF;

    SELECT target_length INTO goal FROM editorial_profiles WHERE space_id=cfg.space_id;
    IF NOT supported_text(title,n) THEN
        note := 'Факт или число не подтверждены. Используй точные предложения источника.';
    ELSIF length(title)>goal THEN
        note := 'Текст длиннее цели. Сократи его через /post edit.';
    END IF;
    INSERT INTO post_versions(id,space_id,channel_id,revision,topic,root_id,version,origin,zone,
        release_at,observation_id,body,caption,theme,image,note)
      VALUES (run_id,cfg.space_id,cfg.channel_id,cfg.revision,spec->>'topic',COALESCE(parent.root_id,run_id),
        COALESCE(parent.version+1,1),COALESCE(parent.origin,CASE WHEN src.event->>'kind'='edition' THEN 'daily' ELSE 'manual' END),
        zone_name,COALESCE((spec->>'release_at')::timestamptz,(src.event->>'planned_at')::timestamptz,at_time),n.id,title,
        'Демо · '||title||E'\n\nИсточник — '||n.primary_url,spec->>'theme',decode(req->>'image','base64'),note)
        RETURNING * INTO v;
    automatic := v.origin='daily' AND cfg.mode='auto' AND v.version=1 AND note IS NULL AND NOT cfg.paused;
    IF automatic THEN
        RETURN jsonb_build_object('op','approve','id',v.id);
    END IF;
    RETURN post_preview(v,cfg.mode<>'draft' AND NOT cfg.paused);
END $$;

CREATE FUNCTION decide_post(cfg channel_policies,version_id bigint,run_id bigint,automatic boolean,
                             at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v post_versions;
    m memory_spaces;
    scheduled bigint;
BEGIN
    SELECT * INTO v FROM post_versions WHERE id=version_id AND space_id=cfg.space_id AND channel_id=cfg.channel_id FOR UPDATE;
    IF NOT FOUND OR v.state<>'draft' OR v.revision<>cfg.revision OR v.note IS NOT NULL OR v.zone<>zone_name
      OR cfg.mode='draft' OR cfg.paused OR (automatic AND (cfg.mode<>'auto' OR v.id<>run_id OR v.origin<>'daily')) THEN
        RETURN jsonb_build_object('text','Одобрение устарело или публикация запрещена. Проверь /post.');
    END IF;
    SELECT * INTO STRICT m FROM memory_spaces WHERE id=cfg.space_id;
    IF v.release_at>at_time THEN
        IF (SELECT count(*) FROM schedules WHERE bot_id=m.bot_id AND owner_id=m.owner_id AND enabled)>=24 THEN
            RETURN jsonb_build_object('text','Нет места для расписания. Проверь /schedule.');
        END IF;
        INSERT INTO schedules(bot_id,owner_id,topic_id,kind,zone,message,next_at,purpose,space_id,active_version)
            VALUES (m.bot_id,m.owner_id,m.topic_id,'once',v.zone,'Одобренный выпуск #'||v.root_id,
                    v.release_at,'release',v.space_id,v.id) RETURNING id INTO scheduled;
    END IF;

    INSERT INTO post_decisions(version_id,job_id,automatic,channel_id,release_at,caption_hash,image_hash)
        VALUES(v.id,run_id,automatic,v.channel_id,v.release_at,sha256(convert_to(v.caption,'UTF8')),sha256(v.image));
    UPDATE post_versions SET state='approved' WHERE id=v.id;
    IF scheduled IS NOT NULL THEN
        RETURN jsonb_build_object('text','Одобрено · версия '||v.version||' · расписание #'||scheduled);
    END IF;
    RETURN news_request(cfg,at_time,zone_name,'check',v.id);
END $$;

INSERT INTO atlas_migrations(version) VALUES (17);
\endif
COMMIT;
