#include "server/market.h"
#include "modules/market/candles.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool valid_request(const char* key)
{
    return key && strlen(key) >= 8 && strlen(key) <= 80 &&
           strspn(key, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz01234"
                       "56789-_") == strlen(key);
}

static const char* symbol_of(struct api_request* r)
{
    const char* symbol = api_string(r->body, "symbol");
    size_t n =
        symbol ? strspn(symbol, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") : 0;
    return n && n <= 15 && !strcmp(symbol + n, "-USDC") ? symbol : NULL;
}

static bool decimal(json_t* body, const char* key, bool positive)
{
    int64_t value;
    return market_units(json_object_get(body, key), &value) &&
           (!positive || value > 0);
}

static json_t* found(struct api_request* r, json_t* result)
{
    if (json_is_null(result))
    {
        return api_error(r, 404, "not_found");
    }

    return result;
}

static json_t* access_status(struct api_request* r)
{
    return api_query(
        r->db,
        "SELECT jsonb_build_object('state',state,'trade',trade,'demo',demo,"
        "'login_url',CASE WHEN state='consent' THEN login_url END,"
        "'checked_at',checked_at,'refreshed_at',refreshed_at,'error',error) FROM "
        "market_access",
        0, NULL);
}

static json_t* connect_walt(struct api_request* r)
{
    json_t* trade = json_object_get(r->body, "trade");
    if (json_object_size(r->body) != 1 || !json_is_boolean(trade))
    {
        return api_error(r, 400, "invalid_scope");
    }

    if (json_is_true(trade) && !market_trading_enabled(r->db))
    {
        return api_error(r, 403, "trading_disabled");
    }

    const char* args[] = {json_is_true(trade) ? "true" : "false",
                          api_demo() ? "true" : "false"};
    json_t* result = api_query(
        r->db,
        "UPDATE market_access SET epoch=epoch+1, state='connecting',error=NULL,"
        "trade=$1::bool,demo=$2::bool,login_url=NULL,account=NULL,checked_at="
        "NULL,"
        "refresh_after=now(),refreshed_at=NULL,sealed=NULL "
        "WHERE (state IN ('disconnected','failed') OR "
        "(state='connected' AND NOT trade AND $1::bool)) "
        "AND (NOT $1::bool OR EXISTS (SELECT FROM owner_preferences "
        "WHERE singleton AND trading FOR SHARE)) RETURNING "
        "jsonb_build_object('state',state)",
        2, args);
    return json_is_null(result) ? api_error(r, 409, "already_connected") : result;
}

static json_t* disconnect_walt(struct api_request* r)
{
    return api_query(r->db,
                     "WITH revoked AS (UPDATE market_access SET "
                     "state='disconnected',epoch=epoch+1,"
                     "trade=false,login_url=NULL,sealed=NULL,error=NULL,account="
                     "NULL,checked_at=NULL,"
                     "refreshed_at=NULL RETURNING state), cancelled AS ("
                     "UPDATE market_trades SET state='cancelled' WHERE state IN "
                     "('preparing','waiting_walt','review','confirmed')) "
                     "SELECT jsonb_build_object('state',state) FROM revoked",
                     0, NULL);
}

static json_t* check_walt(struct api_request* r)
{
    json_t* result = api_query(
        r->db,
        "UPDATE market_access SET refresh_after=now() WHERE state='connected' "
        "RETURNING jsonb_build_object('state','queued','last_check',checked_at)",
        0, NULL);
    return json_is_null(result) ? api_error(r, 409, "walt_disconnected") : result;
}

static json_t* contracts(struct api_request* r)
{
    const char* args[] = {strstr(r->path, "/favorites") ? "true" : "false"};
    json_t* version = api_query(
        r->db,
        "SELECT to_jsonb('market_'||catalog_version::text||'_'||$1::text) "
        "FROM market_access WHERE state='connected'",
        1, args);
    const char* key = json_string_value(version);
    json_t* cached = key ? api_cache_get(key) : NULL;
    if (json_is_object(cached))
    {
        json_decref(version);
        return cached;
    }

    json_decref(cached);
    json_t* result = api_query(
        r->db,
        "SELECT jsonb_build_object('state',a.state,'items',coalesce(("
        "SELECT jsonb_agg(jsonb_build_object('symbol',c.symbol,'quote',c.quote,"
        "'observed_at',c.observed_at,'scanned_at',c.scanned_at,'error',c.error,"
        "'favorite',f.symbol IS NOT NULL) ORDER BY c.symbol) "
        "FROM market_contracts c LEFT JOIN market_favorites f USING(symbol) "
        "WHERE c.epoch=a.epoch AND c.observed_at=a.refreshed_at AND "
        "a.state='connected' "
        "AND (NOT $1::bool OR f.symbol IS NOT NULL)),'[]'), "
        "'demo',a.demo,'updated_at',a.refreshed_at) FROM market_access a",
        1, args);
    if (key && result)
    {
        api_cache_set(key, result, 60);
    }

    json_decref(version);
    return result;
}

static json_t* favorite(struct api_request* r)
{
    const char* symbol = symbol_of(r);
    json_t* enabled = json_object_get(r->body, "enabled");
    if (!symbol || !json_is_boolean(enabled))
    {
        return api_error(r, 400, "invalid_favorite");
    }

    const char* add = "INSERT INTO market_favorites(symbol) SELECT symbol FROM "
                      "market_contracts c "
                      "JOIN market_access a USING(epoch) WHERE symbol=$1 AND "
                      "a.state='connected' "
                      "AND c.observed_at=a.refreshed_at ON CONFLICT DO NOTHING";
    const char* remove = "DELETE FROM market_favorites WHERE symbol=$1";
    if (!api_exec(r->db, json_is_true(enabled) ? add : remove, 1, &symbol))
    {
        return NULL;
    }

    json_t* result = api_query(
        r->db,
        "SELECT to_jsonb(EXISTS(SELECT FROM market_favorites WHERE symbol=$1))",
        1, &symbol);
    if (!result)
    {
        return NULL;
    }

    return json_equal(result, enabled)
               ? json_pack("{s:s,s:O}", "symbol", symbol, "enabled", enabled)
               : api_error(r, 409, "unknown_contract");
}

static json_t* related_news(struct api_request* r)
{
    const char* symbol = symbol_of(r);
    if (!symbol)
    {
        return api_error(r, 400, "invalid_symbol");
    }

    return api_query(
        r->db,
        "SELECT "
        "jsonb_build_object('items',coalesce(jsonb_agg(to_jsonb(n)),'[]')) FROM "
        "(SELECT "
        "id::text,title,summary,url,image_url,published_at,checked_at,demo FROM "
        "news "
        "WHERE important AND NOT withdrawn AND title||' '||summary ~* "
        "('\\m'||split_part($1,'-',1)||'\\M') "
        "ORDER BY published_at DESC LIMIT 20) n",
        1, &symbol);
}

static json_t* asset(struct api_request* r)
{
    const char* symbol = symbol_of(r);
    if (!symbol)
    {
        return api_error(r, 400, "invalid_symbol");
    }

    json_t* item = api_query(
        r->db,
        "SELECT jsonb_build_object('symbol',symbol,'quote',quote,'demo',demo,"
        "'observed_at',observed_at,'scanned_at',scanned_at,'error',c.error,"
        "'stale',observed_at<now()-interval '90 seconds',"
        "'favorite',EXISTS(SELECT FROM market_favorites WHERE symbol=$1),"
        "'epoch',epoch::text,'analysis',CASE WHEN analysis#>>'{decision,version}'='2' "
        "THEN analysis-'snapshot' END,"
        "'saved_ms',analysis#>'{snapshot,observed_ms}') FROM market_contracts c "
        "JOIN market_access a USING(epoch) WHERE state='connected' AND symbol=$1 "
        "AND observed_at=refreshed_at",
        1, &symbol);
    if (!json_is_object(item))
    {
        return found(r, item);
    }

    char key[96];
    int length = snprintf(key, sizeof(key), "candles_%s_%s",
                          api_string(item, "epoch"), symbol);
    if (length < 0 || (size_t)length >= sizeof(key))
    {
        json_decref(item);
        return NULL;
    }

    json_t* cached = api_cache_get(key);
    json_t* analysis = json_object_get(item, "analysis");
    bool hit = json_is_object(cached) &&
               json_equal(json_object_get(cached, "observed_ms"),
                          json_object_get(item, "saved_ms"));
    if (!hit && json_is_object(analysis))
    {
        json_decref(cached);
        const char* args[] = {symbol, api_string(item, "epoch"),
                              api_string(item, "scanned_at")};
        cached = api_query(
            r->db,
            "SELECT analysis->'snapshot' FROM market_contracts WHERE symbol=$1 "
            "AND epoch=$2 AND scanned_at=$3",
            3, args);
        if (!json_is_object(cached))
        {
            json_decref(item);
            return api_error(r, 409, "snapshot_changed");
        }
        api_cache_set(key, cached, 60);
    }

    json_object_del(item, "saved_ms");
    json_object_del(item, "epoch");
    json_t* news = related_news(r);
    bool ok = (!json_is_object(analysis) ||
               !json_object_set(analysis, "snapshot", cached)) &&
              !json_object_set_new(item, "cache_hit", json_boolean(hit)) &&
              !json_object_set(item, "news", json_object_get(news, "items"));
    json_decref(cached);
    json_decref(news);
    if (!ok)
    {
        json_decref(item);
        return NULL;
    }

    return item;
}

static json_t* signal_for(struct api_request* r)
{
    const char* symbol = symbol_of(r);
    if (!symbol)
    {
        return api_error(r, 400, "invalid_symbol");
    }

    return found(
        r, api_query(
               r->db,
               "UPDATE market_contracts c SET requested_at=CASE WHEN scanned_at "
               "IS NULL OR "
               "scanned_at<now()-interval '60 seconds' OR "
               "scanned_at<date_trunc('hour',now()) OR c.error IS NOT NULL OR "
               "c.analysis#>>'{decision,version}' IS DISTINCT FROM '2' "
               "THEN coalesce(requested_at,now()) END FROM market_access a "
               "WHERE a.state='connected' AND a.epoch=c.epoch AND "
               "c.observed_at=a.refreshed_at "
               "AND c.symbol=$1 RETURNING CASE WHEN c.requested_at IS NOT NULL "
               "THEN jsonb_build_object('status','queued') ELSE c.analysis END",
               1, &symbol));
}

static json_t* analyze(struct api_request* r)
{
    json_t* result = signal_for(r);
    json_t* decision = json_object_get(result, "decision");
    if (!json_is_object(decision))
    {
        return result;
    }

    char key[96];
    json_int_t stamp = json_integer_value(
        json_object_get(json_object_get(result, "snapshot"), "closed_ms"));
    int n = snprintf(key, sizeof(key), "analysis_v2_%s_%s_%lld", symbol_of(r), api_string(decision, "reason"),
                     (long long)stamp);
    if (n < 0 || (size_t)n >= sizeof(key))
    {
        json_decref(result);
        return NULL;
    }

    json_t* cached = api_cache_get(key);
    if (json_is_string(cached))
    {
        if (json_object_set_new(result, "commentary", cached))
        {
            json_decref(result);
            return NULL;
        }
        return result;
    }

    json_decref(cached);
    if (!api_cache_lock(key, 30))
    {
        json_decref(result);
        return api_error(r, 429, "analysis_busy");
    }

    char* indicators = json_dumps(decision, JSON_COMPACT);
    json_t* prompt =
        indicators
            ? json_sprintf(
                  "Кратко объясни решение и риски по %s на основе данных Walt. "
                  "При no_signal или insufficient_data не предлагай вход. "
                  "Уровни в тиках. В setup доли в bps, 10000 означает 100%%. "
                  "Учитывай структуру, пробой, тело и тени свечи. "
                  "Не придумывай объём при volume_bps=null и не обещай доходность. %s",
                  symbol_of(r), indicators)
            : NULL;
    free(indicators);
    char* answer =
        prompt ? api_generate(r->db, "analysis", json_string_value(prompt))
               : NULL;
    json_decref(prompt);
    if (!answer)
    {
        json_decref(result);
        return api_error(r, 503, "analysis_unavailable");
    }

    json_t* commentary = json_string(answer);
    free(answer);
    if (!commentary || json_object_set_new(result, "commentary", commentary))
    {
        json_decref(result);
        return NULL;
    }

    api_cache_set(key, commentary, 300);
    return result;
}

static json_t* signals(struct api_request* r)
{
    const char* id = api_string(r->body, "id");
    return api_query(
        r->db,
        "SELECT "
        "jsonb_build_object('items',coalesce(jsonb_agg(to_jsonb(items)),'[]')) FROM "
        "(SELECT id::text,symbol,data,created_at,expires_at,NOT coalesce((" MARKET_SIGNAL_ACTIVE "),false) AS expired "
        "FROM market_signals s WHERE ($1::text IS NULL OR id::text=$1) ORDER BY "
        "created_at DESC,s.id DESC LIMIT 50) items",
        1, &id);
}

static json_t* account(struct api_request* r)
{
    return found(
        r,
        api_query(
            r->db,
            "SELECT "
            "account||jsonb_build_object('demo',demo,'trade',trade,'orders_by_"
            "contract',"
            "(SELECT "
            "coalesce(jsonb_agg(jsonb_build_object('symbol',symbol,'orders',"
            "orders,"
            "'checked_at',scanned_at) ORDER BY symbol),'[]') FROM "
            "market_contracts c "
            "WHERE c.epoch=a.epoch AND orders IS NOT NULL)) FROM market_access a "
            "WHERE state='connected' AND account IS NOT NULL",
            0, NULL));
}

static json_t* performance(struct api_request* r)
{
    return api_query(
        r->db,
        "WITH p AS (SELECT * FROM market_performance), daily AS ("
        "SELECT day,count(*) AS trades,count(*) FILTER (WHERE net::numeric>0) AS "
        "wins,"
        "sum(net::numeric)::text AS known_net FROM p WHERE day IS NOT NULL AND "
        "status='closed' GROUP BY day),"
        "risks AS (SELECT symbol,side,count(*) AS losses FROM p WHERE "
        "net::numeric<0 "
        "GROUP BY symbol,side HAVING count(*)>=2) "
        "SELECT jsonb_build_object('currency','USDC','demo',(SELECT demo FROM "
        "market_access),"
        "'open',count(*) FILTER (WHERE status='open'),'closed',count(*) FILTER "
        "(WHERE status='closed'),"
        "'positive',count(*) FILTER (WHERE net::numeric>0),'negative',count(*) "
        "FILTER (WHERE net::numeric<0),"
        "'unknown',count(*) FILTER (WHERE status='closed' AND net IS NULL),"
        "'known_net',sum(net::numeric)::text,'positions',coalesce(jsonb_agg(to_"
        "jsonb(p)),'[]'),"
        "'daily',coalesce((SELECT jsonb_agg(to_jsonb(daily) ORDER BY day) FROM "
        "daily),'[]'),"
        "'repeated_losses',coalesce((SELECT jsonb_agg(to_jsonb(risks)) FROM "
        "risks),'[]')) FROM p",
        0, NULL);
}

static json_t* trade_status(struct api_request* r)
{
    const char* args[] = {api_string(r->body, "request_id"),
                          api_string(r->body, "id")};
    return api_query(
        r->db,
        "SELECT "
        "jsonb_build_object('items',coalesce(jsonb_agg(to_jsonb(t)),'[]')) FROM "
        "(SELECT * FROM market_public_trades WHERE ($1::text IS NULL OR "
        "request_id=$1) "
        "AND ($2::text IS NULL OR id=$2) "
        "ORDER BY created_at DESC LIMIT 100) t",
        2, args);
}

static json_t* preview(struct api_request* r)
{
    const char* key = api_string(r->body, "request_id");
    const char* symbol = symbol_of(r);
    const char* side = api_string(r->body, "side");
    if (!valid_request(key) || !symbol || !side ||
        (strcmp(side, "long") && strcmp(side, "short")) || json_object_size(r->body) != 3)
    {
        return api_error(r, 400, "invalid_order");
    }

    char* proposal = json_dumps(r->body, JSON_COMPACT);
    if (!proposal)
    {
        return NULL;
    }

    const char* args[] = {key, proposal, symbol, api_demo() ? "true" : "false"};
    bool ok =
        market_trading_enabled(r->db) &&
        api_exec(
            r->db,
            "INSERT INTO market_trades(epoch,demo,request_id,proposal,state) "
            "SELECT epoch,demo,$1,$2::jsonb,'preparing' FROM market_access a "
            "JOIN market_contracts c USING(epoch) "
            "WHERE a.state='connected' AND a.trade AND c.symbol=$3 AND "
            "EXISTS (SELECT FROM owner_preferences WHERE singleton AND trading "
            "FOR SHARE) AND "
            "c.observed_at=a.refreshed_at "
            "AND a.demo=$4::bool AND a.refreshed_at>now()-interval '90 seconds' "
            "ON CONFLICT DO NOTHING",
            4, args);
    json_t* result =
        ok ? api_query(r->db,
                       "SELECT to_jsonb(t) FROM market_public_trades t WHERE "
                       "t.request_id=$1 AND proposal @> $2::jsonb",
                       2, args)
           : NULL;
    free(proposal);
    return !ok || json_is_null(result) ? api_error(r, 409, "preview_unavailable")
                                       : result;
}

static json_t* confirm(struct api_request* r)
{
    const char* key = api_string(r->body, "request_id");
    json_t* review = json_object_get(r->body, "review");
    if (!valid_request(key) || !json_is_object(review) ||
        json_object_size(r->body) != 2)
    {
        return api_error(r, 400, "invalid_confirmation");
    }

    char* raw = json_dumps(review, JSON_COMPACT);
    const char* args[] = {key, raw, api_demo() ? "true" : "false"};
    json_t* result =
        raw && market_trading_enabled(r->db)
            ? api_query(r->db,
                        "UPDATE market_trades t SET "
                        "state='confirmed',confirmed_at=clock_timestamp() "
                        "FROM market_access a WHERE t.request_id=$1 AND "
                        "t.review=$2::jsonb AND t.state='review' "
                        "AND t.expires_at>clock_timestamp() AND t.epoch=a.epoch "
                        "AND a.state='connected' "
                        "AND EXISTS (SELECT FROM owner_preferences WHERE singleton AND trading "
                        "FOR SHARE) "
                        "AND a.trade AND t.demo=$3::bool RETURNING "
                        "jsonb_build_object('state',t.state)",
                        3, args)
            : NULL;
    free(raw);
    return !result || json_is_null(result) ? api_error(r, 409, "review_required")
                                           : result;
}

static json_t* cancel(struct api_request* r)
{
    const char* key = api_string(r->body, "request_id");
    json_t* result = api_query(
        r->db,
        "UPDATE market_trades SET state='cancelled' WHERE request_id=$1 AND "
        "state IN ('preparing','waiting_walt','review','confirmed') RETURNING "
        "jsonb_build_object('state',state)",
        1, &key);
    return json_is_null(result) ? api_error(r, 409, "cannot_cancel") : result;
}

static json_t* goals(struct api_request* r)
{
    return api_query(
        r->db,
        "SELECT "
        "jsonb_build_object('items',coalesce(jsonb_agg(to_jsonb(g)),'[]')) FROM "
        "(SELECT "
        "id::text,recorded_at,currency,target::text,capital::text,infrastructure:"
        ":text,income::text,"
        "(capital-lag(capital) OVER (PARTITION BY currency ORDER BY id))::text "
        "AS change "
        "FROM market_capital ORDER BY recorded_at DESC LIMIT 365) g",
        0, NULL);
}

static json_t* record_goal(struct api_request* r)
{
    const char* key = api_string(r->body, "request_id");
    const char* code = api_string(r->body, "currency");
    if (!valid_request(key) || !code || strlen(code) < 3 || strlen(code) > 6 ||
        strspn(code, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") != strlen(code) ||
        !decimal(r->body, "target", true) ||
        !decimal(r->body, "capital", false) ||
        !decimal(r->body, "infrastructure", false) ||
        (json_object_get(r->body, "income") &&
         !decimal(r->body, "income", false)))
    {
        return api_error(r, 400, "invalid_capital");
    }

    const char* args[] = {key,
                          code,
                          api_string(r->body, "target"),
                          api_string(r->body, "capital"),
                          api_string(r->body, "infrastructure"),
                          api_string(r->body, "income")};
    json_t* result = api_query(
        r->db,
        "INSERT INTO "
        "market_capital(request_id,currency,target,capital,infrastructure,income)"
        " "
        "VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT (request_id) DO UPDATE SET "
        "request_id=excluded.request_id "
        "WHERE "
        "(market_capital.currency,market_capital.target,market_capital.capital,"
        "market_capital.infrastructure,market_capital.income) IS NOT DISTINCT "
        "FROM "
        "(excluded.currency,excluded.target,excluded.capital,excluded."
        "infrastructure,excluded.income) "
        "RETURNING jsonb_build_object('id',id::text)",
        6, args);
    return json_is_null(result) ? api_error(r, 409, "duplicate_request") : result;
}

const struct api_route market_routes[] = {
    {"GET", "/api/v1/walt/status", access_status},
    {"POST", "/api/v1/walt/connect", connect_walt},
    {"POST", "/api/v1/walt/check", check_walt},
    {"POST", "/api/v1/walt/disconnect", disconnect_walt},
    {"GET", "/api/v1/walt/account", account},
    {"GET", "/api/v1/market/contracts", contracts},
    {"GET", "/api/v1/market/favorites", contracts},
    {"POST", "/api/v1/market/favorite", favorite},
    {"GET", "/api/v1/market/asset", asset},
    {"GET", "/api/v1/market/news", related_news},
    {"POST", "/api/v1/market/signal", signal_for},
    {"POST", "/api/v1/market/analyze", analyze},
    {"GET", "/api/v1/market/signals", signals},
    {"POST", "/api/v1/trades/preview", preview},
    {"POST", "/api/v1/trades/confirm", confirm},
    {"POST", "/api/v1/trades/cancel", cancel},
    {"GET", "/api/v1/trades", trade_status},
    {"GET", "/api/v1/trades/analytics", performance},
    {"GET", "/api/v1/goals", goals},
    {"POST", "/api/v1/goals/record", record_goal},
    {0}};
