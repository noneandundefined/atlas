CREATE INDEX studio_open_delivery ON studio_releases (target) WHERE state IN ('sending','unknown');

CREATE FUNCTION studio_current_master(v studio_versions,r studio_renders)
RETURNS boolean LANGUAGE sql STABLE STRICT AS $$
    SELECT r.version_id=v.id AND r.mode='master' AND r.state='ready' AND v.expires_at>now()
       AND v.result#>'{quality,ok}'='true' AND v.result#>'{quality,warnings}'='[]'
       AND NOT EXISTS (
           SELECT FROM studio_versions newer JOIN studio_renders x ON x.version_id=newer.id
           WHERE newer.project_id=v.project_id AND newer.version>v.version AND x.mode='master'
             AND x.state NOT IN ('failed','cancelled','blocked','needs_input'))
$$;

CREATE FUNCTION studio_preview_sent(src updates,v studio_versions,r studio_renders,live boolean)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT FROM studio_telegram_files f JOIN external_operations e ON e.job_id=f.preview_job
        JOIN jobs j ON j.id=e.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
        JOIN outbox x ON x.job_id=e.job_id AND x.kind=e.operation
        JOIN studio_current p ON p.id=v.project_id
        WHERE (p.bot_id,p.owner_id,p.topic_id,p.space_id,p.generation,p.profile_revision)=
            (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation,src.profile_revision)
          AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation,u.profile_revision)=
            (p.bot_id,p.owner_id,p.topic_id,p.space_id,p.generation,p.profile_revision)
          AND e.operation='local.sendVideo' AND e.external_id IS NOT NULL
          AND e.state=CASE WHEN f.transport='emulator' THEN 'simulated' ELSE 'sent' END
          AND x.payload->'studio'=studio_artifact(v,r) AND x.payload->>'chat_id'=p.owner_id::text
          AND f.bot_id=p.bot_id AND (f.transport='direct')=live AND f.kind='video'
          AND f.artifact=r.artifact AND f.version=v.version AND f.sha256=v.result#>>'{manifest,sha256}')
$$;

CREATE FUNCTION studio_package(v studio_versions,r studio_renders,c channel_policies,h channel_bindings)
RETURNS jsonb LANGUAGE sql STABLE STRICT AS $$
    SELECT jsonb_build_object('v',1,'platform','telegram','target',c.channel_id,'policy',c.revision,
        'live',h.direct,'binding',h.bound_by,'visibility','channel','when','immediate','send_format','video',
        'studio',studio_artifact(v,r),'caption',v.result#>>'{plan,caption}',
        'source',v.result#>'{plan,facts}','version_id',v.id,
        'project',v.project_id,'profile_revision',p.profile_revision,'generation',p.generation)
    FROM studio_projects p WHERE p.id=v.project_id
$$;

-- Test the UTC offsets on both sides of the requested wall time. Neither
-- a skipped minute nor either occurrence of a repeated minute is accepted.
CREATE FUNCTION studio_instant(wall text,zone_name text)
RETURNS timestamptz LANGUAGE plpgsql STABLE STRICT AS $$
DECLARE
    requested timestamp;
    anchor timestamptz;
    resolved timestamptz;
BEGIN
    IF wall !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2} ([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
        RETURN NULL;
    END IF;
    requested := wall::timestamp;
    anchor := requested AT TIME ZONE zone_name;
    SELECT min(candidate) INTO resolved FROM (
        SELECT DISTINCT ((probe AT TIME ZONE 'UTC')+(requested-(probe AT TIME ZONE zone_name)))
            AT TIME ZONE 'UTC' AS candidate
        FROM generate_series(anchor-interval '36 hours',anchor+interval '36 hours',interval '12 hours') AS s(probe)
    ) times WHERE (candidate AT TIME ZONE zone_name)=requested HAVING count(*)=1;
    RETURN resolved;
EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format OR invalid_parameter_value THEN
    RETURN NULL;
END $$;

CREATE FUNCTION studio_timing(due timestamptz,zone_name text) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN due IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('when','scheduled',
        'due_epoch',extract(epoch FROM due),'release_zone',zone_name,
        'local_time',to_char(due AT TIME ZONE zone_name,'YYYY-MM-DD HH24:MI')) END
$$;

CREATE FUNCTION studio_review(src updates,v studio_versions,r studio_renders,live boolean,local_time text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    h channel_bindings;
    c channel_policies;
    pack jsonb;
    rid uuid;
    settings schedule_settings;
    due timestamptz;
    timing text := 'сразу после согласия';
    approve jsonb;
BEGIN
    SELECT * INTO h FROM channel_bindings WHERE space_id=src.memory_id AND direct=live;
    SELECT * INTO c FROM channel_policies WHERE (space_id,channel_id)=(src.memory_id,h.channel_id);
    IF c.channel_id IS NULL OR c.paused OR c.mode='draft' THEN
        RETURN '{"text":"Сначала подключи канал и включи ручное согласование через /channel approval."}';
    END IF;
    IF NOT publication_enabled(src.memory_id,src.received_at) THEN
        RETURN '{"text":"Публикации приостановлены. Проверь /actions."}';
    END IF;
    IF studio_current_master(v,r) IS NOT TRUE THEN
        RETURN '{"text":"Для публикации нужна актуальная полная версия без предупреждений. Открой /studio archive."}';
    END IF;
    IF NOT studio_preview_sent(src,v,r,live) THEN
        RETURN '{"text":"Сначала посмотри проверенную полную версию в личном чате."}';
    END IF;
    IF local_time IS NOT NULL THEN
        IF src.update_id<0 OR src.event->>'kind' IS DISTINCT FROM 'text' OR src.event ? 'assistant_action' THEN
            RETURN '{"text":"Задай время лично через /studio at."}';
        END IF;
        SELECT * INTO settings FROM schedule_settings WHERE (bot_id,owner_id)=(src.bot_id,src.owner_id);
        IF NOT FOUND THEN
            RETURN '{"text":"Сначала задай часовой пояс через /timezone."}';
        END IF;
        due := studio_instant(local_time,settings.zone);
        IF due IS NULL THEN
            RETURN '{"text":"Проверь дату и время. При переводе часов выбери однозначную минуту."}';
        END IF;
        IF due<=clock_timestamp() OR due>=v.expires_at THEN
            RETURN '{"text":"Нужно будущее время до окончания срока хранения ролика."}';
        END IF;
        IF quiet_end(settings,due)>due THEN
            RETURN '{"text":"Это тихие часы. Выбери другое время или проверь /quiet."}';
        END IF;
        timing := local_time||' · '||settings.zone||' · один раз, окно 5 минут';
    END IF;
    pack := studio_package(v,r,c,h)||studio_timing(due,settings.zone);
    INSERT INTO studio_releases(version_id,target,package,state,due_at,release_zone)
        VALUES(v.id,c.channel_id,pack,'awaiting_approval',due,settings.zone)
        ON CONFLICT(version_id,platform,target) DO UPDATE SET package=excluded.package,
            id=gen_random_uuid(),state='awaiting_approval',created_at=now(),
            due_at=excluded.due_at,release_zone=excluded.release_zone,consent_by=NULL,consent_token=NULL,
            approval=NULL,approved_by=NULL,approved_attempt=NULL,reserved_at=NULL
            WHERE studio_releases.state IN ('revoked','draft','awaiting_approval') RETURNING id INTO rid;
    IF NOT FOUND THEN
        RETURN '{"text":"У этой версии уже есть попытка отправки. Проверь квитанцию в истории."}';
    END IF;
    approve := CASE WHEN due IS NOT NULL THEN studio_key('Запланировать','approve_at',v.id,rid::text)
                    ELSE studio_key('Одобрить','approve',v.id,rid::text) END;
    approve := jsonb_set(approve,'{selection,seal}',to_jsonb(encode(sha256(convert_to(pack::text,'UTF8')),'hex')));
    RETURN jsonb_build_object('text',format(E'%sTelegram · канал %s · видимость канала · %s\nВерсия %s · %s\n\n%s',
        CASE WHEN live THEN '' ELSE 'Эмулятор · ' END,c.channel_id,timing,v.version,left(pack#>>'{studio,sha256}',12),pack->>'caption')
        ||CASE WHEN v.brief ? 'owner_sha256' THEN E'\nВ ролике твоя запись. Проверь право на её публикацию.' ELSE '' END
        ||CASE WHEN due IS NULL THEN format(E'\nДля отправки позже — /studio at %s ГГГГ-ММ-ДД ЧЧ:ММ',v.id) ELSE '' END,
        'buttons',jsonb_build_array(approve,studio_key('Отозвать','cancel',v.id)));
END $$;

-- Only the owner's live, single-use approval can create this one job.
-- The original button may expire after commit without affecting the job.
CREATE FUNCTION studio_schedule_release(src updates,jid bigint,live boolean,v studio_versions,r studio_renders,arg text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    d studio_releases;
    h channel_bindings;
    c channel_policies;
    settings schedule_settings;
    incoming bigint;
    delivery bigint;
    token_id uuid;
    seal text;
    stale jsonb := '{"text":"Согласование устарело. Проверь права, время и версию через /studio at."}';
BEGIN
    IF src.event->>'kind' IS DISTINCT FROM 'callback' OR src.update_id<0 OR src.event ? 'assistant_action' THEN
        RETURN stale;
    END IF;
    SELECT k.token,k.selection->>'seal' INTO token_id,seal FROM buttons k JOIN topics t ON t.current_menu=k.job_id
      JOIN jobs j ON j.id=k.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      WHERE k.token::text=src.event->>'button' AND k.action='studio' AND k.selection->>'op'='approve_at'
        AND k.selection->>'arg'=arg AND k.selection->>'version'=v.id::text
        AND k.job_id::text=src.event->>'message_id' AND (k.reserved_by IS NULL OR k.reserved_by=jid)
        AND k.used_at IS NULL AND k.expires_at>clock_timestamp() AND j.state='succeeded'
        AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
        AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation,u.profile_revision)=
            (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation,src.profile_revision)
        AND u.event->>'kind'='text' AND NOT u.event ? 'assistant_action' FOR UPDATE OF k;
    IF NOT FOUND THEN
        RETURN stale;
    END IF;
    SELECT * INTO h FROM channel_bindings WHERE space_id=src.memory_id AND direct=live FOR SHARE;
    SELECT * INTO c FROM channel_policies WHERE (space_id,channel_id)=(src.memory_id,h.channel_id) FOR SHARE;
    SELECT * INTO settings FROM schedule_settings WHERE (bot_id,owner_id)=(src.bot_id,src.owner_id) FOR SHARE;
    SELECT * INTO d FROM studio_releases WHERE version_id=v.id AND platform='telegram' AND target=h.channel_id
      AND id::text=arg AND state='awaiting_approval' AND due_at>clock_timestamp() AND due_at<v.expires_at
      AND release_zone=settings.zone AND created_at>clock_timestamp()-interval '15 minutes' FOR UPDATE;
    IF NOT FOUND OR c.channel_id IS NULL OR c.paused OR c.mode='draft'
       OR NOT publication_enabled(src.memory_id,least(src.received_at,d.created_at))
       OR studio_current_master(v,r) IS NOT TRUE OR NOT studio_preview_sent(src,v,r,live)
       OR seal IS DISTINCT FROM encode(sha256(convert_to(d.package::text,'UTF8')),'hex')
       OR d.package IS DISTINCT FROM (studio_package(v,r,c,h)||studio_timing(d.due_at,d.release_zone))
       OR quiet_end(settings,d.due_at)>d.due_at THEN
        RETURN stale;
    END IF;

    incoming := -nextval('scheduled_update_ids');
    IF NOT enqueue(src.bot_id,src.owner_id,jsonb_build_object('kind','text','topic_id',src.topic_id,
        'update_id',incoming,'text','/studio deliver','studio_release',d.id,'studio_version',v.id),1000) THEN
        RETURN stale;
    END IF;
    UPDATE jobs SET available_at=d.due_at WHERE bot_id=src.bot_id AND update_id=incoming AND state='queued'
        RETURNING id INTO STRICT delivery;
    UPDATE studio_releases SET consent_by=jid,consent_token=token_id,approved_by=delivery,
        approval=sha256(convert_to(package::text,'UTF8')),state='scheduled' WHERE id=d.id;
    RETURN jsonb_build_object('text',format(E'Запланировано · %s · %s · канал %s · ролик №%s.\nОтмена — /studio cancel %s.',
        d.package->>'local_time',d.release_zone,d.target,v.id,v.id),
        'buttons',jsonb_build_array(studio_key('Отозвать','cancel',v.id),studio_key('История','archive')));
EXCEPTION WHEN raise_exception THEN
    IF SQLERRM='queue_full' THEN
        RETURN '{"text":"Очередь заполнена. Выпуск не запланирован."}';
    END IF;
    RAISE;
END $$;

CREATE FUNCTION studio_due(d studio_releases,src updates,stamp timestamptz)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT src.update_id<0 AND src.event->>'kind'='text' AND src.event->>'text'='/studio deliver'
      AND src.event->>'studio_release'=d.id::text AND src.event->>'studio_version'=d.version_id::text
      AND stamp>=d.due_at AND stamp<d.due_at+interval '5 minutes'
      AND (stamp AT TIME ZONE d.release_zone)::date=(d.due_at AT TIME ZONE d.release_zone)::date
      AND EXISTS (
          SELECT FROM jobs j JOIN updates u USING(bot_id,update_id)
            JOIN schedule_settings s USING(bot_id,owner_id)
          WHERE j.id=d.consent_by AND j.state='succeeded' AND j.id<d.approved_by
            AND u.update_id>=0 AND u.event->>'kind'='callback' AND u.event->>'button'=d.consent_token::text
            AND (u.bot_id,u.owner_id,u.topic_id,u.memory_id,u.memory_generation,u.profile_revision)=
                (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation,src.profile_revision)
            AND s.zone=d.release_zone AND quiet_end(s,d.due_at)=d.due_at AND quiet_end(s,stamp)=stamp)
$$;

CREATE FUNCTION studio_authorized(b bigint,o bigint,jid bigint,n integer) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT FROM studio_releases d JOIN studio_versions v ON v.id=d.version_id
      JOIN studio_renders r ON r.version_id=v.id AND r.state='ready' AND r.mode='master'
      JOIN studio_current p ON p.id=v.project_id JOIN channel_bindings h ON h.space_id=p.space_id AND h.channel_id=d.target
      JOIN channel_policies c ON c.space_id=p.space_id AND c.channel_id=h.channel_id
      JOIN jobs j ON j.id=d.approved_by JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id)=(b,o,p.topic_id)
      LEFT JOIN buttons k ON k.job_id=t.current_menu AND k.reserved_by=j.id AND k.token::text=u.event->>'button'
      WHERE j.id=jid AND j.bot_id=b AND j.attempt=n AND d.approved_attempt=n
        AND j.state='running' AND j.lease_until>clock_timestamp()
        AND u.owner_id=o AND (
            (d.due_at IS NULL AND d.consent_by IS NULL AND u.event->>'kind'='callback'
             AND k.action='studio' AND k.selection->>'op'='approve' AND k.job_id::text=u.event->>'message_id'
             AND k.selection->>'arg'=d.id::text AND k.selection->>'version'=v.id::text
             AND k.selection->>'seal'=encode(d.approval,'hex')
             AND k.used_at IS NULL AND k.expires_at>now() AND d.created_at>now()-interval '15 minutes')
            OR (d.due_at IS NOT NULL AND studio_due(d,u,clock_timestamp())))
        AND (p.bot_id,p.owner_id,p.topic_id,p.space_id,p.generation,p.profile_revision)=
            (b,o,u.topic_id,u.memory_id,u.memory_generation,u.profile_revision)
        AND NOT c.paused AND c.mode IN ('approval','auto')
        AND publication_enabled(p.space_id,least(u.received_at,d.created_at))
        AND studio_current_master(v,r)
        AND d.state='sending' AND d.package=(studio_package(v,r,c,h)||studio_timing(d.due_at,d.release_zone))
        AND d.approval=sha256(convert_to(d.package::text,'UTF8')))
$$;

CREATE FUNCTION studio_reserve(b bigint,o bigint,jid bigint,n integer,req jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    d studio_releases;
    channel bigint := (req->>'channel')::bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(channel);
    IF EXISTS (SELECT FROM channel_deliveries WHERE channel_id=channel AND state='unknown')
       OR EXISTS (SELECT FROM studio_releases WHERE target=channel AND state IN ('sending','unknown')) THEN
        RETURN '{}';
    END IF;
    SELECT x.* INTO d FROM studio_releases x
        WHERE x.target=channel AND x.platform='telegram' AND x.package->'live'=req->'live'
          AND ((x.state='scheduled' AND x.approved_by=jid AND x.due_at IS NOT NULL)
            OR (x.state='awaiting_approval' AND x.due_at IS NULL AND EXISTS (
                SELECT FROM buttons k WHERE k.reserved_by=jid AND k.selection->>'arg'=x.id::text
                    AND k.action='studio' AND k.selection->>'op'='approve')))
          AND x.package->'binding'=req->'binding' FOR UPDATE OF x;
    IF NOT FOUND THEN
        RETURN '{}';
    END IF;
    IF d.state='awaiting_approval' THEN
        UPDATE studio_releases SET state='approved',approval=sha256(convert_to(package::text,'UTF8')),
            approved_by=jid WHERE id=d.id;
    END IF;
    -- Never sign the package again when a scheduled delivery is claimed.
    UPDATE studio_releases SET state='sending',reserved_at=clock_timestamp(),approved_attempt=n WHERE id=d.id;
    IF NOT studio_authorized(b,o,jid,n) THEN
        UPDATE studio_releases SET state='revoked' WHERE id=d.id;
        RETURN '{}';
    END IF;
    INSERT INTO external_operations(job_id,operation,state) VALUES(jid,'channel.sendVideo','unknown');
    RETURN d.package;
END $$;

CREATE FUNCTION studio_receipt(b bigint,o bigint,jid bigint,n integer,receipt jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    msg bigint := (receipt->>'message')::bigint;
    outcome text := CASE WHEN msg>0 THEN 'published'
        WHEN receipt->>'failure' IN ('not_sent','telegram_rejected') THEN 'failed' ELSE 'unknown' END;
    d studio_releases;
BEGIN
    -- A late reply belongs to the attempt which reserved this release, even
    -- when the worker lease expired and the job has since been reclaimed.
    UPDATE studio_releases x SET state=outcome,external_id=CASE WHEN msg>0 THEN msg::text END,
        sent_at=CASE WHEN msg>0 THEN now() END
      FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE x.approved_by=jid AND j.id=jid AND j.bot_id=b AND u.owner_id=o AND x.approved_attempt=n
        AND x.state IN ('sending','unknown') RETURNING x.* INTO d;
    IF NOT FOUND THEN
        RETURN '{"text":"Нет новой квитанции. Проверь историю."}';
    END IF;
    UPDATE external_operations SET state=CASE WHEN msg>0 AND d.package->'live'='true' THEN 'sent'
        WHEN msg>0 THEN 'simulated' ELSE outcome END,external_id=d.external_id
        WHERE job_id=jid AND operation='channel.sendVideo';
    RETURN jsonb_build_object('text',CASE outcome WHEN 'published' THEN
        format('%s · канал %s · сообщение %s',CASE WHEN d.package->'live'='true' THEN 'Telegram подтвердил отправку'
            ELSE 'Эмулятор подтвердил отправку' END,d.target,msg)
        WHEN 'failed' THEN 'Отправка отклонена. Проверь доступ к каналу и целостность MP4.'
        ELSE format(E'Результат неизвестен. Проверь канал %s вручную. Повтор заблокирован.\n'
                    'Нашёл ролик — /studio verify %s ID_СООБЩЕНИЯ.\nРолика нет — /studio verify %s absent.',
                    d.target,d.version_id,d.version_id) END);
END $$;

-- Telegram cannot list channel history through the Bot API. Only a separate
-- owner attestation can settle this reservation. Neither choice reopens it.
CREATE FUNCTION studio_reconcile(src updates,jid bigint,live boolean,args text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    callback boolean := src.event->>'kind'='callback';
    fields text[] := regexp_match(args,'^([1-9][0-9]{0,17}) (absent|[1-9][0-9]{0,17})$');
    msg bigint := nullif(fields[2],'absent')::bigint;
    h channel_bindings;
    d studio_releases;
    choice jsonb;
    stale jsonb := '{"text":"Сверка недоступна. Проверь номер задания, тему и текущий канал в /studio archive."}';
BEGIN
    IF fields IS NULL THEN
        RETURN '{"text":"Укажи /studio verify НОМЕР_ЗАДАНИЯ ID_СООБЩЕНИЯ или /studio verify НОМЕР_ЗАДАНИЯ absent."}';
    END IF;
    IF src.update_id<=0 OR src.event ? 'assistant_action'
       OR (NOT callback AND (src.event->>'kind'<>'text'
           OR btrim(src.event->>'text') IS DISTINCT FROM '/studio verify '||args)) THEN
        RETURN stale;
    END IF;
    SELECT * INTO h FROM channel_bindings WHERE space_id=src.memory_id AND direct=live
        AND channel_id IS NOT NULL FOR SHARE;
    IF NOT FOUND THEN
        RETURN stale;
    END IF;
    PERFORM pg_advisory_xact_lock(h.channel_id);
    SELECT x.* INTO d FROM studio_releases x JOIN studio_versions v ON v.id=x.version_id
      JOIN studio_current p ON p.id=v.project_id JOIN jobs j ON j.id=x.approved_by
      JOIN external_operations e ON e.job_id=j.id AND e.operation='channel.sendVideo' AND e.state='unknown'
      WHERE (p.bot_id,p.owner_id,p.topic_id,p.space_id,p.generation,p.profile_revision)=
          (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation,src.profile_revision)
        AND j.bot_id=p.bot_id AND j.id<jid AND j.state IN ('succeeded','failed','cancelled','unknown')
        AND x.version_id=fields[1]::bigint AND x.platform='telegram' AND x.target=h.channel_id
        AND x.package->'live'=to_jsonb(live) AND x.approval=sha256(convert_to(x.package::text,'UTF8'))
        AND x.state='unknown' AND x.external_id IS NULL AND x.reconciled_by IS NULL FOR UPDATE OF x;
    IF NOT FOUND THEN
        RETURN stale;
    END IF;
    IF msg IS NOT NULL AND (
        EXISTS (SELECT FROM studio_releases WHERE platform='telegram' AND target=d.target AND external_id=msg::text)
        OR EXISTS (SELECT FROM channel_deliveries WHERE channel_id=d.target AND message_id=msg)) THEN
        RETURN '{"text":"Этот номер сообщения уже связан с другим выпуском. Проверь канал."}';
    END IF;

    choice := jsonb_build_object('op','verify','arg',args,'release',d.id,'binding',h.bound_by);
    IF NOT callback THEN
        RETURN jsonb_build_object('text',format(E'%sКанал %s · ролик №%s · %s\n%s\n'
            'Запишу твоё решение отдельно от ответа Telegram. Повторной отправки не будет.',
            CASE WHEN live THEN '' ELSE 'Эмулятор · ' END,d.target,d.version_id,left(d.package#>>'{studio,sha256}',12),
            CASE WHEN msg IS NULL THEN 'Проверь, что ролика точно нет. Сообщение могло задержаться.'
                 ELSE format('Ты нашёл этот ролик в сообщении %s?',msg) END),
            'buttons',jsonb_build_array(jsonb_build_object('action','studio','selection',choice,'text',
                CASE WHEN msg IS NULL THEN 'Подтвердить отсутствие' ELSE 'Подтвердить сообщение' END),
                studio_key('В Studio','home')));
    END IF;

    PERFORM 1 FROM buttons k JOIN topics t ON t.current_menu=k.job_id
      JOIN jobs j ON j.id=k.job_id JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      WHERE k.token::text=src.event->>'button' AND k.action='studio' AND k.selection=choice
        AND k.job_id::text=src.event->>'message_id' AND (k.reserved_by IS NULL OR k.reserved_by=jid)
        AND k.used_at IS NULL AND k.expires_at>clock_timestamp() AND j.state='succeeded'
        AND (t.bot_id,t.owner_id,t.topic_id)=(src.bot_id,src.owner_id,src.topic_id)
        AND (u.memory_id,u.memory_generation,u.profile_revision)=(src.memory_id,src.memory_generation,src.profile_revision)
        AND u.event->>'kind'='text' AND NOT u.event ? 'assistant_action'
        AND btrim(u.event->>'text')='/studio verify '||args FOR UPDATE OF k;
    IF NOT FOUND THEN
        RETURN stale;
    END IF;
    UPDATE studio_releases SET state=CASE WHEN msg IS NULL THEN 'failed' ELSE 'published' END,
        reconciled_by=jid,reconciled_at=clock_timestamp(),external_id=msg::text,
        sent_at=CASE WHEN msg IS NOT NULL THEN reserved_at END WHERE id=d.id;
    UPDATE external_operations SET state=CASE WHEN msg IS NULL THEN 'failed' WHEN live THEN 'sent' ELSE 'simulated' END,
        external_id=msg::text WHERE job_id=d.approved_by AND operation='channel.sendVideo';
    RETURN jsonb_build_object('text',format('Сверка записана. По твоему подтверждению %s. Повторной отправки не было.',
        CASE WHEN msg IS NULL THEN 'ролика в канале нет' ELSE 'ролик опубликован в сообщении '||msg END));
END $$;
