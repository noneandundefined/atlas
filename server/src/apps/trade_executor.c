#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif

#include "storage/db.h"
#include "integrations/walt/client.h"
#include "integrations/walt/session.h"
#include "modules/market/candles.h"

#include <curl/curl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static volatile sig_atomic_t stopping;

static void stop_requested(int signal_number)
{
    (void)signal_number;
    stopping = 1;
}

// Never retain OAuth material for the delayed attempt. The original grant
// must still pass all checks in walt_grant on the same executor connection.
struct restore_retry
{
    time_t due;
    json_int_t space;
    json_int_t generation;
    json_int_t login;
    bool trading;
};

struct executor
{
    PGconn* db;
    struct atlas_config config;
    struct atlas_job job;
    struct walt_client client;
    const char* ceiling;
    json_int_t space;
    json_int_t generation;
    json_int_t saved_login;
    bool persistent;
    struct restore_retry retry;
    time_t renewed;
    time_t deadline;
};

static const char* string(json_t* data, const char* name)
{
    const char* s = json_string_value(json_object_get(data, name));
    return s ? s : "";
}

static time_t monotonic(void)
{
    struct timespec value;
    return clock_gettime(CLOCK_MONOTONIC, &value) ? 0 : value.tv_sec;
}

static bool alive(void* context)
{
    struct executor* e = context;
    time_t now = monotonic();
    if (stopping || !now || now >= e->deadline)
    {
        return false;
    }
    if (!e->job.event)
    {
        return PQstatus(e->db) == CONNECTION_OK;
    }
    if (e->renewed != now)
    {
        if (!db_renew(e->db, &e->config, &e->job))
        {
            return false;
        }
        e->renewed = now;
    }
    return true;
}

static json_t* query(struct executor* e, const char* sql, const json_t* data)
{
    char* encoded = data ? json_dumps(data, JSON_COMPACT) : NULL;
    if (data && !encoded)
    {
        return NULL;
    }
    const char* params[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID"), encoded};
    PGresult* result = PQexecParams(e->db, sql, data ? 3 : 2, NULL, params, NULL, NULL, 0);
    free(encoded);
    json_t* value = NULL;
    if (result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1)
    {
        value = json_loads(PQgetvalue(result, 0, 0), JSON_REJECT_DUPLICATES, NULL);
    }

    PQclear(result);
    return value;
}

// Only report the current phase. Telegram credentials stay with the worker.
static void signal_stage(void* context, bool checking)
{
    struct executor* e = context;
    if (json_is_true(json_object_get(e->job.event, "background")) || !alive(e))
    {
        return;
    }

    json_t* input = json_pack("{s:I,s:I,s:b}", "job", (json_int_t)e->job.id,
                              "attempt", (json_int_t)e->job.attempt, "checking", checking);
    if (input)
    {
        json_decref(query(e, "SELECT walt_signal_stage($1,$2,$3)", input));
        json_decref(input);
    }
}

static bool grant_changed(void* context, bool discard)
{
    struct executor* e = context;
    if (!e->saved_login)
    {
        return true;
    }

    json_t* input = json_pack("{s:s,s:I,s:I}", "op", discard ? "discard" : "rotate",
                              "login", e->saved_login, "generation", e->generation);
    if (!discard && input &&
        json_object_set_new(input, "sealed", walt_seal_grant(&e->client, e->space, e->saved_login)))
    {
        json_decref(input);
        input = NULL;
    }

    json_t* result = input && e->db ? query(e, "SELECT walt_grant($1,$2,$3)", input) : NULL;
    bool ok = json_is_true(json_object_get(result, "ok"));
    json_decref(result);
    json_decref(input);
    if (discard)
    {
        e->saved_login = 0;
    }
    else if (!ok)
    {
        e->client.revoked = true;
    }
    return ok;
}

static json_t* failure(struct walt_client* c)
{
    const char* code = "unavailable";
    if (c->restricted)
    {
        code = "restricted";
    }
    else if (c->revoked)
    {
        code = "revoked";
    }
    else if (c->incompatible)
    {
        code = "schema";
    }
    else if (c->client_id && !c->authorized)
    {
        code = "pending";
    }

    if (c->revoked || c->restricted || !c->client_id)
    {
        walt_clear(c, false);
    }
    return json_pack("{s:s}", "error", code);
}

// Never exchange a code in the callback thread or as part of a later
// account request. The original owner and topic are bound by the login job.
static void complete_login(struct executor* e)
{
    struct walt_client* c = &e->client;
    if (!c->login_job || !walt_login_ready())
    {
        return;
    }

    const char* sql = "SELECT walt_complete_login($1,$2,$3)";
    json_t* input = json_pack("{s:I,s:I,s:I,s:b}", "space", e->space, "generation", e->generation,
                              "job", c->login_job, "trade", c->trading);
    json_t* status = input ? query(e, sql, input) : NULL;
    if (!status)
    {
        json_decref(input);
        return;
    }

    bool current = json_is_true(json_object_get(status, "valid"));
    json_decref(status);
    status = NULL;
    bool connected = false;
    if (current)
    {
        e->deadline = monotonic() + 20;
        bool verified = walt_verify_access(c);
        if (verified && e->persistent &&
            json_object_set_new(input, "sealed", walt_seal_grant(c, e->space, c->login_job)))
        {
            verified = false;
            c->login_stage = "storage";
        }
        if (!stopping && !json_object_set_new(input, "success", json_boolean(verified)) &&
            !json_object_set_new(input, "stage", json_string(c->login_stage ? c->login_stage : "unknown")))
        {
            status = query(e, sql, input);
            connected = verified && json_is_true(json_object_get(status, "valid"));
        }
    }

    // The local receipt and Telegram share the result of the same commit.
    walt_login_finish(string(status, "message"));
    json_decref(status);
    json_decref(input);
    if (connected)
    {
        e->saved_login = e->persistent ? c->login_job : 0;
        c->login_job = 0;
    }
    else
    {
        walt_clear(c, false);
    }
}

static bool observe(struct executor* e, const char* symbol, json_t* snapshot, bool background)
{
    json_t* params = json_pack("{s:I,s:I,s:s,s:O}", "space", e->space, "generation", e->generation,
                               "symbol", symbol, "snapshot", snapshot ? snapshot : json_null());
    const char* sql = background ? "SELECT walt_monitor($1,$2,$3)" : "SELECT walt_observe($1,$2,$3)";
    json_t* result = params ? query(e, sql, params) : NULL;
    json_decref(params);

    bool ok = json_is_true(json_object_get(result, "ok"));
    json_decref(result);
    return ok;
}

// Poll orders and positions already linked to this grant. A poll does
// not own a Telegram job, and never holds a database lock during a read.
static void monitor(struct executor* e)
{
    struct walt_client* c = &e->client;
    if (!c->authorized || !e->space)
    {
        return;
    }

    json_t* params = json_pack("{s:I,s:I}", "space", e->space, "generation", e->generation);
    json_t* due = params ? query(e, "SELECT walt_due($1,$2,$3)", params) : NULL;
    json_decref(params);

    const char* symbol = string(due, "symbol");
    if (*symbol)
    {
        e->deadline = monotonic() + 10;
        json_t* snapshot = walt_read(c, symbol, false);
        if (!observe(e, symbol, snapshot, true))
        {
            fputs("{\"service\":\"trade-executor\",\"event\":\"protection_check_failed\"}\n", stderr);
        }
        json_decref(snapshot);
        if (c->restricted || c->revoked)
        {
            walt_clear(c, false);
        }
    }
    json_decref(due);
}

static json_t* reconcile(struct executor* e, json_t* snapshot, json_t* order)
{
    json_t* input = json_pack("{s:I,s:O,s:s}", "job", (json_int_t)e->job.id,
                              "snapshot", snapshot ? snapshot : json_null(),
                              "order", order ? json_string_value(order) : "");
    json_t* report = input ? query(e, "SELECT walt_reconcile($1,$2,$3)", input) : NULL;
    json_decref(input);
    return report;
}

static json_t* execute(struct executor* e, bool automatic)
{
    struct walt_client* c = &e->client;
    // The intent is already committed as unknown. Even an interrupted or
    // malformed response must never put this capability back in circulation.
    json_t* order = walt_execute(c, automatic);
    json_t* snapshot = NULL;
    if (!c->revoked && !c->restricted && alive(e))
    {
        snapshot = walt_read(c, string(e->job.event, "symbol"), false);
    }
    json_t* result = reconcile(e, snapshot, order);
    json_decref(order);
    json_decref(snapshot);
    if (c->restricted || c->revoked)
    {
        walt_clear(c, false);
    }
    return result;
}

static bool positive_check(json_t* item)
{
    json_t* passed = json_object_get(item, "passed");
    json_t* ok = json_object_get(item, "ok");
    return (passed || ok) && (!passed || json_is_true(passed)) && (!ok || json_is_true(ok));
}

static bool risk_passed(json_t* result)
{
    json_t* passed = json_object_get(result, "checksPassed");
    json_t* checks = json_object_get(result, "riskChecks");
    if ((passed && !json_is_true(passed)) || (checks && !json_is_array(checks) && !json_is_object(checks)))
    {
        return false;
    }

    json_t* item;
    const char* name;
    json_object_foreach(checks, name, item)
    {
        if (!*name || (!json_is_true(item) && !positive_check(item)))
        {
            return false;
        }
    }

    size_t i;
    json_array_foreach(checks, i, item)
    {
        if (!positive_check(item))
        {
            return false;
        }
    }
    return json_is_true(passed) || json_array_size(checks) > 0 || json_object_size(checks) > 0;
}

// Only local descriptions of understood warning codes may reach the owner.
// Unknown warnings cannot be silently omitted from an approval.
static bool warnings(json_t* check, json_t* result, bool fixture)
{
    json_t* raw = json_object_get(result, "warnings");
    if ((raw && !json_is_array(raw)) || json_array_size(raw) > 8 ||
        json_object_set_new(check, "warnings", json_array()))
    {
        return false;
    }

    size_t i;
    json_t* item;
    json_array_foreach(raw, i, item)
    {
        const char* code = json_is_string(item) ? json_string_value(item) : string(item, "code");
        if (fixture && !strcmp(code, "demo"))
        {
            continue;
        }
        const char* label = NULL;
        if (!strcmp(code, "high_leverage"))
        {
            label = "Высокое кредитное плечо";
        }
        else if (!strcmp(code, "slippage"))
        {
            label = "Возможно проскальзывание цены";
        }
        else if (!strcmp(code, "liquidation_risk"))
        {
            label = "Повышенный риск ликвидации";
        }
        if (!label || json_array_append_new(json_object_get(check, "warnings"), json_string(label)))
        {
            return false;
        }
    }
    return true;
}

// A liquidation estimate is optional. When available, refuse a stop that
// would trigger at or after liquidation. Neither level guarantees a fill.
static bool liquidation_check(json_t* check, json_t* result)
{
    json_t* price = json_object_get(result, "liquidation_price");
    json_t* alias = json_object_get(result, "liquidationPrice");
    if (price && alias && !json_equal(price, alias))
    {
        return false;
    }
    if (!price)
    {
        price = alias;
    }
    if (!price || json_is_null(price))
    {
        return true;
    }

    json_t* args = json_object_get(check, "arguments");
    const char* side = string(args, "side");
    json_t* value = json_is_integer(price) ? json_sprintf("%lld", (long long)json_integer_value(price)) : json_incref(price);
    int64_t level;
    int64_t stop;
    bool valid = market_units(value, &level) && level > 0 && market_units(json_object_get(args, "stopLoss"), &stop) &&
                 ((!strcmp(side, "long") && level < stop) || (!strcmp(side, "short") && level > stop)) &&
                 !json_object_set(check, "liquidation_price", value);
    json_decref(value);
    return valid;
}

// Walt's text summary is for the private confirmation card only. Do not
// truncate it or allow a link, credential or formatting escape on that card.
static bool wallet_summary(struct walt_client* c, json_t* check, json_t* result)
{
    json_t* value = json_object_get(result, "summary");
    const char* summary = json_string_value(value);
    size_t length = json_string_length(value);
    if (!summary || !length || length > 1024 || strlen(summary) != length ||
        strspn(summary, " \n") == length || strchr(summary, '\x60') || strstr(summary, "://") ||
        strstr(summary, "confirmationToken") || strstr(summary, "Bearer "))
    {
        return false;
    }

    const char* secrets[] = {string(result, "confirmationToken"), string(c->tokens, "access_token"),
                             string(c->tokens, "refresh_token"), c->session};
    for (size_t i = 0; i < sizeof(secrets) / sizeof(secrets[0]); i++)
    {
        if (*secrets[i] && strstr(summary, secrets[i]))
        {
            return false;
        }
    }

    const unsigned char* bytes = (const unsigned char*)summary;
    for (size_t i = 0; i < length; i++)
    {
        if ((bytes[i] < 32 && bytes[i] != '\n') || bytes[i] == 127 ||
            (i + 2 < length && bytes[i] == 0xe2 &&
             ((bytes[i + 1] == 0x80 && bytes[i + 2] >= 0xaa && bytes[i + 2] <= 0xae) ||
              (bytes[i + 1] == 0x81 && bytes[i + 2] >= 0xa6 && bytes[i + 2] <= 0xa9))))
        {
            return false;
        }
    }
    return !json_object_set(check, "wallet_summary", value);
}

static bool remember(struct executor* e, json_t* check, json_t* result, bool inspecting)
{
    struct walt_client* c = &e->client;
    json_t* arguments = json_object_get(check, "arguments");
    bool wallet_amount = json_is_true(json_object_get(check, "wallet_amount"));
    json_t* required = json_object_get(result, "requiresConfirmation");
    bool app = json_is_true(required);
    json_int_t expiry = walt_time_ms(json_object_get(result, "expiresAt"));
    if (!expiry || (required && !json_is_boolean(required)) || !warnings(check, result, c->fixture) ||
        !liquidation_check(check, result) ||
        json_object_set_new(check, "expiresAt", json_integer(expiry)))
    {
        return false;
    }

    if (app)
    {
        if (!*string(result, "intentId") || json_object_get(result, "confirmationToken") ||
            (inspecting && strcmp(string(result, "status"), "pending")) ||
            json_object_set_new(check, "app_required", json_true()))
        {
            return false;
        }
    }
    else
    {
        if ((inspecting && strcmp(string(result, "status"), "confirmed")) ||
            !*string(result, "confirmationToken") || strlen(string(result, "confirmationToken")) > 8192 ||
            !risk_passed(result))
        {
            return false;
        }
        if (wallet_amount ? !wallet_summary(c, check, result) : !json_equal(json_object_get(result, "summary"), arguments))
        {
            return false;
        }
    }

    bool autonomous = c->autonomous && c->ready_to_trade && !app && !inspecting && !wallet_amount &&
                      !json_object_get(result, "intentId") && !json_object_get(result, "requiresUserConfirmation") &&
                      !json_array_size(json_object_get(check, "warnings")) &&
                      !json_object_get(json_object_get(check, "arguments"), "positionId");
    if (json_object_set_new(check, "autonomous", json_boolean(autonomous)))
    {
        return false;
    }

    json_t* prepared = json_pack("{s:O,s:O,s:b}", "result", result, "arguments", arguments, "wallet_amount", wallet_amount);
    if (!prepared)
    {
        return false;
    }
    json_decref(c->prepared);
    c->prepared = prepared;
    c->preview_job = e->job.id;
    c->preview_until = expiry;
    c->prepared_auto = autonomous;
    return true;
}

static const char* operation_id(json_t* prepared)
{
    const char* id = string(json_object_get(prepared, "result"), "operationId");
    if (strlen(id) != 36)
    {
        return "";
    }
    for (size_t i = 0; i < 36; i++)
    {
        bool dash = i == 8 || i == 13 || i == 18 || i == 23;
        if (dash ? id[i] != '-' : !strchr("0123456789abcdef", id[i]))
        {
            return "";
        }
    }
    return id;
}

static json_t* prepare(struct executor* e, json_t* snapshot)
{
    struct walt_client* c = &e->client;
    json_t* plan = e->job.event;
    const char* decision = string(plan, "decision");
    bool automatic = c->fixture && c->allow_auto && !strcmp(decision, "automatic") &&
                     json_is_true(json_object_get(plan, "autonomous"));
    bool executable = (automatic || !strcmp(decision, "approve")) &&
                      json_integer_value(json_object_get(plan, "review")) == c->preview_job &&
                      walt_executable(c, automatic);
    json_t* input = json_pack("{s:I,s:I,s:O,s:I,s:s,s:b,s:b}", "job", (json_int_t)e->job.id,
                              "attempt", (json_int_t)e->job.attempt, "snapshot", snapshot,
                              "preview", c->preview_job, "order", operation_id(c->prepared),
                              "executable", executable, "autonomous", automatic && executable);
    json_t* check = input ? query(e, "SELECT walt_gate($1,$2,$3)", input) : NULL;
    json_decref(input);

    if (json_is_true(json_object_get(check, "execute")))
    {
        json_decref(check);
        if (!executable)
        {
            return json_pack("{s:s}", "error", "policy");
        }
        return execute(e, automatic);
    }

    json_t* args = json_object_get(check, "arguments");
    if (!args)
    {
        return check;
    }

    bool inspecting = json_is_true(json_object_get(check, "inspect"));
    // The verified minute is display evidence, not part of the order terms.
    // A later minute at the same price must not invalidate an unchanged preview.
    json_t* rate = json_object_get(snapshot, "rate");
    if (!strcmp(string(rate, "candle_interval"), "1m") &&
        json_object_set(check, "candle_ms", json_object_get(rate, "timestamp_ms")))
    {
        json_decref(check);
        return NULL;
    }
    bool wallet_amount = json_is_true(json_object_get(check, "wallet_amount"));
    json_t* result = inspecting ? walt_inspect(c, args, wallet_amount) : walt_prepare(c, args, wallet_amount);
    if (!result)
    {
        json_decref(check);
        return failure(c);
    }

    bool valid = remember(e, check, result, inspecting);
    bool declined = inspecting && !strcmp(string(result, "status"), "declined");
    json_decref(result);
    if (!valid)
    {
        json_decref(check);
        return json_pack("{s:s}", "error", declined ? "declined" : "preview");
    }
    return check;
}

static const char* wallet_read_issue(json_t* snapshot)
{
    json_t* contract = json_object_get(snapshot, "contract");
    json_t* rate = json_object_get(snapshot, "rate");
    if (!json_object_get(contract, "taker_fee_rate"))
    {
        return "Wallet не вернул ставку комиссии по контракту. Заявка не отправлена.";
    }
    if (!json_object_get(rate, "timestamp_ms") && !json_object_get(rate, "timestamp"))
    {
        return "Не удалось сверить цену с текущей минутной свечой Wallet. Запроси свежий сигнал. Заявка не отправлена.";
    }
    if (!json_object_get(json_object_get(snapshot, "results"), "daily_loss_quote"))
    {
        return "Wallet не подтвердил результат за сутки с учётом комиссий и фандинга. Не могу проверить дневной лимит. Заявка не отправлена.";
    }
    return NULL;
}

static bool heartbeat(struct executor* e);

static json_t* process(struct executor* e)
{
    json_t* plan = e->job.event;
    struct walt_client* c = &e->client;
    const char* op = string(plan, "op");
    json_int_t space = json_integer_value(json_object_get(plan, "space"));
    json_int_t generation = json_integer_value(json_object_get(plan, "generation"));
    if (!strcmp(e->ceiling, "off"))
    {
        return json_pack("{s:s}", "error", "off");
    }
    if (!strcmp(e->ceiling, "paper"))
    {
        return json_pack("{s:s}", "error", "paper");
    }
    if (e->space == space && e->generation != generation)
    {
        // A request can arrive before the first heartbeat after /forget.
        if (!heartbeat(e) || (c->authorized && e->generation != generation))
        {
            return json_pack("{s:s}", "error", "scope");
        }
    }
    if (c->client_id && e->space != space)
    {
        return json_pack("{s:s}", "error", "scope");
    }

    bool trade = !strcmp(op, "trade");
    if (!strcmp(op, "disconnect") || !strcmp(op, "off") || !strcmp(op, "paper"))
    {
        walt_clear(c, true);
        return json_pack("{s:b}", "disconnected", 1);
    }
    if (!strcmp(op, "connect") || trade)
    {
        bool wallet = json_is_true(json_object_get(plan, "wallet")) && !strcmp(e->ceiling, "confirm");
        bool upgrade = c->authorized && !c->trading && json_is_true(json_object_get(plan, "policy"));
        if (trade && (!c->allow_trading || (!wallet && !upgrade)))
        {
            return json_pack("{s:s}", "error", "trade_denied");
        }
        walt_clear(c, true);
        e->space = space;
        e->generation = generation;
        e->saved_login = 0;
        json_t* message = walt_connect(c, trade);
        if (message)
        {
            if (json_object_get(message, "link"))
            {
                c->login_job = e->job.id;
                return message;
            }
            bool grant_failed = !strcmp(string(message, "error"), "grant");
            json_decref(message);
            // Discovery and link creation run before any grant exists. A
            // failed registration says nothing about the owner's permissions.
            if (!grant_failed && !c->restricted)
            {
                walt_clear(c, false);
                if (wallet)
                {
                    return json_pack("{s:s,s:s}", "error", "unavailable", "report",
                                     "Не удалось получить ссылку для входа в Wallet MCP. "
                                     "Подключение не началось. Попробуй позже через «🔌 Интеграции» → «🔌 Подключить Wallet».");
                }
                return json_pack("{s:s}", "error", "unavailable");
            }
            if (grant_failed && !c->restricted)
            {
                c->revoked = true;
            }
            return failure(c);
        }
    }

    if (!c->client_id)
    {
        return json_pack("{s:s}", "error", "disconnected");
    }
    if (c->login_job)
    {
        return json_pack("{s:s}", "error", "pending");
    }
    if (!strcmp(op, "signal"))
    {
        json_t* result = walt_signal(c, plan);
        return result ? result : failure(c);
    }
    // The personal assistant asks for in-flight orders. The older scoped
    // history view also needs terminal fills and the account snapshot.
    if (!strcmp(op, "orders") && json_is_true(json_object_get(plan, "wallet")))
    {
        json_t* result = walt_orders(c, string(plan, "symbol"));
        return result ? result : failure(c);
    }
    if (!strcmp(op, "preview") && (c->monitor_only || !c->trading || !c->allow_trading))
    {
        return json_pack("{s:s}", "error", "trade_denied");
    }
    bool with_reference = !strcmp(op, "positions") && json_is_true(json_object_get(plan, "outlook"));
    json_t* snapshot = walt_read(c, string(plan, "symbol"), with_reference);
    if (!observe(e, string(plan, "symbol"), snapshot, false))
    {
        json_decref(snapshot);
        return failure(c);
    }
    if (!snapshot)
    {
        return failure(c);
    }

    if (!strcmp(op, "reconcile"))
    {
        json_t* report = reconcile(e, snapshot, NULL);
        json_decref(snapshot);
        return report;
    }
    if (!strcmp(op, "preview"))
    {
        if (!c->ready_to_trade && json_is_true(json_object_get(plan, "wallet")))
        {
            json_decref(snapshot);
            return json_pack("{s:s,s:s}", "error", "not_ready", "report",
                             "Wallet подключён, но готовность к торговле не подтверждена. "
                             "Проверь агентский счёт в Wallet. Заявка не отправлена.");
        }
        const char* issue = json_is_true(json_object_get(plan, "wallet")) ? wallet_read_issue(snapshot) : NULL;
        json_t* data = issue ? json_pack("{s:s,s:s}", "error", "market_data", "report", issue) : prepare(e, snapshot);
        json_decref(snapshot);
        return data ? data : failure(c);
    }

    return json_pack("{s:o,s:b}", "snapshot", snapshot, "trade", c->trading && !c->monitor_only);
}

static bool handle(struct executor* e)
{
    const char* op = string(e->job.event, "op");
    if (!strcmp(op, "connect") || !strcmp(op, "trade") || !strcmp(op, "disconnect") ||
        !strcmp(op, "off") || !strcmp(op, "paper"))
    {
        e->retry.due = 0;
    }

    e->job.id = json_integer_value(json_object_get(e->job.event, "job"));
    e->job.attempt = json_integer_value(json_object_get(e->job.event, "attempt"));
    e->renewed = 0;
    e->deadline = monotonic() + 40;
    if (!alive(e))
    {
        return false;
    }

    json_t* data = process(e);
    json_t* reply = data ? json_pack("{s:o,s:b}", "walt_response", data, "fixture", e->client.fixture) : NULL;
    bool ok = reply && alive(e) && db_finish(e->db, &e->config, &e->job, reply);
    json_decref(reply);
    if (!ok && (!strcmp(string(e->job.event, "op"), "connect") ||
                !strcmp(string(e->job.event, "op"), "trade")))
    {
        walt_clear(&e->client, false);
    }
    return ok;
}

static bool configure(struct executor* e)
{
    const char* transport = getenv("WALT_TRANSPORT");
    e->ceiling = getenv("TRADING_MODE");
    if (!e->ceiling)
    {
        e->ceiling = "off";
    }

    const char* writes = getenv("EXTERNAL_WRITES");
    bool read = !strcmp(e->ceiling, "readonly");
    bool trade = !strcmp(e->ceiling, "confirm") || !strcmp(e->ceiling, "auto");
    bool callback_fixture = transport && !strcmp(transport, "fixture_callback") && (read || trade);
    e->client.fixture = !transport || !strcmp(transport, "fixture") || callback_fixture;
    e->client.interactive = callback_fixture || (!e->client.fixture && (read || trade));
    e->client.allow_trading = trade && (!e->client.interactive || (writes && !strcmp(writes, "true")));
    e->client.allow_auto = e->client.fixture && e->client.allow_trading && !strcmp(e->ceiling, "auto");
    if (!e->client.fixture && !strcmp(e->ceiling, "auto"))
    {
        return false;
    }
    e->client.context = e;
    e->client.alive = alive;
    e->client.signal_stage = signal_stage;
    e->persistent = e->client.interactive && getenv("ATLAS_WALT_VAULT") != NULL;
    e->client.grant_changed = grant_changed;
    e->config.lease_seconds = "12";
    e->config.button_ttl = "180";
    e->config.queue_limit = getenv("JOB_QUEUE_LIMIT");
    if (!e->config.queue_limit)
    {
        e->config.queue_limit = "1000";
    }
    int64_t capacity;
    bool safe = !strcmp(e->ceiling, "off") || !strcmp(e->ceiling, "paper") || read;
    return (safe || e->client.allow_trading) && (e->client.fixture || !strcmp(transport, "direct")) &&
           atlas_positive_id(getenv("TELEGRAM_BOT_ID"), &e->config.bot_id) &&
           atlas_positive_id(getenv("OWNER_TELEGRAM_ID"), &e->config.owner_id) &&
           atlas_positive_id(e->config.queue_limit, &capacity) && capacity <= 1000000;
}

static PGconn* acquire(struct executor* e)
{
    PGconn* db = db_open();
    if (!db)
    {
        return NULL;
    }

    const char* ids[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID")};
    // On a persistent installation, announce only obligations that still
    // need manual intervention after the attempt to restore read access.
    const char* start = e->persistent ? "SELECT walt_start_before_monitor($1,$2)" : "SELECT walt_start($1,$2)";
    PGresult* r = PQexecParams(db, start, 2, NULL, ids, NULL, NULL, 0);
    bool acquired = r && PQresultStatus(r) == PGRES_TUPLES_OK && PQntuples(r) == 1 &&
                    !strcmp(PQgetvalue(r, 0, 0), "t");
    PQclear(r);
    if (!acquired)
    {
        PQfinish(db);
        return NULL;
    }

    e->saved_login = 0;
    e->space = 0;
    e->generation = 0;
    e->retry = (struct restore_retry){0};
    walt_clear(&e->client, false);
    return db;
}

static bool restore_idle(struct executor* e)
{
    // An owner action in any topic takes precedence. For outstanding orders
    // report the interrupted monitoring immediately, without a late retry.
    const char* sql = "SELECT jsonb_build_object('idle',NOT EXISTS ("
                      "SELECT FROM memory_spaces m LEFT JOIN walt_settings s ON s.space_id=m.id "
                      "WHERE m.bot_id=$1 AND m.owner_id=$2 AND (s.login_job IS NOT NULL OR s.mode<>'off' "
                      "OR walt_outstanding(m.id) OR EXISTS (SELECT FROM walt_requests r WHERE r.space_id=m.id "
                      "AND r.proposal->>'op' IN ('connect','trade','disconnect','off','paper')))))";
    json_t* result = query(e, sql, NULL);
    bool idle = json_is_true(json_object_get(result, "idle"));
    json_decref(result);
    return idle;
}

static bool same_grant(const struct restore_retry* retry, const json_t* row)
{
    return retry->space == json_integer_value(json_object_get(row, "space")) &&
           retry->generation == json_integer_value(json_object_get(row, "generation")) &&
           retry->login == json_integer_value(json_object_get(row, "login")) &&
           retry->trading == json_is_true(json_object_get(row, "trade"));
}

static void restore_access(struct executor* e, bool retry)
{
    const char* sql = "SELECT walt_grant($1,$2,$3)";
    json_t* input = json_pack("{s:s}", "op", "load");
    json_t* row = input ? query(e, sql, input) : NULL;
    json_decref(input);
    bool restored = false;
    e->client.monitor_only = true;

    if (row && (!retry || same_grant(&e->retry, row)) && walt_open_grant(&e->client, row))
    {
        e->space = json_integer_value(json_object_get(row, "space"));
        e->generation = json_integer_value(json_object_get(row, "generation"));
        e->saved_login = json_integer_value(json_object_get(row, "login"));
        e->deadline = monotonic() + 20;
        if (walt_resume_access(&e->client) && !stopping && (!retry || restore_idle(e)))
        {
            input = json_pack("{s:s,s:I,s:I}", "op", "resume", "login", e->saved_login, "generation", e->generation);
            json_t* result = input ? query(e, sql, input) : NULL;
            restored = json_is_true(json_object_get(result, "ok"));
            json_decref(result);
            json_decref(input);
        }
    }

    if (!restored)
    {
        if (!retry && !stopping && e->client.retry_discovery && !e->client.authorized &&
            !e->client.revoked && !e->client.restricted && e->saved_login && restore_idle(e))
        {
            // monotonic() truncates to seconds. Never shorten Retry-After.
            e->retry = (struct restore_retry){
                .due = monotonic() + WALT_DISCOVERY_RETRY_SECONDS + 1,
                .space = e->space,
                .generation = e->generation,
                .login = e->saved_login,
                .trading = e->client.trading,
            };
            fputs("{\"service\":\"trade-executor\",\"event\":\"restore_discovery_retry\"}\n", stderr);
        }
        else if (!stopping && (!row || json_object_size(row)))
        {
            fputs("{\"service\":\"trade-executor\",\"event\":\"restore_failed\"}\n", stderr);
        }
        walt_clear(&e->client, false);
        e->space = 0;
        e->generation = 0;
        e->saved_login = 0;
    }
    json_decref(row);

    // The first pass already notified every affected project.
    if (retry)
    {
        return;
    }
    input = json_pack("{s:s,s:I}", "op", "notify", "restored", e->space);
    if (input)
    {
        json_decref(query(e, sql, input));
        json_decref(input);
    }
}

static bool heartbeat(struct executor* e)
{
    char space[32];
    char generation[32];
    char preview[32];
    int n = snprintf(space, sizeof(space), "%lld", (long long)e->space);
    int m = snprintf(generation, sizeof(generation), "%lld", (long long)e->generation);
    int k = snprintf(preview, sizeof(preview), "%lld", (long long)e->client.preview_job);
    if (n <= 0 || (size_t)n >= sizeof(space) || m <= 0 || (size_t)m >= sizeof(generation) ||
        k <= 0 || (size_t)k >= sizeof(preview))
    {
        return false;
    }

    bool autonomous = e->client.ready_to_trade && e->client.autonomous;
    const char* args[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID"),
                          e->config.queue_limit, e->ceiling, space, generation, preview,
                          e->client.fixture ? "fixture" : "direct", e->client.authorized ? "true" : "false",
                          autonomous ? "true" : "false"};
    const char* sql = "SELECT walt_pulse($1,$2,$3,$4,$5,generation,$8,$9,$10),"
                      "EXISTS (SELECT FROM walt_previews WHERE job_id=$7 AND space_id=$5 "
                      "AND state='waiting_approval' AND expires_at>clock_timestamp()),generation "
                      "FROM walt_session_generation($1,$2,$5,$6,$9) AS session(generation)";
    PGresult* r = PQexecParams(e->db, sql, 10, NULL, args, NULL, NULL, 0);
    bool ok = r && PQresultStatus(r) == PGRES_TUPLES_OK && PQntuples(r) == 1;
    if (ok && strcmp(PQgetvalue(r, 0, 1), "t"))
    {
        // Keep only the public revision for a possible request to renew.
        json_decref(e->client.prepared);
        e->client.prepared = NULL;
    }
    if (ok && strcmp(PQgetvalue(r, 0, 0), "t"))
    {
        walt_clear(&e->client, false);
        e->space = 0;
        e->generation = 0;
    }
    else if (ok && e->space)
    {
        int64_t current;
        ok = atlas_positive_id(PQgetvalue(r, 0, 2), &current);
        if (ok && e->generation != current)
        {
            // A surviving grant can service existing obligations only. An
            // account read cannot restore trading after the chat was erased.
            e->client.monitor_only = true;
            e->generation = current;
        }
    }
    PQclear(r);
    return ok;
}

static void run(struct executor* e)
{
    time_t pulse = 0;
    while (!stopping)
    {
        if (!e->db)
        {
            e->db = acquire(e);
            pulse = 0;
        }
        time_t now = monotonic();
        if (e->db && now != pulse)
        {
            bool start = !pulse;
            pulse = now;
            if (!heartbeat(e))
            {
                fputs("{\"service\":\"trade-executor\",\"event\":\"pulse_failed\"}\n", stderr);
                PQfinish(e->db);
                e->db = NULL;
            }
            else
            {
                if (start && e->persistent)
                {
                    restore_access(e, false);
                }
                else if (e->retry.due && now >= e->retry.due)
                {
                    time_t due = e->retry.due;
                    e->retry.due = 0;
                    if (!stopping && now - due <= 3 && !e->space && !e->saved_login && !e->client.client_id &&
                        !e->client.login_job && !e->client.authorized && restore_idle(e))
                    {
                        restore_access(e, true);
                    }
                }
                complete_login(e);
                monitor(e);
            }
        }

        if (e->db)
        {
            e->job.event = query(e, "SELECT walt_claim($1,$2)", NULL);
            if (e->job.event)
            {
                if (!handle(e))
                {
                    fputs("{\"service\":\"trade-executor\",\"event\":\"not_completed\"}\n", stderr);
                }
                db_job_free(&e->job);
                e->job = (struct atlas_job){0};
                continue;
            }

            if (PQstatus(e->db) != CONNECTION_OK)
            {
                PQfinish(e->db);
                e->db = NULL;
            }
        }

        struct timespec delay = {.tv_sec = e->db ? 0 : 1, .tv_nsec = 120000000};
        nanosleep(&delay, NULL);
    }
}

int main(void)
{
    struct executor e = {0};
    struct sigaction action = {.sa_handler = stop_requested};
    if (!configure(&e) || sigemptyset(&action.sa_mask) || sigaction(SIGTERM, &action, NULL) ||
        sigaction(SIGINT, &action, NULL) || signal(SIGPIPE, SIG_IGN) == SIG_ERR ||
        curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK)
    {
        return EXIT_FAILURE;
    }
    chttpx_app_t app;
    bool listen = e.client.interactive;
    if (listen && cHTTPX_AppInit(&app) != cHTTPX_OK)
    {
        curl_global_cleanup();
        return EXIT_FAILURE;
    }
    bool ready = !listen || walt_listen(&app);
    if (ready)
    {
        run(&e);
    }
    if (listen)
    {
        cHTTPX_AppShutdown(&app);
    }

    walt_clear(&e.client, false);
    PQfinish(e.db);
    curl_global_cleanup();
    return ready ? EXIT_SUCCESS : EXIT_FAILURE;
}
