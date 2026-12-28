#include "candles.h"

#include <stdlib.h>
#include <string.h>

enum
{
    MAX_ROWS = 301,
    PRICE_SCALE = 8,
    MAX_CLOCK_SKEW_MS = 60000,
};

struct candle
{
    int64_t start;
    int64_t price[4];
    int64_t volume;
    bool volume_known;
};

static const char* string(const json_t* object, const char* key)
{
    const char* value = json_string_value(json_object_get(object, key));
    return value ? value : "";
}

// All incoming prices and quantities are decimal strings. The adapter only
// accepts values representable as signed integers in units of 10^-8.
bool market_units(const json_t* field, int64_t* value)
{
    const char* s = json_string_value(field);
    if (!value || !s || *s < '0' || *s > '9' || strlen(s) > 30)
    {
        return false;
    }

    int64_t result = 0;
    int fraction = 0;
    bool point = false;
    for (; *s; s++)
    {
        if (*s == '.' && !point && s[1])
        {
            point = true;
            continue;
        }
        if (*s < '0' || *s > '9')
        {
            return false;
        }
        if (point && fraction == PRICE_SCALE)
        {
            if (*s != '0')
            {
                return false;
            }
            continue;
        }
        int digit = *s - '0';
        if (result > (INT64_MAX - digit) / 10)
        {
            return false;
        }
        result = result * 10 + digit;
        if (point)
        {
            fraction++;
        }
    }
    while (fraction < PRICE_SCALE)
    {
        if (result > INT64_MAX / 10)
        {
            return false;
        }
        result *= 10;
        fraction++;
    }
    *value = result;
    return true;
}

static int64_t price_step(const json_t* product)
{
    size_t i;
    json_t* filter;
    int64_t step = 0;
    json_array_foreach(json_object_get(product, "filters"), i, filter)
    {
        if (!strcmp(string(filter, "filterType"), "PRICE_FILTER") &&
            (step || !market_units(json_object_get(filter, "tickSize"), &step) || !step))
        {
            return 0;
        }
    }
    return step;
}

// Missing exchange limits do not invalidate a chart. They do prevent sizing.
static json_t* order_limits(const json_t* product)
{
    int64_t step = 0;
    int64_t minimum = 0;
    int64_t maximum = 0;
    int64_t notional = 0;
    int64_t cap = 0;
    size_t i;
    json_t* filter;
    json_array_foreach(json_object_get(product, "filters"), i, filter)
    {
        const char* type = string(filter, "filterType");
        if (!strcmp(type, "LOT_SIZE"))
        {
            if (step || !market_units(json_object_get(filter, "stepSize"), &step) ||
                !market_units(json_object_get(filter, "minQty"), &minimum) ||
                !market_units(json_object_get(filter, "maxQty"), &maximum))
            {
                return json_null();
            }
        }
        else if (!strcmp(type, "MIN_NOTIONAL") || !strcmp(type, "NOTIONAL"))
        {
            int64_t lower;
            if (!market_units(json_object_get(filter, "minNotional"), &lower) ||
                (!strcmp(type, "NOTIONAL") && !market_units(json_object_get(filter, "maxNotional"), &cap)))
            {
                return json_null();
            }
            if (lower > notional)
            {
                notional = lower;
            }
        }
    }

    if (!step || !minimum || maximum < minimum || !notional || (cap && cap < notional))
    {
        return json_null();
    }
    return json_pack("{s:I,s:I,s:I,s:I,s:I}", "lot", (json_int_t)step, "minimum", (json_int_t)minimum,
                     "maximum", (json_int_t)maximum, "notional", (json_int_t)notional, "cap", (json_int_t)cap);
}

static bool price(const json_t* field, int64_t step, int64_t* ticks)
{
    int64_t amount;
    if (!market_units(field, &amount) || amount <= 0 || amount % step)
    {
        return false;
    }
    *ticks = amount / step;
    return true;
}

static json_t* liquidity(const json_t* book, const char* symbol, int64_t step)
{
    int64_t bid, ask, bids, asks;
    if (strcmp(string(book, "symbol"), symbol) ||
        !price(json_object_get(book, "bidPrice"), step, &bid) ||
        !price(json_object_get(book, "askPrice"), step, &ask) || ask < bid ||
        !market_units(json_object_get(book, "bidQty"), &bids) || !market_units(json_object_get(book, "askQty"), &asks) ||
        !bids || !asks)
    {
        return json_null();
    }
    return json_pack("{s:I,s:I,s:I,s:I,s:I}", "bid", (json_int_t)bid, "ask", (json_int_t)ask,
                     "spread_ticks", (json_int_t)(ask - bid),
                     "bid_units", (json_int_t)bids, "ask_units", (json_int_t)asks);
}

static bool parse_prices(json_t* row, int64_t step, struct candle* bar)
{
    for (size_t i = 0; i < 4; i++)
    {
        if (!price(json_array_get(row, i + 1), step, &bar->price[i]))
        {
            return false;
        }
    }
    const int64_t* p = bar->price;
    if (p[2] > p[0] || p[2] > p[3] || p[1] < p[0] || p[1] < p[3])
    {
        return false;
    }

    json_t* volume = json_array_get(row, 5);
    bar->volume_known = !json_is_null(volume);
    return !bar->volume_known || market_units(volume, &bar->volume);
}

static int chronological(const void* a, const void* b)
{
    const struct candle* x = a;
    const struct candle* y = b;
    return (x->start > y->start) - (x->start < y->start);
}

struct series
{
    struct candle rows[MAX_ROWS];
    size_t count;
    size_t duplicates;
    size_t incomplete;
    bool has_volume;
    bool gap;
};

static bool normalize_rows(struct series* series, json_t* rows, int64_t width, int64_t clock, int64_t step, size_t columns)
{
    if (!json_is_array(rows) || json_array_size(rows) > MAX_ROWS)
    {
        return false;
    }
    size_t i;
    json_t* row;
    json_array_foreach(rows, i, row)
    {
        int64_t start = json_integer_value(json_array_get(row, 0));
        int64_t end = json_integer_value(json_array_get(row, 6));
        if (json_array_size(row) != columns || start <= 0 || start % width || start > clock ||
            end != start + width - 1)
        {
            return false;
        }
        if (end >= clock)
        {
            series->incomplete++;
            continue;
        }
        struct candle* bar = &series->rows[series->count++];
        bar->start = start;
        if (!parse_prices(row, step, bar))
        {
            return false;
        }
    }

    qsort(series->rows, series->count, sizeof(series->rows[0]), chronological);
    size_t kept = 0;
    series->has_volume = series->count > 0;
    for (i = 0; i < series->count; i++)
    {
        struct candle* current = &series->rows[i];
        if (kept)
        {
            const struct candle* previous = &series->rows[kept - 1];
            if (previous->start == current->start)
            {
                if (memcmp(previous->price, current->price, sizeof(current->price)) ||
                    previous->volume_known != current->volume_known || previous->volume != current->volume)
                {
                    return false;
                }
                series->duplicates++;
                continue;
            }
            if (current->start != previous->start + width)
            {
                series->gap = true;
            }
        }
        series->has_volume = series->has_volume && current->volume_known;
        series->rows[kept++] = *current;
    }
    series->count = kept;
    return true;
}

static json_t* encode_rows(const struct series* series)
{
    json_t* result = json_array();
    if (!result)
    {
        return NULL;
    }
    for (size_t i = 0; i < series->count; i++)
    {
        const struct candle* c = &series->rows[i];
        json_t* volume = c->volume_known ? json_integer(c->volume) : json_null();
        json_t* item = json_pack("[I,I,I,I,I,o]", (json_int_t)c->start, (json_int_t)c->price[0],
                                 (json_int_t)c->price[1], (json_int_t)c->price[2], (json_int_t)c->price[3], volume);
        if (!item || json_array_append_new(result, item))
        {
            json_decref(result);
            return NULL;
        }
    }
    return result;
}

static int64_t duration_ms(const char* interval)
{
    if (!strcmp(interval, "15m"))
    {
        return 900000;
    }
    if (!strcmp(interval, "1h"))
    {
        return 3600000;
    }
    return !strcmp(interval, "4h") ? 14400000 : 0;
}

static bool asset(const char* name)
{
    return *name && strlen(name) <= 16 && strspn(name, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") == strlen(name);
}

json_t* market_mark_series(json_t* rows, const char* interval, int64_t now_ms, int64_t step)
{
    int64_t width = interval ? duration_ms(interval) : 0;
    struct series series = {0};
    if (!width || step <= 0 || now_ms < 1000000000000LL || now_ms > 9999999999999LL ||
        !normalize_rows(&series, rows, width, now_ms, step, 7))
    {
        return NULL;
    }

    int64_t last = series.count ? series.rows[series.count - 1].start + width - 1 : 0;
    const char* reason = "ready";
    if (series.gap)
    {
        reason = "gap";
    }
    else if (last && last != now_ms - now_ms % width - 1)
    {
        reason = "stale";
    }
    else if (series.count < 40)
    {
        reason = "warmup";
    }

    json_t* metrics = json_pack("{s:b,s:n,s:n,s:n}", "volume", series.has_volume, "liquidity", "open_interest", "funding");
    json_t* parameters = json_pack("{s:i,s:s,s:I,s:i}", "version", 1, "interval", interval,
                                   "width_ms", (json_int_t)width, "warmup", 40);
    return json_pack("{s:o,s:o,s:o,s:s,s:I,s:o,s:i,s:i}",
                     "metrics", metrics, "parameters", parameters, "candles", encode_rows(&series),
                     "reason", reason, "observed_ms", (json_int_t)now_ms, "closed_ms", last ? json_integer(last) : json_null(),
                     "duplicates", (int)series.duplicates, "incomplete", (int)series.incomplete);
}

json_t* market_normalize(const json_t* raw, const char* symbol, const char* interval,
                         bool demo, int64_t now_ms, size_t warmup)
{
    if (!raw || !symbol || !interval || !warmup || warmup > 100)
    {
        return NULL;
    }
    int64_t width = duration_ms(interval);
    int64_t clock = json_integer_value(json_object_get(json_object_get(raw, "clock"), "serverTime"));
    json_t* info = json_object_get(raw, "metadata");
    json_t* symbols = json_object_get(info, "symbols");
    json_t* product = json_array_get(symbols, 0);
    const char* base = string(product, "baseAsset");
    const char* quote = string(product, "quoteAsset");
    int64_t step = price_step(product);
    if (!width || !step || clock < 1000000000000LL || clock > 9999999999999LL ||
        json_array_size(symbols) != 1 || strcmp(string(product, "symbol"), symbol) ||
        !asset(base) || !asset(quote) || strncmp(symbol, base, strlen(base)) || strcmp(symbol + strlen(base), quote) ||
        !*string(product, "status") || !json_is_boolean(json_object_get(product, "isSpotTradingAllowed")))
    {
        return NULL;
    }

    struct series series = {0};
    if (!normalize_rows(&series, json_object_get(raw, "bars"), width, clock, step, 12))
    {
        return NULL;
    }
    bool open = !strcmp(string(product, "status"), "TRADING") &&
                json_is_true(json_object_get(product, "isSpotTradingAllowed"));
    int64_t last = series.count ? series.rows[series.count - 1].start + width - 1 : 0;
    const char* reason = "ready";
    if (!open)
    {
        reason = "session_closed";
    }
    else if (!demo && (now_ms < clock - MAX_CLOCK_SKEW_MS || now_ms > clock + MAX_CLOCK_SKEW_MS))
    {
        reason = "clock_skew";
    }
    else if (series.gap)
    {
        reason = "gap";
    }
    else if (last && last != clock - clock % width - 1)
    {
        reason = "stale";
    }
    else if (series.count < warmup)
    {
        reason = "warmup";
    }

    json_t* metadata = json_pack("{s:s,s:s,s:s,s:s,s:s,s:s,s:s,s:b,s:I,s:i,s:s}",
                                 "venue", "Binance Spot", "contract", symbol, "base", base, "currency", quote,
                                 "timezone", "UTC", "session", "continuous", "price_type", "last_trade",
                                 "open", open, "step_units", (json_int_t)step, "scale", PRICE_SCALE,
                                 "mode", demo ? "fixture" : "direct");
    if (json_object_set_new(metadata, "limits", order_limits(product)))
    {
        json_decref(metadata);
        return NULL;
    }

    json_t* metrics = json_pack("{s:b,s:o,s:n,s:n}", "volume", series.has_volume,
                                "liquidity", liquidity(json_object_get(raw, "book"), symbol, step),
                                "open_interest", "funding");
    json_t* parameters = json_pack("{s:i,s:s,s:I,s:i}", "version", 1, "interval", interval,
                                   "width_ms", (json_int_t)width, "warmup", (int)warmup);
    return json_pack("{s:o,s:o,s:o,s:o,s:s,s:I,s:o,s:i,s:i}",
                     "instrument", metadata, "metrics", metrics, "parameters", parameters,
                     "candles", encode_rows(&series), "reason", reason, "observed_ms", (json_int_t)clock,
                     "closed_ms", last ? json_integer(last) : json_null(),
                     "duplicates", (int)series.duplicates, "incomplete", (int)series.incomplete);
}
