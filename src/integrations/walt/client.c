#include "integrations/walt/client.h"

#include <string.h>

static const char* text(json_t* data, const char* name)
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

    struct http_request request = {
        .url = c->endpoint,
        .mcp = true,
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
    json_decref(c->catalog);
    c->catalog = json_object();
    c->session[0] = 0;
    c->request_id = 0;
    json_t* params = json_pack("{s:s,s:{},s:{s:s,s:s}}", "protocolVersion", "2025-11-25",
                               "capabilities", "clientInfo", "name", "Atlas", "version", "1.0");
    json_t* init = rpc(c, "initialize", params);
    json_decref(params);
    bool ok = c->catalog && !strcmp(text(init, "protocolVersion"), "2025-11-25") &&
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
        data = json_loads(raw, JSON_REJECT_DUPLICATES, NULL);
        if (!data && *raw && !strcmp(name, "perps_guide"))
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
    if (!json_is_array(issues))
    {
        c->incompatible = true;
        return false;
    }
    size_t i;
    json_t* issue;
    json_array_foreach(issues, i, issue)
    {
        const char* code = json_is_string(issue) ? json_string_value(issue) : text(issue, "code");
        if (strstr(code, "region") || strstr(code, "jurisdiction"))
        {
            c->restricted = true;
            return false;
        }
        if (!strcmp(code, "mcp.forbidden_scope") && c->trading)
        {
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

static json_t* project(json_t* ready, json_t* balance, json_t* contracts, json_t* selected,
                       json_t* rate, json_t* orders, json_t* positions, json_t* results)
{
    const char* accounts[] = {"type", "asset", "currency", "available", "available_balance", "balance", NULL};
    const char* specs[] = {"contract_id", "id", "contract_name", "name", "max_leverage", "min_margin_quote",
                           "min_margin", "tick_size", "taker_fee_rate", NULL};
    const char* prices[] = {"contract_id", "contractId", "price", "rate", "mark_price", "timestamp", "timestamp_ms", NULL};
    const char* fills[] = {"order_id", "position_id", "contract_id", "status", "filled_price",
                           "filled_base_amount", "total_fee_charged", "pnl_quote", NULL};
    const char* exposure[] = {"id", "contract_name", "status", "side", "value_base", "avg_entry_price",
                              "funding_paid_quote", "notional_quote", NULL};
    const char* totals[] = {"net_pnl_quote", "net_result_quote", "total_fee_quote", "funding_paid_quote", "daily_loss_quote", NULL};

    return json_pack("{s:{s:b,s:I},s:o,s:o,s:o,s:o,s:o,s:o,s:o}",
                     "readiness", "ready", json_is_true(json_object_get(ready, "ready")),
                     "issues", (json_int_t)json_array_size(json_object_get(ready, "issues")),
                     "accounts", rows(json_object_get(balance, "accounts"), accounts),
                     "contracts", rows(contracts, specs), "contract", fields(selected, specs),
                     "rate", fields(rate, prices), "orders", rows(orders, fills), "positions", position_rows(positions, exposure),
                     "results", fields(results, totals));
}

static json_t* read_once(struct walt_client* c, const char* symbol)
{
    c->incompatible = false;
    if (!walt_authorize(c) || !discover_tools(c))
    {
        return NULL;
    }

    json_t* empty = json_object();
    json_t* guide = call(c, "perps_guide", empty);
    bool instructed = json_object_size(guide) || json_string_length(guide);
    json_t* ready = instructed ? call(c, "perps_readiness", empty) : NULL;
    json_decref(guide);
    json_t* balance = readiness(c, ready) ? call(c, "balance_get", empty) : NULL;
    json_t* contracts = balance ? list(c, "perps_list_contracts", "contracts", empty) : NULL;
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
            if (selected)
            {
                selected = NULL;
                break;
            }
            selected = contract;
        }
    }

    json_t* prices = selected ? contract_args(c, "perps_latest_rate", selected) : NULL;
    json_t* rate = prices ? call(c, "perps_latest_rate", prices) : NULL;
    json_t* filter = rate ? contract_args(c, "perps_list_orders", selected) : NULL;
    json_t* orders = filter ? list(c, "perps_list_orders", "orders", filter) : NULL;
    json_t* positions = orders ? list(c, "perps_list_positions", "positions", empty) : NULL;
    json_object_clear(empty);
    json_t* results = positions ? call(c, "perps_trade_results", empty) : NULL;
    json_t* answer = NULL;
    if (results && json_is_object(balance) && json_is_object(rate))
    {
        answer = project(ready, balance, contracts, selected, rate, orders, positions, results);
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
    json_decref(prices);
    json_decref(contracts);
    json_decref(balance);
    json_decref(ready);
    json_decref(empty);
    return answer;
}

json_t* walt_read(struct walt_client* c, const char* symbol)
{
    c->lost_session = false;
    json_t* result = read_once(c, symbol);
    if (!result && c->lost_session && !c->revoked && !c->restricted)
    {
        c->lost_session = false;
        result = read_once(c, symbol);
    }
    return result;
}

static bool demo_grant(struct walt_client* c)
{
    return c->fixture && c->authorized && c->trading && !c->revoked && !c->restricted;
}

json_t* walt_prepare(struct walt_client* c, json_t* arguments)
{
    if (!demo_grant(c))
    {
        return NULL;
    }

    if (json_object_get(arguments, "positionId"))
    {
        return call(c, "perps_prepare_auto_close_set", arguments);
    }
    return call(c, "perps_prepare_order_place", arguments);
}

json_t* walt_inspect(struct walt_client* c)
{
    if (!demo_grant(c) || !*text(c->prepared, "intentId"))
    {
        return NULL;
    }

    json_t* args = json_pack("{s:O}", "intentId", json_object_get(c->prepared, "intentId"));
    json_t* response = call(c, "perps_get_trading_intent", args);
    json_decref(args);
    if (!json_equal(json_object_get(response, "intentId"), json_object_get(c->prepared, "intentId")))
    {
        json_decref(response);
        return NULL;
    }
    return response;
}

static json_t* execution_args(struct walt_client* c)
{
    if (!demo_grant(c) || !c->preview_job || !*text(c->prepared, "confirmationToken") ||
        json_object_get(c->prepared, "requiresConfirmation"))
    {
        return NULL;
    }

    return json_pack("{s:O,s:O}", "summary", json_object_get(c->prepared, "summary"),
                     "confirmationToken", json_object_get(c->prepared, "confirmationToken"));
}

bool walt_executable(struct walt_client* c)
{
    json_t* args = execution_args(c);
    bool ok = compatible(json_object_get(c->catalog, "perps_execute_operation"), args);
    json_decref(args);
    return ok;
}

void walt_execute(struct walt_client* c)
{
    json_t* args = execution_args(c);
    json_decref(c->prepared);
    c->prepared = NULL;
    c->preview_job = 0;

    // A transport acknowledgement is not proof of a fill. Only the subsequent
    // order and position reads settle the durable intent. Never retry this RPC.
    if (args)
    {
        json_decref(call(c, "perps_execute_operation", args));
        json_decref(args);
    }
}
