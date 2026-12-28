-- Identifiers in the chat are the stable version IDs from the archive, not
-- per-project revision numbers. A delivery without a receipt has no metrics.
CREATE FUNCTION studio_metric_releases(src updates) RETURNS SETOF studio_releases
LANGUAGE sql STABLE AS $$
    SELECT d.* FROM studio_current p JOIN studio_versions v ON v.project_id=p.id
      JOIN studio_releases d ON d.version_id=v.id AND d.state='published'
      WHERE (p.bot_id,p.owner_id,p.topic_id,p.space_id,p.generation,p.profile_revision)=
            (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation,src.profile_revision)
        AND d.sent_at<=now() AND d.external_id IS NOT NULL AND v.expires_at>now()
$$;

CREATE FUNCTION studio_metric_due(item studio_releases) RETURNS integer[]
LANGUAGE sql STABLE AS $$
    SELECT ARRAY(SELECT hours FROM unnest(ARRAY[24,72,168]) hours
        WHERE item.state='published' AND item.sent_at+make_interval(hours=>hours)<=now()
          AND NOT EXISTS (SELECT FROM studio_metrics m WHERE m.release_id=item.id
              AND m.observed>=item.sent_at+make_interval(hours=>hours)
              AND m.observed<item.sent_at+make_interval(hours=>CASE hours
                  WHEN 24 THEN 72 WHEN 72 THEN 168 ELSE 720 END)))
$$;

-- A deliberately restricted CSV dialect. No quoting, formulas, identifiers
-- from the source account, or free text can become part of the report.
CREATE FUNCTION studio_metric_csv(item studio_releases,seconds integer,table_text text)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    lines text[] := string_to_array(replace(table_text,E'\r\n',E'\n'),E'\n');
    fields text[];
    stamp timestamptz;
    sample bigint;
    amount bigint;
    metric text;
    seen text[] := '{}';
    changed integer := 0;
BEGIN
    IF cardinality(lines) NOT BETWEEN 2 AND 257 OR octet_length(table_text)>32768
       OR lines[1]<>'platform,version,observed_utc,sample_size,metric,value' THEN
        RAISE EXCEPTION 'invalid CSV header';
    END IF;
    FOR i IN 2..cardinality(lines) LOOP
        fields := string_to_array(lines[i],',');
        IF cardinality(fields)<>6 OR fields[1]<>item.platform OR fields[2]<>item.version_id::text
           OR fields[3] !~ '^[1-9][0-9]{0,9}$' OR fields[4] !~ '^[0-9]{1,14}$'
           OR fields[6] !~ '^[0-9]{1,14}$' THEN
            RAISE EXCEPTION 'invalid CSV row';
        END IF;
        stamp := to_timestamp(fields[3]::bigint);
        sample := fields[4]::bigint;
        metric := fields[5];
        amount := fields[6]::bigint;
        IF stamp<item.sent_at OR stamp>now() OR (fields[3]||metric)=ANY(seen)
           OR metric='completions' AND amount>sample THEN
            RAISE EXCEPTION 'invalid observation';
        END IF;
        IF metric ~ '^retention_[1-9][0-9]{0,2}s$' THEN
            IF item.platform='telegram' OR amount>10000 OR sample=0
               OR substring(metric FROM '[0-9]+')::int>seconds THEN
                RAISE EXCEPTION 'invalid retention point';
            END IF;
        ELSIF metric NOT IN ('views','completions','mean_ms','replays','saved') THEN
            RAISE EXCEPTION 'unknown metric';
        END IF;

        seen := array_append(seen,fields[3]||metric);
        INSERT INTO studio_metrics(release_id,observed,origin,sample_size,metrics)
            VALUES(item.id,stamp,'csv',sample,jsonb_build_object(metric,amount))
            ON CONFLICT(release_id,observed) DO UPDATE SET metrics=studio_metrics.metrics||excluded.metrics
            WHERE studio_metrics.origin='csv' AND studio_metrics.sample_size=sample
              AND (NOT studio_metrics.metrics ? metric OR studio_metrics.metrics->metric=to_jsonb(amount));
        IF NOT FOUND THEN
            RAISE EXCEPTION 'conflicting observation';
        END IF;
        changed := changed+1;
    END LOOP;
    RETURN changed;
END $$;

CREATE FUNCTION studio_metric_report(src updates,item studio_releases,seconds integer) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    latest studio_metrics;
    due integer[] := studio_metric_due(item);
    result text := format('%s%s · №%s · %s с',
        CASE WHEN item.package->'live'='false' THEN 'Эмулятор · ' ELSE '' END,item.platform,item.version_id,seconds);
    peers integer;
    typical bigint;
    point record;
BEGIN
    SELECT * INTO latest FROM studio_metrics WHERE release_id=item.id ORDER BY observed DESC LIMIT 1;
    IF NOT FOUND THEN
        result := result||E'\nПока нет данных.';
    ELSE
        result := result||format(E'\n%s UTC · %s · выборка %s%s\nПросмотры — %s. Досмотры — %s.\nСреднее время (мс) — %s. Повторы — %s. Сохранения — %s.',
            to_char(latest.observed AT TIME ZONE 'UTC','DD.MM.YYYY HH24:MI'),
            CASE latest.origin WHEN 'csv' THEN 'CSV' WHEN 'manual' THEN 'ввод владельца' ELSE 'API' END,
            latest.sample_size,CASE WHEN latest.sample_size<100 THEN ' (малая)' ELSE '' END,
            COALESCE(latest.metrics->>'views','нет данных'),COALESCE(latest.metrics->>'completions','нет данных'),
            COALESCE(latest.metrics->>'mean_ms','нет данных'),COALESCE(latest.metrics->>'replays','нет данных'),
            COALESCE(latest.metrics->>'saved','нет данных'));
        FOR point IN SELECT key,value FROM jsonb_each_text(latest.metrics)
                        WHERE key ~ '^retention_[0-9]+s$' ORDER BY substring(key FROM '[0-9]+')::int LIMIT 8 LOOP
            result := result||format(E'\nУдержание на %s с — %s%%',substring(point.key FROM '[0-9]+'),point.value::numeric/100);
        END LOOP;
        IF latest.sample_size>=100 AND latest.metrics ? 'views' THEN
            SELECT count(*),percentile_disc(0.5) WITHIN GROUP (ORDER BY other.views) INTO peers,typical
            FROM studio_metric_releases(src) d JOIN studio_versions v ON v.id=d.version_id
            JOIN LATERAL (
                SELECT (m.metrics->>'views')::bigint AS views FROM studio_metrics m
                WHERE m.release_id=d.id AND m.metrics ? 'views' AND m.sample_size>=100
                  AND abs(extract(epoch FROM (m.observed-d.sent_at)-(latest.observed-item.sent_at)))<=3600
                ORDER BY m.observed DESC LIMIT 1
            ) other ON true
            WHERE d.id<>item.id AND d.platform=item.platform AND d.target=item.target
              AND (d.package->'live') IS NOT DISTINCT FROM (item.package->'live')
              AND abs((v.result#>>'{manifest,duration}')::int-seconds)*5<=seconds;
            IF peers>=3 THEN
                result := result||format(E'\nМедиана просмотров у %s похожих выпусков — %s.',peers,typical)
                    ||E'\nГипотеза для следующего ролика — показать действие в первом кадре и сравнить досмотры при той же длине.';
            ELSE
                result := result||E'\nДля сравнения нужно ещё несколько похожих выпусков.';
            END IF;
        END IF;
    END IF;
    IF cardinality(due)>0 THEN
        result := result||format(E'\nБез замера через %s ч.',array_to_string(due,', '));
    END IF;
    RETURN result;
END $$;

CREATE FUNCTION studio_metrics_page(src updates,args text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    item studio_releases;
    spec text[];
    content text := '';
    table_text text;
    target_id bigint;
    seconds integer;
    keys jsonb := jsonb_build_array(studio_key('В Studio','home'));
BEGIN
    args := btrim(COALESCE(args,''),E' \r\n');
    IF args='reset' THEN
        UPDATE studio_settings SET feedback='{}' WHERE space_id=src.memory_id AND EXISTS (
            SELECT FROM studio_current p WHERE (p.bot_id,p.owner_id,p.topic_id,p.space_id,p.generation,p.profile_revision)=
                (src.bot_id,src.owner_id,src.topic_id,src.memory_id,src.memory_generation,src.profile_revision));
        RETURN jsonb_build_object('text',CASE WHEN FOUND THEN 'Предпочтения сброшены. История сохранена.'
            ELSE 'Нет доступных предпочтений.' END,'buttons',keys);
    END IF;
    keys := jsonb_build_array(studio_key('Сбросить предпочтения','metrics',NULL,'reset'))||keys;
    IF args<>'' THEN
        IF args LIKE 'csv %' THEN
            args := replace(args,E'\r\n',E'\n');
            table_text := substr(args,strpos(args,E'\n')+1);
            args := split_part(substr(args,5),E'\n',1);
        END IF;
        spec := regexp_match(args,'^([1-9][0-9]{0,18})(?: +([0-9]{1,14}))?$');
        IF spec IS NULL OR (table_text IS NOT NULL AND spec[2] IS NOT NULL) THEN
            RETURN jsonb_build_object('text','Введи /studio metrics ID или /studio metrics ID ПРОСМОТРЫ. ID указан в истории.','buttons',keys);
        END IF;
        target_id := spec[1]::bigint;
    END IF;
    SELECT * INTO item FROM studio_metric_releases(src)
        WHERE target_id IS NULL OR version_id=target_id ORDER BY sent_at DESC,id LIMIT 1;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('text','Нет данных. Выбери выпуск с подтверждённой отправкой в этом проекте.','buttons',keys);
    END IF;
    IF target_id IS NOT NULL AND (SELECT count(*) FROM studio_metric_releases(src) WHERE version_id=target_id)>1 THEN
        RETURN jsonb_build_object('text','У этой версии несколько получателей. Импорт по одному номеру недоступен.','buttons',keys);
    END IF;
    SELECT (v.result#>>'{manifest,duration}')::int INTO STRICT seconds FROM studio_versions v WHERE v.id=item.version_id;
    IF table_text IS NOT NULL THEN
        content := format(E'Проверено строк CSV — %s.\n',studio_metric_csv(item,seconds,table_text));
    ELSIF spec[2] IS NOT NULL THEN
        INSERT INTO studio_metrics(release_id,observed,origin,sample_size,metrics)
            VALUES(item.id,clock_timestamp(),'manual',spec[2]::bigint,jsonb_build_object('views',spec[2]::bigint));
    END IF;
    content := content||studio_metric_report(src,item,seconds)
        ||format(E'\n\nВвести просмотры — /studio metrics %s ЧИСЛО.\nИмпорт — /studio metrics csv %s и со следующей строки CSV с заголовком\nplatform,version,observed_utc,sample_size,metric,value',
            item.version_id,item.version_id);
    RETURN jsonb_build_object('text',content,'buttons',keys);
EXCEPTION WHEN data_exception OR raise_exception THEN
    RETURN jsonb_build_object('text','Замеры не сохранены. Проверь номер, платформу, время UTC в секундах и значения.','buttons',keys);
END $$;
