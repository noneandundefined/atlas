-- Facts are inserted whole. Context determines which questions are useful,
-- but can never inject extra words, dates, figures, quotes or links.
CREATE FUNCTION editorial_angles(n news_observations)
RETURNS TABLE(dilemma text,contrast text,checklist text,discussion text) LANGUAGE sql IMMUTABLE AS $$
    WITH topic AS (SELECT owner_lower(n.title||' '||n.fact) AS subject)
    SELECT opening,opinion,task,question FROM topic CROSS JOIN LATERAL (
        VALUES
        (0,'(фрс|fomc|federal reserve)',
          'Банк уже предложил новый процент по вкладу. При чём здесь решение ФРС?',
          'Сначала я бы уточнил валюту вклада. Для рублёвого предложения сравнение с долларовой ставкой оставляет за скобками движение курса.',
          'Возьмите предложения на один срок и в одной валюте. Что изменилось в условиях досрочного выхода?',
          'Какое сравнение провести следующим — ставки по вкладам или доходности коротких облигаций в долларах?'),
        (0,'(фрс|fomc|federal reserve)',
          'В день заседания ФРС я бы открыл два графика. Почему одного мало?',
          'Короткие бумаги помогают понять, чего ждут от ближайших заседаний. В длинных отражаются и ожидания на годы вперёд. Эти истории могут разойтись.',
          'Сравните доходности коротких и длинных казначейских бумаг США до заявления и после него. Как изменился разрыв?',
          'Что разобрать по итогам заседания — сам текст заявления или реакцию облигаций?'),
        (0,'(налог|ндфл|вычет)',
          'На счёт пришло меньше, чем вы насчитали. Как найти разницу?',
          'Я бы положил рядом две строки из отчёта. В одной — сумма до удержаний, в другой — сколько зачислили. У разницы может быть несколько причин.',
          'Найдите в выписке дату операции, комиссию и удержанный налог. Проверьте, относятся ли они к одной выплате.',
          'На каком шаге труднее разобраться — найти удержание или понять, за какой период оно начислено?'),
        (0,'(брокер.{0,30}(комисси|тариф)|(комисси|тариф).{0,30}брокер|комисси.{1,5} за (сделк|операци))',
          'Покупка и продажа прошли по одной цене. Почему на счёте могло стать меньше денег?',
          'Я бы открыл выписку за весь день. Плата за исполнение поручения и обслуживание счёта могут проходить в разных строках.',
          'Сверьте обе операции с тарифом. Есть ли минимальная плата и к чему она привязана?',
          'Что посчитать на примере — одну крупную заявку или серию мелких покупок?'),
        (1,'(^|[^а-яa-z])(ставк|центробанк|банк россии)',
          'У вас заканчивается вклад. Зафиксировать ставку сейчас или подождать?',
          'Для короткого вклада важны ближайшие условия продления. Для длинной облигации я бы ещё посмотрел, что рынок уже заложил в цену.',
          'Сопоставьте доходность коротких и длинных облигаций до решения и после. Где движение заметнее?',
          'Что вы сейчас выбрали бы для свободных денег — короткий вклад или длинную облигацию? Почему?'),
        (2,'(дивиденд|отсечк)',
          'Покупать перед отсечкой ради выплаты или дождаться её?',
          'Я бы разделил два вопроса. Из чего компания заплатит сейчас и сможет ли повторить выплату через год?',
          'Откройте отчёт о движении денег. Сколько остаётся после инвестиций и хватит ли этого на выплату?',
          'Что для вас важнее — размер ближайшей выплаты или её устойчивость?'),
        (3,'(облигац|купон|оферт)',
          'Купон выглядит щедро. А если деньги понадобятся раньше погашения?',
          'Я бы положил рядом календарь выплат и свой календарь расходов. Если придётся продавать бумагу раньше срока, хватит ли денег, когда покупатель предложит меньше, чем вы заплатили?',
          'Найдите дату ближайшей оферты и сравните её со сроком, на который готовы оставить деньги.',
          'Что вы проверяете раньше — дату оферты или долг эмитента?'),
        (4,'(нефт|баррел|brent|марки wti)',
          'Один и тот же баррель. Что изменится для добытчика и для перевозчика?',
          'У одной компании сырьё идёт в выручку, у другой — в расходы. Я бы начал с условий их контрактов.',
          'Посмотрите, какая часть цены зафиксирована по контракту. Когда её смогут пересмотреть?',
          'Чей отчёт вы открыли бы первым — производителя или крупного покупателя сырья?'),
        (4,'(бпиф|биржев.{1,5} фонд|паев.{1,5} фонд|etf|па[ий] фонда)',
          'В портфеле несколько фондов. Сколько раз вы купили одну и ту же компанию?',
          'Я бы разложил фонды по составу. Разные названия на обложке вполне совместимы с похожим набором бумаг внутри.',
          'Выпишите крупнейшие позиции каждого фонда на одну дату. Какие названия встречаются чаще всего?',
          'С чего начать сравнение фондов — с состава портфеля или с расходов?'),
        (5,'(выруч|прибыл|отчетност|отчет компан|марж|расход)',
          'Вы смотрите отчёт компании. С какой строки начнёте?',
          'Я бы проверил, успели ли покупатели заплатить. Представьте, что товар уже отгрузили, а оплату по договору получат только в следующем месяце. В отчёте выручка есть. На счёте денег пока нет.',
          'Сверьте операционный денежный поток с прибылью за тот же период. Отдельно проверьте разовые статьи.',
          'Куда заглянули бы дальше — в расчёты с покупателями или в расходы на закупки?'),
        (6,'(^|[^а-яa-z])(биткоин|эфириум|крипт|btc|eth|токен)',
          'Представьте, что график цены пока закрыт. Какие данные вы проверите первыми?',
          'Я бы разделил интерес к самому активу и спрос на сделки с плечом. Для этого нужны данные и со спота, и с рынка фьючерсов.',
          'Сопоставьте объём на споте и открытый интерес за один период. Подтверждают ли они одну версию?',
          'С чего начнёте разбор — с объёма на споте или с открытого интереса?'),
        (7,'(индекс.{0,18}(мосбирж|ртс|акци|рынк|миров|фондов)|фондов.{1,5} индекс|nasdaq|s&p)',
          'Представьте, что из индекса на день убрали крупнейшие компании. Осталась бы та же картина?',
          'У движения индекса могут быть разные причины. Одно дело, когда за ним стоит несколько тяжеловесов, другое — когда участвует большинство бумаг.',
          'Сравните индекс с его равновзвешенной версией за тот же период. Посмотрите, какие бумаги объясняют разницу.',
          'Что сейчас интереснее разобрать — лидеров индекса или компании, которые остались в стороне?'),
        (8,'(курс.{0,12}(рубл|доллар|юан)|валют|девальвац|usd[/]?rub)',
          'Покупатель платит в рублях, а поставщик выставляет счёт в валюте. На ком останется разница?',
          'Для экспортёра важна валюта выручки, для импортёра — затрат. В обоих случаях я бы ещё проверил валюту долга.',
          'Посмотрите в отчёте, в какой валюте компания получает деньги, закупает сырьё и погашает долг.',
          'Какой пример разобрать подробнее — экспортёра или импортёра?'),
        (8,'(риск|просадк|волатильн)',
          'Представьте, что завтра придётся оплатить ремонт. Какую часть портфеля вы сможете использовать?',
          'В такой ситуации важна и цена, и срок. Можно найти покупателя на бумагу сегодня, а деньги получить позже.',
          'Запишите срок платежа, дату расчётов по сделке и срок вывода денег. Где запас времени самый маленький?',
          'Какой риск разобрать подробнее — падение цены или задержку доступа к деньгам?'),
        (9,'.',
          'Как объяснить эту новость человеку, который не смотрит котировки?',
          'Я бы начал с простого вопроса. У кого после этого изменятся доходы или расходы? Если ответ пока неясен, стоит дождаться деталей.',
          'Выпишите участников события. Рядом с каждым укажите, какой документ поможет проверить последствия.',
          'Какую часть истории стоит проверить в первую очередь?'),
        (9,'.',
          'Представьте, что вы читаете эту новость через месяц. По чему поймёте, была ли она важной?',
          'Я бы разделил саму новость и её последствия. Чтобы судить о вторых, нужно заранее выбрать показатель для сравнения.',
          'Запишите, чего ждёте после этой новости. Какой следующий факт заставит вас пересмотреть ожидания?',
          'С чем вы бы сравнили эту новость — с прошлым результатом или с тем, чего ждали?')
    ) v(priority,pattern,opening,opinion,task,question)
    -- Stable for rechecks and review, with room for different angles on the
    -- same subject across events.
    WHERE subject ~ pattern ORDER BY priority,md5(n.event_key||opening) LIMIT 1
$$;

CREATE FUNCTION editorial_stories(n news_observations)
RETURNS TABLE(voice text,body text) LANGUAGE sql IMMUTABLE AS $$
    WITH frame AS (
        SELECT *,CASE WHEN n.title<>n.fact THEN '**'||n.title||'**'||E'\n\n' ELSE '' END heading,
               E'> '||n.fact excerpt FROM editorial_angles(n)
    )
    SELECT s.* FROM frame CROSS JOIN LATERAL (
        VALUES
        ('case',format(E'**%s**\n\n%s\n\n%s',dilemma,excerpt,contrast)),
        ('fork',format(E'%s%s\n\n🔎 **%s**\n\n%s\n\n*%s*',heading,n.fact,dilemma,contrast,checklist)),
        ('trap',format(E'**%s**\n\n%s\n\n%s\n\n%s',dilemma,contrast,excerpt,checklist)),
        ('note',format(E'%s*%s*\n\n%s\n\n> %s',heading,dilemma,n.fact,checklist)),
        ('check',format(E'✍️ **%s**\n\n%s',checklist,n.fact)),
        ('debate',format(E'%s%s\n\n%s\n\n**%s**',heading,excerpt,contrast,discussion)),
        ('brief',format(E'%s%s\n\n*%s*',heading,n.fact,discussion))
    ) s(voice,body)
    WHERE n.kind IN ('api','rss','search')
      AND translate(n.title||n.fact,'*_~#<>[]'||chr(96)||chr(92),'')=n.title||n.fact
$$;

CREATE FUNCTION story_voice(article text,n news_observations) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT s.voice FROM editorial_stories(n) s
    WHERE article=s.body OR article=E'**Важное на рынке**\n\n'||s.body LIMIT 1
$$;

ALTER FUNCTION supported_text(text,news_observations) RENAME TO supported_before_desk;
CREATE FUNCTION supported_text(article text,n news_observations) RETURNS boolean LANGUAGE plpgsql STABLE AS $$
DECLARE
    normalized text;
BEGIN
    IF n.kind='dialogue' AND n.fact=dialogue_fact(article) AND article ~ '(?m)^> [^[:space:]]' THEN
        -- A single line marker is presentation. Check the original hash first,
        -- then run the same link, privacy and numerical checks on the content.
        normalized := regexp_replace(article,'(?m)^> ([^[:space:]])','\1','g');
        n.fact := dialogue_fact(normalized);
        RETURN supported_before_desk(normalized,n);
    END IF;
    RETURN supported_before_desk(article,n) OR
        (n.kind IN ('api','rss','search') AND story_voice(article,n) IS NOT NULL);
END $$;

CREATE FUNCTION mark_story_format() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    chosen text;
BEGIN
    SELECT story_voice(NEW.body,n) INTO chosen FROM news_observations n
      WHERE n.id=NEW.observation_id AND n.space_id=NEW.space_id AND n.kind IN ('api','rss','search') AND NOT n.recheck;
    IF chosen IS NOT NULL THEN
        NEW.send_format := 'caption';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER mark_story_format BEFORE INSERT ON post_versions FOR EACH ROW
    WHEN (NEW.send_format IS NULL AND NEW.note IS NULL) EXECUTE FUNCTION mark_story_format();

ALTER FUNCTION project_post(post_versions) RENAME TO project_before_desk;
CREATE FUNCTION project_post(v post_versions) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    payload jsonb;
BEGIN
    IF v.origin='manual' AND v.send_format='caption' AND EXISTS (
        SELECT FROM news_observations n WHERE n.id=v.observation_id AND n.space_id=v.space_id
          AND NOT n.recheck AND n.kind IN ('api','rss','search') AND story_voice(v.body,n) IS NOT NULL
    ) THEN
        payload := project_before_articles(v);
        RETURN payload||'{"format":"caption"}';
    END IF;
    RETURN project_before_desk(v);
END $$;

CREATE FUNCTION remember_story_voice() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO editorial_trials(job_id,space_id,binding,voice)
        SELECT NEW.id,c.space_id,c.bound_by,f.voice
        FROM channel_bindings c JOIN news_observations n ON n.space_id=c.space_id AND n.id=NEW.observation_id
        JOIN editorial_voices() f ON f.voice=story_voice(NEW.body,n)
        WHERE (c.space_id,c.channel_id)=(NEW.space_id,NEW.channel_id) AND c.bound_by<NEW.id
          AND NOT EXISTS (SELECT FROM post_versions p WHERE p.root_id=NEW.root_id AND p.id<NEW.id AND p.body=NEW.body)
        ON CONFLICT DO NOTHING;
    RETURN NEW;
END $$;
CREATE TRIGGER remember_story_voice AFTER INSERT ON post_versions FOR EACH ROW
    WHEN (NEW.send_format='caption' AND NEW.note IS NULL) EXECUTE FUNCTION remember_story_voice();
