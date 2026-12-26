BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=73) AS installed \gset
\if :installed
\else

-- A literal in the question is necessary, but it may belong to another
-- parameter. Do not silently exchange the stop and target, or cash and leverage.
ALTER FUNCTION outlook_terms(text,jsonb) RENAME TO outlook_literals;
CREATE FUNCTION outlook_terms(question text,terms jsonb) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    checked jsonb := outlook_literals(question,terms);
    pair jsonb := jsonb_build_object('pair',checked->>'pair');
    line text := owner_lower(replace(upper(question),checked->>'pair',''));
    label text;
    field text;
    amount numeric;
    unit text;
BEGIN
    IF checked IS NULL OR checked=pair THEN
        RETURN checked;
    END IF;
    IF line ~ '[-−][ ]*[0-9]' OR
       (checked ? 'side' AND (
          (checked->>'side'='long') IS DISTINCT FROM (line ~ '(^|[^a-zа-я])(лонг|long)([^a-zа-я]|$)') OR
          (checked->>'side'='short') IS DISTINCT FROM (line ~ '(^|[^a-zа-я])(шорт|short)([^a-zа-я]|$)'))) THEN
        RETURN pair;
    END IF;
    FOR label,amount,unit IN
        SELECT m[1],replace(m[2],',','.')::numeric,m[3]
        FROM regexp_matches(line,
            '(?:^|[^а-яa-z0-9])(марж[ауыеи]|плеч[оае]|стоп|цель|тейк|прибыль|срок|[xх×])' ||
            '[ :=]*([0-9]+(?:[.,][0-9]+)?)[ ]*(%|usdt|usdc|[xх×])?','g') m
        WHERE length(m[2])<=24
    LOOP
        field := CASE
            WHEN label LIKE 'марж%' THEN 'margin'
            WHEN label LIKE 'плеч%' OR label IN ('x','х','×') THEN 'leverage'
            WHEN label='стоп' THEN 'stop_pct'
            WHEN label='срок' THEN 'days'
            WHEN label='прибыль' OR (label='цель' AND unit='usdc') THEN 'goal'
            ELSE 'target_pct' END;
        IF (unit='%' AND field NOT IN ('stop_pct','target_pct'))
           OR (unit IN ('x','х','×') AND field<>'leverage')
           OR (unit='usdt' AND field<>'margin') OR (unit='usdc' AND field<>'goal')
           OR (checked ? field AND (checked->>field)::numeric<>amount)
           OR (NOT checked ? field AND EXISTS (SELECT FROM jsonb_each_text(checked-'pair'-'side')
                WHERE value::numeric=amount)) THEN
            RETURN pair;
        END IF;
    END LOOP;
    RETURN checked;
END $$;

-- Only accept a single typed value for the field actually requested.
CREATE FUNCTION wallet_outlook_answer(field text,answer text) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    line text := owner_lower(btrim(answer));
    amount text;
BEGIN
    IF field='side' AND line IN ('лонг','шорт','long','short') THEN
        RETURN jsonb_build_object('side',CASE WHEN line IN ('лонг','long') THEN 'long' ELSE 'short' END);
    ELSIF field='leverage' AND line ~ '^(плечо +)?([1-9][0-9]? *[хx×]|[хx×] *[1-9][0-9]?)$' THEN
        amount := substring(line FROM '[0-9]+');
    ELSIF field='margin' AND line ~ '^(маржа +)?[0-9]{1,10}([.,][0-9]{1,10})? *usdt$' THEN
        amount := substring(line FROM '[0-9]+(?:[.,][0-9]+)?');
    ELSIF field IN ('target_pct','stop_pct') AND line ~ '^[0-9]{1,2}([.,][0-9]{1,10})? *%$' THEN
        amount := substring(line FROM '[0-9]+(?:[.,][0-9]+)?');
    ELSE
        RETURN NULL;
    END IF;
    IF replace(amount,',','.')::numeric>0 THEN
        RETURN jsonb_build_object(field,trim_scale(replace(amount,',','.')::numeric)::text);
    END IF;
    RETURN NULL;
END $$;

-- Only the server-generated last line of a successful private read can open
-- a question. Keep inputs in the short-lived prompt, never a quote or balance.
ALTER FUNCTION walt_summary(bigint,bigint,jsonb,jsonb,boolean) RENAME TO summary_before_clarification;
CREATE FUNCTION walt_summary(scope bigint,jid bigint,p jsonb,r jsonb,fixture boolean)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    body text := summary_before_clarification(scope,jid,p,r,fixture);
    field text;
BEGIN
    IF p->'outlook' IS DISTINCT FROM 'true'::jsonb OR p->>'op' IS DISTINCT FROM 'positions' OR r ? 'error' THEN
        RETURN body;
    END IF;
    field := CASE
        WHEN body LIKE '%Какое плечо использовать для расчёта?' OR body LIKE '%Какое плечо взять для расчёта?' THEN 'leverage'
        WHEN body LIKE '%Какую сумму маржи в USDT заложить в расчёт?' THEN 'margin'
        WHEN body LIKE '%Какое направление рассчитать — лонг или шорт?' THEN 'side'
        WHEN body LIKE '%Какое движение цены в процентах заложить до стопа?'
          OR body LIKE '%Какой процент движения до стопа взять?' THEN 'stop_pct'
        WHEN body LIKE '%Какое движение цены в процентах взять за цель?'
          OR body LIKE '%На сколько процентов сдвинуть цель?' THEN 'target_pct' END;
    IF field IS NOT NULL THEN
        INSERT INTO prompts(job_id,action,selection,expires_at)
          SELECT jid,'wallet_outlook',jsonb_build_object('field',field,'symbol',p->>'symbol',
                 'terms',u.event#>'{market_outlook,terms}'),clock_timestamp()+interval '5 minutes'
            FROM jobs j JOIN updates u USING(bot_id,update_id)
            WHERE j.id=jid AND u.memory_id=scope AND u.memory_generation=(p->>'generation')::bigint
              AND u.event#>>'{market_outlook,symbol}'=p->>'symbol';
        body := body||E'\nОтветь в течение 5 минут ('||
            CASE field WHEN 'leverage' THEN 'например, 5×' WHEN 'margin' THEN 'сумма в USDT'
                WHEN 'side' THEN 'лонг или шорт' ELSE 'число со знаком %' END||
            '). Это только расчёт.';
    END IF;
    RETURN body;
END $$;

-- Bind after enqueue has deduplicated the update and pinned its provider,
-- project and memory generation. The original handler rechecks Wallet rights
-- and fetches a new snapshot. This path can only request a positions read.
ALTER FUNCTION enqueue(bigint,bigint,jsonb,integer) RENAME TO enqueue_before_clarification;
CREATE FUNCTION enqueue(p_bot bigint,p_owner bigint,p_event jsonb,p_limit integer)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    incoming bigint := (p_event->>'update_id')::bigint;
    pending prompts;
    value jsonb;
BEGIN
    IF NOT enqueue_before_clarification(p_bot,p_owner,p_event,p_limit) THEN
        RETURN false;
    END IF;
    IF p_event->>'kind' IS DISTINCT FROM 'assistant' OR p_event ?| ARRAY['file_id','prompt_id'] THEN
        RETURN true;
    END IF;
    SELECT p.* INTO pending FROM updates u JOIN topics t USING(bot_id,owner_id,topic_id)
      JOIN prompts p ON p.job_id=t.current_menu AND p.action='wallet_outlook'
      JOIN jobs j ON j.id=p.job_id AND j.state='succeeded'
      JOIN updates prev ON (prev.bot_id,prev.update_id)=(j.bot_id,j.update_id)
      JOIN external_operations e ON e.job_id=p.job_id AND e.operation='local.sendMessage'
      WHERE (u.bot_id,u.owner_id,u.update_id)=(p_bot,p_owner,incoming)
        AND u.event->>'kind'='assistant' AND p.expires_at>clock_timestamp() AND p.resumed_by IS NULL
        AND (prev.memory_id,prev.memory_generation,prev.profile_revision)=
            (u.memory_id,u.memory_generation,u.profile_revision)
        AND e.state IN ('sent','simulated') AND (NOT p_event ? 'reply_to' OR p_event->>'reply_to'=e.external_id)
      FOR UPDATE OF p;
    IF NOT FOUND THEN
        RETURN true;
    END IF;

    value := wallet_outlook_answer(pending.selection->>'field',p_event->>'text');
    IF value IS NULL AND owner_lower(btrim(p_event->>'text')) ~
       '^([хx×]?[ +-]?[0-9]{1,10}([.,][0-9]{1,10})? *(%|[хx×]|usdt|usdc)?|лонг|шорт|long|short)$' THEN
        -- A mismatched unit is a local validation error. Do not send the
        -- number to a model or consume the still valid question.
        UPDATE updates SET event=(event-'reply_to')||jsonb_build_object('kind','text','text','/walt clarify',
            'outlook_field',pending.selection->>'field')
          WHERE (bot_id,owner_id,update_id)=(p_bot,p_owner,incoming);
        RETURN true;
    END IF;
    DELETE FROM prompts WHERE job_id=pending.job_id;
    IF value IS NOT NULL THEN
        UPDATE updates SET event=(event-'reply_to')||jsonb_build_object('kind','text','text','/walt positions',
            'assistant_action','walt_positions','market_outlook',jsonb_build_object('parent',pending.job_id,
                'symbol',pending.selection->>'symbol','terms',(pending.selection->'terms')||value))
          WHERE (bot_id,owner_id,update_id)=(p_bot,p_owner,incoming);
    END IF;
    RETURN true;
END $$;

ALTER FUNCTION wallet_dispatch(updates,bigint,integer,boolean) RENAME TO dispatch_before_clarification;
CREATE FUNCTION wallet_dispatch(src updates,jid bigint,attempt_no integer,live boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF src.event->>'text'='/walt clarify' AND src.event ? 'outlook_field' THEN
        RETURN jsonb_build_object('text',CASE src.event->>'outlook_field'
            WHEN 'leverage' THEN 'Для расчёта укажи целое плечо, например 5×.'
            WHEN 'margin' THEN 'Для расчёта укажи положительную сумму маржи в USDT.'
            WHEN 'side' THEN 'Какое направление рассчитать — лонг или шорт?'
            ELSE 'Укажи движение цены в процентах со знаком %.' END);
    END IF;
    RETURN dispatch_before_clarification(src,jid,attempt_no,live);
END $$;

CREATE FUNCTION clear_outlook_prompts() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM prompts p USING jobs j,updates u
      WHERE p.action='wallet_outlook' AND j.id=p.job_id AND (j.bot_id,j.update_id)=(u.bot_id,u.update_id)
        AND u.memory_id=NEW.id;
    RETURN NEW;
END $$;
CREATE TRIGGER clear_outlook_prompts AFTER UPDATE OF generation ON memory_spaces FOR EACH ROW
    WHEN (OLD.generation<>NEW.generation) EXECUTE FUNCTION clear_outlook_prompts();

INSERT INTO atlas_migrations(version) VALUES(73);
\endif
COMMIT;
