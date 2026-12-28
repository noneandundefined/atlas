BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=89) AS installed \gset
\if :installed
\else

-- Price questions use signed-in private chat context and fixed public
-- symbols. Text from archives, attachments and model output cannot select
-- the destination or inject search parameters.
CREATE FUNCTION index_price_topic(line text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN q ~ '(что там|как (он|они|торгу|закрыл)|что (с |по )|куда|цен[аыеу]|котиров|уровн|динамик|прогноз|сколько|подешев|подорож|покажи|по чем|почем)'
                 AND q !~ 'https?://|(^[[:space:]]*/)|(^|[^а-я])(не|хватит|отмени|напиши|подготовь|создай|пост|публикац[а-я]*|напомни|лонг|шорт|купи|продай|заявк[а-я]*|ордер[а-я]*|сделк[а-я]*|открой|закрой)([^а-я]|$)'
                THEN nullif(concat_ws(' ',
                    CASE WHEN q ~ '(^|[^а-яa-z0-9])((s[[:space:]]*&?[[:space:]]*p|сп|сипи)[[:space:]‑–—-]*500|spx|gspc)([^а-яa-z0-9]|$)' THEN 'S&P 500' END,
                    CASE WHEN q ~ '(^|[^а-яa-z0-9])((nasdaq|на[сз]дак)[[:space:]‑–—-]*100|ndx)([^а-яa-z0-9]|$)' THEN 'Nasdaq-100' END),
                    '')
                END
      FROM (SELECT owner_lower(line) q) a
$$;

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_index_closes;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ctx jsonb := context_before_index_closes(b,o,jid,attempt_no);
    symbols text;
BEGIN
    IF ctx IS NULL OR ctx='{}' OR ctx#>'{web,search}' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN ctx;
    END IF;
    SELECT index_price_topic(u.event->>'text') INTO symbols FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND u.event->>'kind'='assistant' AND NOT u.event ? 'reply_to';
    IF symbols IS NULL THEN
        RETURN ctx;
    END IF;
    RETURN ctx||jsonb_build_object('index_closes',symbols);
END $$;

INSERT INTO atlas_migrations(version) VALUES(89);
\endif
COMMIT;
