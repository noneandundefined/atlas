#include "integrations/walt/signal.h"
#include "modules/market/candles.h"
#include "modules/market/strategy.h"

#include <string.h>

enum
{
    SCAN_LIMIT = 8,
    HISTORY_LIMIT = 120,
    CLOCK_SKEW_MS = 60000,
};

static const char* text(const json_t* object, const char* name)
{
    const char* s = json_string_value(json_object_get(object, name));
    return s ? s : "";
}

static json_t* field(json_t* object, const char* key, const char* alias)
{
    json_t* value = json_object_get(object, key);
    return value ? value : json_object_get(object, alias);
}

static json_t* rows(json_t* object, const char* key, const char* alias)
{
    if (json_is_array(object))
    {
        return object;
    }

    json_t* items = field(object, key, alias);
    return items ? items : field(object, "items", "data");
}

static bool fresh(json_t* item, json_int_t now)
{
    json_t* value = field(item, "timestamp_ms", "timestamp");
    if (!value)
    {
        return true;
    }
    json_int_t stamp = walt_time_ms(value);
    return stamp >= now - CLOCK_SKEW_MS && stamp <= now + 2000;
}

static int width_ms(const char* frame)
{
    if (!strcmp(frame, "1h"))
    {
        return 3600000;
    }
    if (!strcmp(frame, "15m"))
    {
        return 900000;
    }
    return !strcmp(frame, "4h") ? 14400000 : 0;
}

static const char* name_of(json_t* contract)
{
    const char* name = text(contract, "contract_name");
    return *name ? name : text(contract, "name");
}

// The overview controls eligibility; only the contract catalogue can supply
// the tick size and id passed to a candle request. Reject conflicting ids.
static json_t* find_contract(json_t* contracts, json_t* market)
{
    const char* name = name_of(market);
    const char* ticker = text(market, "ticker");
    json_t* id = field(market, "contract_id", "contractId");
    if (!*name && !id && !*ticker)
    {
        return NULL;
    }

    json_t* match = NULL;
    size_t i;
    json_t* entry;
    json_array_foreach(contracts, i, entry)
    {
        json_t* candidate = field(entry, "contract_id", "id");
        const char* symbol = name_of(entry);
        size_t base = strcspn(symbol, "-");
        if ((*name && strcmp(name, symbol)) || (id && !json_equal(id, candidate)) ||
            (*ticker && strcmp(symbol, ticker) && (strlen(ticker) != base || strncmp(symbol, ticker, base))))
        {
            continue;
        }
        if (match || !candidate || json_is_false(json_object_get(entry, "active")))
        {
            return NULL;
        }
        match = entry;
    }
    return match;
}

// The overview may contain only a ticker. Resolve it against the catalogue
// just as we do for candles, never by assuming a quote currency.
json_t* walt_market_quotes(json_t* contracts, json_t* overview, const char** error)
{
    json_t* markets = rows(overview, "markets", "contracts");
    json_int_t now = (json_int_t)time(NULL) * 1000;
    json_t* stamp = field(overview, "timestamp_ms", "timestamp");
    *error = "overview_unavailable";
    if (!json_array_size(contracts) || !json_array_size(markets) ||
        json_array_size(markets) > 1024 || json_is_false(json_object_get(overview, "rates_available")) ||
        (stamp && (walt_time_ms(stamp) < now - CLOCK_SKEW_MS || walt_time_ms(stamp) > now + 2000)))
    {
        return NULL;
    }

    *error = "contracts_unmatched";
    json_t* quotes = json_array();
    size_t i;
    json_t* market;
    json_array_foreach(markets, i, market)
    {
        json_t* contract = find_contract(contracts, market);
        const char* symbol = name_of(contract);
        size_t base = strspn(symbol, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789");
        if (!base || base > 15 || strcmp(symbol + base, "-USDC") ||
            json_is_false(json_object_get(market, "active")))
        {
            continue;
        }

        *error = "rates_unavailable";
        json_t* rate = field(market, "rate", "price");
        json_t* at = field(market, "timestamp_ms", "timestamp");
        if ((at && (walt_time_ms(at) < now - CLOCK_SKEW_MS || walt_time_ms(at) > now + 2000)) ||
            (!json_is_integer(rate) && (!json_is_string(rate) || json_string_length(rate) > 128)))
        {
            continue;
        }

        json_t* quote = json_pack("{s:s,s:O,s:O}", "contract_name", symbol,
                                  "contract_id", field(contract, "contract_id", "id"), "rate", rate);
        if (json_is_integer(rate) && json_object_set_new(quote, "rate", json_sprintf("%lld", (long long)json_integer_value(rate))))
        {
            json_decref(quote);
            quote = NULL;
        }
        const char* optional[] = {"funding_rate", "max_leverage", "timestamp_ms", "timestamp", NULL};
        for (size_t j = 0; quote && optional[j]; j++)
        {
            json_t* value = json_object_get(market, optional[j]);
            if ((json_is_integer(value) || (json_is_string(value) && json_string_length(value) <= 128)) &&
                json_object_set(quote, optional[j], value))
            {
                json_decref(quote);
                quote = NULL;
            }
        }
        if (!quote || json_array_append_new(quotes, quote))
        {
            json_decref(quotes);
            return NULL;
        }
    }

    if (!json_array_size(quotes))
    {
        json_decref(quotes);
        return NULL;
    }
    return quotes;
}

static bool supported(json_t* spec, const char* frame)
{
    json_t* options = json_object_get(spec, "enum");
    if (!options)
    {
        return true;
    }
    size_t i;
    json_t* option;
    json_array_foreach(options, i, option)
    {
        if (json_is_string(option) && !strcmp(json_string_value(option), frame))
        {
            return true;
        }
    }
    return false;
}

// Use only declared MCP properties. Unknown required fields are rejected
// by the same schema check used for every Walt tool.
static json_t* candle_query(json_t* schema, json_t* contract, const char* frame, json_int_t now)
{
    json_t* properties = json_object_get(schema, "properties");
    const char* key = json_object_get(properties, "contractId") ? "contractId" : "contract_id";
    json_t* id = field(contract, "contract_id", "id");
    if (!json_is_integer(id) && !json_is_string(id))
    {
        return NULL;
    }

    json_t* arg = json_incref(id);
    if (json_is_integer(id) && !strcmp(text(json_object_get(properties, key), "type"), "string"))
    {
        json_decref(arg);
        arg = json_sprintf("%lld", (long long)json_integer_value(id));
    }
    json_t* params = json_pack("{s:o}", key, arg);
    if (!params)
    {
        return NULL;
    }

    int width = width_ms(frame);
    json_int_t next = now - now % width;
    bool interval = false;
    const char* name;
    json_t* spec;
    json_object_foreach(properties, name, spec)
    {
        json_t* value = NULL;
        if (!strcmp(name, "interval") || !strcmp(name, "timeframe") || !strcmp(name, "resolution"))
        {
            if (!supported(spec, frame))
            {
                json_decref(params);
                return NULL;
            }
            interval = true;
            value = json_string(frame);
        }
        else if (!strcmp(name, "intervalSeconds") || !strcmp(name, "interval_seconds"))
        {
            interval = true;
            value = json_integer(width / 1000);
        }
        else if (!strcmp(name, "limit") || !strcmp(name, "count"))
        {
            json_int_t maximum = json_integer_value(json_object_get(spec, "maximum"));
            value = json_integer(maximum > 0 && maximum < HISTORY_LIMIT ? maximum : HISTORY_LIMIT);
        }
        else if (!strcmp(name, "startTimeMs") || !strcmp(name, "fromMs") || !strcmp(name, "from_ms") ||
                 !strcmp(name, "start_time_ms"))
        {
            value = json_integer(next - (json_int_t)HISTORY_LIMIT * width);
        }
        else if (!strcmp(name, "endTimeMs") || !strcmp(name, "toMs") || !strcmp(name, "to_ms") ||
                 !strcmp(name, "end_time_ms"))
        {
            value = json_integer(next - 1);
        }
        else
        {
            continue;
        }
        if (!value || json_object_set_new(params, name, value))
        {
            json_decref(params);
            return NULL;
        }
    }
    if (!interval)
    {
        json_decref(params);
        return NULL;
    }
    return params;
}

static json_t* bar_value(json_t* row, size_t index, const char* key, const char* alias)
{
    json_t* value = json_is_array(row) ? json_array_get(row, index) : field(row, key, alias);
    if (json_is_integer(value))
    {
        return json_sprintf("%lld", (long long)json_integer_value(value));
    }
    return json_incref(value ? value : json_null());
}

static json_t* bars(json_t* reply, int width)
{
    json_t* history = rows(reply, "candles", "bars");
    if (!json_is_array(history) || !json_array_size(history) || json_array_size(history) > 301)
    {
        return NULL;
    }
    json_t* result = json_array();
    json_t* row;
    size_t i;
    json_array_foreach(history, i, row)
    {
        json_t* time = json_is_array(row) ? json_array_get(row, 0) : field(row, "open_time_ms", "start_ms");
        if (!time)
        {
            time = field(row, "timestamp_ms", "timestamp");
        }
        if (!time)
        {
            time = field(row, "time", "t");
        }
        json_int_t start = walt_time_ms(time);
        json_t* end = field(row, "close_time_ms", "end_ms");
        json_int_t finish = walt_time_ms(end);
        if (!start || (end && finish != start + width - 1 && finish != start + width))
        {
            json_decref(result);
            return NULL;
        }
        json_t* item = json_pack("[I,o,o,o,o,o,I]", start, bar_value(row, 1, "open", "o"),
                                 bar_value(row, 2, "high", "h"), bar_value(row, 3, "low", "l"),
                                 bar_value(row, 4, "close", "c"), bar_value(row, 5, "volume", "v"),
                                 start + width - 1);
        if (!item || json_array_append_new(result, item))
        {
            json_decref(result);
            return NULL;
        }
    }
    return result;
}

static json_t* analyze(json_t* contract, json_t* market, json_t* reply,
                       const char* frame, json_int_t now, bool fixture)
{
    int64_t tick;
    int64_t fee;
    json_t* id = field(reply, "contract_id", "contractId");
    if ((id && !json_equal(id, field(contract, "contract_id", "id"))) ||
        (json_object_get(contract, "market_id") && !json_equal(json_object_get(reply, "market_id"), json_object_get(contract, "market_id"))) ||
        (*text(reply, "interval") && strcmp(text(reply, "interval"), frame)) ||
        !market_units(field(contract, "tick_size", "tickSize"), &tick) || tick <= 0 ||
        !market_units(field(contract, "taker_fee_rate", "takerFeeRate"), &fee) || fee > 10000000)
    {
        return NULL;
    }

    json_t* history = bars(reply, width_ms(frame));
    json_t* snapshot = market_mark_series(history, frame, now, tick);
    json_decref(history);
    if (!snapshot)
    {
        return NULL;
    }

    const char* symbol = name_of(contract);
    json_t* metadata = json_pack("{s:s,s:s,s:s%,s:s,s:s,s:s,s:s,s:b,s:I,s:i,s:s}",
                                 "venue", "Wallet MCP - Walt", "contract", symbol,
                                 "base", symbol, strlen(symbol) - 5, "currency", "USDC",
                                 "timezone", "UTC", "session", "continuous", "price_type", "mark",
                                 "open", 1, "step_units", (json_int_t)tick, "scale", 8,
                                 "mode", fixture ? "fixture" : "direct");
    if (!metadata || json_object_set_new(snapshot, "instrument", metadata))
    {
        json_decref(snapshot);
        return NULL;
    }
    json_t* rate = field(market, "rate", "price");
    json_t* decimal = json_is_integer(rate) ? json_sprintf("%lld", (long long)json_integer_value(rate))
                                            : json_incref(rate);
    int64_t units = 0;
    bool available = market_units(decimal, &units) && units > 0;
    json_decref(decimal);
    if (available)
    {
        int64_t ticks = units / tick;
        if (units % tick > (tick - 1) / 2)
        {
            ticks++;
        }
        if (json_object_set_new(snapshot, "mark_ticks", json_integer(ticks)))
        {
            json_decref(snapshot);
            return NULL;
        }
    }

    struct market_rules rules = market_default_rules;
    rules.fee_bps = (int)((fee + 9999) / 10000);
    json_t* decision = market_decide_mark(snapshot, &rules);
    if (!decision || json_object_set_new(decision, "compact", json_true()))
    {
        json_decref(snapshot);
        json_decref(decision);
        return NULL;
    }

    json_t* setup = json_object_get(decision, "setup");
    const char* pattern = text(setup, "pattern");
    bool strong = !strcmp(text(decision, "status"), "candidate") &&
                  (!strcmp(pattern, "retest") || !strcmp(pattern, "engulfing_breakout") ||
                   json_integer_value(json_object_get(setup, "volume_bps")) >= 12000);
    return json_pack("{s:o,s:o,s:b,s:s}", "snapshot", snapshot, "decision", decision, "strong", strong, "symbol", symbol);
}

static int rank_of(json_t* result)
{
    json_t* decision = json_object_get(result, "decision");
    if (!strcmp(text(decision, "status"), "candidate"))
    {
        return json_is_true(json_object_get(result, "strong")) ? 3 : 2;
    }
    return !strcmp(text(decision, "status"), "no_signal") ? 1 : 0;
}

json_t* walt_select_signal(struct walt_client* c, const json_t* plan, json_t* contracts, json_t* overview)
{
    json_t* markets = rows(overview, "markets", "contracts");
    json_t* schema = json_object_get(c->catalog, "perps_candles");
    const char* frame = text(plan, "interval");
    if (!*frame)
    {
        frame = "1h";
    }
    struct timespec clock;
    if (!schema || !width_ms(frame) || !json_is_array(markets) || json_array_size(markets) > 1024 ||
        clock_gettime(CLOCK_REALTIME, &clock))
    {
        c->incompatible = true;
        return NULL;
    }
    json_int_t now = (json_int_t)clock.tv_sec * 1000 + clock.tv_nsec / 1000000;
    if (!fresh(overview, now) || json_is_false(json_object_get(overview, "rates_available")))
    {
        return NULL;
    }

    const char* requested = text(plan, "symbol");
    const json_t* seen = json_object_get(plan, "seen");
    int scanned = 0;
    bool fetching = false;
    bool checking = false;
    json_t* best = NULL;
    json_t* market;
    size_t i;
    json_array_foreach(markets, i, market)
    {
        json_t* contract = find_contract(contracts, market);
        const char* symbol = name_of(contract);
        size_t base = strspn(symbol, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789");
        if (!base || base > 15 || strcmp(symbol + base, "-USDC") ||
            (*requested && strcmp(symbol, requested)) || (!*requested && json_object_get(seen, symbol)) ||
            !fresh(market, now) || json_is_false(json_object_get(market, "active")) || json_is_null(json_object_get(market, "rate")))
        {
            continue;
        }

        json_t* args = candle_query(schema, contract, frame, now);
        if (args && c->signal_stage && !fetching)
        {
            c->signal_stage(c->context, false);
            fetching = true;
        }

        json_t* reply = args ? walt_candles(c, args) : NULL;
        json_decref(args);
        if (reply && c->signal_stage && !checking)
        {
            c->signal_stage(c->context, true);
            checking = true;
        }

        json_t* result = reply ? analyze(contract, market, reply, frame, now, c->fixture) : NULL;
        json_decref(reply);
        if (c->restricted || c->revoked || c->lost_session)
        {
            json_decref(result);
            json_decref(best);
            return NULL;
        }
        if (result && (!best || rank_of(result) > rank_of(best)))
        {
            json_decref(best);
            best = result;
        }
        else
        {
            json_decref(result);
        }
        scanned++;
        if (*requested || rank_of(best) == 3 || scanned >= SCAN_LIMIT)
        {
            break;
        }
    }
    if (!best && !scanned && json_object_size(seen))
    {
        return json_pack("{s:{s:s}}", "decision", "status", "no_signal");
    }
    return best;
}
