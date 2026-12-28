#include "modules/market/candles.h"
#include "server/market.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

bool market_trading_enabled(PGconn* db)
{
    json_t* flag = api_query(db, "SELECT to_jsonb(trading) FROM owner_preferences WHERE singleton", 0, NULL);
    bool enabled = json_is_true(flag);
    json_decref(flag);
    return enabled;
}

static void discard(struct walt_client* client)
{
    json_decref(client->prepared);
    client->prepared = NULL;
    client->preview_job = 0;
    client->preview_until = 0;
}

static json_t* risk_check(PGconn* db, struct walt_client* client,
                          json_t* proposal)
{
    const char* symbol = api_string(proposal, "symbol");
    if (!symbol || !client->allow_trading || !client->trading ||
        client->fixture != api_demo())
    {
        return NULL;
    }

    // Only the executor can read the trading account. Repeat the same calculation
    // against a fresh quote and closed candles before reserving a submission.
    json_t* plan = json_pack("{s:s,s:s}", "symbol", symbol, "interval", "1h");
    json_t* analysis = plan ? walt_signal(client, plan) : NULL;
    json_decref(plan);
    json_t* current = analysis ? walt_read(client, symbol, false) : NULL;
    char* snapshot = current ? json_dumps(current, JSON_COMPACT) : NULL;
    char* order = json_dumps(proposal, JSON_COMPACT);
    char* candles = analysis ? json_dumps(analysis, JSON_COMPACT) : NULL;
    const char* args[] = {snapshot, order, candles};
    json_t* check = snapshot && order && candles && client->ready_to_trade
                        ? api_query(db,
                                    "SELECT market_size_order($1::jsonb,$2::jsonb,$3::jsonb) "
                                    "FROM owner_preferences WHERE singleton AND trading",
                                    3, args)
                        : NULL;
    free(candles);
    free(order);
    free(snapshot);
    json_decref(current);
    json_decref(analysis);
    return check;
}

static bool approved_checks(json_t* reply)
{
    json_t* passed = json_object_get(reply, "checksPassed");
    json_t* checks = json_object_get(reply, "riskChecks");
    if ((passed && !json_is_true(passed)) || (checks && !json_is_array(checks)))
    {
        return false;
    }

    size_t i;
    json_t* item;
    json_array_foreach(checks, i, item)
    {
        if (!json_is_true(json_object_get(item, "passed")))
        {
            return false;
        }
    }

    return json_is_true(passed) || json_array_size(checks);
}

static bool safe_summary(struct walt_client* client, json_t* check,
                         json_t* reply)
{
    const char* token = api_string(reply, "confirmationToken");
    if (!token || !*token || !approved_checks(reply) ||
        (json_object_get(reply, "requiresConfirmation") &&
         !json_is_false(json_object_get(reply, "requiresConfirmation"))))
    {
        return false;
    }

    if (!json_is_true(json_object_get(check, "wallet_amount")))
    {
        return json_equal(json_object_get(reply, "summary"),
                          json_object_get(check, "arguments"));
    }

    const char* summary = api_string(reply, "summary");
    if (!summary || !*summary || strlen(summary) > 1024 ||
        strstr(summary, "://") || strstr(summary, "confirmationToken") ||
        strstr(summary, "Bearer ") || strstr(summary, token) ||
        strstr(summary, "\xe2\x80\xae"))
    {
        return false;
    }

    const char* private[] = {api_string(client->tokens, "access_token"),
                             api_string(client->tokens, "refresh_token"),
                             client->session};
    for (size_t i = 0; i < sizeof(private) / sizeof(private[0]); i++)
    {
        if (private[i] && *private[i] && strstr(summary, private[i]))
        {
            return false;
        }
    }

    return true;
}

static bool warnings(json_t* review, json_t* reply, bool demo)
{
    json_t* input = json_object_get(reply, "warnings");
    if ((input && !json_is_array(input)) || json_array_size(input) > 8)
    {
        return false;
    }

    size_t i;
    json_t* item;
    json_array_foreach(input, i, item)
    {
        const char* code = json_is_string(item) ? json_string_value(item)
                                                : api_string(item, "code");
        if (!code ||
            ((!demo || strcmp(code, "demo")) && strcmp(code, "high_leverage") &&
             strcmp(code, "liquidation_risk") && strcmp(code, "slippage")))
        {
            return false;
        }

        if (json_array_append_new(json_object_get(review, "warnings"),
                                  json_string(code)))
        {
            return false;
        }
    }

    json_t* price = json_object_get(reply, "liquidation_price");
    json_t* alias = json_object_get(reply, "liquidationPrice");
    if (price && alias && !json_equal(price, alias))
    {
        return false;
    }

    price = price ? price : alias;
    if (!price || json_is_null(price))
    {
        return true;
    }

    json_t* args = json_object_get(json_object_get(review, "check"), "arguments");
    int64_t level;
    int64_t stop;
    bool buy = !strcmp(api_string(args, "side"), "long");
    return market_units(price, &level) && level > 0 &&
           market_units(json_object_get(args, "stopLoss"), &stop) &&
           (buy ? level < stop : level > stop) &&
           !json_object_set(review, "liquidation_price", price);
}

static bool remember(PGconn* db, struct walt_client* client, json_t* trade,
                     json_t* check, json_t* reply)
{
    json_int_t expiry = walt_time_ms(json_object_get(reply, "expiresAt"));
    json_int_t now = (json_int_t)time(NULL) * 1000;
    bool in_app = json_is_true(json_object_get(reply, "requiresConfirmation"));
    if (expiry <= now || expiry > now + 180000 ||
        (in_app && !api_string(reply, "intentId")) ||
        (!in_app && !safe_summary(client, check, reply)))
    {
        return false;
    }

    json_t* review = in_app
                         ? NULL
                         : json_pack("{s:O,s:O,s:[],s:I,s:b,s:b}", "check", check,
                                     "summary", json_object_get(reply, "summary"),
                                     "warnings", "expires_at_ms", expiry,
                                     "checks_passed", 1, "demo", client->fixture);
    if (!in_app && (!review || !warnings(review, reply, client->fixture)))
    {
        json_decref(review);
        return false;
    }

    json_t* private = json_pack(
        "{s:O,s:O,s:O,s:O,s:O}", "arguments", json_object_get(check, "arguments"),
        "wallet_amount", json_object_get(check, "wallet_amount"), "result", reply,
        "check", check, "review", in_app ? json_null() : review);
    char* serialized = review ? json_dumps(review, JSON_COMPACT) : NULL;
    char deadline[32];
    int n = snprintf(deadline, sizeof(deadline), "%lld", (long long)expiry);
    json_t* terms = json_object_get(check, "arguments");
    char* priced = json_dumps(terms, JSON_COMPACT);
    const char* args[] = {api_string(trade, "request_id"),
                          in_app ? "waiting_walt" : "review", serialized,
                          deadline, api_string(trade, "state"), priced};
    json_t* saved =
        private && priced && (in_app || serialized) && n > 0 && (size_t)n < sizeof(deadline)
            ? api_query(db,
                        "UPDATE market_trades SET state=$2,review=$3::jsonb,"
                        "proposal=proposal||jsonb_build_object('amount',$6::jsonb->'margin',"
                        "'leverage',$6::jsonb->'leverage','stop_loss',$6::jsonb->'stopLoss',"
                        "'take_profit',$6::jsonb->'takeProfit'),"
                        "expires_at=timestamptz 'epoch'+$4::bigint*interval '1 "
                        "millisecond' "
                        "WHERE request_id=$1 AND state=$5 AND "
                        "expires_at>clock_timestamp() "
                        "RETURNING 'true'::jsonb",
                        6, args)
            : NULL;
    if (json_is_true(saved))
    {
        discard(client);
        client->preview_job = json_integer_value(json_object_get(trade, "id"));
        client->preview_until = expiry;
        client->prepared = private;
    }
    else
    {
        json_decref(private);
    }

    free(priced);
    free(serialized);
    json_decref(review);
    return json_is_true(saved);
}

static bool execute(PGconn* db, struct walt_client* client, json_t* trade,
                    const char* epoch)
{
    if (!json_equal(json_object_get(client->prepared, "review"),
                    json_object_get(trade, "review")) ||
        !walt_executable(client, false))
    {
        return false;
    }

    // Commit uncertainty before crossing the network. A lost acknowledgement
    // leaves this intent terminal for submission, even after a process crash.
    const char* key = api_string(trade, "request_id");
    const char* args[] = {key, epoch, client->fixture ? "true" : "false"};
    json_t* reserved = api_query(db,
                                 "UPDATE market_trades t SET "
                                 "state='unknown',submitted_at=clock_timestamp() "
                                 "FROM market_access a WHERE t.request_id=$1 AND "
                                 "EXISTS (SELECT FROM owner_preferences WHERE singleton AND trading "
                                 "FOR SHARE) AND "
                                 "t.epoch=$2 AND a.epoch=t.epoch "
                                 "AND a.state='connected' AND a.trade AND "
                                 "a.demo=$3::bool AND t.demo=a.demo "
                                 "AND t.state='confirmed' AND t.confirmed_at IS "
                                 "NOT NULL AND t.expires_at>clock_timestamp() "
                                 "RETURNING 'true'::jsonb",
                                 3, args);
    if (!json_is_true(reserved))
    {
        return false;
    }

    json_t* order = walt_execute(client, false);
    const char* receipt[] = {key, json_string_value(order)};
    if (receipt[1])
    {
        api_exec(
            db,
            "WITH sent AS (UPDATE market_trades SET order_id=$2,state='pending' "
            "WHERE request_id=$1 AND state='unknown' RETURNING proposal->>'symbol' "
            "AS symbol) "
            "UPDATE market_contracts c SET requested_at=now() FROM sent WHERE "
            "c.symbol=sent.symbol",
            2, receipt);
    }

    json_decref(order);
    return true;
}

static bool advance(PGconn* db, struct walt_client* client, json_t* trade,
                    const char* epoch)
{
    const char* state = api_string(trade, "state");
    bool preparing = !strcmp(state, "preparing");
    if (!preparing && (!client->prepared ||
                       client->preview_job !=
                           json_integer_value(json_object_get(trade, "id"))))
    {
        return false;
    }

    if (!strcmp(state, "review"))
    {
        return true;
    }

    json_t* check = risk_check(db, client, json_object_get(trade, "proposal"));
    if (!json_is_object(check) ||
        (!preparing &&
         !json_equal(check, json_object_get(client->prepared, "check"))))
    {
        json_decref(check);
        return false;
    }

    if (!strcmp(state, "confirmed"))
    {
        json_decref(check);
        return execute(db, client, trade, epoch);
    }

    json_t* arguments = json_object_get(check, "arguments");
    bool wallet = json_is_true(json_object_get(check, "wallet_amount"));
    json_t* reply = preparing ? walt_prepare(client, arguments, wallet)
                              : walt_inspect(client, arguments, wallet);
    const char* status = api_string(reply, "status");
    bool ok = !preparing && status && !strcmp(status, "pending");
    if (!ok && (preparing || (status && !strcmp(status, "confirmed"))))
    {
        ok = remember(db, client, trade, check, reply);
    }

    json_decref(reply);
    json_decref(check);
    return ok;
}

void market_trade_step(PGconn* db, struct walt_client* client,
                       const char* epoch)
{
    if (!api_exec(
            db,
            "UPDATE market_trades SET state='expired' WHERE "
            "expires_at<=clock_timestamp() "
            "AND state IN ('preparing','waiting_walt','review','confirmed')",
            0, NULL))
    {
        return;
    }

    json_t* trade = api_query(
        db,
        "SELECT "
        "jsonb_build_object('id',id,'request_id',request_id,'proposal',proposal,"
        "'state',state,'review',review) FROM market_trades WHERE epoch=$1 "
        "AND state IN ('preparing','waiting_walt','review','confirmed')",
        1, &epoch);
    if (json_is_null(trade))
    {
        discard(client);
    }
    else if (json_is_object(trade) && (!market_trading_enabled(db) || !advance(db, client, trade, epoch)))
    {
        const char* args[] = {api_string(trade, "request_id"),
                              api_string(trade, "state")};
        api_exec(db,
                 "UPDATE market_trades SET state=CASE WHEN state='preparing' THEN "
                 "'rejected' ELSE 'changed' END "
                 "WHERE request_id=$1 AND state=$2",
                 2, args);
        discard(client);
    }

    json_decref(trade);
}

void market_reconcile(PGconn* db, const char* epoch, const char* symbol)
{
    const char* args[] = {epoch, symbol};
    api_exec(
        db,
        "WITH observed AS (SELECT t.id,o,p FROM market_trades t JOIN "
        "market_contracts c USING(epoch) "
        "JOIN market_access a USING(epoch) CROSS JOIN LATERAL "
        "jsonb_array_elements(c.orders) o "
        "LEFT JOIN LATERAL jsonb_array_elements(a.account->'positions') p ON "
        "p->>'id'=o->>'position_id' "
        "WHERE t.epoch=$1 AND c.symbol=$2 AND t.proposal->>'symbol'=c.symbol "
        "AND t.state IN ('pending','filled','partially_filled') "
        "AND t.order_id=o->>'order_id' AND (o->>'status' IN "
        "('failed','canceled') OR "
        "(o->>'status' IN ('filled','partially_filled') AND "
        "p->>'contract_name'=c.symbol "
        "AND p->>'side'=t.proposal->>'side' AND "
        "market_decimal(o->>'filled_base_amount')>0))) "
        "UPDATE market_trades t SET checked_at=now(),state=o->>'status',"
        "receipt=jsonb_build_object('order',o,'position',p),protection=CASE WHEN "
        "p->>'status'='open' THEN "
        "coalesce((SELECT count(*)=2 FROM (VALUES ('take_profit'),('stop_loss')) "
        "legs(leg) "
        "WHERE p->'auto_close'->leg->>'status'='active' "
        "AND "
        "market_decimal(p->'auto_close'->leg->>'trigger_price')=market_decimal(t."
        "proposal->>leg) "
        "AND "
        "market_decimal(p->'auto_close'->leg->>'base_amount')=market_decimal(p->>"
        "'value_base') "
        "AND "
        "market_decimal(p->'auto_close'->leg->>'expires_at_ms')>extract(epoch "
        "FROM now())*1000),false) END "
        "FROM observed WHERE t.id=observed.id",
        2, args);
}
