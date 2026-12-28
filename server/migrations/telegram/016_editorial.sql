BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=16) AS installed \gset
\if :installed
\else

CREATE TABLE editorial_profiles (
    space_id bigint PRIMARY KEY REFERENCES memory_spaces ON DELETE CASCADE,
    audience text,
    language text,
    style text,
    target_length integer CHECK (target_length BETWEEN 1 AND 4096),
    per_week integer CHECK (per_week BETWEEN 1 AND 7),
    rubrics text[] NOT NULL DEFAULT ARRAY[
        'Календарь недели и риски','Инструмент ИИ для инвестора',
        'Разбор стратегии и ограничений','Дневник разработки собственного инструмента',
        'Результаты экспериментов, включая неудачные','Обучающий материал',
        'Итоги и план следующей недели'
    ] CHECK (cardinality(rubrics)=7)
);

CREATE TABLE editorial_materials (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    space_id bigint NOT NULL REFERENCES editorial_profiles ON DELETE CASCADE,
    kind text NOT NULL CHECK (kind IN ('source','example')),
    content text NOT NULL
);
CREATE INDEX editorial_list ON editorial_materials(space_id,id);

CREATE FUNCTION clear_editorial() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM editorial_profiles WHERE space_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER forget_editorial AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_editorial();

CREATE FUNCTION editorial_command(src updates) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
    cmd text := split_part(line,' ',1);
    args text := btrim(substr(line,length(cmd)+1));
    choice text := split_part(args,' ',1);
    entry text := btrim(substr(args,length(choice)+1));
    profile editorial_profiles;
    list text;
    chosen bigint;
    days text[] := ARRAY['Пн','Вт','Ср','Чт','Пт','Сб','Вс'];
BEGIN
    INSERT INTO editorial_profiles(space_id) VALUES(src.memory_id) ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT profile FROM editorial_profiles WHERE space_id=src.memory_id FOR UPDATE;
    IF args='' THEN
        SELECT string_agg(days[n]||' · '||profile.rubrics[n],E'\n' ORDER BY n) INTO list
          FROM generate_series(1,7) n;
        RETURN format(E'Редакция · черновики\nАудитория — %s\nЯзык — %s\nСтиль — %s\nДлина в знаках — %s\nВыпусков в неделю — %s\n\n%s\n\n/editor audience, language, style, length, frequency\n/editor example, source, list · /rubric 1 Название',
            COALESCE(profile.audience,'—'),COALESCE(profile.language,'—'),COALESCE(profile.style,'—'),
            COALESCE(profile.target_length::text,'—'),COALESCE(profile.per_week::text,'—'),list);
    END IF;
    IF cmd='/rubric' THEN
        IF choice !~ '^[1-7]$' OR length(entry) NOT BETWEEN 1 AND 120 OR entry ~ '[[:cntrl:]]' THEN
            RETURN 'Укажи день от 1 (Пн) до 7 (Вс) и название до 120 знаков. Пример — /rubric 1 Календарь.';
        END IF;
        UPDATE editorial_profiles SET rubrics[choice::integer]=entry WHERE space_id=src.memory_id;
        RETURN 'Рубрика обновлена · '||days[choice::int]||' · '||entry;
    END IF;
    IF choice IN ('audience','language','style') THEN
        IF length(entry) NOT BETWEEN 1 AND 600 OR (choice='language' AND length(entry)>64) THEN
            RETURN 'Опиши аудиторию или стиль до 600 знаков, язык до 64.';
        END IF;
        UPDATE editorial_profiles SET
            audience=CASE WHEN choice='audience' THEN entry ELSE audience END,
            language=CASE WHEN choice='language' THEN entry ELSE language END,
            style=CASE WHEN choice='style' THEN entry ELSE style END
          WHERE space_id=src.memory_id;
    ELSIF choice='length' THEN
        IF entry !~ '^[1-9][0-9]{0,3}$' THEN
            RETURN 'Укажи длину от 1 до 4096 знаков.';
        END IF;
        IF entry::int>4096 THEN
            RETURN 'Укажи длину от 1 до 4096 знаков.';
        END IF;
        UPDATE editorial_profiles SET target_length=entry::int WHERE space_id=src.memory_id;
    ELSIF choice='frequency' THEN
        IF entry !~ '^[1-7]$' THEN
            RETURN 'Укажи от 1 до 7 выпусков в неделю.';
        END IF;
        UPDATE editorial_profiles SET per_week=entry::int WHERE space_id=src.memory_id;
    ELSIF choice IN ('example','source') THEN
        IF choice='source' AND (length(entry)>512 OR entry !~ '^https://([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}(/[a-zA-Z0-9_./~-]*)?$'
            OR entry LIKE '%/../%' OR entry LIKE '%/./%') THEN
            RETURN 'Укажи адрес HTTPS без логина, параметров и фрагмента, например https://example.org/news.';
        END IF;
        IF length(entry) NOT BETWEEN 1 AND 3800 THEN
            RETURN 'Добавь пример публикации до 3800 знаков.';
        END IF;
        SELECT id INTO chosen FROM editorial_materials WHERE space_id=src.memory_id AND kind=choice AND content=entry;
        IF FOUND THEN
            RETURN 'Уже сохранено #'||chosen;
        END IF;
        INSERT INTO editorial_materials(space_id,kind,content) VALUES(src.memory_id,choice,entry) RETURNING id INTO chosen;
        RETURN 'Сохранено #'||chosen||'. Проверить — /editor list.';
    ELSIF choice='list' AND (entry='' OR entry ~ '^[0-9]{1,18}$') THEN
        SELECT string_agg('#'||id||CASE WHEN kind='source' THEN ' · источник · ' ELSE ' · пример · ' END||
                   left(content,240),E'\n' ORDER BY id) INTO list
            FROM (SELECT * FROM editorial_materials WHERE space_id=src.memory_id
                  AND id>COALESCE(NULLIF(entry,''),'0')::bigint ORDER BY id LIMIT 8) page;
        RETURN COALESCE(list,'Больше записей нет.')||E'\n/editor show ID · /editor remove ID · дальше /editor list ID';
    ELSIF choice IN ('show','remove') THEN
        SELECT content INTO list FROM editorial_materials WHERE space_id=src.memory_id AND id::text=entry;
        IF NOT FOUND THEN
            RETURN 'Запись не найдена в этом проекте.';
        END IF;
        IF choice='show' THEN
            RETURN list;
        END IF;
        DELETE FROM editorial_materials WHERE space_id=src.memory_id AND id::text=entry;
        RETURN 'Запись удалена из редакции.';
    ELSE
        RETURN 'Настройки — /editor. Примеры — /editor language русский, /editor length 1500, /editor frequency 5.';
    END IF;
    RETURN 'Настройки редакции сохранены. Проверить — /editor.';
END $$;

ALTER FUNCTION finish_dialog(bigint,bigint,bigint,integer,jsonb,integer) RENAME TO finish_before_editorial;
CREATE FUNCTION finish_dialog(p_bot bigint,p_owner bigint,p_job bigint,p_attempt integer,
                              p_reply jsonb,p_ttl integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    src updates;
BEGIN
    IF p_reply ? 'editorial' THEN
        SELECT u.* INTO src FROM jobs j JOIN updates u USING(bot_id,update_id)
          JOIN memory_spaces m ON m.id=u.memory_id AND m.generation=u.memory_generation
          JOIN topics t ON (t.bot_id,t.owner_id,t.topic_id,t.project)=(m.bot_id,m.owner_id,m.topic_id,m.project)
          WHERE j.id=p_job AND j.bot_id=p_bot AND u.owner_id=p_owner AND j.attempt=p_attempt
            AND j.state='running' AND j.lease_until>now() FOR UPDATE OF j,m;
        IF FOUND THEN
            p_reply := jsonb_build_object('text',editorial_command(src));
            UPDATE updates SET memory_data=true WHERE bot_id=p_bot AND update_id=src.update_id;
        ELSE
            p_reply := jsonb_build_object('text','Контекст изменился. Открой проект и повтори команду.');
        END IF;
    END IF;
    RETURN finish_before_editorial(p_bot,p_owner,p_job,p_attempt,p_reply,p_ttl);
END $$;

INSERT INTO atlas_migrations(version) VALUES (16);
\endif
COMMIT;
