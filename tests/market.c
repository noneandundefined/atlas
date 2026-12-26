#include "modules/market/candles.h"

#include "modules/market/strategy.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static void check(json_t* data, int64_t now, const char* reason)
{
    json_t* item = market_normalize(data, "BTCUSDT", "1h", false, now, 1);
    assert(item);
    assert(!strcmp(json_string_value(json_object_get(item, "reason")), reason));
    json_decref(item);
}

static json_t* series(int step)
{
    json_t* rows = json_array();
    for (int i = 0; i < 80; i++)
    {
        int n = 10000 + step * i;
        int open = n - step;
        int top = (n > open ? n : open) + 10;
        int bottom = (n < open ? n : open) - 10;
        assert(!json_array_append_new(rows, json_pack("[iiiiii]", i, open, top, bottom, n, 2000000000)));
    }

    return json_pack("{s:s,s:o,s:{s:{s:i}}}", "reason", "ready", "candles", rows,
                     "metrics", "liquidity", "spread_ticks", 1);
}

static void verify(const json_t* snapshot, const char* expected)
{
    json_t* d = market_decide(snapshot, &market_default_rules, 60, false);
    assert(d && !strcmp(json_string_value(json_object_get(d, "reason")), expected));
    json_decref(d);
}

static void strategy_tests(void)
{
    json_t* rising = series(10);
    json_t* d = market_decide(rising, &market_default_rules, 60, false);
    json_t* a = json_object_get(d, "indicators");
    assert(json_integer_value(json_object_get(a, "ema12")) == 10535000);
    assert(json_integer_value(json_object_get(a, "ema26")) == 10465000);
    assert(json_integer_value(json_object_get(a, "macd")) == 70000);
    assert(json_integer_value(json_object_get(a, "signal")) == 70000);
    assert(json_integer_value(json_object_get(a, "atr")) == 30000);
    assert(json_integer_value(json_object_get(a, "rsi_bps")) == 10000);
    assert(json_integer_value(json_object_get(a, "support")) == 10370);
    assert(json_integer_value(json_object_get(a, "resistance")) == 10590);
    assert(json_integer_value(json_object_get(a, "trend")) == 1);
    assert(!strcmp(json_string_value(json_object_get(json_object_get(d, "levels"), "side")), "long"));
    json_decref(d);

    json_t* flat = series(0);
    verify(flat, "weak_trend");
    d = market_decide(flat, &market_default_rules, 60, false);
    assert(json_integer_value(json_object_get(json_object_get(d, "indicators"), "rsi_bps")) == 5000);
    json_decref(d);
    json_decref(flat);

    json_t* falling = series(-10);
    d = market_decide(falling, &market_default_rules, 60, false);
    a = json_object_get(d, "indicators");
    assert(json_integer_value(json_object_get(a, "rsi_bps")) == 0);
    assert(json_integer_value(json_object_get(a, "trend")) == -1);
    assert(!strcmp(json_string_value(json_object_get(json_object_get(d, "levels"), "side")), "short"));
    json_decref(d);
    json_decref(falling);

    json_t* metrics = json_object_get(rising, "metrics");
    assert(!json_object_set_new(metrics, "event_risk", json_true()));
    verify(rising, "event");
    json_object_del(metrics, "event_risk");
    assert(!json_object_set_new(metrics, "open_interest", json_integer(0)));
    verify(rising, "interest");
    json_object_del(metrics, "open_interest");
    assert(!json_object_set_new(metrics, "funding", json_integer(-11)));
    verify(rising, "funding");
    json_object_del(metrics, "funding");
    assert(!json_object_set_new(json_object_get(metrics, "liquidity"), "spread_ticks", json_integer(11)));
    verify(rising, "spread");

    json_t* first = market_replay(rising, &market_default_rules);
    json_t* rows = json_object_get(rising, "candles");
    json_t* next = json_array_get(rows, 41);
    assert(!json_array_set_new(next, 2, json_integer(11000)));
    assert(!json_array_set_new(next, 3, json_integer(9000)));
    json_t* second = market_replay(rising, &market_default_rules);
    json_t* before = json_array_get(json_object_get(first, "log"), 0);
    json_t* after = json_array_get(json_object_get(second, "log"), 0);
    assert(json_equal(json_object_get(before, "decision"), json_object_get(after, "decision")));
    json_t* fill = json_object_get(after, "execution");
    assert(!strcmp(json_string_value(json_object_get(fill, "outcome")), "stop"));
    assert(json_integer_value(json_object_get(fill, "opened")) == 41);
    assert(json_integer_value(json_object_get(fill, "net_ticks")) == -86);
    json_decref(first);
    json_decref(second);

    for (size_t i = 41; i < 80; i++)
    {
        assert(!json_array_set_new(rows, i, json_pack("[iiiiii]", (int)i, 10400, 10400, 10400, 10400, 2000000000)));
    }
    json_t* constant = market_replay(rising, &market_default_rules);
    fill = json_object_get(json_array_get(json_object_get(constant, "log"), 0), "execution");
    assert(json_integer_value(json_object_get(fill, "net_ticks")) == -26);
    json_decref(constant);
    json_decref(rising);
}

static json_t* first_fill(json_t* replay)
{
    assert(replay);
    json_t* first = json_array_get(json_object_get(replay, "log"), 0);
    return json_object_get(first, "execution");
}

static void history_tests(void)
{
    json_t* history = series(10);
    json_t* rows = json_object_get(history, "candles");
    json_t* initial = market_decide(history, &market_default_rules, 80, true);
    assert(initial && json_object_get(initial, "levels"));

    // Future bars reverse the trend. The historical decision must not change.
    for (int i = 80; i < 300; i++)
    {
        int n = 10790 - (i - 79) * 10;
        assert(!json_array_append_new(rows, json_pack("[iiiiii]", i, n + 10, n + 20, n - 10, n, 2000000000)));
    }

    json_t* after = market_decide(history, &market_default_rules, 80, true);
    assert(json_equal(initial, after));
    json_t* replay = market_replay(history, &market_default_rules);
    assert(json_array_size(json_object_get(replay, "log")) == 260);
    json_t* validation = json_object_get(replay, "validation");
    assert(json_integer_value(json_object_get(validation, "start")) == 170);
    assert(json_is_true(json_object_get(validation, "compared")));
    assert(json_integer_value(json_object_get(validation, "closed")) > 0);

    // Removing all liquidity from the held-out period changes only its result.
    for (size_t i = 170; i < 300; i++)
    {
        assert(!json_array_set_new(json_array_get(rows, i), 5, json_integer(0)));
    }

    json_t* changed = market_replay(history, &market_default_rules);
    json_t* second = json_object_get(changed, "validation");
    assert(json_equal(json_object_get(validation, "horizon"), json_object_get(second, "horizon")));
    assert(json_equal(json_object_get(validation, "baseline_ticks"), json_object_get(second, "baseline_ticks")));
    assert(json_equal(json_object_get(validation, "alternative_ticks"), json_object_get(second, "alternative_ticks")));
    assert(json_integer_value(json_object_get(second, "closed")) == 0);
    json_decref(changed);
    json_decref(replay);
    json_decref(after);
    json_decref(initial);
    json_decref(history);
}

static void execution_tests(void)
{
    json_t* rising = series(10);
    json_t* events = json_array();
    assert(events);
    for (int i = 0; i < 80; i++)
    {
        assert(!json_array_append_new(events, json_null()));
    }
    assert(!json_object_set_new(rising, "execution_events", events));

    struct market_rules rules = market_default_rules;
    rules.cash_benchmark = true;
    rules.delay_bars = 1;
    assert(!json_array_set_new(events, 42, json_pack("{s:b}", "open", 0)));
    json_t* replay = market_replay(rising, &rules);
    assert(!strcmp(json_string_value(json_object_get(first_fill(replay), "outcome")), "session_closed"));
    json_decref(replay);

    assert(!json_array_set_new(events, 42, json_pack("{s:i}", "parts", 0)));
    replay = market_replay(rising, &rules);
    assert(!strcmp(json_string_value(json_object_get(first_fill(replay), "outcome")), "no_liquidity"));
    json_decref(replay);

    rules.delay_bars = 0;
    assert(!json_array_set_new(events, 41, json_pack("{s:i}", "parts", 5000)));
    assert(!json_array_set_new(events, 42, json_pack("{s:i}", "funding_bps", 10)));
    assert(!json_array_set_new(events, 46, json_pack("{s:i}", "parts", 1000)));
    assert(!json_array_set_new(events, 47, json_pack("{s:b}", "open", 0)));
    replay = market_replay(rising, &rules);
    json_t* fill = first_fill(replay);
    assert(json_integer_value(json_object_get(fill, "parts")) == 5000);
    assert(json_integer_value(json_object_get(fill, "funding_parts")) == 52050);
    assert(json_integer_value(json_object_get(fill, "closed")) == 48);
    assert(json_integer_value(json_object_get(fill, "gross_parts")) == 340000);
    assert(json_integer_value(json_object_get(fill, "cost_parts")) == 130000);
    assert(json_integer_value(json_object_get(fill, "net_ticks")) == 16);
    assert(json_array_size(json_object_get(fill, "events")) == 4);
    assert(json_integer_value(json_object_get(json_object_get(replay, "metrics"), "partial")) == 1);
    json_decref(replay);

    assert(!json_array_set_new(events, 42, json_pack("{s:i}", "funding_bps", -10)));
    replay = market_replay(rising, &rules);
    assert(json_integer_value(json_object_get(first_fill(replay), "net_ticks")) == 26);
    json_decref(replay);

    assert(!json_array_set_new(events, 41, json_pack("{s:i}", "parts", 10001)));
    assert(!market_replay(rising, &rules));
    json_decref(rising);
}

int main(void)
{
    strategy_tests();
    history_tests();
    execution_tests();

    const int64_t clock = INT64_C(1800000000000);
    json_t* raw = json_loads(
        "{\"metadata\":{\"symbols\":[{\"symbol\":\"BTCUSDT\",\"baseAsset\":\"BTC\","
        "\"quoteAsset\":\"USDT\",\"isSpotTradingAllowed\":true,\"status\":\"TRADING\","
        "\"filters\":[{\"filterType\":\"PRICE_FILTER\",\"tickSize\":\"0.00000001\"}]}]},"
        "\"clock\":{\"serverTime\":1800000000000},"
        "\"bars\":[[1799996400000,\"1.0\",\"2\",\"0.00000001\",\"1.00000001\","
        "\"0\",1799999999999,\"0\",1,\"0\",\"0\",\"0\"]]}",
        JSON_REJECT_DUPLICATES, NULL);
    assert(raw);
    assert(!market_normalize(NULL, "BTCUSDT", "1h", true, 0, 1));
    assert(!market_normalize(raw, "ETHUSDT", "1h", true, 0, 1));
    assert(!market_normalize(raw, "BTCUSDT", "1m", true, 0, 1));
    assert(!market_normalize(raw, "BTCUSDT", "1h", true, 0, 101));
    check(raw, clock, "ready");
    check(raw, clock - 60001, "clock_skew");
    check(raw, clock + 60001, "clock_skew");

    json_t* item = market_normalize(raw, "BTCUSDT", "1h", true, 0, 1);
    json_t* first = json_array_get(json_object_get(item, "candles"), 0);
    assert(json_integer_value(json_array_get(first, 4)) == 100000001);
    assert(json_is_integer(json_array_get(first, 5)) && json_integer_value(json_array_get(first, 5)) == 0);
    assert(json_is_null(json_object_get(json_object_get(item, "metrics"), "liquidity")));
    json_decref(item);

    json_t* row = json_array_get(json_object_get(raw, "bars"), 0);
    const char* invalid[] = {"-1", "9", "1e-8", "0.", "1.000000001", "9223372036854775808", "", NULL};
    for (size_t i = 0; invalid[i]; i++)
    {
        assert(!json_array_set_new(row, 4, json_string(invalid[i])));
        assert(!market_normalize(raw, "BTCUSDT", "1h", true, 0, 1));
    }
    assert(!json_array_set_new(row, 4, json_string("1.00")));
    assert(!json_array_set_new(row, 6, json_integer(1800000000000LL)));
    assert(!market_normalize(raw, "BTCUSDT", "1h", true, 0, 1));
    json_decref(raw);
    puts("market: exact ticks, zero volume, skew, symbol, bounds and invalid prices ok");
    return 0;
}
