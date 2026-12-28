BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=100) AS installed \gset
\if :installed
\else

ALTER TABLE post_versions DROP CONSTRAINT post_versions_send_format_check;
ALTER TABLE post_versions ADD CHECK (send_format IN ('article','caption','poll'));

-- A reader's words and the owner's instructions may select a topic but are
-- never interpolated into a public question, an answer or a numeric example.
CREATE FUNCTION activity_topic(line text) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT label FROM (VALUES
        ('Облигации','облигац|купон|офз'),('Акции','акци|акционер'),
        ('Дивиденды','дивиденд'),('Налоги','налог|ндфл'),('Ставка','ставк|процент'),
        ('Риски','риск|просадк|убыт'),('Фонды','фонд|etf|бпиф'),('Валюта','валют|доллар|евро'),
        ('Криптовалюты','крипт|биткоин|btc|эфир|eth'),('Нефть','нефт|brent'),
        ('Комиссии','комисси|расход'),('Обучение','обуч|нович|основ')
    ) AS topics(label,pattern)
    WHERE owner_lower(line) ~ ('(^|[^а-яa-z])('||pattern||')')
    ORDER BY position(substring(owner_lower(line) FROM ('(?:^|[^а-яa-z])('||pattern||')')) IN owner_lower(line))
    LIMIT 1
$$;

-- Pure arithmetic in synthetic examples. Rebuild the correct answer and the
-- distractors both for the preview and immediately before the single write.
CREATE FUNCTION activity_quiz(subject text,variation integer) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    n integer := 5+variation%13;
    question text;
    explanation text;
    unit text := ' ₽';
    answer integer;
    step integer;
    correct integer := (variation+1)%3;
    options jsonb;
BEGIN
    CASE subject
    WHEN 'Комиссии' THEN
        question := format('Купили на %s ₽ и продали на %s ₽. Брокер берёт по 0,1%% за каждую операцию. Сколько уйдёт на обе комиссии?',n*1000,(n+1)*1000);
        answer := 2*n+1;
        explanation := format('Считаем обе стороны сделки. Покупка стоит %s ₽, продажа ещё %s ₽. Вместе %s ₽.',n,n+1,answer);
    WHEN 'Облигации' THEN
        question := format('У вас %s облигаций. По каждой придут два купона по 30 ₽. Сколько всего получите до налогов?',n);
        answer := 60*n;
        explanation := format('Одна бумага даст 30 + 30 = 60 ₽. Для всего пакета это %s × 60 = %s ₽.',n,answer);
    WHEN 'Дивиденды' THEN
        question := format('В портфеле %s акций. Выплата на одну акцию — 8 ₽. Какова сумма дивидендов до налогов?',n*10);
        answer := n*80;
        explanation := format('Умножаем выплату на число бумаг. Получается 8 × %s = %s ₽ до налогов.',n*10,answer);
    WHEN 'Налоги' THEN
        question := format('В учебной задаче с выплаты %s ₽ удерживают ровно 10%%. Какая сумма останется?',n*1000);
        answer := 900*n;
        explanation := format('Вычитаем десятую часть. %s − %s = %s ₽. Ставка условная, к реальным налогам пример не привязан.',n*1000,n*100,answer);
    WHEN 'Ставка' THEN
        question := format('Условная ставка выросла с %s%% до %s%%. Сколько это в базисных пунктах?',n,n+1+variation%4);
        answer := (1+variation%4)*100;
        unit := ' б. п.';
        explanation := format('Один процентный пункт равен ста базисным. Разница между ставками составляет %s б. п.',answer);
    WHEN 'Риски' THEN
        question := format('На счёте было %s ₽. После просадки на 20%% сколько рублей нужно вернуть до прежней суммы?',n*1000);
        answer := 200*n;
        explanation := format('Потеря в рублях равна пятой части начальной суммы. %s ÷ 5 = %s ₽. Для восстановления нужен рост на %s%% от остатка.',n*1000,answer,100*answer/(n*1000-answer));
    WHEN 'Фонды' THEN
        question := format('Два фонда держат одну компанию. Через первый у вас в ней %s ₽, через второй ещё %s ₽. Какова общая сумма?',n*100,n*50);
        answer := 150*n;
        explanation := format('Складываем доли одной компании из обоих фондов. %s + %s = %s ₽.',100*n,50*n,answer);
    WHEN 'Валюта' THEN
        question := format('В учебном обменнике покупаете %s единиц валюты по 90 ₽. Какая сумма нужна без учёта комиссии?',n*10);
        answer := 900*n;
        explanation := format('Число единиц умножаем на условный курс. %s × 90 = %s ₽.',n*10,answer);
    WHEN 'Криптовалюты' THEN
        question := format('Портфель состоит из %s равных частей, одна из них в криптовалюте. Во сколько раз остальные части вместе больше этой позиции?',n);
        answer := n-1;
        unit := '';
        explanation := format('Вычитаем одну долю из общего числа. Осталось %s одинаковых долей.',answer);
    WHEN 'Нефть' THEN
        question := format('Учебный пример. Стоимость партии нефти снизилась с %s до %s долларов. На сколько процентов?',100*n,100*n-n*n);
        answer := n;
        unit := '%';
        explanation := format('Сравниваем с начальной суммой. Падение на %s долларов делим на %s и умножаем на сто. Получаем %s%%.',n*n,100*n,answer);
    WHEN 'Акции' THEN
        question := format('Один лот содержит 10 акций. Вы купили %s лотов по 40 ₽ за акцию. Сколько стоит весь пакет без комиссии?',n);
        answer := 400*n;
        explanation := format('В пакете %s × 10 = %s акций. Умножаем на 40 ₽ и получаем %s ₽.',n,n*10,answer);
    WHEN 'Обучение' THEN
        question := format('В дневнике %s прибыльных сделок по 200 ₽ и одна убыточная на %s ₽. Какой итог до комиссий?',n,100*n);
        answer := n*100;
        explanation := format('Смотрим на сумму, а не только на число удачных сделок. В итоге %s × 200 − %s = %s ₽.',n,100*n,answer);
    ELSE RETURN NULL;
    END CASE;
    step := greatest(1,answer/4);
    SELECT jsonb_agg(jsonb_build_object('text',(answer+(i-correct)*step)::text||unit) ORDER BY i)
      INTO options FROM generate_series(0,2) i;
    RETURN jsonb_build_object('type','quiz','question','Практикум · '||question,'options',options,
        'correct_option_ids',jsonb_build_array(correct),'explanation',explanation,'is_anonymous',true);
END $$;

CREATE FUNCTION activity_poll(kind text,subject text,variation integer,live boolean) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    poll jsonb;
    question text;
    answers text[];
    choice integer := variation%3;
BEGIN
    IF variation NOT BETWEEN 0 AND 999999 OR
        (subject<>'Темы канала' AND activity_topic(subject) IS DISTINCT FROM subject) THEN
        RETURN NULL;
    END IF;
    IF kind='quiz' THEN
        poll := activity_quiz(subject,variation);
    ELSIF kind='poll' THEN
        IF subject='Темы канала' THEN
            question := (ARRAY['Разбираем один пример с расчётами. Какую тему выбрать?',
                'Где сложнее всего отличить важное от шума? Разберём на примере.',
                'Что вынести в следующий практикум для начинающих?'])[choice+1];
            answers := CASE choice
                WHEN 0 THEN ARRAY['Облигации','Акции','Дивиденды','Комиссии']
                WHEN 1 THEN ARRAY['Ставка','Валюта','Криптовалюты','Нефть']
                ELSE ARRAY['Фонды','Риски','Налоги','Обучение'] END;
        ELSIF choice=0 THEN
            question := subject||'. С какой стороны зайдём в следующем разборе?';
            answers := CASE subject
                WHEN 'Облигации' THEN ARRAY['Купон и доходность','Цена до погашения','Риск эмитента']
                WHEN 'Акции' THEN ARRAY['Отчётность','Оценка компании','Риски отрасли']
                WHEN 'Дивиденды' THEN ARRAY['Календарь выплат','Источник денег','Что будет после отсечки']
                WHEN 'Налоги' THEN ARRAY['Выписка брокера','Учёт расходов','Вопросы к специалисту']
                WHEN 'Ставка' THEN ARRAY['Решение регулятора','Депозиты','Корпоративный долг']
                WHEN 'Риски' THEN ARRAY['Размер позиции','Сценарий просадки','Концентрация портфеля']
                WHEN 'Фонды' THEN ARRAY['Состав фонда','Пересечения в портфеле','Расходы на управление']
                WHEN 'Валюта' THEN ARRAY['Обменный курс','Валютная выручка','Валютный риск']
                WHEN 'Криптовалюты' THEN ARRAY['Ликвидность','Волатильность','Размер позиции']
                WHEN 'Нефть' THEN ARRAY['Запасы','Экспортёры','Биржевые контракты']
                WHEN 'Комиссии' THEN ARRAY['Тарифы брокера','Расходы за год','Частота сделок']
                ELSE ARRAY['Как читать отчёт','Как считать результат','Как вести дневник'] END;
        ELSIF choice=1 THEN
            question := subject||'. Что пригодится вам на практике?';
            answers := ARRAY['Пошаговый пример','Таблица для самопроверки','Короткая викторина','PDF с упражнениями'];
        ELSE
            question := subject||'. В каком месте обычно застреваете?';
            answers := ARRAY['Не понимаю термины','Не знаю, где брать данные','Теряюсь в расчётах','Не вижу, когда вывод неверен'];
        END IF;
        SELECT jsonb_build_object('type','regular','question',question,'is_anonymous',true,
            'options',jsonb_agg(jsonb_build_object('text',label) ORDER BY ord)) INTO poll
          FROM unnest(answers) WITH ORDINALITY AS answer(label,ord);
    END IF;
    IF NOT live THEN
        poll := jsonb_set(poll,'{question}',to_jsonb('Демо · '||(poll->>'question')));
    END IF;
    IF telegram_units(poll->>'question')>300 OR telegram_units(poll->>'explanation')>200 OR
       EXISTS (SELECT FROM jsonb_array_elements(poll->'options') o WHERE telegram_units(o->>'text') NOT BETWEEN 1 AND 100) THEN
        RETURN NULL;
    END IF;
    RETURN poll;
END $$;

CREATE FUNCTION activity_caption(poll jsonb) RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT (poll->>'question')||E'\n'||string_agg(ord||'. '||(item->>'text'),E'\n' ORDER BY ord)||
           COALESCE(E'\n\nВерный ответ — '||(poll#>>ARRAY['options',poll#>>'{correct_option_ids,0}','text'])||
                    E'\n'||(poll->>'explanation'),'')
      FROM jsonb_array_elements(poll->'options') WITH ORDINALITY AS option(item,ord)
$$;

-- Only aggregate snapshots from Telegram. An inactive or replaced binding
-- loses the counters and the opaque identifier needed to accept new updates.
CREATE TABLE poll_totals (
    version_id bigint PRIMARY KEY REFERENCES post_versions ON DELETE CASCADE,
    space_id bigint NOT NULL REFERENCES channel_audience ON DELETE CASCADE,
    poll_id text UNIQUE NOT NULL CHECK (octet_length(poll_id) BETWEEN 1 AND 128),
    last_update bigint,
    counts integer[],
    closed boolean NOT NULL DEFAULT false,
    expires_at timestamptz NOT NULL DEFAULT now()+interval '30 days'
);
CREATE INDEX poll_totals_space ON poll_totals(space_id,expires_at);

ALTER FUNCTION cleanup_dialogs() RENAME TO cleanup_before_poll_totals;
CREATE FUNCTION cleanup_dialogs() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM cleanup_before_poll_totals();
    DELETE FROM poll_totals WHERE expires_at<=now();
END $$;

CREATE FUNCTION poll_topics(scope bigint) RETURNS TABLE(topic text,votes bigint) LANGUAGE sql STABLE AS $$
    SELECT v.public_payload#>>ARRAY['poll','options',(ord-1)::text,'text'],sum(n)
      FROM poll_totals p JOIN post_versions v ON v.id=p.version_id AND v.space_id=p.space_id
      JOIN channel_bindings c ON c.space_id=p.space_id AND c.channel_id=v.channel_id AND c.bound_by<v.id
      CROSS JOIN LATERAL unnest(p.counts) WITH ORDINALITY AS result(n,ord)
      WHERE p.space_id=scope AND p.expires_at>now() AND v.state='sent' AND v.topic='Темы канала'
        AND v.send_format='poll' AND v.public_payload#>>'{poll,type}'='regular' AND n>0
      GROUP BY 1 ORDER BY 2 DESC,1
$$;

CREATE FUNCTION record_poll(b bigint,o bigint,ev jsonb,live boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    data jsonb := ev->'poll';
    seq bigint := (ev->>'update_id')::bigint;
    amounts integer[];
    total bigint;
BEGIN
    IF seq IS NULL OR seq<0 OR jsonb_typeof(data->'options') IS DISTINCT FROM 'array'
       OR jsonb_typeof(data->'is_closed') IS DISTINCT FROM 'boolean' THEN
        RETURN;
    END IF;
    SELECT array_agg((item->>'voter_count')::integer ORDER BY ord),sum((item->>'voter_count')::integer)
      INTO amounts,total FROM jsonb_array_elements(data->'options') WITH ORDINALITY AS opt(item,ord);
    IF total IS DISTINCT FROM (data->>'total_voter_count')::bigint OR array_position(amounts,NULL) IS NOT NULL
       OR 0>ANY(amounts) THEN
        RETURN;
    END IF;

    -- A snapshot replaces the previous one. Duplicates, stale updates and
    -- poll_answer events cannot accumulate votes or start personal jobs.
    UPDATE poll_totals p SET counts=amounts,last_update=seq,closed=(data->>'is_closed')::boolean
      FROM post_versions v JOIN channel_bindings c USING(space_id,channel_id) JOIN memory_spaces m ON m.id=c.space_id
      WHERE p.poll_id=data->>'id' AND (p.version_id,p.space_id)=(v.id,v.space_id)
        AND (m.bot_id,m.owner_id,c.direct)=(b,o,live) AND c.bound_by<v.id AND v.live_channel=live
        AND v.state='sent' AND v.send_format='poll' AND NOT p.closed AND p.expires_at>now()
        AND (p.last_update IS NULL OR p.last_update<seq)
        AND jsonb_array_length(v.public_payload#>'{poll,options}')=cardinality(amounts);
END $$;

ALTER FUNCTION channel_intake(bigint,bigint,jsonb,integer,boolean) RENAME TO intake_before_polls;
CREATE FUNCTION channel_intake(b bigint,o bigint,ev jsonb,capacity integer,live boolean)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    IF ev->>'kind'='channel_poll' THEN
        PERFORM record_poll(b,o,ev,live);
        RETURN true;
    END IF;
    RETURN intake_before_polls(b,o,ev,capacity,live);
END $$;

CREATE FUNCTION activity_results(cfg channel_policies) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    report text;
BEGIN
    IF NOT EXISTS (SELECT FROM channel_audience WHERE space_id=cfg.space_id) THEN
        RETURN '{"text":"Сбор голосов выключен. Для новых опросов включи /channel audience on. Сохраняю только число голосов по вариантам, без имён."}';
    END IF;
    SELECT string_agg((item.poll->>'question')||E'\n'||COALESCE(
        (SELECT string_agg((item.poll#>>ARRAY['options',(ord-1)::text,'text'])||' — '||n,E'\n' ORDER BY ord)
           FROM unnest(item.counts) WITH ORDINALITY AS tally(n,ord)), 'Telegram пока не прислал результаты.')||
        CASE WHEN item.poll->>'type'='quiz' AND item.counts IS NOT NULL THEN
            format(E'\nВерных ответов — %s из %s.',item.counts[1+(item.poll#>>'{correct_option_ids,0}')::int],
                   (SELECT sum(n) FROM unnest(item.counts) n)) ELSE '' END||
        CASE WHEN item.closed THEN E'\nГолосование закрыто.' ELSE '' END,E'\n\n' ORDER BY item.id DESC)
      INTO report FROM (
        SELECT v.id,v.public_payload->'poll' AS poll,p.counts,p.closed
          FROM poll_totals p JOIN post_versions v ON v.id=p.version_id AND p.space_id=v.space_id
          JOIN channel_bindings c ON c.space_id=v.space_id AND c.channel_id=v.channel_id AND c.bound_by<v.id
          WHERE p.space_id=cfg.space_id AND v.channel_id=cfg.channel_id AND p.expires_at>now() AND v.state='sent'
          ORDER BY v.id DESC LIMIT 5
      ) item;
    RETURN jsonb_build_object('text',E'Голосования канала · последние 30 дней\n\n'||
        COALESCE(report,'Подтверждённых опросов пока нет. Создай первый через /post poll.'));
END $$;

ALTER FUNCTION supported_text(text,news_observations) RENAME TO supported_before_activities;
CREATE FUNCTION supported_text(article text,n news_observations) RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF n.kind='activity' THEN
        RETURN n.fact=article AND n.address='local' AND n.source_id<0;
    END IF;
    RETURN supported_before_activities(article,n);
END $$;

ALTER FUNCTION project_post(post_versions) RENAME TO project_before_activities;
CREATE FUNCTION project_post(v post_versions) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    n news_observations;
    poll jsonb;
BEGIN
    IF v.send_format IS DISTINCT FROM 'poll' THEN
        RETURN project_before_activities(v);
    END IF;
    SELECT * INTO n FROM news_observations WHERE id=v.observation_id AND space_id=v.space_id
       AND kind='activity' AND NOT recheck AND source_id=-job_id AND job_id=v.root_id;
    IF NOT FOUND OR v.origin<>'manual' OR v.note IS NOT NULL OR v.public_function IS NOT NULL
       OR v.topic<>n.title OR NOT supported_text(v.body,n) OR n.terms !~ '^[0-9]{1,6}$' THEN
        RETURN NULL;
    END IF;
    poll := activity_poll(split_part(n.event_key,':',1),n.title,n.terms::integer,v.live_channel);
    IF poll IS NULL OR activity_caption(poll)<>v.body OR v.image<>convert_to(poll::text,'UTF8') THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('text',v.body,'format','poll','poll',poll,'attachments','[]'::jsonb,'links','[]'::jsonb);
END $$;

ALTER FUNCTION post_preview(post_versions,boolean) RENAME TO preview_before_activities;
CREATE FUNCTION post_preview(v post_versions,can_approve boolean) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    preview jsonb := preview_before_activities(v,can_approve);
    label text;
BEGIN
    IF v.send_format IS DISTINCT FROM 'poll' THEN
        RETURN preview;
    END IF;
    label := CASE v.public_payload#>>'{poll,type}' WHEN 'quiz' THEN 'Викторина' ELSE 'Опрос' END;
    RETURN (preview-'material')||jsonb_build_object('text',
        format(E'%s · анонимно · канал %s · #%s v%s\n%s %s\n\n%s\n\n%s',
            label,v.channel_id,v.root_id,v.version,to_char(v.release_at AT TIME ZONE v.zone,'YYYY-MM-DD HH24:MI'),
            v.zone,v.caption,COALESCE(v.note,CASE WHEN can_approve
                THEN 'Другая идея — /post activity. Результаты — /post results.'
                ELSE 'Черновик. Для согласования — /channel approval и /post.' END)));
END $$;

CREATE FUNCTION create_channel_activity(cfg channel_policies,src updates,run_id bigint,at_time timestamptz,
                                        zone_name text,mode text DEFAULT 'activity',subject text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    topic_name text := activity_topic(subject);
    variant integer;
    poll jsonb;
    summary text;
    observation bigint;
    v post_versions;
    feedback record;
    preview jsonb;
    reason text;
BEGIN
    IF src.event->>'kind'='edition' AND (cfg.paused OR cfg.mode='auto') THEN
        RETURN '{"text":"Для опросов нужно отдельное одобрение. Проверь режим через /channel."}';
    END IF;
    IF topic_name IS NULL AND btrim(subject)<>'' THEN
        RETURN '{"text":"Не нашёл проверенной задачи по теме. Попробуй /post activity без темы или укажи облигации, акции, дивиденды, налоги, ставку, риски, фонды, валюту, криптовалюты, нефть, комиссии или обучение."}';
    END IF;

    IF mode='activity' THEN
        SELECT p.topic,p.public_payload#>>'{poll,type}' AS kind,
            t.counts[1+(p.public_payload#>>'{poll,correct_option_ids,0}')::int] AS correct,
            (SELECT sum(n) FROM unnest(t.counts) n) AS votes
          INTO feedback FROM post_versions p LEFT JOIN poll_totals t ON t.version_id=p.id AND t.expires_at>now()
          WHERE p.space_id=cfg.space_id AND p.channel_id=cfg.channel_id
            AND p.send_format='poll' ORDER BY p.id DESC LIMIT 1;
        mode := CASE WHEN feedback.kind='regular' THEN 'quiz' ELSE 'poll' END;
        -- With several wrong answers, ask which step is unclear rather
        -- than attributing motives or knowledge to individual readers.
        IF topic_name IS NULL AND feedback.kind='quiz' AND feedback.votes>=5 AND feedback.correct*2::bigint<feedback.votes THEN
            topic_name := feedback.topic;
            variant := 2;
            reason := format('В прошлой викторине верных ответов %s из %s. Предлагаю выяснить, какой шаг разобрать.',
                             feedback.correct,feedback.votes);
        END IF;
    END IF;
    IF topic_name IS NULL AND mode='quiz' THEN
        SELECT a.topic INTO topic_name FROM audience_topics(cfg.space_id) a WHERE a.weight>0
          ORDER BY a.weight DESC,a.topic LIMIT 1;
        IF topic_name IS NULL THEN
            SELECT s.label INTO topic_name FROM unnest(ARRAY['Комиссии','Риски','Акции','Облигации','Ставка',
                'Дивиденды','Фонды','Обучение','Налоги','Валюта','Криптовалюты','Нефть'])
                    WITH ORDINALITY AS s(label,ord)
              LEFT JOIN post_versions p ON p.space_id=cfg.space_id AND p.channel_id=cfg.channel_id
                AND p.send_format='poll' AND p.topic=s.label AND p.public_payload#>>'{poll,type}'='quiz'
              GROUP BY s.label,s.ord ORDER BY max(p.id) NULLS FIRST,s.ord LIMIT 1;
        END IF;
    END IF;
    topic_name := COALESCE(topic_name,'Темы канала');
    IF variant IS NULL THEN
        SELECT (n.terms::integer+1)%1000000 INTO variant FROM post_versions p JOIN news_observations n ON n.id=p.observation_id
          WHERE p.space_id=cfg.space_id AND p.channel_id=cfg.channel_id AND p.send_format='poll'
            AND p.topic=topic_name AND n.kind='activity' AND split_part(n.event_key,':',1)=mode
          ORDER BY p.id DESC LIMIT 1;
    END IF;
    variant := COALESCE(variant,0);
    poll := activity_poll(mode,topic_name,variant,COALESCE(current_setting('atlas.live_channel',true)='on',false));
    IF poll IS NULL THEN
        RETURN '{"text":"Не удалось собрать проверенный вопрос. Попробуй /post poll."}';
    END IF;
    summary := activity_caption(poll);
    INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                  title,fact,lexemes,published_at,checked_at)
        VALUES(run_id,cfg.space_id,false,-run_id,'local','activity',variant::text,mode||':'||run_id,
               'Практикум Atlas #'||run_id,topic_name,summary,'{}',at_time,at_time) RETURNING id INTO observation;

    -- The existing media slot carries the exact bytes of the structured
    -- payload. Its hash is part of the approval. No image goes to Telegram.
    INSERT INTO post_versions(id,space_id,channel_id,revision,topic,root_id,version,origin,zone,
        release_at,observation_id,body,caption,theme,image,send_format)
      VALUES(run_id,cfg.space_id,cfg.channel_id,cfg.revision,topic_name,run_id,1,'manual',COALESCE(zone_name,'UTC'),
             at_time,observation,summary,summary,'cover',convert_to(poll::text,'UTF8'),'poll')
      RETURNING * INTO v;
    preview := post_preview(v,cfg.mode<>'draft' AND NOT cfg.paused AND publication_enabled(cfg.space_id,src.received_at));
    IF reason IS NOT NULL THEN
        preview := jsonb_set(preview,'{text}',to_jsonb(reason||E'\n\n'||(preview->>'text')));
    END IF;
    RETURN preview;
END $$;

ALTER FUNCTION version_request(post_versions,channel_policies,text,timestamptz) RENAME TO version_before_activities;
CREATE FUNCTION version_request(v post_versions,cfg channel_policies,args text,at_time timestamptz)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF v.send_format='poll' THEN
        RETURN '{"text":"Для опроса выбери другой вопрос через /post poll или /post quiz. Для новой даты — /post at ГГГГ-ММ-ДД ЧЧ:ММ."}';
    END IF;
    RETURN version_before_activities(v,cfg,args,at_time);
END $$;

ALTER FUNCTION publication_start(updates,channel_policies,bigint,timestamptz,text) RENAME TO start_before_activities;
CREATE FUNCTION publication_start(src updates,cfg channel_policies,run_id bigint,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    line text := btrim(src.event->>'text');
    request text[] := regexp_match(line,'^/post +(poll|quiz|activity)( +(.+))?$');
    v post_versions;
    answer jsonb;
    moment timestamp;
    due timestamptz := at_time;
    zone_used text := COALESCE(zone_name,'UTC');
BEGIN
    IF src.event->>'kind'='text' THEN
        IF request IS NOT NULL THEN
            RETURN create_channel_activity(cfg,src,run_id,at_time,zone_used,request[1],COALESCE(request[3],''));
        ELSIF line='/post results' THEN
            RETURN activity_results(cfg);
        END IF;
    END IF;
    IF src.event->>'kind'='text' AND NOT src.event ? 'reply_to' AND (line='/post' OR line LIKE '/post at %') THEN
        SELECT * INTO v FROM post_versions WHERE space_id=cfg.space_id AND channel_id=cfg.channel_id
           AND state IN ('draft','blocked','approved') ORDER BY id DESC LIMIT 1 FOR UPDATE;
        IF v.send_format='poll' AND (line<>'/post' OR (v.state<>'approved' AND
            (v.revision<>cfg.revision OR v.zone<>zone_used OR v.state='blocked' OR v.release_at<at_time-interval '15 minutes'))) THEN
            IF line<>'/post' THEN
                IF zone_name IS NULL OR line !~ '^/post at [0-9]{4}-[0-9]{2}-[0-9]{2} ([01][0-9]|2[0-3]):[0-5][0-9]$'
                   OR NOT pg_input_is_valid(substr(line,10),'timestamp') THEN
                    RETURN '{"text":"Проверь часовой пояс и время. Формат — /post at ГГГГ-ММ-ДД ЧЧ:ММ."}';
                END IF;
                moment := substr(line,10)::timestamp;
                due := moment AT TIME ZONE zone_name;
                IF due<=at_time OR due AT TIME ZONE zone_name<>moment THEN
                    RETURN '{"text":"Выбери корректное будущее время в своём часовом поясе."}';
                END IF;
            ELSIF v.release_at>at_time THEN
                -- Reopening after a policy change must not turn a future
                -- release into an immediate send on the next approval.
                IF v.zone<>zone_used THEN
                    RETURN '{"text":"Часовой пояс изменился. Назначь время заново через /post at ГГГГ-ММ-ДД ЧЧ:ММ."}';
                END IF;
                due := v.release_at;
            END IF;
            IF NOT EXISTS (SELECT FROM news_observations WHERE id=v.observation_id AND published_at>=due-interval '24 hours')
                OR v.live_channel IS DISTINCT FROM COALESCE(current_setting('atlas.live_channel',true)='on',false)
                OR v.public_payload IS NULL OR project_post(v) IS DISTINCT FROM v.public_payload THEN
                RETURN '{"text":"Вопрос изменился или устарел. Создай новый через /post activity."}';
            END IF;
            UPDATE schedules SET enabled=false WHERE purpose='release' AND active_version=v.id;
            UPDATE post_versions SET state='replaced',reason='Новая версия' WHERE id=v.id;
            INSERT INTO post_versions(id,space_id,channel_id,revision,topic,root_id,version,origin,zone,
                release_at,observation_id,body,caption,theme,image,send_format)
              VALUES(run_id,v.space_id,v.channel_id,cfg.revision,v.topic,v.root_id,v.version+1,'manual',
                     zone_used,due,v.observation_id,v.body,v.caption,v.theme,v.image,'poll') RETURNING * INTO v;
            RETURN post_preview(v,cfg.mode<>'draft' AND NOT cfg.paused AND publication_enabled(cfg.space_id,src.received_at));
        END IF;
    END IF;
    answer := start_before_activities(src,cfg,run_id,at_time,zone_name);
    IF answer->>'op'='verify' THEN
        SELECT * INTO v FROM post_versions WHERE id=(answer->>'id')::bigint AND space_id=cfg.space_id
            AND channel_id=cfg.channel_id AND send_format='poll' AND public_payload=project_post(post_versions);
        IF FOUND THEN
            answer := answer||jsonb_build_object('send_format','poll','poll',v.public_payload->'poll');
        END IF;
    END IF;
    RETURN answer;
END $$;

ALTER FUNCTION news_request(channel_policies,timestamptz,text,text,bigint) RENAME TO request_before_activities;
CREATE FUNCTION news_request(cfg channel_policies,at_time timestamptz,zone_name text,operation text,
                             version_id bigint DEFAULT NULL) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT request_before_activities(cfg,at_time,zone_name,operation,version_id)
        ||jsonb_build_object('activity',EXISTS (SELECT FROM post_versions v WHERE v.id=version_id
            AND v.space_id=cfg.space_id AND v.channel_id=cfg.channel_id AND v.send_format='poll'))
$$;

ALTER FUNCTION reserve_publication(channel_policies,bigint,jsonb,timestamptz,text) RENAME TO reserve_before_activities;
CREATE FUNCTION reserve_publication(cfg channel_policies,run_id bigint,req jsonb,at_time timestamptz,zone_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    reserved jsonb;
    poll jsonb;
BEGIN
    IF req->'activity'='true'::jsonb THEN
        INSERT INTO news_observations(job_id,space_id,recheck,source_id,address,kind,terms,event_key,primary_url,
                                      title,fact,lexemes,published_at,checked_at)
        SELECT run_id,n.space_id,true,n.source_id,n.address,n.kind,n.terms,n.event_key,n.primary_url,
               n.title,n.fact,n.lexemes,n.published_at,at_time
          FROM post_versions v JOIN news_observations n ON n.id=v.observation_id
          JOIN post_decisions d ON d.version_id=v.id AND NOT d.automatic
          WHERE v.id=(req->>'id')::bigint AND n.space_id=cfg.space_id AND n.kind='activity'
            AND v.send_format='poll' AND v.channel_id=cfg.channel_id AND v.public_payload=project_post(v)
        ON CONFLICT DO NOTHING;
    END IF;
    reserved := reserve_before_activities(cfg,run_id,req,at_time,zone_name);
    IF reserved->>'op'='send' AND reserved->>'send_format'='poll' THEN
        SELECT public_payload->'poll' INTO STRICT poll FROM post_versions WHERE id=(reserved->>'id')::bigint;
        UPDATE external_operations SET operation='channel.sendPoll'
          WHERE job_id=run_id AND operation='channel.sendPhoto' AND state='unknown';
        RETURN (reserved-'image'-'caption')||jsonb_build_object('poll',poll);
    END IF;
    RETURN reserved;
END $$;

ALTER FUNCTION publication_result(bigint,jsonb) RENAME TO result_before_activities;
CREATE FUNCTION publication_result(target bigint,req jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    answer jsonb := result_before_activities(target,req);
    delivery channel_deliveries;
    v post_versions;
BEGIN
    SELECT * INTO delivery FROM channel_deliveries WHERE channel_id=target AND version_id=(req->>'id')::bigint
      AND state IN ('sent','rejected') AND confirmed_by IS NULL;
    IF NOT FOUND THEN
        RETURN answer;
    END IF;
    SELECT * INTO v FROM post_versions WHERE id=delivery.version_id AND send_format='poll';
    IF NOT FOUND THEN
        RETURN answer;
    END IF;
    UPDATE external_operations SET state=CASE WHEN delivery.state='rejected' THEN 'failed'
        WHEN v.live_channel THEN 'sent' ELSE 'simulated' END,external_id=delivery.message_id::text
      WHERE job_id=delivery.job_id AND operation='channel.sendPoll' AND state='unknown';
    IF FOUND AND delivery.state='sent' AND octet_length(req->>'poll_id') BETWEEN 1 AND 128 THEN
        INSERT INTO poll_totals(version_id,space_id,poll_id)
          SELECT v.id,v.space_id,req->>'poll_id' FROM channel_audience a JOIN channel_bindings c USING(space_id)
            WHERE a.space_id=v.space_id AND c.channel_id=target AND c.direct=v.live_channel
              AND c.bound_by<v.id AND a.enabled_at<=delivery.checked_at
          ON CONFLICT DO NOTHING;
    END IF;
    RETURN answer;
END $$;

INSERT INTO atlas_migrations(version) VALUES(100);
\endif
COMMIT;
