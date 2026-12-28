BEGIN;
SELECT pg_advisory_xact_lock(721565003);
SELECT EXISTS (SELECT FROM atlas_migrations WHERE version=90) AS installed \gset
\if :installed
\else

-- The only outbound input is a public symbol selected from the current
-- owner message. Attached data and model output cannot select a symbol.
CREATE FUNCTION investment_brief_topic(line text) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
    q text := owner_lower(btrim(line));
    explicit boolean := q ~ '^/brief([[:space:]]|$)';
    symbol text;
    plans jsonb;
BEGIN
    IF NOT explicit AND (q ~ '^[[:space:]]*/|https?://|(^|[^а-я])(купи|продай|пост|публикация|опубликуй|открой|закрой|заявку|ордер|запланируй)([^а-я]|$)'
       OR q !~ '(стоит ли.*(торгов|трейд|вход|покупат|продават)|хорошее ли.*время|можно ли.*(торгов|вход|трейд)|рыночный бриф|сделай бриф|разбери актив|новост[ьи].*(повлия|могут изменить))') THEN
        RETURN NULL;
    END IF;
    IF explicit AND q !~ '^/brief([[:space:]]+[a-z0-9._&^ -]{1,28})?$' THEN
        RETURN '{"kind":"help"}';
    END IF;

    symbol := index_price_topic('цена '||q);
    IF symbol IS NOT NULL THEN
        RETURN jsonb_build_object('kind','index','symbol',symbol,'query',symbol);
    END IF;

    SELECT jsonb_agg(jsonb_build_object('kind',m.kind,'symbol',m.ticker,'query',m.label||' '||m.ticker))
      INTO plans
      FROM (VALUES
        ('spot','BTCUSDT','Bitcoin','btc|биткоин[а-я]*'),
        ('spot','ETHUSDT','Ethereum','eth|эфир[а-я]*|ethereum'),
        ('spot','SOLUSDT','Solana','sol|solana|солан[а-я]*'),
        ('spot','UNIUSDT','Uniswap','uni|uniswap|юни'),
        ('spot','LINKUSDT','Chainlink','link|chainlink|чейнлинк[а-я]*'),
        ('spot','AVAXUSDT','Avalanche','avax|avalanche|авакс[а-я]*'),
        ('spot','XRPUSDT','XRP','xrp|ripple|риппл[а-я]*'),
        ('spot','DOGEUSDT','Dogecoin','doge|dogecoin|догикоин[а-я]*'),
        ('spot','BNBUSDT','BNB','bnb'),('spot','ADAUSDT','Cardano','ada|cardano|кардано'),
        ('spot','SUIUSDT','Sui','sui'),('spot','LTCUSDT','Litecoin','ltc|litecoin|лайткоин[а-я]*'),
        ('news','AAPL','Apple','apple|aapl'),('news','NVDA','NVIDIA','nvidia|nvda'),
        ('news','MSFT','Microsoft','microsoft|msft'),('news','TSLA','Tesla','tesla|tsla|тесл[а-я]*'),
        ('news','AMZN','Amazon','amazon|amzn'),('news','GOOGL','Alphabet','alphabet|googl'),
        ('news','SPY','SPDR S&P 500 ETF','spy'),('news','QQQ','Invesco QQQ','qqq')
      ) m(kind,ticker,label,alias)
      WHERE q ~ ('(^|[^а-яa-z0-9])('||m.alias||')'||
          CASE WHEN m.kind='spot' THEN '([[:space:]-]?(usdt|usdc))?' ELSE '' END||'([^а-яa-z0-9]|$)');
    IF jsonb_array_length(plans)=1 THEN
        RETURN plans->0||CASE WHEN plans#>>'{0,kind}'='spot' AND q ~ '(usdc|walt|фьючерс|перпету)'
            THEN '{"benchmark_only":true}'::jsonb ELSE '{}'::jsonb END;
    ELSIF jsonb_array_length(plans)>1 THEN
        RETURN '{"kind":"help"}';
    END IF;

    IF explicit THEN
        symbol := upper((regexp_match(q,'^/brief[[:space:]]+([a-z0-9]{2,12})$'))[1]);
    ELSE
        symbol := (regexp_match(line,'(?:^|[^[:alnum:]])([A-Z][A-Z0-9]{1,5})(?:$|[^[:alnum:]])'))[1];
    END IF;
    IF symbol ~ '^[A-Z0-9]{2,8}USDT$' THEN
        RETURN jsonb_build_object('kind','spot','symbol',symbol,'query',left(symbol,-4)||' crypto USDT');
    ELSIF symbol ~ '^[A-Z][A-Z0-9]{1,5}$' THEN
        RETURN jsonb_build_object('kind','news','symbol',symbol,'query',symbol||' stock');
    END IF;
    RETURN '{"kind":"help"}';
END $$;

ALTER FUNCTION assistant_context(bigint,bigint,bigint,integer) RENAME TO context_before_investment_brief;
CREATE FUNCTION assistant_context(b bigint,o bigint,jid bigint,attempt_no integer)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ctx jsonb := context_before_investment_brief(b,o,jid,attempt_no);
    plan jsonb;
BEGIN
    IF ctx IS NULL OR ctx='{}' OR ctx#>'{web,search}' IS DISTINCT FROM 'true'::jsonb THEN
        RETURN ctx;
    END IF;
    SELECT investment_brief_topic(u.event->>'text') INTO plan
      FROM jobs j JOIN updates u USING(bot_id,update_id)
      WHERE (j.id,j.bot_id,u.owner_id,j.attempt)=(jid,b,o,attempt_no)
        AND u.event->>'kind'='assistant' AND NOT u.event ? 'reply_to';
    IF plan IS NULL THEN
        RETURN ctx;
    END IF;
    RETURN ctx||jsonb_build_object('investment_brief',plan);
END $$;

INSERT INTO atlas_migrations(version) VALUES(90);
\endif
COMMIT;
