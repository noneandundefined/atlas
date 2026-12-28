#include "integrations/walt/session.h"
#include "server/market.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The HTTP process can request a login, but only the executor owns grants,
// the Walt callback and the one-use confirmation token.
static chttpx_app_t callback;
static struct walt_client client;
static json_int_t generation;
static bool waiting;
static bool listening;

struct tick
{
    PGconn* db;
    const char* epoch;
    time_t deadline;
};

static bool active(void* context)
{
    struct tick* tick = context;
    return tick && time(NULL) < tick->deadline;
}

static bool persist(void* context, bool discard)
{
    if (client.fixture)
    {
        return true;
    }

    struct tick* tick = context;
    json_t* record = discard ? NULL : walt_seal_grant(&client, 1, generation);
    if (!discard && !record)
    {
        return false;
    }

    const char* args[] = {tick->epoch, json_string_value(record)};
    json_t* saved = api_query(tick->db,
                              "UPDATE market_access SET sealed=$2 WHERE epoch=$1 "
                              "RETURNING 'true'::jsonb",
                              2, args);
    json_decref(record);
    return json_is_true(saved);
}

bool market_start(void)
{
    client = (struct walt_client){
        .fixture = api_demo(),
        .interactive = !api_demo(),
        .alive = active,
        .grant_changed = persist,
    };
    if (client.fixture)
    {
        return true;
    }

    if (cHTTPX_AppInit(&callback) != cHTTPX_OK)
    {
        return false;
    }

    listening = walt_listen(&callback);
    if (!listening)
    {
        cHTTPX_AppShutdown(&callback);
    }
    return listening;
}

void market_stop(void)
{
    client.grant_changed = NULL;
    walt_clear(&client, false);
    if (listening)
    {
        cHTTPX_AppShutdown(&callback);
        listening = false;
    }
}

static void fail_login(struct tick* tick)
{
    api_exec(
        tick->db,
        "UPDATE market_access SET state='failed',error='access_denied',"
        "checked_at=now(),sealed=NULL,login_url=NULL,account=NULL WHERE epoch=$1",
        1, &tick->epoch);
    if (waiting)
    {
        walt_login_finish(
            "Не удалось подтвердить доступ. Начните новое подключение в Atlas.");
    }
    waiting = false;
    walt_clear(&client, false);
}

static bool authorize(struct tick* tick, json_t* record)
{
    const char* state = api_string(record, "state");
    bool trade = json_is_true(json_object_get(record, "trade"));
    if ((trade && !client.allow_trading) ||
        client.fixture != json_is_true(json_object_get(record, "demo")))
    {
        fail_login(tick);
        return false;
    }

    bool verified = false;
    if (waiting)
    {
        if (!walt_login_ready())
        {
            return false;
        }
        verified = walt_authorize(&client) && walt_verify_access(&client);
    }
    else if (!strcmp(state, "connected") && !client.fixture)
    {
        verified = walt_open_grant(&client, record) && walt_resume_access(&client);
    }
    else if (!strcmp(state, "connecting") || client.fixture)
    {
        json_t* result = walt_connect(&client, trade);
        const char* url = api_string(result, "link");
        if (url && !client.fixture)
        {
            const char* args[] = {tick->epoch, url};
            waiting = api_exec(
                tick->db,
                "UPDATE market_access SET "
                "state='consent',login_url=$2,checked_at=now() WHERE epoch=$1",
                2, args);
            json_decref(result);
            if (!waiting)
            {
                fail_login(tick);
            }
            return false;
        }
        verified = !result && walt_verify_access(&client);
        json_decref(result);
    }

    if (!verified || !persist(tick, false) ||
        !api_exec(
            tick->db,
            "UPDATE market_access SET state='connected',login_url=NULL,"
            "error=NULL,checked_at=now(),refresh_after=now() WHERE epoch=$1",
            1, &tick->epoch))
    {
        fail_login(tick);
        return false;
    }

    if (waiting)
    {
        walt_login_finish(
            "Доступ к отдельному счёту Walt проверен. Можно вернуться в Atlas.");
    }
    waiting = false;
    return true;
}

static void refresh(struct tick* tick)
{
    const char* error = "overview_unavailable";
    json_t* rows = walt_universe(&client, &error);
    char* encoded = rows ? json_dumps(rows, JSON_COMPACT) : NULL;
    const char* args[] = {tick->epoch, encoded};
    bool ok =
        encoded &&
        api_exec(tick->db,
                 "WITH data AS (SELECT coalesce(q->>'contract_name',q->>'name') "
                 "AS symbol,q "
                 "FROM jsonb_array_elements($2::jsonb) q WHERE q->>'active' IS "
                 "DISTINCT FROM 'false' "
                 "AND market_decimal(coalesce(q->>'rate',q->>'price'))>0), "
                 "access AS (UPDATE market_access SET "
                 "checked_at=now(),refreshed_at=now(),"
                 "refresh_after=now()+interval '60 seconds',error=NULL "
                 "WHERE epoch=$1 AND state='connected' AND EXISTS (SELECT FROM data) RETURNING epoch) "
                 "INSERT INTO market_contracts(symbol,epoch,quote) SELECT "
                 "symbol,epoch,q FROM data,access "
                 "WHERE symbol ~ '^[A-Z0-9]{1,15}-USDC$' ON CONFLICT(symbol) DO "
                 "UPDATE SET "
                 "quote=excluded.quote,observed_at=excluded.observed_at,epoch="
                 "excluded.epoch,"
                 "analysis=CASE WHEN market_contracts.epoch=excluded.epoch THEN "
                 "market_contracts.analysis END,"
                 "orders=CASE WHEN market_contracts.epoch=excluded.epoch THEN "
                 "market_contracts.orders END,"
                 "scanned_at=CASE WHEN market_contracts.epoch=excluded.epoch "
                 "THEN market_contracts.scanned_at END,"
                 "scan_after=CASE WHEN market_contracts.epoch=excluded.epoch "
                 "THEN market_contracts.scan_after ELSE now() END",
                 2, args);
    if (!ok)
    {
        const char* failure[] = {tick->epoch, rows ? "overview_storage" : error};
        api_exec(tick->db,
                 "UPDATE market_access SET "
                 "checked_at=now(),error=$2,"
                 "refresh_after=now()+interval '30 seconds' WHERE epoch=$1",
                 2, failure);
    }
    free(encoded);
    json_decref(rows);
}

static void store_account(struct tick* tick, const char* symbol)
{
    json_t* account = walt_read(&client, symbol, true);
    if (!account)
    {
        return;
    }

    json_t* positions = json_object_get(account, "positions");
    json_t* closed = walt_closed_positions(&client);
    json_t* balances = json_object_get(account, "accounts");
    json_t* filtered = json_array();
    size_t i;
    json_t* entry;
    bool ok = filtered && json_is_array(positions) && json_is_array(balances);
    json_array_foreach(balances, i, entry)
    {
        const char* type = api_string(entry, "type");
        if (!type || !strcmp(type, "agent"))
        {
            ok = ok && !json_array_append(filtered, entry);
        }
    }

    json_array_foreach(closed, i, entry)
    {
        const char* state = api_string(entry, "status");
        if (!state || strcmp(state, "closed") || !json_object_get(entry, "id"))
        {
            continue;
        }

        size_t j;
        json_t* other;
        json_array_foreach(positions, j, other)
        {
            if (json_equal(json_object_get(entry, "id"),
                           json_object_get(other, "id")))
            {
                break;
            }
        }

        if (j < json_array_size(positions))
        {
            ok = ok && !json_array_set(positions, j, entry);
        }
        else
        {
            ok = ok && !json_array_append(positions, entry);
        }
    }

    json_t* summary = ok ? json_pack("{s:O,s:O,s:O,s:b}", "accounts", filtered,
                                     "positions", positions, "day_results",
                                     json_object_get(account, "results"),
                                     "history_available", closed != NULL)
                         : NULL;
    char* data = summary ? json_dumps(summary, JSON_COMPACT) : NULL;
    char* orders = json_dumps(json_object_get(account, "orders"), JSON_COMPACT);
    const char* args[] = {tick->epoch, symbol, data, orders};
    if (data && orders &&
        api_exec(tick->db,
                 "WITH saved AS (UPDATE market_access SET "
                 "account=$3::jsonb||jsonb_build_object("
                 "'observed_at',now()) WHERE state='connected' AND epoch=$1 "
                 "RETURNING epoch) "
                 "UPDATE market_contracts c SET orders=$4::jsonb FROM saved "
                 "WHERE symbol=$2 AND c.epoch=saved.epoch",
                 4, args))
    {
        market_reconcile(tick->db, tick->epoch, symbol);
    }

    free(data);
    free(orders);
    json_decref(summary);
    json_decref(filtered);
    json_decref(closed);
    json_decref(account);
}

static const char* explanation(json_t* decision, const char* side)
{
    const char* pattern = api_string(json_object_get(decision, "setup"), "pattern");
    if (side && pattern)
    {
        bool up = !strcmp(side, "long");
        if (!strcmp(pattern, "retest"))
        {
            return up ? "Лонг. После пробоя цена удержалась над сопротивлением."
                      : "Шорт. После пробоя цена осталась под поддержкой.";
        }
        if (!strcmp(pattern, "engulfing_breakout"))
        {
            return up ? "Лонг. Бычье поглощение и закрытие выше максимума за 20 часов."
                      : "Шорт. Медвежье поглощение и закрытие ниже минимума за 20 часов.";
        }
        return up ? "Лонг. Часовая свеча закрылась выше максимума за 20 часов."
                  : "Шорт. Часовая свеча закрылась ниже минимума за 20 часов.";
    }

    static const struct
    {
        const char* code;
        const char* text;
    } messages[] = {
        {"structure", "Максимумы и минимумы не подтверждают направление."},
        {"candle", "Тело или тень часовой свечи не подтверждают движение."},
        {"volatility", "Диапазон свечи не прошёл проверку по ATR."},
        {"volume", "Объём ниже обычного для последних 20 свечей."},
        {"repeated_breakout", "Недавний пробой уже учтён."},
        {"no_pattern", "Нет нового пробоя или подтверждённого повторного теста."},
        {"weak_trend", "Нет согласованного направления по EMA и RSI."},
        {"costs", "Расчётные уровни не прошли проверку с учётом издержек."},
        {"price_moved", "Цена вернулась за уровень или ушла от закрытия слишком далеко."},
        {"stale", "Последняя закрытая свеча ещё недоступна."},
        {"gap", "В истории свечей есть пропуски."},
        {"unavailable", "Нет подтверждённой текущей котировки."},
    };

    const char* reason = api_string(decision, "reason");
    for (size_t i = 0; reason && i < sizeof(messages) / sizeof(*messages); i++)
    {
        if (!strcmp(reason, messages[i].code))
        {
            return messages[i].text;
        }
    }

    return "Недостаточно данных для сигнала.";
}

static bool explain(json_t* analysis)
{
    json_t* decision = json_object_get(analysis, "decision");
    const char* status = api_string(decision, "status");
    const char* side = api_string(json_object_get(decision, "levels"), "side");
    if (!status || !api_string(analysis, "symbol"))
    {
        return false;
    }

    const char* reason = explanation(decision, side);

    return !json_object_set_new(analysis, "demo", json_boolean(client.fixture)) &&
           !json_object_set_new(analysis, "source",
                                json_string("https://walt.io/docs/mcp")) &&
           !json_object_set_new(
               analysis, "summary",
               json_sprintf("%s%s - %s", client.fixture ? "Демо - " : "",
                            api_string(analysis, "symbol"), reason)) &&
           !json_object_set_new(
               analysis, "risk",
               json_string("Прогноз по закрытым свечам. Возможны "
                           "проскальзывание, комиссии и потеря маржи.")) &&
           !json_object_set_new(analysis, "invalidation",
                                json_string("Достижение стоп-уровня, смена "
                                            "направления или истечение срока."));
}

static void scan(struct tick* tick, const char* symbol)
{
    json_t* plan = json_pack("{s:s,s:s}", "symbol", symbol, "interval", "1h");
    json_t* result = plan ? walt_signal(&client, plan) : NULL;
    json_decref(plan);

    char* encoded =
        result && explain(result) ? json_dumps(result, JSON_COMPACT) : NULL;
    const char* args[] = {symbol, tick->epoch, encoded};
    bool saved =
        api_exec(tick->db,
                 "WITH scanned AS (UPDATE market_contracts c SET "
                 "analysis=$3::jsonb,requested_at=NULL,"
                 "scanned_at=now(),scan_after=now()+interval '60 seconds',"
                 "error=CASE WHEN $3 IS NULL THEN 'candles_unavailable' END FROM "
                 "market_access a "
                 "WHERE c.symbol=$1 AND a.epoch=$2 AND a.epoch=c.epoch AND "
                 "a.state='connected' "
                 "RETURNING c.symbol,c.analysis AS data), valid AS ("
                 "SELECT *, "
                 "to_timestamp((data#>>'{snapshot,closed_ms}')::bigint/"
                 "1000+3601) AS expiry "
                 "FROM scanned WHERE data#>>'{decision,status}'='candidate') "
                 "INSERT INTO market_signals(symbol,data,expires_at) "
                 "SELECT symbol,data,expiry FROM valid WHERE expiry>now() ON "
                 "CONFLICT DO NOTHING",
                 3, args);
    if (saved && encoded)
    {
        char key[96];
        int n = snprintf(key, sizeof(key), "candles_%s_%s", tick->epoch, symbol);
        if (n > 0 && (size_t)n < sizeof(key))
        {
            api_cache_set(key, json_object_get(result, "snapshot"), 60);
        }
    }

    free(encoded);
    json_decref(result);
    if (!client.revoked && !client.restricted)
    {
        store_account(tick, symbol);
    }
}

static void notifications(PGconn* db)
{
    // The intent survives a crash between submitting the order and receiving
    // its acknowledgement. Retry the warning independently of that order.
    json_t* alert = api_query(
        db,
        "SELECT "
        "jsonb_build_object('target','trade_'||t.id,'unknown',t.state='unknown') "
        "FROM market_trades t WHERE (t.state='unknown' OR t.protection IS FALSE) "
        "AND "
        "NOT EXISTS(SELECT FROM notifications n WHERE n.kind='trade' AND "
        "n.target='trade_'||t.id) "
        "ORDER BY t.id LIMIT 1",
        0, NULL);
    const char* link = api_string(alert, "target");
    if (link)
    {
        const char* message =
            json_is_true(json_object_get(alert, "unknown"))
                ? "Результат отправки неизвестен. Проверьте заявку в Walt."
                : "Защита позиции не подтверждена. Проверьте TP и SL в Walt.";
        api_notify(db, "trade", message, link);
    }
    json_decref(alert);

    // The executor owns the per-role advisory lock. Process each intent once,
    // including suppressed signals, so an exhausted quota never builds a backlog.
    api_exec(db,
             "WITH picked AS (SELECT id,symbol,data,(" MARKET_SIGNAL_ACTIVE ") AS active FROM market_signals s "
             "WHERE NOT notified AND expires_at>now() "
             "ORDER BY (data->>'strong'='true') DESC NULLS LAST,id LIMIT 1 FOR UPDATE), "
             "added AS (INSERT INTO notifications(kind,summary,target) "
             "SELECT 'signal',left(p.data->>'summary',512),'signal_'||p.id FROM picked p "
             "WHERE p.active "
             "AND (SELECT count(*) FROM notifications WHERE kind='signal' "
             "AND created_at>now()-interval '1 hour')<3 "
             "AND NOT EXISTS (SELECT FROM market_signals s JOIN notifications n "
             "ON n.kind='signal' AND n.target='signal_'||s.id "
             "WHERE s.symbol=p.symbol AND n.created_at>now()-interval '6 hours' "
             "AND s.data#>>'{decision,levels,side}'=p.data#>>'{decision,levels,side}') "
             "ON CONFLICT DO NOTHING RETURNING kind), "
             "logged AS (INSERT INTO activity(actor,action,status) SELECT 'atlas',kind,200 FROM added) "
             "UPDATE market_signals s SET notified=true FROM picked p WHERE s.id=p.id",
             0, NULL);
}

static void process(struct tick* tick, json_t* record)
{
    json_int_t epoch = json_integer_value(json_object_get(record, "login"));
    const char* state = api_string(record, "state");
    if (!epoch || !tick->epoch || !state)
    {
        return;
    }

    client.allow_trading = json_is_true(json_object_get(record, "trade")) &&
                           market_trading_enabled(tick->db);
    if (epoch != generation)
    {
        waiting = false;
        client.grant_changed = NULL;
        walt_clear(&client, false);
        client.grant_changed = persist;
        generation = epoch;
    }

    if (!strcmp(state, "disconnected") || !strcmp(state, "failed"))
    {
        return;
    }

    bool login = !client.authorized;
    if (login && !authorize(tick, record))
    {
        return;
    }

    market_trade_step(tick->db, &client, tick->epoch);
    if (login || json_is_true(json_object_get(record, "refresh")))
    {
        refresh(tick);
    }

    json_t* contract = api_query(
        tick->db,
        "SELECT to_jsonb(c.symbol) FROM market_contracts c JOIN market_access a "
        "USING(epoch) "
        "WHERE epoch=$1 AND a.state='connected' AND c.observed_at=a.refreshed_at "
        "AND a.refreshed_at>now()-interval '90 seconds' "
        "AND (c.requested_at IS NOT NULL OR c.scan_after<=now()) "
        "ORDER BY requested_at NULLS LAST,scan_after,c.symbol LIMIT 1",
        1, &tick->epoch);
    if (json_is_string(contract) && !client.revoked && !client.restricted)
    {
        scan(tick, json_string_value(contract));
    }
    json_decref(contract);

    if (client.revoked || client.restricted)
    {
        fail_login(tick);
        return;
    }

    notifications(tick->db);
}

void market_tick(PGconn* db)
{
    json_t* record = api_query(db,
                               "SELECT "
                               "jsonb_build_object('epoch',epoch::text,'login',"
                               "epoch,'space',1,'sealed',sealed,"
                               "'state',state,'trade',trade,'demo',demo,'refresh'"
                               ",refresh_after<=now()) FROM market_access",
                               0, NULL);
    struct tick tick = {.db = db,
                        .epoch = api_string(record, "epoch"),
                        .deadline = time(NULL) + 35};
    client.context = &tick;
    process(&tick, record);
    client.context = NULL;
    json_decref(record);
}
