BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=92) AS installed \gset
\if :installed
\else

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_brief_detail;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ctx jsonb := context_before_brief_detail(b,o,jid,attempt_no);
    brief jsonb := ctx->'investment_brief';
    line text;
    symbols text;
BEGIN
    IF ctx IS NULL OR ctx='{}' OR ctx#>'{web,search}' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN ctx;
    END IF;
    SELECT owner_lower(u.event->>'text') INTO line FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND u.event->>'kind'='assistant' AND NOT u.event ? 'reply_to';
    IF line ~ '(покажи[[:space:]]+последнее[[:space:]]+закрытие|только[[:space:]]+закрытие)'
       AND line !~ '^[[:space:]]*/|диапазон|коридор|уровн|прогноз|сценари|куда' THEN
        symbols := COALESCE(ctx->>'index_closes',index_price_topic('покажи '||line));
        IF symbols IS NOT NULL THEN
            ctx := ctx||jsonb_build_object('index_closes',symbols,'index_close_only',true);
            IF brief->>'kind'='index' THEN
                ctx := jsonb_set(ctx,'{investment_brief,close_only}','true');
            END IF;
        END IF;
    END IF;
    IF brief IS NOT NULL AND line ~ '(^|[^а-яa-z])(коротко|кратко|сжато|в двух словах|без воды)([^а-яa-z]|$)' THEN
        RETURN jsonb_set(ctx,'{investment_brief,concise}','true');
    END IF;
    RETURN ctx;
END $$;

INSERT INTO atlas_migrations(version) VALUES(92);
\endif
COMMIT;
