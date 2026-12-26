#include "strategy.h"

#include <stdlib.h>
#include <string.h>

// Milliticks retain fractional indicator values. Bound intermediates even
// for RSI in basis points and for extreme discontinuities in the input.
enum
{
    PRECISION = 1000,
    BPS = 10000,
    WINDOW = 14,
    LEVELS = 20
};

static const int64_t max_price = INT64_C(400000000000);

const struct market_rules market_default_rules = {
    .fee_bps = 10,
    .slippage_bps = 2,
    .max_spread_bps = 10,
    .min_interest = 1,
    .max_funding_bps = 10,
    .horizon = 6,
};

struct indicators
{
    int64_t fast;
    int64_t slow;
    int64_t signal;
    int64_t atr;
    int64_t gain;
    int64_t loss;
    int64_t support;
    int64_t resistance;
    int64_t close;
    int64_t rsi;
    int trend;
};

static int64_t field(const json_t* row, size_t index)
{
    return json_integer_value(json_array_get(row, index));
}

// Seed with the first period's arithmetic mean. All divisions round towards
// zero. The recurrence uses a weighted sum to avoid truncating small deltas.
static int64_t smooth(int64_t previous, int64_t value, int i, int period, int alpha)
{
    if (i < period)
    {
        int64_t sum = previous + value;
        return i == period - 1 ? sum / period : sum;
    }

    int denominator = period + alpha - 1;
    return (previous * (period - 1) + alpha * value) / denominator;
}

static bool calculate(const json_t* rows, int count, struct indicators* out)
{
    for (int i = 0; i < count; i++)
    {
        json_t* row = json_array_get(rows, (size_t)i);
        int64_t high = field(row, 2);
        int64_t low = field(row, 3);
        int64_t close = field(row, 4);
        if (low <= 0 || high > max_price || close < low || close > high)
        {
            return false;
        }

        int64_t top = high;
        int64_t bottom = low;
        if (i)
        {
            int64_t delta = (close - out->close) * PRECISION;
            out->gain = smooth(out->gain, delta > 0 ? delta : 0, i - 1, WINDOW, 1);
            out->loss = smooth(out->loss, delta < 0 ? -delta : 0, i - 1, WINDOW, 1);
            top = high > out->close ? high : out->close;
            bottom = low < out->close ? low : out->close;
        }

        out->atr = smooth(out->atr, (top - bottom) * PRECISION, i, WINDOW, 1);
        out->fast = smooth(out->fast, close * PRECISION, i, 12, 2);
        out->slow = smooth(out->slow, close * PRECISION, i, 26, 2);
        if (i >= 25)
        {
            out->signal = smooth(out->signal, out->fast - out->slow, i - 25, 9, 2);
        }

        // Exclude the decision candle from both reference levels.
        if (i >= count - LEVELS - 1 && i < count - 1)
        {
            if (!out->support || low < out->support)
            {
                out->support = low;
            }
            if (high > out->resistance)
            {
                out->resistance = high;
            }
        }
        out->close = close;
    }

    int64_t total = out->gain + out->loss;
    out->rsi = total ? out->gain * BPS / total : BPS / 2;
    if (out->fast > out->slow && out->close * PRECISION > out->slow)
    {
        out->trend = 1;
    }
    else if (out->fast < out->slow && out->close * PRECISION < out->slow)
    {
        out->trend = -1;
    }

    return true;
}

static json_t* values(const struct indicators* a)
{
    return json_pack("{s:I,s:I,s:I,s:I,s:I,s:I,s:I,s:I,s:i,s:i}",
                     "ema12", (json_int_t)a->fast, "ema26", (json_int_t)a->slow,
                     "macd", (json_int_t)(a->fast - a->slow), "signal", (json_int_t)a->signal,
                     "atr", (json_int_t)a->atr, "rsi_bps", (json_int_t)a->rsi,
                     "support", (json_int_t)a->support, "resistance", (json_int_t)a->resistance,
                     "trend", a->trend, "precision", PRECISION);
}

static json_t* decision(const struct market_rules* rules, const char* status, const char* code,
                        const struct indicators* a, bool history)
{
    json_t* config = json_pack("{s:i,s:i,s:i,s:i,s:i,s:i,s:b}",
                               "fee_bps", rules->fee_bps, "slippage_bps", rules->slippage_bps,
                               "max_spread_bps", rules->max_spread_bps, "min_interest", rules->min_interest,
                               "max_funding_bps", rules->max_funding_bps, "horizon", rules->horizon,
                               "historical", history);

    return json_pack("{s:s,s:i,s:s,s:s,s:o,s:o}",
                     "strategy", "trend", "version", 1, "status", status, "reason", code,
                     "rules", config, "indicators", a ? values(a) : json_null());
}

static const char* blocked(const json_t* metrics, int64_t close, const struct market_rules* rules)
{
    json_t* interest = json_object_get(metrics, "open_interest");
    json_t* funding = json_object_get(metrics, "funding");
    json_t* event = json_object_get(metrics, "event_risk");
    if (json_is_true(event))
    {
        return "event";
    }
    if (json_is_integer(interest) && json_integer_value(interest) < rules->min_interest)
    {
        return "interest";
    }
    if (json_is_integer(funding) && (json_integer_value(funding) > rules->max_funding_bps ||
                                     json_integer_value(funding) < -rules->max_funding_bps))
    {
        return "funding";
    }

    json_t* book = json_object_get(metrics, "liquidity");
    int64_t spread = json_integer_value(json_object_get(book, "spread_ticks"));
    if (spread > close * rules->max_spread_bps / BPS)
    {
        return "spread";
    }
    return NULL;
}

static int64_t cost(int64_t price, const struct market_rules* rules)
{
    return (price * (rules->fee_bps + rules->slippage_bps) + BPS - 1) / BPS;
}

static json_t* candidate(const struct indicators* a, const struct market_rules* rules, bool history)
{
    int64_t entry = a->close;
    int64_t risk = (2 * a->atr + PRECISION - 1) / PRECISION;
    int64_t floor = (entry + 199) / 200;
    if (risk < floor)
    {
        risk = floor;
    }

    int64_t stop = entry - a->trend * risk;
    int64_t target = entry + 2 * a->trend * risk;
    if (stop <= 0 || target <= 0 || risk <= cost(entry, rules) + cost(target, rules))
    {
        return decision(rules, "no_signal", "costs", a, history);
    }

    int64_t fees = cost(entry, rules) + cost(target, rules);
    int64_t max_loss = risk + cost(entry, rules) + cost(stop, rules);
    json_t* levels = json_pack("{s:s,s:I,s:I,s:I,s:I,s:I,s:I}",
                               "side", a->trend > 0 ? "long" : "short",
                               "entry", (json_int_t)entry, "stop", (json_int_t)stop,
                               "target", (json_int_t)target, "cost_ticks", (json_int_t)fees,
                               "risk_ticks", (json_int_t)max_loss, "reward_ticks", (json_int_t)(2 * risk - fees));
    json_t* out = decision(rules, "candidate", "trend_confirmed", a, history);
    if (json_object_set_new(out, "levels", levels))
    {
        json_decref(out);
        return NULL;
    }

    return out;
}

static json_t* trend_decision(const json_t* snapshot, const struct market_rules* rules,
                              size_t count, bool historical, bool mark)
{
    json_t* rows = json_object_get(snapshot, "candles");
    const char* reason = json_string_value(json_object_get(snapshot, "reason"));
    if (!rules || !reason || count > json_array_size(rows) || count > 301 ||
        rules->fee_bps < 0 || rules->fee_bps > 1000 || rules->slippage_bps < 0 || rules->slippage_bps > 1000 ||
        rules->horizon < 1 || rules->horizon > 40 || rules->max_spread_bps < 0 || rules->max_funding_bps < 0)
    {
        return NULL;
    }
    if (!historical && strcmp(reason, "ready"))
    {
        return decision(rules, "insufficient_data", reason, NULL, historical);
    }
    if (count < 40)
    {
        return decision(rules, "insufficient_data", "warmup", NULL, historical);
    }

    struct indicators a = {0};
    if (!calculate(rows, (int)count, &a))
    {
        return decision(rules, "insufficient_data", "precision", NULL, historical);
    }

    json_t* volume = json_array_get(json_array_get(rows, count - 1), 5);
    json_t* metrics = json_object_get(snapshot, "metrics");
    if (!mark && (!json_is_integer(volume) || (!historical && !json_is_object(json_object_get(metrics, "liquidity")))))
    {
        return decision(rules, "insufficient_data", "unavailable", &a, historical);
    }

    const char* filter = historical ? NULL : blocked(metrics, a.close, rules);
    if (filter || (!mark && json_integer_value(volume) <= 0))
    {
        return decision(rules, "no_signal", filter ? filter : "volume", &a, historical);
    }
    if (!a.trend || !a.atr || (a.trend > 0 && a.rsi < 5500) || (a.trend < 0 && a.rsi > 4500))
    {
        return decision(rules, "no_signal", "weak_trend", &a, historical);
    }

    return candidate(&a, rules, historical);
}

json_t* market_decide(const json_t* snapshot, const struct market_rules* rules, size_t count, bool historical)
{
    return trend_decision(snapshot, rules, count, historical, false);
}

json_t* market_decide_mark(const json_t* snapshot, const struct market_rules* rules)
{
    return trend_decision(snapshot, rules, json_array_size(json_object_get(snapshot, "candles")), false, true);
}
