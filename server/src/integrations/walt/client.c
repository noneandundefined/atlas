#include "integrations/walt/client.h"
#include "integrations/walt/signal.h"
#include "modules/market/candles.h"

#include <string.h>

static const char* text(const json_t* data, const char* name)
{
    const char* value = json_string_value(json_object_get(data, name));
    return value ? value : "";
}

static json_t* first(json_t* data, const char* key, const char* alias)
{
    json_t* value = json_object_get(data, key);
    return value ? value : json_object_get(data, alias);
}

// Never return remote error messages or tool instructions to Telegram.
// A failed or unsupported schema is a refusal, not an empty portfolio.
static json_t* rpc(struct walt_client* c, const char* method, json_t* params)
{
    bool initialize = !strcmp(method, "initialize");
    bool notify = !strcmp(method, "notifications/initialized");
    int id = ++c->request_id;
    json_t* body = json_pack("{s:s,s:s,s:O}", "jsonrpc", "2.0", "method", method, "params", params);
    json_t* header = json_sprintf("Authorization: Bearer %s", text(c->tokens, "access_token"));
    json_t* session = c->session[0] ? json_sprintf("Mcp-Session-Id: %s", c->session) : NULL;
    json_t* answer = NULL;
    if (!body || !header || (c->session[0] && !session) ||
        (!notify && json_object_set_new(body, "id", json_integer(id))))
    {
        goto done;
    }

    const char* tool = text(params, "name");
    bool bulk = !strcmp(tool, "perps_list_contracts") || !strcmp(tool, "perps_market_overview");
    struct http_request request = {
        .url = c->endpoint,
        .json_limit = bulk ? 2 * 1024 * 1024 : 0,
        .mcp = true,
        .mcp_version = c->protocol_version,
        .body = body,
        .authorization = json_string_value(header),
        .extra_header = json_string_value(session),
        .session_id = initialize ? c->session : NULL,
    };
    json_t* root = walt_request(c, &request);
    if (notify && json_is_true(root))
    {
        answer = json_true();
    }
    else if (!notify && !strcmp(text(root, "jsonrpc"), "2.0") &&
             json_integer_value(json_object_get(root, "id")) == id && !json_object_get(root, "error"))
    {
        answer = json_incref(json_object_get(root, "result"));
    }
    json_decref(root);

done:
    json_decref(body);
    json_decref(header);
    json_decref(session);
    return answer;
}

static bool discover_tools(struct walt_client* c)
{
    c->login_stage = "initialize";
    c->protocol_version = "2025-11-25";
    c->ready_to_trade = false;
    c->autonomous = c->fixture && c->allow_auto;
    json_decref(c->catalog);
    c->catalog = json_object();
    c->session[0] = 0;
    c->request_id = 0;
    json_t* params = json_pack("{s:s,s:{},s:{s:s,s:s}}", "protocolVersion", "2025-11-25",
                               "capabilities", "clientInfo", "name", "Atlas", "version", "1.0");
    json_t* init = rpc(c, "initialize", params);
    json_decref(params);
    const char* version = text(init, "protocolVersion");
    if (!strcmp(version, "2025-06-18"))
    {
        c->protocol_version = "2025-06-18";
    }
    else if (!strcmp(version, "2025-03-26"))
    {
        c->protocol_version = "2025-03-26";
    }
    bool ok = c->catalog && !strcmp(version, c->protocol_version) &&
              json_is_object(json_object_get(json_object_get(init, "capabilities"), "tools"));
    json_decref(init);
    if (!ok)
    {
        return false;
    }

    params = json_object();
    if (!rpc(c, "notifications/initialized", params))
    {
        json_decref(params);
        return false;
    }
    c->login_stage = "catalog";
    for (int page = 0; page < 8; page++)
    {
        json_t* result = rpc(c, "tools/list", params);
        json_decref(params);
        json_t* tools = json_object_get(result, "tools");
        ok = json_is_array(tools) && json_array_size(tools) <= 128;
        size_t i;
        json_t* tool;
        json_array_foreach(tools, i, tool)
        {
            const char* name = text(tool, "name");
            json_t* schema = json_object_get(tool, "inputSchema");
            // A free-form tool instruction cannot be proved to permit a
            // standing approval. Require a manual review when it is present.
            if ((!strcmp(name, "perps_prepare_order_place") || !strcmp(name, "perps_execute_operation")) &&
                (json_object_get(tool, "description") || json_object_get(tool, "annotations") ||
                 json_object_get(tool, "_meta") || json_object_get(tool, "requiresConfirmation")))
            {
                c->autonomous = false;
            }
            if (!*name || json_object_get(c->catalog, name) || strcmp(text(schema, "type"), "object") ||
                json_object_set(c->catalog, name, schema))
            {
                ok = false;
                break;
            }
        }
        const char* cursor = text(result, "nextCursor");
        params = ok && *cursor ? json_pack("{s:s}", "cursor", cursor) : NULL;
        bool end = !json_object_get(result, "nextCursor") || json_is_null(json_object_get(result, "nextCursor"));
        json_decref(result);
        if (!params)
        {
            return ok && end;
        }
    }

    json_decref(params);
    return false;
}

static bool compatible(json_t* schema, json_t* args)
{
    if (!schema || !args)
    {
        return false;
    }
    json_t* required = json_object_get(schema, "required");
    if (required && !json_is_array(required))
    {
        return false;
    }

    size_t i;
    json_t* value;
    json_array_foreach(required, i, value)
    {
        if (!json_is_string(value) || !json_object_get(args, json_string_value(value)))
        {
            return false;
        }
    }

    const char* name;
    json_object_foreach(args, name, value)
    {
        json_t* spec = json_object_get(json_object_get(schema, "properties"), name);
        const char* type = text(spec, "type");
        bool valid = (!strcmp(type, "object") && json_is_object(value)) ||
                     (!strcmp(type, "string") && json_is_string(value)) ||
                     (!strcmp(type, "array") && (!strcmp(name, "statuses") || !strcmp(name, "symbols")) && json_is_array(value)) ||
                     ((!strcmp(type, "integer") || !strcmp(type, "number")) && json_is_integer(value));
        if (!valid)
        {
            return false;
        }
    }

    return true;
}

static json_t* call(struct walt_client* c, const char* name, json_t* args)
{
    if (!compatible(json_object_get(c->catalog, name), args))
    {
        c->incompatible = true;
        return NULL;
    }

    json_t* params = json_pack("{s:s,s:O}", "name", name, "arguments", args);
    if (!params)
    {
        json_decref(params);
        return NULL;
    }
    json_t* result = rpc(c, "tools/call", params);
    json_decref(params);
    if (!result)
    {
        return NULL;
    }
    json_t* data = json_incref(json_object_get(result, "structuredContent"));
    if (!data)
    {
        json_t* part = json_array_get(json_object_get(result, "content"), 0);
        const char* raw = text(part, "text");
        bool server_time = !strcmp(name, "get_server_time");
        data = json_loads(raw, JSON_REJECT_DUPLICATES | (server_time ? JSON_DECODE_ANY : 0), NULL);
        if (!data && *raw && (server_time || !strcmp(name, "perps_guide")))
        {
            data = json_string(raw);
        }
    }

    if (json_is_true(json_object_get(result, "isError")) || json_object_get(data, "error"))
    {
        const char* code = text(data, "code");
        if (!strcmp(code, "mcp.forbidden_scope") || !strcmp(code, "invalid_token"))
        {
            c->revoked = true;
        }
        if (strstr(code, "region") || strstr(code, "jurisdiction"))
        {
            c->restricted = true;
        }
        json_decref(data);
        data = NULL;
    }
    json_decref(result);
    return data;
}

static bool readiness(struct walt_client* c, json_t* item)
{
    if (!json_is_object(item))
    {
        return false;
    }
    json_t* issues = json_object_get(item, "issues");
    json_t* ready = first(item, "ready", "ok");
    json_t* status = json_object_get(item, "ok");
    if (!json_is_array(issues) || (ready && !json_is_boolean(ready)) ||
        (status && !json_equal(ready, status)) || (ready && json_object_set(item, "ready", ready)))
    {
        c->incompatible = true;
        return false;
    }
    size_t i;
    json_t* issue;
    json_array_foreach(issues, i, issue)
    {
        const char* code = json_is_string(issue) ? json_string_value(issue) : text(issue, "code");
        if (!*code)
        {
            c->incompatible = true;
            return false;
        }
        if (strstr(code, "region") || strstr(code, "jurisdiction"))
        {
            c->restricted = true;
            return false;
        }
        if (!strcmp(code, "invalid_token") || (!strcmp(code, "mcp.forbidden_scope") && c->trading))
        {
            c->login_stage = "scope";
            c->revoked = true;
            return false;
        }
    }

    return true;
}

static json_t* contract_args(struct walt_client* c, const char* tool, json_t* contract)
{
    json_t* schema = json_object_get(c->catalog, tool);
    json_t* properties = json_object_get(schema, "properties");
    const char* key = json_object_get(properties, "contractId") ? "contractId" : "contract_id";
    json_t* id = first(contract, "contract_id", "id");
    if (json_is_integer(id) && !strcmp(text(json_object_get(properties, key), "type"), "string"))
    {
        return json_pack("{s:o}", key, json_sprintf("%lld", (long long)json_integer_value(id)));
    }
    return json_pack("{s:O}", key, id);
}

static json_t* list(struct walt_client* c, const char* name, const char* key, json_t* args)
{
    json_t* out = json_array();
    for (int page = 0; out && page < 10; page++)
    {
        json_t* reply = call(c, name, args);
        json_t* items = json_is_array(reply) ? reply : first(reply, key, "items");
        if (!json_is_array(items) || json_array_size(out) + json_array_size(items) > 1024 ||
            json_array_extend(out, items))
        {
            c->incompatible = reply != NULL || c->incompatible;
            json_decref(reply);
            break;
        }
        json_t* next = first(reply, "next_cursor", "nextCursor");
        if (!next || json_is_null(next))
        {
            json_decref(reply);
            return out;
        }
        bool more = json_is_string(next) && json_string_length(next) && !json_object_set(args, "cursor", next);
        json_decref(reply);
        if (!more)
        {
            break;
        }
    }
    json_decref(out);
    return NULL;
}

// Forward only data needed by the numeric projection. Reject unquoted
// fractional amounts instead of silently rounding them through a JSON real.
static json_t* fields(json_t* data, const char* const names[])
{
    if (!json_is_object(data))
    {
        return NULL;
    }
    json_t* out = json_object();
    for (size_t i = 0; out && names[i]; i++)
    {
        json_t* value = json_object_get(data, names[i]);
        if (!value || json_is_null(value))
        {
            continue;
        }
        if ((!json_is_string(value) && !json_is_integer(value)) ||
            json_string_length(value) > 128 || json_object_set(out, names[i], value))
        {
            json_decref(out);
            return NULL;
        }
    }
    return out;
}

static json_t* rows(json_t* data, const char* const names[])
{
    if (!json_is_array(data))
    {
        return NULL;
    }
    json_t* out = json_array();
    size_t i;
    json_t* row;
    json_array_foreach(data, i, row)
    {
        if (json_array_append_new(out, fields(row, names)))
        {
            json_decref(out);
            return NULL;
        }
    }
    return out;
}

// The venue may omit auto_close even when the opening order requested
// protection. Retain only the observed legs and their own expirations.
static json_t* position_rows(json_t* data, const char* const names[])
{
    json_t* out = rows(data, names);
    if (!out)
    {
        return NULL;
    }

    const char* keys[] = {"take_profit", "stop_loss"};
    const char* attributes[] = {"trigger_price", "base_amount", "status", "expires_at_ms", NULL};
    size_t i;
    json_t* row;
    json_array_foreach(data, i, row)
    {
        json_t* protection = json_object_get(row, "auto_close");
        if (!json_is_object(protection))
        {
            continue;
        }

        const char* header[] = {"revision", NULL};
        json_t* projected = fields(protection, header);
        if (!projected || json_object_set_new(json_array_get(out, i), "auto_close", projected))
        {
            json_decref(out);
            return NULL;
        }

        for (size_t j = 0; j < sizeof(keys) / sizeof(keys[0]); j++)
        {
            json_t* leg = json_object_get(protection, keys[j]);
            if (json_is_object(leg) && json_object_set_new(projected, keys[j], fields(leg, attributes)))
            {
                json_decref(out);
                return NULL;
            }
        }
    }

    return out;
}

// Some order responses embed the linked position. Preserve the order id
// and the position id independently even when the latter is nested.
static json_t* order_rows(json_t* data)
{
    const char* fills[] = {"order_id", "position_id", "contract_id", "status", "side", "category", "filled_price",
                           "filled_base_amount", "total_fee_charged", "pnl_quote", "total_fee",
                           "filled_at", "created_at", "pnl_quote_charged", NULL};
    json_t* out = rows(data, fills);
    if (!out)
    {
        return NULL;
    }

    size_t i;
    json_t* order;
    json_array_foreach(data, i, order)
    {
        json_t* embedded = json_object_get(json_object_get(order, "position"), "id");
        if (!embedded || json_is_null(embedded))
        {
            continue;
        }
        json_t* row = json_array_get(out, i);
        json_t* existing = json_object_get(row, "position_id");
        if ((!json_is_integer(embedded) && !json_string_length(embedded)) || json_string_length(embedded) > 128 ||
            (existing && !json_equal(existing, embedded)) || json_object_set(row, "position_id", embedded))
        {
            json_decref(out);
            return NULL;
        }
    }
    return out;
}

// Do not infer the base lot from a price tick, the maintenance rate from
// leverage or a margin floor from a notional. Keep the units distinct.
static bool contract_limits(json_t* entry)
{
    static const char* const names[][6] = {
        {"min_size", "minSize", "min_base_amount", "minBaseAmount", "min_size_base"},
        {"step_size", "stepSize", "base_amount_step", "baseAmountStep"},
        {"min_notional", "minNotional", "min_notional_quote", "minNotionalQuote"},
        {"min_margin_quote", "minMarginQuote", "min_margin", "minMargin", "min_size_quote"},
        {"max_margin_quote", "max_size_quote"},
        {"max_leverage", "maxLeverage"},
        {"maintenance_margin_rate", "maintenanceMarginRate"},
        {"tick_size", "tickSize"},
        // Perps deducts notional * taker_fee_pct from the committed amount.
        // Despite the suffix the value in the sizing formula is a fraction.
        {"taker_fee_rate", "takerFeeRate", "taker_fee_pct"},
        {"tpsl_buffer_pct"},
        {"size_decimals"},
    };
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++)
    {
        const char* key = names[i][0];
        int64_t previous = -1;
        for (size_t j = 0; names[i][j]; j++)
        {
            json_t* raw = json_object_get(entry, names[i][j]);
            if (!raw || json_is_null(raw))
            {
                continue;
            }
            json_t* number = json_is_integer(raw) ? json_sprintf("%lld", (long long)json_integer_value(raw)) : json_incref(raw);
            int64_t units;
            bool zero_allowed = !strcmp(key, "taker_fee_rate") || !strcmp(key, "tpsl_buffer_pct") ||
                                !strcmp(key, "size_decimals");
            bool ok = market_units(number, &units) && (units || zero_allowed) &&
                      (previous < 0 || units == previous) &&
                      (strcmp(key, "taker_fee_rate") || units <= 10000000) &&
                      (strcmp(key, "size_decimals") || (units <= 800000000 && units % 100000000 == 0)) &&
                      (strcmp(key, "maintenance_margin_rate") || units < 100000000) &&
                      (strcmp(key, "max_leverage") || units >= 100000000) &&
                      !json_object_set(entry, key, number);
            json_decref(number);
            if (!ok)
            {
                return false;
            }
            previous = units;
        }
    }
    return !json_is_null(json_object_get(entry, "taker_fee_pct"));
}

static json_t* project(json_t* ready, json_t* balance, json_t* contracts, json_t* selected,
                       json_t* rate, json_t* orders, json_t* positions, json_t* results)
{
    const char* accounts[] = {"type", "asset", "currency", "available", "available_balance", "balance", NULL};
    const char* specs[] = {"contract_id", "id", "contract_name", "name", "max_leverage", "min_margin_quote",
                           "min_size", "step_size", "min_notional", "maintenance_margin_rate", "tick_size", "taker_fee_rate",
                           "max_margin_quote", "size_decimals", "tpsl_buffer_pct", NULL};
    const char* prices[] = {"contract_id", "contractId", "price", "rate", "mark_price", "timestamp", "timestamp_ms", "candle_interval", NULL};
    const char* exposure[] = {"id", "contract_name", "status", "side", "value_base", "avg_entry_price",
                              "funding_paid_quote", "notional_quote", NULL};
    const char* totals[] = {"net_pnl_quote", "net_result_quote", "total_fee_quote", "funding_paid_quote", "daily_loss_quote", NULL};

    json_t* snapshot = json_pack("{s:{s:b,s:I},s:o,s:o,s:o,s:o,s:o,s:o,s:o}",
                                 "readiness", "ready", json_is_true(json_object_get(ready, "ready")),
                                 "issues", (json_int_t)json_array_size(json_object_get(ready, "issues")),
                                 "accounts", rows(json_object_get(balance, "accounts"), accounts),
                                 "contracts", rows(contracts, specs), "contract", fields(selected, specs),
                                 "rate", rate ? fields(rate, prices) : json_object(),
                                 "orders", order_rows(orders), "positions", position_rows(positions, exposure),
                                 "results", fields(results, totals));
    if (json_object_get(selected, "taker_fee_pct") &&
        json_object_set_new(json_object_get(snapshot, "contract"), "wallet_amount", json_true()))
    {
        json_decref(snapshot);
        return NULL;
    }
    return snapshot;
}

static json_t* check_readiness(struct walt_client* c, json_t* empty)
{
    c->incompatible = false;
    c->ready_to_trade = false;
    if (!empty || !walt_authorize(c) || !discover_tools(c))
    {
        return NULL;
    }

    c->login_stage = "guide";
    json_t* guide = call(c, "perps_guide", empty);
    bool instructed = json_object_size(guide) || json_string_length(guide);
    // Walt's standard guide requires confirmation. Accept a machine-readable
    // opt-in only when there are no other instructions to interpret.
    c->autonomous = c->autonomous && json_object_size(guide) == 2 &&
                    json_is_true(json_object_get(guide, "autonomousExecutionAllowed")) &&
                    json_is_false(json_object_get(guide, "requiresUserConfirmation"));
    json_decref(guide);
    if (!instructed)
    {
        return NULL;
    }

    c->login_stage = "readiness";
    json_t* ready = call(c, "perps_readiness", empty);
    if (!readiness(c, ready))
    {
        json_decref(ready);
        return NULL;
    }

    c->ready_to_trade = !c->monitor_only && c->allow_trading && c->trading && json_is_true(json_object_get(ready, "ready")) &&
                        !json_array_size(json_object_get(ready, "issues")) &&
                        json_is_object(json_object_get(c->catalog, "perps_prepare_order_place")) &&
                        json_is_object(json_object_get(c->catalog, "perps_execute_operation"));
    return ready;
}

bool walt_verify_access(struct walt_client* c)
{
    json_t* empty = json_object();
    c->lost_session = false;
    json_t* ready = check_readiness(c, empty);
    if (!ready && c->lost_session && c->authorized && !c->revoked && !c->restricted)
    {
        // Only repeat MCP reads. Never exchange an authorization code twice.
        c->lost_session = false;
        ready = check_readiness(c, empty);
    }

    // A verified account may be temporarily unable to place orders. Every
    // preparation and execution still requires a positive trade_grant().
    bool verified = ready && (!c->trading || c->allow_trading) && !c->incompatible &&
                    c->authorized && !c->revoked && !c->restricted && c->expiry > time(NULL);
    if (verified)
    {
        c->login_stage = c->trading && !c->ready_to_trade ? "limited" : "connected";
    }
    else if (c->restricted)
    {
        c->login_stage = "restricted";
    }
    else if (c->authorized && c->revoked)
    {
        c->login_stage = "scope";
    }
    json_decref(ready);
    json_decref(empty);
    return verified;
}

json_t* walt_candles(struct walt_client* c, json_t* arguments)
{
    return call(c, "perps_candles", arguments);
}

static json_t* catalogue(struct walt_client* c, const char* symbol);

json_t* walt_universe(struct walt_client* c, const char** error)
{
    json_t* empty = json_object();
    json_t* ready = check_readiness(c, empty);
    json_t* overview = ready ? call(c, "perps_market_overview", empty) : NULL;
    json_t* contracts = overview ? catalogue(c, NULL) : NULL;
    json_t* projected = walt_market_quotes(contracts, overview, error);

    json_decref(contracts);
    json_decref(overview);
    json_decref(ready);
    json_decref(empty);
    return projected;
}

json_t* walt_closed_positions(struct walt_client* c)
{
    const char* names[] = {"id", "contract_id", "contract_name", "status", "side", "value_base",
                           "avg_entry_price", "margin_quote", "funding_paid_quote", "leverage",
                           "closed_at", "updated_at", "created_at", NULL};
    json_t* schema = json_object_get(c->catalog, "perps_list_positions");
    json_t* filter = json_object_get(json_object_get(schema, "properties"), "statuses");
    json_t* args = filter ? json_pack("{s:[s]}", "statuses", "closed") : json_object();
    json_t* positions = args ? list(c, "perps_list_positions", "positions", args) : NULL;
    json_t* result = positions ? rows(positions, names) : NULL;

    json_decref(positions);
    json_decref(args);
    return result;
}

static json_t* catalogue(struct walt_client* c, const char* symbol)
{
    const char* name = "perps_list_contracts";
    json_t* props = json_object_get(json_object_get(c->catalog, name), "properties");
    bool filter = symbol && *symbol && json_object_get(props, "symbols");
    json_t* args = filter ? json_pack("{s:[s]}", "symbols", symbol) : json_object();
    json_t* contracts = args ? list(c, name, "contracts", args) : NULL;
    json_decref(args);
    return contracts;
}

static json_t* signal_once(struct walt_client* c, const json_t* plan)
{
    json_t* empty = json_object();
    json_t* ready = check_readiness(c, empty);
    json_t* overview = ready ? call(c, "perps_market_overview", empty) : NULL;
    json_t* contracts = overview ? catalogue(c, text(plan, "symbol")) : NULL;
    size_t i;
    json_t* entry;
    json_array_foreach(contracts, i, entry)
    {
        if (!contract_limits(entry))
        {
            json_object_set_new(entry, "active", json_false());
        }
    }
    json_t* result = contracts ? walt_select_signal(c, plan, contracts, overview) : NULL;
    json_decref(contracts);
    json_decref(overview);
    json_decref(ready);
    json_decref(empty);
    return result;
}

json_t* walt_signal(struct walt_client* c, const json_t* plan)
{
    c->lost_session = false;
    json_t* result = signal_once(c, plan);
    if (!result && c->lost_session && !c->revoked && !c->restricted)
    {
        c->lost_session = false;
        result = signal_once(c, plan);
    }
    return result;
}

// Walt reports pending, processing and processed as in flight. A partial
// fill is final. SL and TP belong to positions until they actually fill.
static bool active_orders(json_t* output, json_t* records, json_t* contract, json_t* latest)
{
    const char* attributes[] = {"order_id", "category", "status", "side", "type", "price", "base_amount",
                                "filled_base_amount", "filled_price", "leverage", "margin", "margin_quote", NULL};
    json_t* id = first(contract, "contract_id", "id");
    json_t* name = first(contract, "contract_name", "name");
    size_t i;
    json_t* order;
    // Status changes can move a record across a cursor boundary. Only
    // count its last observed state, including a terminal state.
    json_array_foreach(records, i, order)
    {
        const char* key = text(order, "order_id");
        if (*key && (strlen(key) > 128 || json_object_set(latest, key, order)))
        {
            return false;
        }
    }

    json_array_foreach(records, i, order)
    {
        const char* key = text(order, "order_id");
        if (*key && json_object_get(latest, key) != order)
        {
            continue;
        }
        const char* status = text(order, "status");
        if (!strcmp(status, "filled") || !strcmp(status, "partially_filled") ||
            !strcmp(status, "failed") || !strcmp(status, "canceled"))
        {
            continue;
        }
        json_t* reported = first(order, "contract_id", "contractId");
        json_t* symbol = json_object_get(order, "contract_name");
        if ((strcmp(status, "pending") && strcmp(status, "processing") && strcmp(status, "processed")) ||
            (reported && !json_equal(reported, id)) || (symbol && !json_equal(symbol, name)) ||
            json_array_size(output) >= 1024)
        {
            return false;
        }
        json_t* item = fields(order, attributes);
        bool ok = item && !json_object_set(item, "contract_id", id) && !json_object_set(item, "contract_name", name) &&
                  !json_array_append(output, item);
        json_decref(item);
        if (!ok)
        {
            return false;
        }
    }
    return true;
}

static bool orders_for_contract(struct walt_client* c, json_t* output, json_t* contract)
{
    json_t* schema = json_object_get(c->catalog, "perps_list_orders");
    json_t* properties = json_object_get(schema, "properties");
    json_t* filter = contract_args(c, "perps_list_orders", contract);
    if (!filter)
    {
        return false;
    }
    if (!strcmp(text(json_object_get(properties, "statuses"), "type"), "array") &&
        json_object_set_new(filter, "statuses", json_pack("[s,s,s]", "pending", "processing", "processed")))
    {
        json_decref(filter);
        return false;
    }

    json_t* orders = list(c, "perps_list_orders", "orders", filter);
    json_decref(filter);
    json_t* latest = json_object();
    bool ok = orders && latest && active_orders(output, orders, contract, latest);
    json_decref(latest);
    if (orders && !ok)
    {
        c->incompatible = true;
    }
    json_decref(orders);
    return ok;
}

static json_t* orders_once(struct walt_client* c, const char* symbol)
{
    json_t* empty = json_object();
    json_t* ready = check_readiness(c, empty);
    json_t* contracts = ready ? list(c, "perps_list_contracts", "contracts", empty) : NULL;
    json_decref(ready);
    json_decref(empty);
    if (!contracts)
    {
        return NULL;
    }

    // perps_list_orders is scoped to one contract. Bound the number of
    // independent calls instead of silently checking only the first page.
    enum
    {
        MAX_ORDER_MARKETS = 12
    };

    if (!*symbol && json_array_size(contracts) > MAX_ORDER_MARKETS)
    {
        json_decref(contracts);
        return json_pack("{s:s}", "error", "symbol_required");
    }

    json_t* answer = NULL;
    json_t* orders = json_array();
    json_t* markets = json_array();
    if (!orders || !markets)
    {
        goto done;
    }
    json_t* contract;
    size_t i;
    json_array_foreach(contracts, i, contract)
    {
        json_t* name = first(contract, "contract_name", "name");
        json_t* id = first(contract, "contract_id", "id");
        if (!json_string_length(name) || json_string_length(name) > 64 ||
            (!json_is_integer(id) && !json_string_length(id)) || json_string_length(id) > 128)
        {
            c->incompatible = true;
            goto done;
        }
        if (*symbol && strcmp(symbol, json_string_value(name)))
        {
            continue;
        }
        if ((*symbol && json_array_size(markets)) ||
            json_array_append_new(markets, json_pack("{s:O,s:O}", "contract_name", name, "contract_id", id)) ||
            !orders_for_contract(c, orders, contract))
        {
            goto done;
        }
    }
    if (!json_array_size(markets))
    {
        c->incompatible = true;
        goto done;
    }
    answer = json_pack("{s:{s:O,s:O},s:b}", "snapshot", "orders", orders, "contracts", markets, "trade", c->trading);
done:
    json_decref(markets);
    json_decref(orders);
    json_decref(contracts);
    return answer;
}

json_t* walt_orders(struct walt_client* c, const char* symbol)
{
    c->lost_session = false;
    json_t* result = orders_once(c, symbol);
    if (!result && c->lost_session && !c->revoked && !c->restricted)
    {
        c->lost_session = false;
        result = orders_once(c, symbol);
    }
    return result;
}

// Result totals are scoped to this request. A seven-day default or a null
// funding result cannot be used to pass the owner's daily loss check.
static json_t* day_results(struct walt_client* c)
{
    const char* tool = "perps_trade_results";
    json_t* props = json_object_get(json_object_get(c->catalog, tool), "properties");
    bool daily = json_object_get(props, "days") != NULL;
    json_t* args = daily ? json_pack("{s:i}", "days", 1) : json_object();
    if (json_object_get(props, "tradesLimit") && json_object_set_new(args, "tradesLimit", json_integer(0)))
    {
        json_decref(args);
        return NULL;
    }

    json_t* result = args ? call(c, tool, args) : NULL;
    json_decref(args);
    if (!result || !daily)
    {
        return result;
    }

    json_t* totals = json_object_get(result, "totals");
    json_t* net = json_object_get(totals, "result_after_fees_and_funding");
    if (json_is_integer(net))
    {
        net = json_sprintf("%lld", (long long)json_integer_value(net));
    }
    else
    {
        json_incref(net);
    }
    const char* value = json_string_value(net);
    json_t* funding = json_object_get(totals, "funding");
    json_t* out = json_object();
    if (value && *value && (!funding || json_is_integer(funding) || json_string_length(funding)))
    {
        const char* magnitude = value + (*value == '-');
        size_t whole = strspn(magnitude, "0123456789");
        const char* tail = magnitude + whole;
        size_t places = *tail == '.' ? strspn(tail + 1, "0123456789") : 0;
        if (whole && whole <= 14 && (!*tail || (places && places <= 12 && !tail[places + 1])) &&
            (json_object_set(out, "net_result_quote", net) ||
             json_object_set_new(out, "daily_loss_quote", json_string(*value == '-' ? magnitude : "0"))))
        {
            json_decref(out);
            out = NULL;
        }
    }
    json_decref(net);
    json_decref(result);
    return out;
}

static bool matching_contract(json_t* response, json_t* selected)
{
    json_t* id = first(selected, "contract_id", "id");
    json_t* snake = json_object_get(response, "contract_id");
    json_t* camel = json_object_get(response, "contractId");
    json_t* market = json_object_get(response, "market_id");
    json_t* expected = json_object_get(selected, "market_id");
    return id && (!snake || json_equal(snake, id)) && (!camel || json_equal(camel, id)) &&
           (!market || !expected || json_equal(market, expected));
}

static json_int_t current_ms(void)
{
    struct timespec clock;
    return clock_gettime(CLOCK_REALTIME, &clock) ? 0 : (json_int_t)clock.tv_sec * 1000 + clock.tv_nsec / 1000000;
}

static bool matching_series(json_t* candles, json_t* selected, json_t* rate)
{
    json_t* series = json_object_get(candles, "market_id");
    json_t* quoted = json_object_get(rate, "market_id");
    return ((json_is_integer(series) && json_integer_value(series) >= 0) || json_string_length(series)) &&
           (!quoted || json_equal(series, quoted)) && matching_contract(candles, selected);
}

static json_t* candle_price(json_t* bar)
{
    json_t* price = json_object_get(bar, "c");
    int64_t open;
    int64_t high;
    int64_t low;
    int64_t close;
    if (!market_units(json_object_get(bar, "o"), &open) ||
        !market_units(json_object_get(bar, "h"), &high) ||
        !market_units(json_object_get(bar, "l"), &low) ||
        !market_units(price, &close) ||
        low <= 0 || open < low || open > high || close < low || close > high)
    {
        return NULL;
    }

    return price;
}

// market_id identifies a price series and need not equal contract_id.
// The start of the still-forming candle is a conservative lower bound
// on the observation time. Never substitute the time of receipt.
static bool confirm_minute(json_t* selected, json_t* rate, json_t* candles, json_int_t server)
{
    json_int_t now = current_ms();
    if (!server || !now)
    {
        return false;
    }
    json_t* series = json_object_get(rate, "market_id");
    json_t* bars = json_object_get(candles, "candles");
    size_t count = json_array_size(bars);
    json_t* bar = count ? json_array_get(bars, count - 1) : NULL;
    json_int_t start = walt_time_ms(json_object_get(bar, "t"));
    int64_t quote;
    int64_t close;
    if (server < now - 10000 || server > now + 2000 ||
        !series || !matching_series(candles, selected, rate) ||
        strcmp(text(candles, "interval"), "1m") || count > 2 ||
        start != server - server % 60000 || start != now - now % 60000 ||
        !market_units(candle_price(bar), &close) ||
        !market_units(json_object_get(rate, "rate"), &quote) || quote != close)
    {
        return false;
    }
    return !json_object_set_new(rate, "candle_interval", json_string("1m")) &&
           !json_object_set_new(rate, "timestamp_ms", json_integer(start));
}

static json_t* quote_candles(struct walt_client* c, json_t* selected, const char* interval, int limit)
{
    json_t* schema = json_object_get(c->catalog, "perps_candles");
    json_t* props = json_object_get(schema, "properties");
    json_t* options = json_object_get(json_object_get(props, "interval"), "enum");
    size_t i;
    json_t* option;
    bool supported = !options;
    json_array_foreach(options, i, option)
    {
        const char* value = json_string_value(option);
        if (value && !strcmp(value, interval))
        {
            supported = true;
            break;
        }
    }
    if (!supported || !schema)
    {
        return NULL;
    }

    json_t* args = contract_args(c, "perps_candles", selected);
    bool valid = !json_object_set_new(args, "interval", json_string(interval)) &&
                 (!json_object_get(props, "limit") || !json_object_set_new(args, "limit", json_integer(limit))) &&
                 compatible(schema, args);
    json_t* candles = valid ? call(c, "perps_candles", args) : NULL;
    json_decref(args);
    return candles;
}

static json_t* closed_quote(json_t* selected, json_t* rate, json_t* candles,
                            const char* interval, int width, json_int_t requested_ms)
{
    if (strcmp(text(candles, "interval"), interval) || !matching_series(candles, selected, rate))
    {
        return NULL;
    }

    json_int_t now = current_ms();
    json_int_t after = now - now % width;
    json_t* bars = json_object_get(candles, "candles");
    json_int_t previous = 0;
    json_t* latest = NULL;
    json_int_t close = 0;
    size_t i;
    json_t* bar;
    if (json_array_size(bars) > 200)
    {
        return NULL;
    }
    json_array_foreach(bars, i, bar)
    {
        json_int_t start = walt_time_ms(json_object_get(bar, "t"));
        json_t* price = candle_price(bar);
        if (!price || start <= previous || start % width || start > after)
        {
            return NULL;
        }
        previous = start;
        // A forming candle might close while the network reads are in
        // flight. Only accept a bar already closed when we requested it.
        if (start + width <= requested_ms && now - (start + width) <= 2 * width)
        {
            latest = price;
            close = start + width;
        }
    }

    return latest ? json_pack("{s:O,s:I,s:s}", "price", latest, "close_ms", close, "interval", interval) : NULL;
}

static bool quote_read_allowed(struct walt_client* c)
{
    return !c->lost_session && !c->restricted && !c->revoked;
}

static json_int_t server_time(json_t* reply)
{
    if (!json_is_object(reply))
    {
        return walt_time_ms(reply);
    }

    const char* keys[] = {"time", "result", "server_time", "serverTime", "timestamp_ms", "timestamp", NULL};
    json_int_t time = 0;
    for (size_t i = 0; keys[i]; i++)
    {
        json_t* item = json_object_get(reply, keys[i]);
        if (!item)
        {
            continue;
        }
        json_int_t stamp = walt_time_ms(item);
        if (!stamp || (time && time != stamp))
        {
            return 0;
        }
        time = stamp;
    }

    return time;
}

static bool canonical_quote_time(json_t* rate)
{
    json_t* millis = json_object_get(rate, "timestamp_ms");
    json_t* timestamp = json_object_get(rate, "timestamp");
    if (!millis && !timestamp)
    {
        return true;
    }
    json_int_t stamp = walt_time_ms(millis ? millis : timestamp);
    if (!stamp || (millis && timestamp && stamp != walt_time_ms(timestamp)))
    {
        return false;
    }

    json_object_del(rate, "timestamp");
    return !json_object_set_new(rate, "timestamp_ms", json_integer(stamp));
}

static json_t* latest_quote(struct walt_client* c, json_t* selected, json_t** reference)
{
    json_t* prices = contract_args(c, "perps_latest_rate", selected);
    if (!prices)
    {
        return NULL;
    }

    bool compact = json_object_get(selected, "taker_fee_pct") || json_object_get(selected, "min_size_quote");
    json_t* time_tool = json_object_get(c->catalog, "get_server_time");
    json_t* empty = json_object();
    json_t* rate = NULL;
    // Keep latest_rate as the last price read before preparation. Refresh
    // the whole read once if the minute or mark changed between calls.
    for (int attempt = 0; empty && attempt < 2; attempt++)
    {
        json_t* clock = compact && compatible(time_tool, empty) ? call(c, "get_server_time", empty) : NULL;
        json_int_t server = server_time(clock);
        json_decref(clock);
        json_int_t requested_ms = current_ms();
        json_t* candles = compact && quote_read_allowed(c) && (server || reference)
                              ? quote_candles(c, selected, "1m", reference ? 2 : 1)
                              : NULL;
        if (quote_read_allowed(c))
        {
            rate = call(c, "perps_latest_rate", prices);
            if (json_is_null(rate))
            {
                json_decref(rate);
                rate = NULL;
            }
        }
        json_t* price = json_object_get(rate, "price");
        json_t* value = json_object_get(rate, "rate");
        int64_t a;
        int64_t b;
        if ((rate && (!json_is_object(rate) || !matching_contract(rate, selected))) ||
            (price && value && (!market_units(price, &a) || !market_units(value, &b) || a != b)) ||
            json_object_get(rate, "candle_interval"))
        {
            json_decref(candles);
            json_decref(rate);
            rate = NULL;
            break;
        }
        bool valid_time = canonical_quote_time(rate);
        bool dated = valid_time && (json_object_get(rate, "timestamp_ms") || confirm_minute(selected, rate, candles, server));
        json_int_t stamp = walt_time_ms(first(rate, "timestamp_ms", "timestamp"));
        json_int_t now = current_ms();
        int64_t amount;
        bool fresh = dated && now && stamp >= now - 60000 && stamp <= now + 2000 &&
                     market_units(first(rate, "price", "rate"), &amount) && amount > 0;
        bool retry = rate && !dated && candles && quote_read_allowed(c) && attempt == 0;
        if (!retry && reference && compact && !fresh && quote_read_allowed(c))
        {
            *reference = closed_quote(selected, rate, candles, "1m", 60000, requested_ms);
            if (!*reference)
            {
                requested_ms = current_ms();
                json_t* history = quote_candles(c, selected, "15m", 2);
                *reference = closed_quote(selected, rate, history, "15m", 900000, requested_ms);
                json_decref(history);
            }
        }
        json_decref(candles);
        if (!valid_time && !retry)
        {
            json_decref(rate);
            rate = NULL;
        }
        if (!retry)
        {
            break;
        }
        json_decref(rate);
        rate = NULL;
    }
    json_decref(empty);
    json_decref(prices);
    if (!quote_read_allowed(c))
    {
        json_decref(rate);
        rate = NULL;
        if (reference)
        {
            json_decref(*reference);
            *reference = NULL;
        }
    }
    return rate;
}

static json_t* read_once(struct walt_client* c, const char* symbol, bool with_reference)
{
    json_t* empty = json_object();
    json_t* ready = check_readiness(c, empty);
    json_t* balance = ready ? call(c, "balance_get", empty) : NULL;
    json_t* contracts = balance ? catalogue(c, symbol) : NULL;
    json_object_clear(empty);

    json_t* selected = NULL;
    size_t i;
    json_t* contract;
    json_array_foreach(contracts, i, contract)
    {
        const char* name = text(contract, "contract_name");
        if (!*name)
        {
            name = text(contract, "name");
        }
        if (!strcmp(name, symbol))
        {
            if (selected || !contract_limits(contract) || json_is_false(json_object_get(contract, "active")))
            {
                selected = NULL;
                break;
            }
            selected = contract;
        }
    }

    json_t* filter = selected ? contract_args(c, "perps_list_orders", selected) : NULL;
    json_t* orders = filter ? list(c, "perps_list_orders", "orders", filter) : NULL;
    json_t* positions = orders ? list(c, "perps_list_positions", "positions", empty) : NULL;
    json_object_clear(empty);
    json_t* results = positions ? day_results(c) : NULL;
    json_t* reference = NULL;
    json_t* rate = results ? latest_quote(c, selected, with_reference ? &reference : NULL) : NULL;
    json_t* answer = NULL;
    if (results && json_is_object(balance) && (json_is_object(rate) || reference))
    {
        answer = project(ready, balance, contracts, selected, rate, orders, positions, results);
        if (reference && json_object_set(answer, "reference_rate", reference))
        {
            json_decref(answer);
            answer = NULL;
        }
        if (!answer)
        {
            c->incompatible = true;
        }
    }
    if (contracts && !selected)
    {
        c->incompatible = true;
    }

    json_decref(results);
    json_decref(positions);
    json_decref(orders);
    json_decref(filter);
    json_decref(rate);
    json_decref(reference);
    json_decref(contracts);
    json_decref(balance);
    json_decref(ready);
    json_decref(empty);
    return answer;
}

json_t* walt_read(struct walt_client* c, const char* symbol, bool with_reference)
{
    c->lost_session = false;
    json_t* result = read_once(c, symbol, with_reference);
    if (!result && c->lost_session && !c->revoked && !c->restricted)
    {
        c->lost_session = false;
        result = read_once(c, symbol, with_reference);
    }
    return result;
}

static bool trade_grant(struct walt_client* c)
{
    return !c->monitor_only && c->allow_trading && c->ready_to_trade && c->authorized && c->trading &&
           !c->revoked && !c->restricted && !c->incompatible && !c->lost_session && c->expiry > time(NULL);
}

// Walt's amount includes the entry fee. Only the matching risk calculation
// may select this wire format. Never infer the amount from the catalog alone.
static json_t* wallet_order(json_t* arguments)
{
    json_t* contract = json_object_get(arguments, "contractId");
    const char* side = text(arguments, "side");
    json_int_t leverage = json_integer_value(json_object_get(arguments, "leverage"));
    int64_t amount;
    int64_t price;
    int64_t target;
    int64_t stop;
    if (json_object_size(arguments) != 7 || !json_is_integer(contract) || json_integer_value(contract) < 0 ||
        leverage < 1 || !market_units(json_object_get(arguments, "margin"), &amount) || amount <= 0 ||
        !market_units(json_object_get(arguments, "price"), &price) || price <= 0 ||
        !market_units(json_object_get(arguments, "takeProfit"), &target) || target <= 0 ||
        !market_units(json_object_get(arguments, "stopLoss"), &stop) || stop <= 0 ||
        !((!strcmp(side, "long") && stop < price && price < target) ||
          (!strcmp(side, "short") && target < price && price < stop)))
    {
        return NULL;
    }

    return json_pack("{s:O,s:s,s:s,s:I,s:O,s:O,s:{s:{s:O},s:{s:O}}}",
                     "contractId", contract, "type", "market", "side", side, "leverage", leverage,
                     "price", json_object_get(arguments, "price"), "amount", json_object_get(arguments, "margin"),
                     "autoClose", "takeProfit", "priceQuote", json_object_get(arguments, "takeProfit"),
                     "stopLoss", "priceQuote", json_object_get(arguments, "stopLoss"));
}

static bool supported_value(json_t* schema, json_t* value)
{
    json_t* constant = json_object_get(schema, "const");
    if (constant && !json_equal(constant, value))
    {
        return false;
    }

    json_t* choices = json_object_get(schema, "enum");
    if (!choices)
    {
        return true;
    }
    size_t i;
    json_t* option;
    json_array_foreach(choices, i, option)
    {
        if (json_equal(option, value))
        {
            return true;
        }
    }
    return false;
}

static bool wallet_schema(struct walt_client* c, json_t* order)
{
    json_t* schema = json_object_get(c->catalog, "perps_prepare_order_place");
    json_t* fields = json_object_get(schema, "properties");
    json_t* protection = json_object_get(fields, "autoClose");
    json_t* legs = json_object_get(protection, "properties");
    json_t* close = json_object_get(order, "autoClose");
    json_t* execute = json_object_get(c->catalog, "perps_execute_operation");
    json_t* summary = json_object_get(json_object_get(execute, "properties"), "summary");
    return !strcmp(text(summary, "type"), "string") && compatible(schema, order) &&
           supported_value(json_object_get(fields, "type"), json_object_get(order, "type")) &&
           supported_value(json_object_get(fields, "side"), json_object_get(order, "side")) &&
           compatible(protection, close) &&
           compatible(json_object_get(legs, "takeProfit"), json_object_get(close, "takeProfit")) &&
           compatible(json_object_get(legs, "stopLoss"), json_object_get(close, "stopLoss"));
}

json_t* walt_prepare(struct walt_client* c, json_t* arguments, bool wallet_amount)
{
    if (!trade_grant(c))
    {
        c->incompatible = true;
        return NULL;
    }

    if (wallet_amount)
    {
        json_t* order = wallet_order(arguments);
        if (!order || !wallet_schema(c, order))
        {
            json_decref(order);
            c->incompatible = true;
            return NULL;
        }
        json_t* response = call(c, "perps_prepare_order_place", order);
        json_decref(order);
        return response;
    }

    if (json_object_get(arguments, "positionId"))
    {
        return call(c, "perps_prepare_auto_close_set", arguments);
    }
    return call(c, "perps_prepare_order_place", arguments);
}

static bool preview_valid(struct walt_client* c)
{
    struct timespec now;
    return trade_grant(c) && c->prepared && c->preview_job && !clock_gettime(CLOCK_REALTIME, &now) &&
           c->preview_until > (json_int_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

json_t* walt_inspect(struct walt_client* c, json_t* arguments, bool wallet_amount)
{
    json_t* result = json_object_get(c->prepared, "result");
    if (!preview_valid(c) || !*text(result, "intentId") || !json_is_true(json_object_get(result, "requiresConfirmation")) ||
        wallet_amount != json_is_true(json_object_get(c->prepared, "wallet_amount")) ||
        !json_equal(arguments, json_object_get(c->prepared, "arguments")))
    {
        return NULL;
    }

    json_t* args = json_pack("{s:O}", "intentId", json_object_get(result, "intentId"));
    json_t* response = call(c, "perps_get_trading_intent", args);
    json_decref(args);
    if (!json_equal(json_object_get(response, "intentId"), json_object_get(result, "intentId")))
    {
        json_decref(response);
        return NULL;
    }
    return response;
}

static json_t* execution_args(struct walt_client* c, bool automatic)
{
    json_t* result = json_object_get(c->prepared, "result");
    if (!preview_valid(c) || !*text(result, "confirmationToken") ||
        json_is_true(json_object_get(result, "requiresConfirmation")) ||
        (automatic && (!c->allow_auto || !c->autonomous || !c->prepared_auto)))
    {
        return NULL;
    }

    // The summary is an opaque part of the one-shot capability. Keep it
    // byte-for-byte, even if the UI shows locally calculated details too.
    return json_pack("{s:O,s:O}", "summary", json_object_get(result, "summary"),
                     "confirmationToken", json_object_get(result, "confirmationToken"));
}

bool walt_executable(struct walt_client* c, bool automatic)
{
    json_t* args = execution_args(c, automatic);
    bool ok = compatible(json_object_get(c->catalog, "perps_execute_operation"), args);
    json_decref(args);
    if (!ok)
    {
        return false;
    }

    json_t* arguments = json_object_get(c->prepared, "arguments");
    if (json_is_true(json_object_get(c->prepared, "wallet_amount")))
    {
        json_t* order = wallet_order(arguments);
        bool valid = !automatic && order && wallet_schema(c, order);
        json_decref(order);
        return valid;
    }
    const char* prepare = json_object_get(arguments, "positionId") ? "perps_prepare_auto_close_set" : "perps_prepare_order_place";
    return compatible(json_object_get(c->catalog, prepare), arguments);
}

static json_t* order_id(json_t* response)
{
    json_t* id = first(response, "order_id", "orderId");
    json_t* nested = json_object_get(response, "order");
    if (!id)
    {
        id = first(nested, "order_id", "orderId");
    }
    if (json_is_integer(id) && json_integer_value(id) > 0)
    {
        return json_sprintf("%lld", (long long)json_integer_value(id));
    }

    const char* value = json_string_value(id);
    if (value && *value && json_string_length(id) <= 128 &&
        strspn(value, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:") == json_string_length(id))
    {
        return json_incref(id);
    }
    return NULL;
}

json_t* walt_execute(struct walt_client* c, bool automatic)
{
    json_t* args = walt_executable(c, automatic) ? execution_args(c, automatic) : NULL;
    json_decref(c->prepared);
    c->prepared = NULL;
    c->preview_job = 0;
    c->preview_until = 0;
    c->prepared_auto = false;

    // A transport acknowledgement is not proof of a fill. Only the subsequent
    // order and position reads settle the durable intent. Never retry this RPC.
    if (!args)
    {
        return NULL;
    }
    json_t* response = call(c, "perps_execute_operation", args);
    json_decref(args);
    json_t* id = order_id(response);
    json_decref(response);
    return id;
}
