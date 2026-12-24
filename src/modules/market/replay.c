#include "strategy.h"

#include <string.h>

// The target is one base unit. One part is 0.0001 of that unit. Cash flows
// are accumulated in tick-parts, with a single rounding per closed trade.
enum
{
    PARTS = 10000,
    SPLIT = 40,
    MAX_BARS = 101
};

struct bar
{
    int64_t open;
    int64_t high;
    int64_t low;
    int64_t close;
    int capacity;
    int funding;
    bool session;
    bool traded;
};

struct trade
{
    size_t opened;
    int side;
    int initial;
    int remaining;
    int64_t entry;
    int64_t gross;
    int64_t expenses;
    int64_t funding;
    const char* reason;
    json_t* events;
};

struct statistics
{
    int closed;
    int open;
    int wins;
    int losses;
    int rejects;
    int partial;
    int consecutive;
    int worst;
    int64_t net;
    int64_t peak;
    int64_t drawdown;
};

static int64_t field(const json_t* row, size_t i)
{
    return json_integer_value(json_array_get(row, i));
}

static int64_t cost(int64_t price, const struct market_rules* rules)
{
    return (price * (rules->fee_bps + rules->slippage_bps) + PARTS - 1) / PARTS;
}

static int64_t rounded(int64_t amount)
{
    return amount < 0 ? (amount - PARTS / 2) / PARTS : (amount + PARTS / 2) / PARTS;
}

static bool load_bars(const json_t* snapshot, struct bar* bars, size_t count)
{
    json_t* rows = json_object_get(snapshot, "candles");
    json_t* events = json_object_get(snapshot, "execution_events");
    if (events && (!json_is_array(events) || json_array_size(events) != count))
    {
        return false;
    }

    for (size_t i = 0; i < count; i++)
    {
        json_t* row = json_array_get(rows, i);
        struct bar* b = &bars[i];
        b->open = field(row, 1);
        b->high = field(row, 2);
        b->low = field(row, 3);
        b->close = field(row, 4);
        if (field(row, 5) < 0 || b->low <= 0 || b->high > INT64_C(400000000000) || b->open < b->low ||
            b->open > b->high || b->close < b->low || b->close > b->high)
        {
            return false;
        }

        // Without archived depth, cap each side at 5% of the PREVIOUS
        // closed volume. Zero trades in this interval preclude an actual fill.
        int64_t previous = i ? field(json_array_get(rows, i - 1), 5) : 0;
        int64_t capacity = previous / 200000;
        b->traded = field(row, 5) > 0;
        b->capacity = capacity > PARTS ? PARTS : (int)capacity;
        b->session = true;

        json_t* event = json_array_get(events, i);
        if (!event || json_is_null(event))
        {
            continue;
        }

        json_t* hours = json_object_get(event, "open");
        json_t* depth = json_object_get(event, "parts");
        json_t* rate = json_object_get(event, "funding_bps");
        int64_t available = json_integer_value(depth);
        int64_t funding = json_integer_value(rate);
        if (!json_is_object(event) || (hours && !json_is_boolean(hours)) ||
            (depth && !json_is_integer(depth)) || available < 0 || available > PARTS ||
            (rate && !json_is_integer(rate)) || funding < -1000 || funding > 1000)
        {
            return false;
        }

        b->session = !json_is_false(hours);
        b->funding = (int)funding;
        if (depth)
        {
            b->capacity = (int)available;
        }
    }

    return true;
}

static const char* unavailable(const struct bar* b)
{
    if (!b->session)
    {
        return "session_closed";
    }

    return !b->traded || !b->capacity ? "no_liquidity" : NULL;
}

static const char* exit_reason(const struct bar* b, int side, int64_t stop, int64_t target,
                               bool expired, int64_t* price)
{
    if (side > 0 ? b->low <= stop : b->high >= stop)
    {
        *price = (b->open - stop) * side < 0 ? b->open : stop;
        return "stop";
    }
    if (side > 0 ? b->high >= target : b->low <= target)
    {
        *price = target;
        return "target";
    }

    *price = b->close;
    return expired ? "horizon" : NULL;
}

static bool settle(struct trade* t, const struct bar* b, const struct market_rules* rules,
                   size_t i, int64_t stop, int64_t target)
{
    // A funding event takes place at the opening boundary, before new
    // entries. Use the side and remaining quantity from the previous bar.
    int64_t transfer = 0;
    if (i > t->opened && b->funding)
    {
        transfer = b->open * t->remaining * b->funding * t->side / PARTS;
        t->funding += transfer;
    }

    const char* skip = unavailable(b);
    if (skip)
    {
        return !json_array_append_new(t->events, json_pack("{s:i,s:s,s:I}", "index", (int)i,
                                                           "reason", skip, "funding_parts", (json_int_t)transfer));
    }

    int64_t price = b->open;
    if (!t->reason)
    {
        bool expired = i + 1 >= t->opened + (size_t)rules->horizon;
        t->reason = exit_reason(b, t->side, stop, target, expired, &price);
    }

    // Once triggered, outstanding exit quantity crosses at subsequent
    // tradable opens. A gap cannot undo a prior stop or fill.
    int quantity = 0;
    int64_t fees = 0;
    if (t->reason)
    {
        quantity = t->remaining < b->capacity ? t->remaining : b->capacity;
        fees = cost(price, rules) * quantity;
        t->expenses += fees;
        t->gross += (price - t->entry) * t->side * quantity;
        t->remaining -= quantity;
    }
    if (!quantity && !transfer)
    {
        return true;
    }

    json_t* item = json_pack("{s:i,s:s,s:i,s:I,s:I,s:I}", "index", (int)i,
                             "reason", t->reason ? t->reason : "funding", "parts", quantity,
                             "price", (json_int_t)price, "cost_parts", (json_int_t)fees,
                             "funding_parts", (json_int_t)transfer);
    return item && !json_array_append_new(t->events, item);
}

static json_t* execute(const struct bar* bars, size_t count, size_t i, const json_t* levels,
                       const struct market_rules* rules)
{
    if (i >= count)
    {
        return json_pack("{s:s}", "outcome", "pending");
    }

    int64_t entry = json_integer_value(json_object_get(levels, "entry"));
    int64_t stop = json_integer_value(json_object_get(levels, "stop"));
    int64_t target = json_integer_value(json_object_get(levels, "target"));
    int side = target > entry ? 1 : -1;
    const struct bar* first = &bars[i];
    const char* skip = unavailable(first);
    if (skip)
    {
        return json_pack("{s:s,s:i}", "outcome", skip, "index", (int)i);
    }
    if ((first->open - entry) * side > 0 || (first->open - stop) * side <= 0)
    {
        return json_pack("{s:s,s:i}", "outcome", "missed_open", "index", (int)i);
    }

    struct trade t = {
        .opened = i,
        .entry = first->open,
        .side = side,
        .initial = first->capacity,
        .remaining = first->capacity,
        .expenses = cost(first->open, rules) * first->capacity,
        .events = json_array(),
    };
    if (!t.events)
    {
        return NULL;
    }

    size_t j = i;
    for (; j < count; j++)
    {
        if (!settle(&t, &bars[j], rules, j, stop, target))
        {
            json_decref(t.events);
            return NULL;
        }
        if (!t.remaining)
        {
            break;
        }
    }

    json_t* fill = json_pack("{s:s,s:i,s:I,s:i,s:i,s:I,s:I,s:I,s:o}",
                             "outcome", t.remaining ? "open" : t.reason, "opened", (int)t.opened,
                             "entry", (json_int_t)t.entry, "parts", t.initial, "remaining", t.remaining,
                             "gross_parts", (json_int_t)t.gross, "cost_parts", (json_int_t)t.expenses,
                             "funding_parts", (json_int_t)t.funding, "events", t.events);
    if (!t.remaining)
    {
        int64_t net = rounded(t.gross - t.expenses - t.funding);
        if (json_object_set_new(fill, "closed", json_integer((int)j)) ||
            json_object_set_new(fill, "net_ticks", json_integer(net)))
        {
            json_decref(fill);
            return NULL;
        }
    }

    return fill;
}

static void record(struct statistics* s, const json_t* fill, int* busy)
{
    if (!json_object_get(fill, "opened"))
    {
        s->rejects++;
        return;
    }
    if (json_integer_value(json_object_get(fill, "parts")) < PARTS)
    {
        s->partial++;
    }

    json_t* result = json_object_get(fill, "net_ticks");
    if (!result)
    {
        *busy = MAX_BARS;
        s->open++;
        return;
    }

    *busy = (int)json_integer_value(json_object_get(fill, "closed"));
    int64_t change = json_integer_value(result);
    s->closed++;
    s->wins += change > 0;
    s->losses += change < 0;
    s->net += change;
    s->consecutive = change < 0 ? s->consecutive + 1 : 0;
    if (s->consecutive > s->worst)
    {
        s->worst = s->consecutive;
    }
    if (s->net > s->peak)
    {
        s->peak = s->net;
    }
    if (s->peak - s->net > s->drawdown)
    {
        s->drawdown = s->peak - s->net;
    }
}

static json_t* summary(const struct statistics* s, const struct bar* bars, size_t count,
                       const struct market_rules* rules, json_t* log)
{
    const struct bar* start = &bars[SPLIT];
    const struct bar* end = &bars[count - 1];
    bool comparable = !unavailable(start) && !unavailable(end);
    int64_t benchmark = end->close - start->open - cost(start->open, rules) - cost(end->close, rules);
    if (rules->cash_benchmark)
    {
        comparable = true;
        benchmark = 0;
    }

    json_t* metrics = json_pack("{s:i,s:i,s:i,s:i,s:i,s:i,s:I,s:s,s:o}",
                                "observations", (int)count - SPLIT, "losses", s->losses, "rejected", s->rejects,
                                "partial", s->partial, "loss_streak", s->worst, "delay", rules->delay_bars,
                                "drawdown", (json_int_t)s->drawdown, "benchmark", rules->cash_benchmark ? "cash" : "hold",
                                "benchmark_ticks", comparable ? json_integer(benchmark) : json_null());

    return json_pack("{s:i,s:i,s:i,s:i,s:I,s:o,s:s,s:o}", "split", SPLIT, "closed", s->closed,
                     "open", s->open, "wins", s->wins, "net_ticks", (json_int_t)s->net, "log", log,
                     "execution", "delayed_limit_stop_first_v2", "metrics", metrics);
}

json_t* market_replay(const json_t* snapshot, const struct market_rules* rules)
{
    size_t count = json_array_size(json_object_get(snapshot, "candles"));
    const char* reason = json_string_value(json_object_get(snapshot, "reason"));
    if (!rules || !reason || strcmp(reason, "ready") || count < 60 || count > MAX_BARS ||
        rules->delay_bars < 0 || rules->delay_bars > 5)
    {
        return NULL;
    }

    struct bar bars[MAX_BARS] = {0};
    if (!load_bars(snapshot, bars, count))
    {
        return NULL;
    }

    json_t* log = json_array();
    if (!log)
    {
        return NULL;
    }

    struct statistics stats = {0};
    int busy = -1;
    for (size_t i = SPLIT; i < count; i++)
    {
        json_t* d = market_decide(snapshot, rules, i + 1, true);
        if (!d)
        {
            json_decref(log);
            return NULL;
        }

        json_t* levels = json_object_get(d, "levels");
        json_t* fill = NULL;
        if (levels)
        {
            if ((int)i < busy)
            {
                fill = json_pack("{s:s}", "outcome", "busy");
            }
            else
            {
                size_t arrival = i + 1 + (size_t)rules->delay_bars;
                busy = (int)arrival;
                fill = execute(bars, count, arrival, levels, rules);
            }
            if (!fill)
            {
                json_decref(d);
                json_decref(log);
                return NULL;
            }

            record(&stats, fill, &busy);
        }

        json_t* row = json_pack("{s:i,s:O,s:O}", "index", (int)i, "decision", d,
                                "execution", fill ? fill : json_null());
        json_decref(d);
        json_decref(fill);
        if (!row || json_array_append_new(log, row))
        {
            json_decref(log);
            return NULL;
        }
    }

    return summary(&stats, bars, count, rules, log);
}
