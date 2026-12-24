BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=21) AS installed \gset
\if :installed
\else

CREATE TABLE personal_functions (
    job_id bigint PRIMARY KEY REFERENCES jobs,
    space_id bigint NOT NULL REFERENCES memory_spaces ON DELETE CASCADE,
    name text NOT NULL CHECK (name ~ '^[A-Za-z][A-Za-z0-9_-]{0,31}$'),
    definition jsonb NOT NULL CHECK (definition ?& ARRAY['entry','input','tool']),
    previous bigint REFERENCES personal_functions ON DELETE SET NULL,
    state text NOT NULL CHECK (state IN ('draft','active','off','replaced')),
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX one_personal_function ON personal_functions(space_id,name) WHERE state='active';
CREATE INDEX function_history ON personal_functions(space_id,name,job_id DESC);

-- Only deployment-reviewed standalone resources are linkable. Neither the
-- command argument nor the result of a personal function is a public URL.
CREATE TABLE public_tools (
    tool text PRIMARY KEY,
    url text NOT NULL UNIQUE CHECK (url ~ '^https://[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,63}/tools/[a-z][a-z-]{1,39}$'
        AND length(url)<=140 AND url !~ '(\.(local|internal|lan|home|localhost|onion|invalid)|t\.me|telegram\.org|telegram\.me)/'
        AND url !~ '(admin|session|token|login|auth|private|localhost|intranet)'),
    enabled boolean NOT NULL DEFAULT true
);
INSERT INTO public_tools(tool,url) VALUES ('education.generate_lesson','https://tools.example.org/tools/fees');

CREATE FUNCTION forget_functions() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM personal_functions WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER forget_functions AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION forget_functions();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_functions;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_functions();
    DELETE FROM personal_functions WHERE (state='draft' AND created_at<now()-interval '1 day')
        OR (state IN ('off','replaced') AND created_at<now()-interval '30 days');
END $$;

CREATE FUNCTION personal_button(title text,operation text,id bigint) RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(jsonb_build_object('text',title,'action','auto_function',
        'selection',jsonb_build_object('op',operation,'id',id)))
$$;

CREATE FUNCTION catalog_request(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,choice jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    src updates;
    line text;
    pieces text[];
    operation text;
    label text;
    fn personal_functions;
    base bigint;
    hint text := E'Личный каталог · /catalog\nСоздать или изменить — /function имя команда текст\nПример — /function fees study комиссии\nПроверить — /try имя · выполнить — /use имя';
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now();
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Открой проект и повтори /catalog.');
    END IF;
    line := btrim(src.event->>'text');
    IF src.event->>'kind'='callback' THEN
        IF NOT EXISTS (SELECT FROM buttons b JOIN topics t ON t.current_menu=b.job_id
            WHERE (t.bot_id,t.owner_id,t.topic_id)=(p_bot,p_owner,src.topic_id)
              AND b.reserved_by=p_job AND b.selection=choice AND b.used_at IS NULL AND b.expires_at>now()
              AND b.action='auto_function' AND b.token::text=src.event->>'button') THEN
            RETURN jsonb_build_object('text','Кнопка устарела. Открой /catalog.');
        END IF;
        operation := choice->>'op';
        SELECT * INTO fn FROM personal_functions WHERE space_id=src.memory_id AND job_id=(choice->>'id')::bigint;
    ELSIF line='/catalog' THEN
        operation := 'list';
    ELSIF split_part(line,' ',1)='/function' THEN
        pieces := regexp_match(line,'^/function +([A-Za-z][A-Za-z0-9_-]{0,31}) +/?([a-z][a-z0-9_.-]{0,63}) +([^[:cntrl:]]+)$');
        IF pieces IS NULL OR octet_length(pieces[3])>500 THEN
            RETURN jsonb_build_object('text',hint);
        END IF;
        SELECT job_id INTO base FROM personal_functions WHERE space_id=src.memory_id AND name=pieces[1] AND state='active';
        RETURN jsonb_build_object('op','draft','personal',true,'name',pieces[1],'tool',pieces[2],
                                  'base',base,'input',jsonb_build_object('text',pieces[3]));
    ELSE
        label := btrim(substr(line,length(split_part(line,' ',1))+1));
        operation := CASE split_part(line,' ',1) WHEN '/try' THEN 'test' WHEN '/use' THEN 'run' ELSE 'open' END;
        SELECT * INTO fn FROM personal_functions WHERE space_id=src.memory_id AND name=label
            AND state IN ('active','off') ORDER BY (state='active') DESC,job_id DESC LIMIT 1;
    END IF;
    IF operation='list' THEN
        RETURN jsonb_build_object('op','list','hint',hint,'page',COALESCE((choice->>'id')::int,0));
    END IF;
    IF fn.job_id IS NULL OR (operation='enable' AND (fn.state<>'draft' OR fn.created_at<now()-interval '1 day'))
        OR (operation IN ('test','run','off') AND fn.state<>'active')
        OR (operation IN ('open','edit') AND fn.state NOT IN ('active','off')) THEN
        RETURN jsonb_build_object('text','Нет доступной версии. Проверь /catalog.');
    END IF;
    RETURN fn.definition||jsonb_build_object('id',fn.job_id,'name',fn.name,'op',operation,'personal',true);
END $$;

CREATE FUNCTION finish_catalog(src updates,run_id bigint,reply jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    spec jsonb := reply->'catalog';
    operation text := spec->>'op';
    fn personal_functions;
    current_id bigint;
    page int;
    seen int := 0;
    body text := '';
    keys jsonb := '[]';
    public_url text;
    result jsonb := reply-'catalog';
BEGIN
    IF operation='list' THEN
        page := (spec->>'page')::int;
        FOR fn IN SELECT * FROM (SELECT DISTINCT ON (name) * FROM personal_functions
                WHERE space_id=src.memory_id AND state IN ('active','off')
                ORDER BY name,(state='active') DESC,job_id DESC) shown ORDER BY name LIMIT 9 OFFSET page*8 LOOP
            seen := seen+1;
            IF seen>8 THEN
                keys := keys||personal_button('Дальше','list',page+1);
                EXIT;
            END IF;
            body := body||format(E'\n%s · %s · %s',fn.name,fn.definition#>>'{entry,tool}',
                CASE WHEN fn.state='active' THEN 'включена' ELSE 'отключена' END);
            keys := keys||personal_button(fn.name,'open',fn.job_id);
        END LOOP;
        IF page>0 THEN
            keys := keys||personal_button('Назад','list',page-1);
        END IF;
        RETURN jsonb_build_object('text',(spec->>'hint')||E'\n'||body,'buttons',keys);
    END IF;

    SELECT job_id INTO current_id FROM personal_functions WHERE space_id=src.memory_id AND name=spec->>'name' AND state='active';
    IF operation='draft' THEN
        IF current_id IS DISTINCT FROM (spec->>'base')::bigint OR reply->>'tool_status' IS DISTINCT FROM '0'
           OR NOT EXISTS (SELECT FROM tool_calls c WHERE c.job_id=run_id AND c.preview
                 AND c.tool=spec#>>'{entry,tool}' AND c.version=spec#>>'{entry,version}') THEN
            RETURN result||jsonb_build_object('text','Проба не подтверждена или версия изменилась. Повтори /function.');
        END IF;
        INSERT INTO personal_functions(job_id,space_id,name,definition,state,previous)
          VALUES(run_id,src.memory_id,spec->>'name',spec-'personal'-'name'-'op'-'base','draft',current_id);
        body := format(E'Проба функции «%s» · только личный чат\n%s\nВход — %s',
                       spec->>'name',left(reply->>'text',2700),spec#>>'{input,text}');
        keys := personal_button('Сохранить функцию','enable',run_id)||personal_button('Отмена','cancel',run_id);
        RETURN result||jsonb_build_object('text',body,'buttons',keys);
    END IF;
    SELECT * INTO fn FROM personal_functions WHERE space_id=src.memory_id AND job_id=(spec->>'id')::bigint FOR UPDATE;
    IF NOT FOUND OR fn.definition->'entry' IS DISTINCT FROM spec->'entry' THEN
        RETURN jsonb_build_object('text','Версия устарела. Открой /catalog.');
    END IF;
    IF operation='cancel' AND fn.state='draft' THEN
        DELETE FROM personal_functions WHERE job_id=fn.job_id;
        RETURN jsonb_build_object('text','Черновик удалён.','buttons',keys);
    ELSIF operation='enable' THEN
        IF fn.state<>'draft' OR current_id IS DISTINCT FROM fn.previous OR fn.created_at<now()-interval '1 day' THEN
            RETURN jsonb_build_object('text','Действующая версия изменилась. Повтори пробу.');
        END IF;
        UPDATE personal_functions SET state='replaced' WHERE job_id=current_id;
        UPDATE personal_functions SET state='active' WHERE job_id=fn.job_id RETURNING * INTO fn;
        body := E'Функция сохранена.\n';
    ELSIF operation IN ('test','run','off') THEN
        IF current_id IS DISTINCT FROM fn.job_id THEN
            RETURN jsonb_build_object('text','Функция изменена или отключена. Результат не отправлен.');
        END IF;
        IF operation='off' THEN
            UPDATE personal_functions SET state='off' WHERE job_id=fn.job_id;
            RETURN jsonb_build_object('text','Функция отключена. Открыть /catalog.','buttons',keys);
        END IF;
        body := left(reply->>'text',3000)||E'\n\n';
    ELSIF operation='edit' THEN
        body := format(E'Исправь команду и отправь её для новой пробы.\n/function %s %s %s\n\n',
                       fn.name,fn.definition->>'tool',fn.definition#>>'{input,text}');
    END IF;
    body := body||format('%s · #%s · %s',fn.name,fn.job_id,fn.definition#>>'{entry,tool}');
    IF fn.state='active' THEN
        keys := personal_button('Выполнить','run',fn.job_id)||personal_button('Проверить','test',fn.job_id)||
                personal_button('Отключить','off',fn.job_id);
        SELECT url INTO public_url FROM public_tools WHERE tool=fn.definition#>>'{entry,tool}' AND enabled;
        IF FOUND THEN
            body := body||format(E'\nПубличная ссылка — %s\nДобавить в черновик — /post link %s',public_url,fn.name);
        END IF;
    ELSE
        body := body||' · отключена';
    END IF;
    keys := keys||personal_button('Доработать','edit',fn.job_id)||personal_button('Каталог','list',0);
    RETURN result||jsonb_build_object('text',body,'buttons',keys);
END $$;

CREATE TABLE action_policies (
    bot_id bigint NOT NULL,
    owner_id bigint NOT NULL,
    paused boolean NOT NULL DEFAULT false,
    channel boolean NOT NULL DEFAULT true,
    board boolean NOT NULL DEFAULT true,
    calendar boolean NOT NULL DEFAULT true,
    channel_after timestamptz NOT NULL DEFAULT '-infinity',
    board_after timestamptz NOT NULL DEFAULT '-infinity',
    calendar_after timestamptz NOT NULL DEFAULT '-infinity',
    PRIMARY KEY (bot_id,owner_id),
    FOREIGN KEY (bot_id,owner_id) REFERENCES owners
);

-- No permission switch here can turn on a transport or the trade executor.
CREATE FUNCTION action_allowed(b bigint,o bigint,kind text,queued timestamptz)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT kind IN ('channel','board','calendar') AND NOT EXISTS (
        SELECT FROM action_policies p WHERE (p.bot_id,p.owner_id)=(b,o) AND
         (p.paused OR CASE kind WHEN 'channel' THEN NOT p.channel OR queued<p.channel_after
              WHEN 'board' THEN NOT p.board OR queued<p.board_after
              WHEN 'calendar' THEN NOT p.calendar OR queued<p.calendar_after ELSE true END))
$$;

ALTER FUNCTION office_step(bigint,bigint,bigint,integer,jsonb) RENAME TO office_before_controls;
CREATE FUNCTION office_step(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    source updates;
    kind text;
BEGIN
    IF req->>'op' IN ('prepare','allow') THEN
        SELECT u.* INTO source FROM jobs j JOIN updates u USING(bot_id,update_id)
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
            AND j.state='running' AND j.lease_until>now();
        IF req->>'op'='allow' AND req->'write'='true'::jsonb THEN
            kind := CASE WHEN req->>'service'='calendar' THEN 'calendar' ELSE 'board' END;
        ELSIF req->>'op'='prepare' THEN
            kind := CASE split_part(source.event->>'text',' ',1)
                    WHEN '/task' THEN 'board' WHEN '/move' THEN 'board' WHEN '/event' THEN 'calendar' END;
        END IF;
        IF kind IS NOT NULL AND NOT action_allowed(p_bot,p_owner,kind,source.received_at) THEN
            RETURN jsonb_build_object('allowed',false,'text','Внешняя запись остановлена. Проверь /actions и отправь новую команду.');
        END IF;
    END IF;
    RETURN office_before_controls(p_bot,p_owner,p_job,p_attempt,req);
END $$;

ALTER TABLE post_versions ADD COLUMN public_function bigint REFERENCES jobs,
                          ADD COLUMN public_payload jsonb;

CREATE FUNCTION standalone_url(scope bigint,version_id bigint) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT pt.url FROM personal_functions f JOIN public_tools pt ON pt.tool=f.definition#>>'{entry,tool}'
      JOIN memory_spaces m ON m.id=f.space_id
      WHERE f.space_id=scope AND f.job_id=version_id AND f.state='active' AND pt.enabled
        AND NOT EXISTS (SELECT FROM module_decisions d WHERE (d.bot_id,d.owner_id)=(m.bot_id,m.owner_id)
            AND d.module=f.definition#>>'{entry,module}' AND
            (NOT d.enabled OR d.version<>f.definition#>>'{entry,version}'))
$$;

-- Rebuild the public projection from the checked source and the generated PNG.
-- Internal metadata, function arguments, private files and buttons never enter it.
CREATE FUNCTION project_post(v post_versions) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    n news_observations;
    url text;
    links jsonb := '[]';
    caption text;
BEGIN
    SELECT * INTO n FROM news_observations WHERE id=v.observation_id AND space_id=v.space_id;
    IF NOT FOUND OR v.note IS NOT NULL OR NOT supported_text(v.body,n)
       OR substring(v.image FROM 1 FOR 8)<>decode('89504e470d0a1a0a','hex')
       OR (n.title||' '||v.body) ~* '(://|www\.|t\.me/|@|[[:<:]](token|session|secret|password|api_key)[[:>:]]|(^|[[:space:]])/[a-z]|[a-z0-9-]+\.[a-z]{2,}|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)' THEN
        RETURN NULL;
    END IF;
    IF n.kind='education' THEN
        IF n.primary_url<>'учебный расчёт Atlas' OR lesson_fact(n.terms::jsonb) IS DISTINCT FROM n.fact THEN
            RETURN NULL;
        END IF;
    ELSE
        IF n.primary_url !~ '^https://([a-z0-9-]+\.)+[a-z]{2,63}/[a-zA-Z0-9_./~-]+$'
            OR n.primary_url ~* '(\.\.|//[^/]*(localhost|intranet)|\.(local|internal|lan|home|localhost|onion|invalid)/|t\.me/|telegram\.(me|org)/|(^|[./_-])(admin|login|session|secret|token|private|oauth|auth|api|bot|webhook|invite|redirect)([./_-]|$))'
            OR NOT EXISTS (SELECT FROM editorial_materials permitted WHERE permitted.space_id=v.space_id
                AND permitted.kind='source' AND split_part(permitted.content,'/',3)=split_part(n.primary_url,'/',3)) THEN
            RETURN NULL;
        END IF;
        links := jsonb_build_array(n.primary_url);
    END IF;
    caption := 'Демо · '||v.body||E'\n\nИсточник — '||n.primary_url;
    IF v.public_function IS NOT NULL THEN
        url := standalone_url(v.space_id,v.public_function);
        IF url IS NULL THEN
            RETURN NULL;
        END IF;
        links := links||jsonb_build_array(url);
        caption := caption||E'\nИнструмент — '||url;
    END IF;
    IF length(caption)>850 THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('text',caption,'links',links,
        'attachments',jsonb_build_array(jsonb_build_object('type','image/png','sha256',encode(sha256(v.image),'hex'))));
END $$;

UPDATE post_versions SET public_payload=project_post(post_versions) WHERE state IN ('approved','draft');

CREATE FUNCTION seal_public_post() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    line text;
BEGIN
    SELECT u.event->>'text' INTO line FROM jobs j JOIN updates u USING(bot_id,update_id)
        WHERE j.id=NEW.id AND u.memory_id=NEW.space_id;
    IF line LIKE '/post link %' AND line<>'/post link off' THEN
        SELECT job_id INTO NEW.public_function FROM personal_functions f
          WHERE f.space_id=NEW.space_id AND f.name=substr(line,12) AND f.state='active';
        IF NOT FOUND THEN
            NEW.note := 'Функция отключена. Нужна новая версия.';
        END IF;
    ELSIF line IS DISTINCT FROM '/post link off' AND NEW.version>1 THEN
        SELECT public_function INTO NEW.public_function FROM post_versions
            WHERE root_id=NEW.root_id AND version=NEW.version-1;
    END IF;
    NEW.public_payload := project_post(NEW);
    IF NEW.public_payload IS NULL THEN
        NEW.note := COALESCE(NEW.note,'Публичная версия не прошла проверку текста, вложения или ссылки.');
    ELSE
        NEW.caption := NEW.public_payload->>'text';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER project_before_preview BEFORE INSERT ON post_versions
    FOR EACH ROW EXECUTE FUNCTION seal_public_post();

CREATE FUNCTION publication_enabled(scope bigint,queued timestamptz) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM memory_spaces m WHERE m.id=scope
        AND action_allowed(m.bot_id,m.owner_id,'channel',queued))
$$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_controls;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := src.event->>'text';
    v post_versions;
    selected bigint;
BEGIN
    IF NOT publication_enabled(cfg.space_id,src.received_at) THEN
        IF src.event->>'kind' IN ('release','edition') OR
            EXISTS (SELECT FROM buttons WHERE reserved_by=run_id AND action='post_approve') THEN
            RETURN jsonb_build_object('text','Публикация остановлена. Проверь /actions и текущую версию.');
        END IF;
        IF line NOT LIKE '/channel%' OR line IS NULL THEN
            cfg.mode := 'draft';
        END IF;
    END IF;
    IF line LIKE '/post link %' THEN
        SELECT * INTO v FROM post_versions WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id
            AND state IN ('draft','blocked','approved') ORDER BY id DESC LIMIT 1 FOR UPDATE;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Сначала создай черновик через /post new или из урока.');
        END IF;
        IF line<>'/post link off' THEN
            SELECT job_id INTO selected FROM personal_functions
                WHERE space_id=cfg.space_id AND name=substr(line,12) AND state='active';
            IF standalone_url(cfg.space_id,selected) IS NULL THEN
                RETURN jsonb_build_object('text','Нет разрешённой публичной ссылки. Проверь /catalog.');
            END IF;
        END IF;
        RETURN version_request(v,cfg,'',at_time);
    END IF;
    RETURN start_before_controls(src,cfg,run_id,at_time,zone_name);
END $$;

ALTER FUNCTION store_edition(channel_policies,updates,bigint,jsonb,timestamptz,text) RENAME TO store_before_controls;
CREATE FUNCTION store_edition(cfg channel_policies,src updates,run_id bigint,req jsonb,
                              at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF NOT publication_enabled(cfg.space_id,src.received_at) THEN
        cfg.mode := 'draft';
    END IF;
    RETURN store_before_controls(cfg,src,run_id,req,at_time,zone_name);
END $$;

ALTER FUNCTION decide_post(channel_policies,bigint,bigint,boolean,timestamptz,text) RENAME TO decide_before_controls;
CREATE FUNCTION decide_post(cfg channel_policies,version_id bigint,run_id bigint,automatic boolean,
                             at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
         JOIN post_versions v ON v.id=version_id AND v.space_id=u.memory_id
         WHERE j.id=run_id AND publication_enabled(cfg.space_id,u.received_at)
           AND v.public_payload IS NOT NULL AND v.public_payload=project_post(v) AND v.caption=v.public_payload->>'text') THEN
        RETURN jsonb_build_object('text','Одобрение устарело или действует пауза. Проверь /actions и /post.');
    END IF;
    RETURN decide_before_controls(cfg,version_id,run_id,automatic,at_time,zone_name);
END $$;

ALTER FUNCTION reserve_publication(channel_policies,bigint,jsonb,timestamptz,text) RENAME TO reserve_before_controls;
CREATE FUNCTION reserve_publication(cfg channel_policies,run_id bigint,req jsonb,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v post_versions;
    payload jsonb;
    reserved jsonb;
BEGIN
    SELECT * INTO v FROM post_versions WHERE id=(req->>'id')::bigint AND space_id=cfg.space_id
        AND channel_id=cfg.channel_id AND state='approved' FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Версия отменена, изменена или уже отправлена.');
    END IF;
    payload := project_post(v);
    IF payload IS NULL OR payload IS DISTINCT FROM v.public_payload OR v.caption<>payload->>'text'
       OR NOT EXISTS (SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
           WHERE j.id=run_id AND publication_enabled(cfg.space_id,u.received_at)) THEN
        UPDATE post_versions SET state='blocked',reason='Изменились права, вложение или публичные данные.' WHERE id=v.id;
        RETURN jsonb_build_object('text','Отправка остановлена. Проверь /actions и публичную версию.');
    END IF;
    reserved := reserve_before_controls(cfg,run_id,req,at_time,zone_name);
    IF reserved->>'op'='send' THEN
        RETURN jsonb_build_object('op','send','id',v.id,'caption',payload->>'text','image',reserved->>'image');
    END IF;
    RETURN reserved;
END $$;

-- A paused release stays pending. No new job or outbox reservation is made.
ALTER FUNCTION due_notice(schedules,schedule_settings,timestamptz,timestamptz,integer) RENAME TO due_before_controls;
CREATE FUNCTION due_notice(p_task schedules,p_settings schedule_settings,p_at timestamptz,
                           p_clock timestamptz,p_limit integer) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    IF p_task.purpose='release' AND NOT action_allowed(p_task.bot_id,p_task.owner_id,'channel',now()) THEN
        RETURN false;
    END IF;
    RETURN due_before_controls(p_task,p_settings,p_at,p_clock,p_limit);
END $$;

CREATE FUNCTION recheck_releases(b bigint,o bigint,at_time timestamptz) RETURNS int LANGUAGE plpgsql AS $$
DECLARE
    rejected int;
BEGIN
    -- Local evidence is rechecked on resume. The actual source, admin rights,
    -- channel and approval hashes are checked again at the time of delivery.
    WITH stale AS (
        UPDATE post_versions v SET state='blocked',reason='После паузы нужна новая проверка и время.'
        FROM memory_spaces m,channel_policies c,news_observations n,post_decisions d
        WHERE v.state='approved' AND m.id=v.space_id AND (m.bot_id,m.owner_id)=(b,o)
          AND c.space_id=v.space_id AND c.channel_id=v.channel_id AND d.version_id=v.id AND n.id=v.observation_id
          AND (v.release_at<=at_time OR v.release_at>n.published_at+interval '24 hours' OR c.paused
            OR c.mode='draft' OR (d.automatic AND c.mode<>'auto') OR v.revision<>c.revision
            OR d.caption_hash<>sha256(convert_to(v.caption,'UTF8')) OR d.image_hash<>sha256(v.image)
            OR v.release_at<>d.release_at OR v.channel_id<>d.channel_id
            OR v.public_payload IS NULL OR project_post(v) IS DISTINCT FROM v.public_payload
            OR NOT EXISTS (SELECT FROM schedule_settings s WHERE (s.bot_id,s.owner_id)=(b,o) AND s.zone=v.zone)
            OR NOT EXISTS (SELECT FROM schedules s WHERE s.space_id=v.space_id AND s.purpose='release'
                AND s.enabled AND s.active_version=v.id AND s.next_at=v.release_at AND active_space(s)))
        RETURNING v.id
    ), disabled AS (
        UPDATE schedules SET enabled=false WHERE purpose='release' AND active_version IN (SELECT id FROM stale)
    )
    SELECT count(*) INTO rejected FROM stale;
    RETURN rejected;
END $$;

CREATE FUNCTION action_command(src updates,run_id bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    setting text := btrim(substr(src.event->>'text',9));
    cfg action_policies;
    was_enabled boolean;
    rejected int;
    body text := '';
    keys jsonb;
BEGIN
    IF src.event->>'kind'='callback' THEN
        SELECT b.selection->>'setting' INTO setting FROM buttons b JOIN topics t ON b.job_id=t.current_menu
            WHERE (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
              AND b.action='actions_switch' AND b.token::text=src.event->>'button' AND b.used_at IS NULL
              AND (b.reserved_by IS NULL OR b.reserved_by=run_id) AND b.expires_at>clock_timestamp() FOR UPDATE OF b;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Меню устарело. Открой /actions.');
        END IF;
    END IF;
    INSERT INTO action_policies(bot_id,owner_id) VALUES(src.bot_id,src.owner_id) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT cfg FROM action_policies WHERE bot_id=src.bot_id AND owner_id=src.owner_id FOR UPDATE;
    was_enabled := cfg.channel AND NOT cfg.paused;
    IF setting IN ('pause','resume') THEN
        cfg.paused := setting='pause';
    ELSIF setting IN ('board on','board off') THEN
        cfg.board := setting='board on';
    ELSIF setting IN ('calendar on','calendar off') THEN
        cfg.calendar := setting='calendar on';
    ELSIF setting IN ('channel on','channel off') THEN
        cfg.channel := setting='channel on';
    ELSIF setting<>'' THEN
        body := E'Торговля недоступна. Настройки — /actions pause, resume, channel on|off, board on|off, calendar on|off.\n';
    END IF;
    UPDATE action_policies SET paused=cfg.paused,channel=cfg.channel,board=cfg.board,calendar=cfg.calendar,
          channel_after=CASE WHEN (paused,channel)<>(cfg.paused,cfg.channel) THEN clock_timestamp() ELSE channel_after END,
          board_after=CASE WHEN (paused,board)<>(cfg.paused,cfg.board) THEN clock_timestamp() ELSE board_after END,
          calendar_after=CASE WHEN (paused,calendar)<>(cfg.paused,cfg.calendar) THEN clock_timestamp() ELSE calendar_after END
        WHERE bot_id=src.bot_id AND owner_id=src.owner_id;
    IF NOT was_enabled AND cfg.channel AND NOT cfg.paused THEN
        rejected := recheck_releases(src.bot_id,src.owner_id,publication_clock());
        body := body||format(E'Отложенные выпуски перепроверены. Заблокировано — %s. Проверь /archive.\n',rejected);
    END IF;
    body := body||format(E'Внешние действия · %s\nКанал — %s · режим через /channel\nДоска — %s\nКалендарь — %s\nТорговля — выключена\nЛичные отчёты, идеи и срочные уведомления доступны.\n\n/actions board on|off · /actions calendar on|off · /actions channel on|off\nСценарии — /running. Настройки не включают внешние транспорты.',
        CASE WHEN cfg.paused THEN 'общая пауза' ELSE 'по разрешениям' END,
        CASE WHEN cfg.channel AND NOT cfg.paused THEN 'по правилам канала' ELSE 'запись закрыта' END,
        CASE WHEN cfg.board AND NOT cfg.paused THEN 'по правам сервиса' ELSE 'запись закрыта' END,
        CASE WHEN cfg.calendar AND NOT cfg.paused THEN 'по правам сервиса' ELSE 'запись закрыта' END);
    keys := jsonb_build_array(jsonb_build_object('action','actions_switch',
        'text',CASE WHEN cfg.paused THEN 'Снять общую паузу' ELSE 'Пауза внешних действий' END,
        'selection',jsonb_build_object('setting',CASE WHEN cfg.paused THEN 'resume' ELSE 'pause' END)));
    RETURN jsonb_build_object('text',body,'buttons',keys);
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_controls;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
BEGIN
    IF NOT p_reply ?| ARRAY['catalog','action_settings'] THEN
        RETURN finish_before_controls(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
    END IF;
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      JOIN chat_profiles p ON p.bot_id=m.bot_id AND p.owner_id=m.owner_id AND p.profile->>'id'=m.provider_id::text
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,t,m;
    IF NOT FOUND THEN
        p_reply := jsonb_build_object('text','Контекст изменился. Открой проект заново.');
    ELSE
        IF p_reply ? 'action_settings' THEN
            p_reply := action_command(src,p_job);
        ELSE
            p_reply := finish_catalog(src,p_job,p_reply);
        END IF;
        UPDATE updates SET memory_data=true,event=event-'text' WHERE bot_id=p_bot AND update_id=src.update_id;
    END IF;

    IF NOT finish_before_controls(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl) THEN
        RAISE SQLSTATE 'A0121';
    END IF;
    RETURN true;
EXCEPTION WHEN SQLSTATE 'A0121' THEN
    RETURN finish_before_controls(p_bot,p_owner,p_job,p_attempt,jsonb_build_object('text','Кнопка устарела.'),p_ttl);
END $$;

INSERT INTO atlas_migrations(version) VALUES (21);
\endif
COMMIT;
