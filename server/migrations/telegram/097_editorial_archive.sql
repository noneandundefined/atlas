BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=97) AS installed \gset
\if :installed
\else

-- Strip Markdown from the full fragment so truncation cannot expose a
-- partial delimiter or link. Receipts are rendered separately.
CREATE FUNCTION editorial_archive_excerpt(value text,max_chars integer) RETURNS text
LANGUAGE sql IMMUTABLE STRICT AS $$
    WITH stripped AS (
        SELECT regexp_replace(regexp_replace(value,'\[([^]]+)\]\([^)]*\)','\1','g'),
            '(https?://|www\.)[^[:space:]<>]+|@[a-z0-9_]+','','gi') AS text
    ), normalized AS (
        SELECT btrim(regexp_replace(translate(text,
            '*_~[]<>#'||chr(96)||chr(92)||U&'\202A\202B\202C\202D\202E\2066\2067\2068\2069',''),
            '[[:space:][:cntrl:]]+',' ','g'),' |') AS text FROM stripped
    )
    SELECT CASE WHEN length(text)>max_chars THEN rtrim(left(text,max_chars-1))||'…' ELSE text END
      FROM normalized
$$;

CREATE FUNCTION editorial_archive(cfg channel_policies,query text,zone_name text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    search text := owner_lower(btrim(query));
    display_zone text := COALESCE(zone_name,'UTC');
    history text;
    pending bigint;
    heading text := 'Архив канала · '||display_zone;
BEGIN
    WITH recent AS (
        SELECT p.id,p.version,p.origin,p.live_channel,p.state,p.body,p.topic,p.reason,p.note,
               COALESCE(d.checked_at,p.release_at) AS stamp,d.state AS delivery,d.link,d.message_id,n.title
          FROM post_versions p
          LEFT JOIN channel_deliveries d ON d.version_id=p.id AND d.channel_id=p.channel_id
          LEFT JOIN news_observations n ON n.id=p.observation_id AND n.space_id=p.space_id
          WHERE (p.space_id,p.channel_id)=(cfg.space_id,cfg.channel_id)
            AND (strpos(owner_lower(concat_ws(' ',p.caption,p.topic,p.reason,n.title)),search)>0
                 OR ltrim(search,'#') IN (p.id::text,p.root_id::text))
          ORDER BY p.id DESC LIMIT 10
    ), entries AS (
        SELECT r.*,COALESCE(label.text,NULLIF(editorial_archive_excerpt(r.title,82),''),
                    NULLIF(editorial_archive_excerpt(r.topic,82),''),'Без заголовка') AS label
          FROM recent r LEFT JOIN LATERAL (
            SELECT part.text FROM regexp_split_to_table(r.body,E'[\r\n]+') WITH ORDINALITY AS line(value,rank)
              CROSS JOIN LATERAL (SELECT editorial_archive_excerpt(line.value,82) AS text) part
              WHERE part.text<>'' AND owner_lower(part.text) NOT IN (
                  'важное на рынке','что изменилось?','на что обратить внимание?','что проверить перед выводами?')
              ORDER BY line.rank LIMIT 1
          ) label ON true
    )
    SELECT string_agg(format(E'#%s%s · %s · %s · %s\n%s%s%s',
        id,CASE WHEN version>1 THEN ' · версия '||version ELSE '' END,
        CASE
            WHEN delivery='absent' THEN 'Отсутствие подтверждено'
            WHEN delivery='unknown' OR state='unknown' THEN 'Отправка не сверена'
            WHEN delivery='rejected' THEN 'Telegram отклонил'
            WHEN state='sent' AND live_channel THEN 'Опубликовано'
            WHEN state='sent' THEN 'Доставлено в эмулятор'
            WHEN state='approved' THEN 'Одобрено'
            WHEN state='blocked' THEN 'Заблокировано'
            WHEN state='replaced' THEN 'Заменено'
            WHEN state='cancelled' THEN 'Отменено'
            WHEN state='rejected' THEN 'Отклонено'
            ELSE 'Черновик'
        END,
        to_char(stamp AT TIME ZONE display_zone,'DD.MM.YYYY HH24:MI'),
        CASE WHEN origin='daily' THEN 'по расписанию' ELSE 'вручную' END,
        label,
        CASE WHEN delivery IN ('sent','absent','unknown') THEN ''
             ELSE COALESCE(' · '||NULLIF(editorial_archive_excerpt(COALESCE(reason,note),88),''),'') END,
        CASE WHEN delivery='sent' AND message_id>0
               AND link='https://t.me/c/'||substr(cfg.channel_id::text,5)||'/'||message_id
             THEN ' · [Открыть пост]('||link||')' ELSE '' END),E'\n\n' ORDER BY id DESC)
      INTO history FROM entries;

    -- Uncertain receipts may outlive their version after /forget. Keep the
    -- same project and channel limits for recovery and list only receipts.
    SELECT d.version_id INTO pending FROM channel_deliveries d JOIN jobs j ON j.id=d.job_id
      JOIN updates u ON (u.bot_id,u.update_id)=(j.bot_id,j.update_id)
      WHERE d.channel_id=cfg.channel_id AND d.state='unknown' AND u.memory_id=cfg.space_id
      ORDER BY d.version_id DESC LIMIT 1;
    IF pending IS NOT NULL THEN
        heading := heading||format(E'\n\nНужна сверка\n/post verify %s ID_СООБЩЕНИЯ\nЕсли поста нет — /post absent %s',
                                    pending,pending);
        IF history IS NULL AND search='' THEN
            RETURN jsonb_build_object('text',heading);
        END IF;
    END IF;
    RETURN jsonb_build_object('text',heading||E'\n\n'||COALESCE(history,'В архиве ничего не найдено.'));
END $$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_editorial_archive;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
BEGIN
    IF src.event->>'kind'='text' AND line ~ '^/archive( |$)' THEN
        RETURN editorial_archive(cfg,substr(line,9),zone_name);
    END IF;
    RETURN start_before_editorial_archive(src,cfg,run_id,at_time,zone_name);
END $$;

INSERT INTO atlas_migrations(version) VALUES(97);
\endif
COMMIT;
