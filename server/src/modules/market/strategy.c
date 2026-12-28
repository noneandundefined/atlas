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
        if (low <= 0 || high > max_price || close < low || close > high ||
            field(row, 1) < low || field(row, 1) > high)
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

static json_t* candidate(const struct indicators* a, const struct market_rules* rules, bool history, int multiplier)
{
    int64_t entry = a->close;
    int64_t risk = (2 * a->atr + PRECISION - 1) / PRECISION;
    int64_t floor = (entry + 199) / 200;
    if (risk < floor)
    {
        risk = floor;
    }

    int64_t stop = entry - a->trend * risk;
    int64_t target = entry + multiplier * a->trend * risk;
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
                               "risk_ticks", (json_int_t)max_loss, "reward_ticks", (json_int_t)(multiplier * risk - fees));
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

    return candidate(&a, rules, historical, mark ? 3 : 2);
}

json_t* market_decide(const json_t* snapshot, const struct market_rules* rules, size_t count, bool historical)
{
    return trend_decision(snapshot, rules, count, historical, false);
}

// All references stop before the trigger candle. Ratios use basis points,
// prices are integer ticks and ATR is expressed in thousandths of a tick.
struct bar
{
    int64_t open;
    int64_t high;
    int64_t low;
    int64_t close;
};

struct setup
{
    const char* pattern;
    int structure;
    int64_t level;
    int64_t body;
    int64_t location;
    int64_t range_atr;
    int64_t volume;
    bool fresh;
};

static struct bar bar_at(const json_t* rows, int index)
{
    const json_t* row = json_array_get(rows, (size_t)index);
    return (struct bar){field(row, 1), field(row, 2), field(row, 3), field(row, 4)};
}

static struct bar bounds(const json_t* rows, int end, int length)
{
    struct bar range = bar_at(rows, end - length);
    for (int i = end - length + 1; i < end; i++)
    {
        struct bar bar = bar_at(rows, i);
        if (bar.low < range.low)
        {
            range.low = bar.low;
        }
        if (bar.high > range.high)
        {
            range.high = bar.high;
        }
    }

    return range;
}

static int structure_at(const json_t* rows, int end)
{
    struct bar first = bounds(rows, end - LEVELS / 2, LEVELS / 2);
    struct bar second = bounds(rows, end, LEVELS / 2);
    if (second.low > first.low && second.high > first.high)
    {
        return 1;
    }
    if (second.low < first.low && second.high < first.high)
    {
        return -1;
    }
    return 0;
}

static int64_t boundary(const json_t* rows, int end, int side)
{
    struct bar range = bounds(rows, end, LEVELS);
    return side > 0 ? range.high : range.low;
}

static bool first_break(const json_t* rows, int index, int side)
{
    for (int i = index - 3; i < index; i++)
    {
        if (side * (bar_at(rows, i).close - boundary(rows, i, side)) > 0)
        {
            return false;
        }
    }
    return true;
}

// The mean is split into quotient and remainder so even 20 maximum volumes
// fit. A missing volume series is common for mark prices and is not evidence.
static int64_t relative_volume(const json_t* rows, int index)
{
    json_t* last = json_array_get(json_array_get(rows, (size_t)index), 5);
    if (!json_is_integer(last))
    {
        return -1;
    }
    int64_t value = json_integer_value(last);
    if (value <= 0)
    {
        return 0;
    }

    int64_t whole = 0;
    int64_t remainder = 0;
    for (int i = index - LEVELS; i < index; i++)
    {
        json_t* volume = json_array_get(json_array_get(rows, (size_t)i), 5);
        if (!json_is_integer(volume) || json_integer_value(volume) < 0)
        {
            return -1;
        }
        int64_t amount = json_integer_value(volume);
        whole += amount / LEVELS;
        remainder += amount % LEVELS;
    }

    int64_t mean = whole + (remainder + LEVELS - 1) / LEVELS;
    if (!mean)
    {
        return -1;
    }

    // Downscale both quantities to keep the ratio representable. Compare the
    // raw values first so rounding never upgrades below-average volume.
    bool below = value < mean;
    while (value > INT64_MAX / BPS)
    {
        value /= 2;
        mean = mean / 2 + mean % 2;
    }
    int64_t ratio = value * BPS / mean;
    if (below)
    {
        return ratio < BPS ? ratio : BPS - 1;
    }
    return ratio < BPS ? BPS : ratio;
}

static bool impulse(struct bar bar, int side, int64_t level, int64_t atr)
{
    int64_t range = bar.high - bar.low;
    int64_t tail = side > 0 ? bar.high - bar.close : bar.close - bar.low;
    return atr > 0 && range * PRECISION * 10 >= 8 * atr && range * PRECISION * 10 <= 22 * atr &&
           side * (bar.close - bar.open) * 100 >= 55 * range && tail * 4 <= range &&
           side * (bar.open - level) <= 0 && side * (bar.close - level) * PRECISION * 10 >= atr;
}

static bool holds_level(struct bar bar, int side, int64_t level, int64_t atr)
{
    int64_t test = side > 0 ? bar.low : bar.high;
    int64_t range = bar.high - bar.low;
    int64_t tail = side > 0 ? bar.high - bar.close : bar.close - bar.low;
    return atr > 0 && range * PRECISION * 10 >= 4 * atr && range * PRECISION * 10 <= 22 * atr &&
           side * (bar.open - level) >= 0 && side * (bar.close - bar.open) > 0 &&
           llabs(test - level) * PRECISION * 5 <= atr && tail * 3 <= range &&
           side * (bar.close - level) * PRECISION * 10 >= atr;
}

static const char* evaluate_setup(const json_t* rows, int last, int side, int64_t prior_atr, struct setup* setup)
{
    struct bar bar = bar_at(rows, last);
    struct bar previous = bar_at(rows, last - 1);
    int64_t range = bar.high - bar.low;
    setup->pattern = "none";
    setup->structure = structure_at(rows, last);
    setup->volume = relative_volume(rows, last);
    if (range)
    {
        setup->body = llabs(bar.close - bar.open) * BPS / range;
        setup->location = (bar.close - bar.low) * BPS / range;
    }
    if (!prior_atr || !range)
    {
        return "volatility";
    }
    setup->range_atr = range * PRECISION * BPS / prior_atr;
    if (!side)
    {
        return "weak_trend";
    }

    int64_t prior_level = boundary(rows, last - 1, side);
    bool retest = side * (previous.close - prior_level) > 0 && holds_level(bar, side, prior_level, prior_atr);
    int trigger = retest ? last - 1 : last;
    setup->level = boundary(rows, trigger, side);
    setup->structure = structure_at(rows, trigger);
    setup->fresh = first_break(rows, trigger, side);
    if (setup->structure != side)
    {
        return "structure";
    }
    if (!setup->fresh)
    {
        return "repeated_breakout";
    }
    if (setup->volume >= 0 && setup->volume < BPS)
    {
        return "volume";
    }

    if (retest)
    {
        struct indicators before = {0};
        int64_t volume = relative_volume(rows, trigger);
        if (volume >= 0 && volume < BPS)
        {
            return "volume";
        }
        if (!calculate(rows, trigger, &before) || !impulse(previous, side, prior_level, before.atr))
        {
            return "no_pattern";
        }
        setup->pattern = "retest";
        return NULL;
    }

    if (setup->range_atr < 8000 || setup->range_atr > 22000)
    {
        return "volatility";
    }
    if (side * (bar.close - bar.open) <= 0 || setup->body < 5500 ||
        (side > 0 ? setup->location < 7500 : setup->location > 2500))
    {
        return "candle";
    }
    if (!impulse(bar, side, setup->level, prior_atr))
    {
        return "no_pattern";
    }

    bool engulfing = side * (previous.close - previous.open) < 0 &&
                     side * (bar.open - previous.close) <= 0 && side * (bar.close - previous.open) > 0;
    setup->pattern = engulfing ? "engulfing_breakout" : "breakout";
    return NULL;
}

static json_t* setup_json(const struct setup* setup)
{
    const char* structure = setup->structure > 0 ? "up" : "down";
    return json_pack("{s:s,s:s,s:I,s:I,s:I,s:I,s:o,s:b}",
                     "pattern", setup->pattern, "structure", setup->structure ? structure : "mixed",
                     "level", (json_int_t)setup->level, "body_bps", (json_int_t)setup->body,
                     "close_bps", (json_int_t)setup->location, "range_atr_bps", (json_int_t)setup->range_atr,
                     "volume_bps", setup->volume < 0 ? json_null() : json_integer(setup->volume),
                     "fresh", setup->fresh);
}

json_t* market_decide_mark(const json_t* snapshot, const struct market_rules* rules)
{
    const json_t* rows = json_object_get(snapshot, "candles");
    size_t count = json_array_size(rows);
    json_t* result = trend_decision(snapshot, rules, count, false, true);
    if (!result || json_object_set_new(result, "version", json_integer(2)))
    {
        json_decref(result);
        return NULL;
    }

    json_t* indicators = json_object_get(result, "indicators");
    if (!json_is_object(indicators))
    {
        return result;
    }

    int side = (int)json_integer_value(json_object_get(indicators, "trend"));
    struct indicators prior = {0};
    struct setup setup = {0};
    int last = (int)count - 1;
    if (!calculate(rows, last, &prior))
    {
        json_decref(result);
        return NULL;
    }
    const char* reason = evaluate_setup(rows, last, side, prior.atr, &setup);
    const json_t* mark = json_object_get(snapshot, "mark_ticks");
    int64_t current = json_integer_value(mark);
    int64_t entry = field(json_array_get(rows, (size_t)last), 4);
    if (!reason && (!json_is_integer(mark) || current <= 0 || current > max_price))
    {
        reason = "unavailable";
    }
    if (!reason && (side * (current - setup.level) <= 0 || llabs(current - entry) * PRECISION * 2 > prior.atr))
    {
        reason = "price_moved";
    }

    if (json_object_set_new(result, "setup", setup_json(&setup)))
    {
        json_decref(result);
        return NULL;
    }
    if (reason && json_object_get(result, "levels"))
    {
        json_object_del(result, "levels");
        if (json_object_set_new(result, "status", json_string("no_signal")) ||
            json_object_set_new(result, "reason", json_string(reason)))
        {
            json_decref(result);
            return NULL;
        }
    }
    return result;
}
