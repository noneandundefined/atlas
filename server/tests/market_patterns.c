#include "modules/market/strategy.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static int distance(int ago)
{
    static const int recent[] = {0, 5, 3, 6, 3, 5};
    static const int wave[] = {8, 6, 9, 12, 10, 14, 11, 15};
    if (ago < 6)
    {
        return recent[ago];
    }
    ago -= 6;
    return 6 * (ago / 8) + wave[ago % 8];
}

static json_t* series(int side)
{
    json_t* rows = json_array();
    for (int i = 0; i < 60; i++)
    {
        int open = 10000 - side * distance(60 - i);
        int close = 10000 - side * distance(59 - i);
        int high = (open > close ? open : close) + 1;
        int low = (open < close ? open : close) - 1;
        assert(!json_array_append_new(rows, json_pack("[iiiiin]", i, open, high, low, close)));
    }

    return json_pack("{s:s,s:o,s:i}", "reason", "ready", "candles", rows, "mark_ticks", 10000);
}

static void check(json_t* snapshot, const char* reason, const char* pattern)
{
    json_t* result = market_decide_mark(snapshot, &market_default_rules);
    assert(result && json_integer_value(json_object_get(result, "version")) == 2);
    assert(!strcmp(json_string_value(json_object_get(result, "reason")), reason));
    json_t* levels = json_object_get(result, "levels");
    json_t* setup = json_object_get(result, "setup");
    const char* status = json_string_value(json_object_get(result, "status"));
    if (pattern)
    {
        assert(levels && !strcmp(status, "candidate"));
        assert(!strcmp(json_string_value(json_object_get(setup, "pattern")), pattern));
        assert(json_is_true(json_object_get(setup, "fresh")));
        bool up = !strcmp(json_string_value(json_object_get(levels, "side")), "long");
        assert(json_integer_value(json_object_get(setup, "level")) == (up ? 9998 : 10002));
        if (json_is_null(json_array_get(json_array_get(json_object_get(snapshot, "candles"), 59), 5)))
        {
            assert(json_is_null(json_object_get(setup, "volume_bps")));
        }
    }
    else
    {
        assert(!levels && strcmp(status, "candidate"));
        if (!strcmp(status, "no_signal"))
        {
            assert(json_integer_value(json_object_get(json_object_get(result, "indicators"), "atr")) > 0);
        }
    }
    json_decref(result);
}

static void breakout(int side)
{
    json_t* snapshot = series(side);
    check(snapshot, "trend_confirmed", "engulfing_breakout");
    json_object_del(snapshot, "mark_ticks");
    check(snapshot, "unavailable", NULL);
    json_object_set_new(snapshot, "mark_ticks", json_integer(10000 - 2 * side));
    check(snapshot, "price_moved", NULL);
    json_object_set_new(snapshot, "mark_ticks", json_integer(10000 + 100 * side));
    check(snapshot, "price_moved", NULL);

    json_t* rows = json_object_get(snapshot, "candles");
    json_object_set_new(snapshot, "mark_ticks", json_integer(10000 + 2 * side));
    assert(!json_array_append_new(rows, json_pack("[iiiiin]", 60, 10000,
                                                  side > 0 ? 10003 : 10002,
                                                  side > 0 ? 9998 : 9997, 10000 + 2 * side)));
    check(snapshot, "trend_confirmed", "retest");
    json_array_set_new(rows, 60, json_pack("[iiiiin]", 60, 10000, side > 0 ? 10006 : 10000, side > 0 ? 10000 : 9994, 10000 + 5 * side));
    check(snapshot, "repeated_breakout", NULL);
    json_decref(snapshot);
}

static void volume(void)
{
    json_t* snapshot = series(1);
    json_t* rows = json_object_get(snapshot, "candles");
    for (size_t i = 0; i < json_array_size(rows); i++)
    {
        json_array_set_new(json_array_get(rows, i), 5, json_integer(INT64_MAX));
    }
    check(snapshot, "trend_confirmed", "engulfing_breakout");
    json_t* last = json_array_get(rows, 59);
    json_array_set_new(last, 5, json_integer(INT64_MAX - 1));
    check(snapshot, "volume", NULL);
    json_array_set_new(last, 5, json_integer(0));
    check(snapshot, "volume", NULL);
    json_object_set_new(snapshot, "mark_ticks", json_integer(10002));
    json_array_append_new(rows, json_pack("[iiiiiI]", 60, 10000, 10003, 9998, 10002, (json_int_t)INT64_MAX));
    check(snapshot, "volume", NULL);
    json_decref(snapshot);
}

int main(void)
{
    breakout(1);
    breakout(-1);
    volume();

    json_t* snapshot = series(1);
    json_t* rows = json_object_get(snapshot, "candles");
    json_t* last = json_array_get(rows, 59);
    json_array_set_new(last, 2, json_integer(10004));
    check(snapshot, "candle", NULL);
    json_array_set_new(last, 2, json_integer(10020));
    check(snapshot, "volatility", NULL);
    json_array_set_new(last, 2, json_integer(10001));
    json_array_set_new(json_array_get(rows, 58), 1, json_integer(9995));
    check(snapshot, "trend_confirmed", "breakout");
    json_array_set_new(json_array_get(rows, 50), 3, json_integer(9900));
    check(snapshot, "structure", NULL);
    json_array_set_new(last, 1, json_integer(10100));
    check(snapshot, "precision", NULL);
    json_object_set_new(snapshot, "reason", json_string("stale"));
    check(snapshot, "stale", NULL);
    json_object_set_new(snapshot, "reason", json_string("ready"));
    json_array_clear(rows);
    check(snapshot, "warmup", NULL);
    json_decref(snapshot);
    puts("Market breakout and retest checks OK");
    return 0;
}
