BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=19) AS installed \gset
\if :installed
\else

CREATE TABLE lesson_profiles (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    settings jsonb NOT NULL DEFAULT '{"level":"beginner","language":"ru","format":"text","limit":5,"style":"blue"}',
    source_job bigint REFERENCES materials(job_id) ON DELETE SET NULL
);
CREATE TABLE lesson_views (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    job_id bigint NOT NULL REFERENCES jobs,
    content jsonb NOT NULL,
    expires_at timestamptz NOT NULL DEFAULT now()+interval '24 hours'
);

CREATE FUNCTION clear_lessons() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM lesson_profiles WHERE space_id=NEW.id;
    DELETE FROM lesson_views WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER clear_lessons AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_lessons();

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_learning;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_learning();
    DELETE FROM lesson_views WHERE expires_at<=now();
END $$;

CREATE FUNCTION lesson_settings(src updates) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    args text := btrim(substr(src.event->>'text',7));
    field text := split_part(args,' ',1);
    val text := btrim(substr(args,length(field)+1));
    profile lesson_profiles;
    file_id bigint;
    settings_view jsonb;
BEGIN
    INSERT INTO lesson_profiles(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    IF field='file' THEN
        SELECT job_id INTO file_id FROM materials WHERE space_id=src.memory_id AND expires_at>now()
          AND jsonb_array_length(facts)>0 AND (val='' OR val=job_id::text) ORDER BY job_id DESC LIMIT 1;
        IF NOT FOUND THEN
            RETURN 'В этом проекте нет такого материала. Пришли файл и повтори /learn file.';
        END IF;
        UPDATE lesson_profiles SET source_job=file_id WHERE space_id=src.memory_id;
    ELSIF field='clear' THEN
        UPDATE lesson_profiles SET source_job=NULL,settings=settings-'link'-'goal' WHERE space_id=src.memory_id;
    ELSIF (field='level' AND val IN ('beginner','advanced'))
        OR (field='language' AND val IN ('ru','en'))
        OR (field='format' AND val IN ('text','cards','pdf','quiz','course'))
        OR (field='limit' AND val ~ '^[1-5]$')
        OR (field='style' AND val IN ('blue','plum'))
        OR (field='goal' AND length(val) BETWEEN 1 AND 90)
        OR (field='link' AND length(val)<=110 AND val ~ '^https://[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}(/[a-zA-Z0-9._/-]*)?$') THEN
        UPDATE lesson_profiles SET settings=settings||jsonb_build_object(field,
            CASE WHEN field='limit' THEN to_jsonb(val::int) ELSE to_jsonb(val) END) WHERE space_id=src.memory_id;
    ELSIF field<>'' THEN
        RETURN 'Проверь параметр через /learn. Для ссылок нужен публичный HTTPS-адрес без параметров и авторизации.';
    END IF;
    SELECT * INTO STRICT profile FROM lesson_profiles WHERE space_id=src.memory_id;
    settings_view := profile.settings;
    RETURN format(E'Уроки · /study комиссии или /study Тема по файлу\nСейчас — %s, %s, %s, до %s стр. или карточек, %s.\nЦель — %s. Файл — %s. Ссылка — %s.\n\nПо умолчанию — начинающий, русский, текст, до 5 страниц, синий акцент. Цель — проверить расчёт до копейки.\nМеняй по одному параметру через /learn\nlevel beginner|advanced · language ru|en\nformat text|cards|pdf|quiz|course · limit 1–5\nstyle blue|plum · goal ТЕКСТ\nfile [номер] — последний разобранный файл\nlink https://… — ссылка для чтения без загрузки\nclear — убрать цель, файл и ссылку.',
        settings_view->>'level',settings_view->>'language',settings_view->>'format',settings_view->>'limit',
        settings_view->>'style',COALESCE(settings_view->>'goal','по теме'),COALESCE(profile.source_job::text,'нет'),
        COALESCE(settings_view->>'link','нет'));
END $$;

CREATE FUNCTION learning_input(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,selection jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    src updates;
    v jsonb;
    cmd text;
    topic text;
    args text[];
    idx int;
    act text := selection->>'op';
    source_id bigint;
    counts jsonb := '{"одну":1,"две":2,"три":3,"четыре":4,"пять":5,"1":1,"2":2,"3":3,"4":4,"5":5}';
    excerpt jsonb;
    line text;
BEGIN
    SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
      JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
      JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
      WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
        AND j.state='running' AND j.lease_until>now();
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Контекст изменился. Открой проект заново.');
    END IF;
    IF EXISTS (SELECT FROM module_decisions WHERE bot_id=p_bot AND owner_id=p_owner
               AND module='education' AND NOT enabled) THEN
        RETURN jsonb_build_object('text','Команда отключена. Открой /modules.');
    END IF;

    IF src.event->>'kind'='callback' THEN
        SELECT content INTO v FROM lesson_views l JOIN buttons b ON b.job_id=l.job_id
            WHERE l.space_id=src.memory_id AND l.expires_at>now() AND b.reserved_by=p_job
            AND b.used_at IS NULL AND b.expires_at>now() AND b.action='learn_view' AND b.selection=$5;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Урок устарел. Повтори /study.');
        END IF;
        IF v->>'format'='test' AND act IN ('short','simple','example','style') THEN
            v := (v-'answer')||'{"format":"text","page":0}'::jsonb;
        END IF;
        idx := (v->>'page')::int;
        IF act IN ('next','back') THEN
            v := v||jsonb_build_object('page',idx+CASE WHEN act='next' THEN 1 ELSE -1 END);
        ELSIF act IN ('cards','pdf','text','test') THEN
            v := (v-'answer')||jsonb_build_object('format',act,'page',0);
        ELSIF act IN ('a','b','c') THEN
            v := v||jsonb_build_object('answer',act);
        ELSIF act='more' THEN
            v := (v-'answer')||jsonb_build_object('page',idx+1);
        ELSIF act='style' THEN
            v := v||jsonb_build_object('style',CASE WHEN v->>'style'='blue' THEN 'plum' ELSE 'blue' END,
                'format',CASE WHEN v->>'format'='pdf' THEN 'pdf' ELSE 'cards' END);
        ELSIF act='short' THEN
            v := v||'{"brief":true,"page":0}'::jsonb;
        ELSIF act='simple' THEN
            v := v||'{"level":"beginner","simple":true,"page":0}'::jsonb;
        ELSIF act='example' THEN
            IF v ? 'reading' THEN
                v := v||jsonb_build_object('alternate',NOT COALESCE((v->>'alternate')::bool,false),'page',0);
            ELSE
                cmd := split_part(v->>'command',' ',1);
                v := (v-'data')||jsonb_build_object('page',0,'command',cmd||CASE
                    WHEN v->>'command' LIKE '%2500 | 2670%' THEN ' комиссии | 10000 | 10200 | 0,1'
                    ELSE ' комиссии | 2500 | 2670 | 0,2' END);
            END IF;
        END IF;
        IF v ? 'excerpt' AND NOT EXISTS (SELECT FROM materials WHERE job_id=(v#>>'{excerpt,ref}')::bigint
                                          AND space_id=src.memory_id AND expires_at>now()) THEN
            RETURN jsonb_build_object('text','Срок хранения источника истёк. Пришли файл заново.');
        END IF;
        RETURN jsonb_build_object('lesson',v);
    END IF;

    SELECT settings,source_job INTO v,source_id FROM lesson_profiles WHERE space_id=src.memory_id;
    IF NOT FOUND THEN
        v := '{"level":"beginner","language":"ru","format":"text","limit":5,"style":"blue"}';
    END IF;
    line := btrim(src.event->>'text');
    cmd := split_part(line,' ',1);
    topic := btrim(substr(line,length(cmd)+1));
    IF cmd NOT IN ('/study','/quiz','/course') THEN
        args := regexp_match(replace(replace(line,chr(160),' '),chr(8239),' '),
            '(?:^| )([1-5]|одну|две|три|четыре|пять) карточ(ку|ки|ек)[^.]*комисси[^.]*[.]? [Пп]окупка за ([0-9 ,.]*) ₽, продажа за ([0-9 ,.]*) ₽, комиссия ([0-9,.]+)% от суммы каждой операции[.]?( Добавь (три|3) вопроса( и PDF( до (пяти|5) страниц)?)?[.]?)?[»]?$');
        IF args IS NULL THEN
            RETURN jsonb_build_object('text','Уточни условия через /study комиссии | 10000 | 10200 | 0,1 и /learn format cards.');
        END IF;
        topic := 'комиссии | '||replace(args[3],' ','')||' | '||replace(args[4],' ','')||' | '||args[5];
        cmd := '/study';
        v := v||jsonb_build_object('level','beginner','format','cards','limit',counts->args[1],'language','ru');
    END IF;
    IF source_id IS NOT NULL THEN
        SELECT jsonb_build_object('ref',job_id,'source',left(facts->0->>'source',40),
            'quote',left(regexp_replace(facts->0->>'text','[[:cntrl:]]+',' ','g'),160)) INTO excerpt
            FROM materials WHERE job_id=source_id AND space_id=src.memory_id AND expires_at>now();
        IF NOT FOUND THEN
            RETURN jsonb_build_object('text','Исходный файл недоступен. Повтори /learn file или /learn clear.');
        END IF;
        v := v||jsonb_build_object('excerpt',excerpt);
    END IF;
    IF topic LIKE 'кратко %' THEN
        topic := substr(topic,8);
        v := v||'{"brief":true}'::jsonb;
    END IF;
    IF topic='' THEN
        topic := 'комиссии';
    ELSIF topic NOT LIKE 'комиссии%' AND topic<>'Комиссии' AND excerpt IS NOT NULL AND length(topic)<=60 THEN
        v := v||jsonb_build_object('reading',topic);
        topic := 'source '||topic;
    ELSIF topic LIKE 'source %' THEN
        RETURN jsonb_build_object('text','Пришли исходный файл и выбери /learn file.');
    END IF;
    v := v||jsonb_build_object('command',cmd||' '||topic,'page',0,
        'format',CASE cmd WHEN '/quiz' THEN 'quiz' WHEN '/course' THEN 'course' ELSE v->>'format' END);
    RETURN jsonb_build_object('lesson',v);
END $$;

CREATE FUNCTION lesson_button(label text,operation text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(jsonb_build_object('text',label,'action','learn_view',
        'selection',jsonb_build_object('op',operation)))
$$;
CREATE FUNCTION lesson_menu(v jsonb) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    buttons jsonb := '[]';
    idx int := (v->>'page')::int;
    fmt text := v->>'format';
BEGIN
    IF fmt='test' THEN
        IF NOT v ? 'answer' THEN
            RETURN lesson_button('A','a')||lesson_button('B','b')||lesson_button('C','c')||lesson_button('К уроку','text');
        ELSIF idx<2 THEN
            RETURN lesson_button('Следующий вопрос','more')||lesson_button('К уроку','text');
        END IF;
    ELSIF fmt='cards' THEN
        IF idx>0 THEN
            buttons := buttons||lesson_button('Назад','back');
        END IF;
        IF idx+1<(v->>'limit')::int THEN
            buttons := buttons||lesson_button('Дальше','next');
        END IF;
    END IF;
    IF fmt<>'cards' THEN
        buttons := buttons||lesson_button('Карточки','cards');
    ELSE
        buttons := buttons||lesson_button('Текст','text');
    END IF;
    buttons := buttons||lesson_button('Пройти тест','test')||lesson_button('Экспортировать','pdf')
        ||lesson_button('Сократить','short')||lesson_button('Объяснить проще','simple')
        ||lesson_button('Сменить пример','example')||lesson_button('Изменить оформление','style');
    IF NOT v ?| ARRAY['excerpt','link','goal','reading'] AND v->>'language'='ru' THEN
        buttons := buttons||jsonb_build_array(jsonb_build_object('text','В редакцию','action','post_lesson'));
    END IF;
    RETURN buttons;
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_learning;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
    v jsonb := p_reply->'lesson';
BEGIN
    IF v IS NOT NULL OR p_reply ? 'learn_settings' THEN
        SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
          JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
            AND j.state='running' AND j.lease_until>now()
            AND (u.event->>'kind'<>'callback' OR EXISTS (SELECT FROM buttons b WHERE b.job_id=t.current_menu
                AND b.reserved_by=p_job AND b.expires_at>clock_timestamp() AND b.used_at IS NULL))
          FOR UPDATE OF j,m,t;
        IF NOT FOUND THEN
            p_reply := jsonb_build_object('text','Контекст изменился. Открой проект и повтори команду.');
        ELSIF EXISTS (SELECT FROM module_decisions WHERE bot_id=p_bot AND owner_id=p_owner
                      AND module='education' AND NOT enabled) THEN
            p_reply := jsonb_build_object('text','Команда отключена. Открой /modules.');
        ELSE
            UPDATE updates SET memory_data=true WHERE bot_id=p_bot AND update_id=src.update_id;
            IF p_reply ? 'learn_settings' THEN
                p_reply := jsonb_build_object('text',lesson_settings(src));
            ELSE
                INSERT INTO lesson_views(space_id,job_id,content) VALUES(src.memory_id,p_job,v)
                    ON CONFLICT (space_id) DO UPDATE SET content=v,job_id=p_job,expires_at=excluded.expires_at;
                IF NOT p_reply->'material' ? 'data' THEN
                    p_reply := p_reply-'material';
                END IF;
                p_reply := (p_reply-'lesson')||jsonb_build_object('buttons',lesson_menu(v));
            END IF;
        END IF;
    END IF;
    RETURN finish_before_learning(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
END $$;

-- Reconstruct only the publishable worked example. Never copy a chat message,
-- a private goal, a button, or an uploaded file to the channel.
CREATE FUNCTION lesson_fact(figures jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    buy numeric := replace(figures->>'buy',',','.')::numeric;
    sell numeric := replace(figures->>'sell',',','.')::numeric;
    rate numeric := replace(figures->>'rate',',','.')::numeric;
    first_fee numeric := round(buy*rate/100,2);
    second_fee numeric := round(sell*rate/100,2);
BEGIN
    IF buy IS NULL OR sell IS NULL OR rate IS NULL OR buy<=0 OR sell<0 OR rate NOT BETWEEN 0 AND 100
       OR replace(figures->>'net',',','.')::numeric IS DISTINCT FROM sell-buy-first_fee-second_fee THEN
        RETURN NULL;
    END IF;
    RETURN format('Комиссии за две операции. Покупка за %s ₽, продажа за %s ₽. До комиссий %s ₽. При ставке %s%% списано %s ₽ и %s ₽. Итог без налогов и других расходов — %s ₽.',
        replace(buy::text,'.',','),replace(sell::text,'.',','),replace((sell-buy)::text,'.',','),
        replace(rate::text,'.',','),replace(first_fee::text,'.',','),replace(second_fee::text,'.',','),
        replace((sell-buy-first_fee-second_fee)::text,'.',','));
END $$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_lessons;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    figures jsonb;
    article text;
    source bigint;
    heading text := 'Комиссии за две операции';
BEGIN
    IF NOT EXISTS (SELECT FROM buttons WHERE reserved_by=run_id AND action='post_lesson') THEN
        RETURN start_before_lessons(src,cfg,run_id,at_time,zone_name);
    END IF;
    SELECT content#>'{data,sections,0,figures}' INTO figures FROM lesson_views l JOIN buttons b USING(job_id)
      JOIN topics t ON t.current_menu=b.job_id AND t.bot_id=src.bot_id AND t.owner_id=src.owner_id AND t.topic_id=src.topic_id
      WHERE l.space_id=src.memory_id AND l.expires_at>now() AND b.token::text=src.event->>'button'
        AND b.reserved_by=run_id AND b.action='post_lesson' AND b.used_at IS NULL AND b.expires_at>now()
        AND NOT l.content ?| ARRAY['goal','excerpt','link','reading'] AND l.content->>'language'='ru';
    article := lesson_fact(figures);
    IF article IS NULL OR EXISTS (SELECT FROM module_decisions WHERE bot_id=src.bot_id AND owner_id=src.owner_id
                                  AND module='education' AND NOT enabled) THEN
        RETURN jsonb_build_object('text','Учебный пример недоступен. Повтори /study.');
    END IF;
    INSERT INTO editorial_profiles(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                  title,fact,lexemes,published_at,checked_at)
        VALUES(run_id,src.memory_id,false,-run_id,'local','education',figures::text,'lesson-'||run_id,
               'учебный расчёт Atlas',heading,article,'{}',at_time,at_time)
        ON CONFLICT (job_id,recheck,source_id,primary_url,fact) DO UPDATE SET fact=excluded.fact RETURNING id INTO source;
    RETURN jsonb_build_object('op','render','observation',source,'title',heading,'topic',heading,'theme','cover',
                              'body',article,'revision',cfg.revision);
END $$;

ALTER FUNCTION news_request(channel_policies,timestamptz,text,text,bigint) RENAME TO request_before_lessons;
CREATE FUNCTION news_request(cfg channel_policies,at_time timestamptz,zone_name text,operation text,
                             version_id bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT request_before_lessons(cfg,at_time,zone_name,operation,version_id)||
        jsonb_build_object('lesson',EXISTS (SELECT FROM post_versions v JOIN news_observations n ON n.id=v.observation_id
            WHERE v.id=version_id AND v.space_id=cfg.space_id AND n.kind='education'))
$$;

ALTER FUNCTION reserve_publication(channel_policies,bigint,jsonb,timestamptz,text) RENAME TO reserve_before_lessons;
CREATE FUNCTION reserve_publication(cfg channel_policies,run_id bigint,req jsonb,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF req->'lesson'='true'::jsonb THEN
        INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                      title,fact,lexemes,published_at,checked_at)
        SELECT run_id,n.space_id,true,n.source_id,n.address,n.kind,n.terms,n.event_key,n.primary_url,
               n.title,n.fact,n.lexemes,n.published_at,at_time
          FROM post_versions v JOIN news_observations n ON n.id=v.observation_id
          JOIN memory_spaces m ON m.id=n.space_id
          WHERE v.id=(req->>'id')::bigint AND n.space_id=cfg.space_id AND n.kind='education'
            AND n.fact=lesson_fact(n.terms::jsonb)
            AND NOT EXISTS (SELECT FROM module_decisions WHERE bot_id=m.bot_id AND owner_id=m.owner_id
                            AND module='education' AND NOT enabled)
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN reserve_before_lessons(cfg,run_id,req,at_time,zone_name);
END $$;

INSERT INTO atlas_migrations(version) VALUES (19);
\endif
COMMIT;
