#include "modules/market/brief.h"
#include "integrations/spot.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const int64_t now_ms = INT64_C(1800000000000);
static const int64_t hour_ms = INT64_C(3600000);
static json_t* response;
static bool feed_fixture;
static int feed_calls;

json_t* spot_read(bool demo, const char* symbol, const char* frame, json_int_t version, bool history,
                  bool (*progress)(void*), void* context)
{
    assert(!strcmp(symbol, "BTCUSDT") && !strcmp(frame, "1h"));
    assert(version == 0 && !history && progress(context));
    feed_fixture = demo;
    feed_calls++;
    return json_incref(response);
}

static bool running(void* context)
{
    return !context || *(const bool*)context;
}

static const char* string(const json_t* result, const char* key)
{
    const char* value = json_string_value(json_object_get(result, key));
    assert(value);
    return value;
}

static json_t* decimal(int cents)
{
    return json_sprintf("%d.%02d", cents / 100, cents % 100);
}

static json_t* series(int slope, int offset)
{
    json_t* market = json_loads(
        "{\"metadata\":{\"symbols\":[{\"symbol\":\"BTCUSDT\",\"baseAsset\":\"BTC\","
        "\"quoteAsset\":\"USDT\",\"isSpotTradingAllowed\":true,\"status\":\"TRADING\","
        "\"filters\":[{\"filterType\":\"PRICE_FILTER\",\"tickSize\":\"0.01\"}]}]},"
        "\"clock\":{\"serverTime\":1800000000000},\"bars\":[],"
        "\"book\":{\"symbol\":\"BTCUSDT\",\"bidPrice\":\"104.00\",\"askPrice\":\"104.01\","
        "\"bidQty\":\"0.01\",\"askQty\":\"0.01\"}}",
        JSON_REJECT_DUPLICATES, NULL);
    assert(market);

    json_t* book = json_object_get(market, "book");
    int observed = 10000 + offset + slope * 40;
    assert(!json_object_set_new(book, "bidPrice", decimal(observed)));
    assert(!json_object_set_new(book, "askPrice", decimal(observed + 1)));

    json_t* rows = json_object_get(market, "bars");
    for (int i = 0; i < 42; i++)
    {
        int64_t start = now_ms + (i - 41) * hour_ms;
        int close = offset + (i < 41 ? 10000 + slope * i : 30000);
        int previous = close - slope;
        int high = (close > previous ? close : previous) + 10;
        int low = (close < previous ? close : previous) - 10;
        assert(!json_array_append_new(rows, json_pack("[IoooosIsisss]", (json_int_t)start,
                                                      decimal(previous), decimal(high), decimal(low), decimal(close),
                                                      "1", (json_int_t)(start + hour_ms - 1), "0", 1, "0", "0", "0")));
    }

    return market;
}

static json_t* check(const char* status, const char* reason)
{
    json_t* result = market_brief_read("BTCUSDT", now_ms, running, NULL);
    assert(result);
    assert(!strcmp(string(result, "status"), status));
    assert(!strcmp(string(result, "reason"), reason));
    assert(!strcmp(string(result, "venue"), "Binance Spot"));
    assert(!strcmp(string(result, "interval"), "1h"));
    return result;
}

int main(void)
{
    assert(!setenv("ATLAS_FEED_TRANSPORT", "fixture", 1));
    assert(!setenv("TELEGRAM_TRANSPORT", "local", 1));
    response = series(10, 0);

    bool cancelled = false;
    assert(!market_brief_read("BTCUSDT&interval=1m", now_ms, running, NULL));
    assert(!market_brief_read("BTCUSDC", now_ms, running, NULL));
    assert(!market_brief_read("BTCUSDT", now_ms, running, &cancelled));
    assert(!feed_calls);

    json_t* result = check("candidate", "trend_confirmed");
    assert(feed_fixture && json_is_true(json_object_get(result, "fixture")));
    assert(json_integer_value(json_object_get(result, "close_ms")) == now_ms);
    assert(!strcmp(string(result, "price"), "104"));
    assert(!strcmp(string(result, "spread_bps"), "0.96"));
    assert(json_integer_value(json_object_get(result, "rsi_bps")) == 10000);
    assert(strstr(string(result, "text"), "синтетические данные"));
    assert(strstr(string(result, "text"), "UTC"));
    assert(!strcmp(string(result, "atr"), "0.3"));
    assert(strstr(string(result, "reason_text"), "восходящий тренд"));
    assert(strstr(string(result, "compact"), "Закрытие 104 USDT"));
    assert(!strstr(string(result, "compact"), "ATR"));
    assert(!strcmp(string(json_object_get(result, "levels"), "side"), "long"));
    json_decref(result);

    json_t* book = json_object_get(response, "book");
    assert(!json_object_set_new(book, "askPrice", json_string("105.00")));
    result = check("no_signal", "spread");
    assert(json_is_null(json_object_get(result, "levels")));
    assert(strstr(string(result, "reason_text"), "Спред превышает"));
    json_decref(result);

    assert(!json_object_del(response, "book"));
    result = check("insufficient_data", "unavailable");
    assert(!json_object_get(result, "spread_bps"));
    assert(strstr(string(result, "text"), "спред не подтверждён"));
    assert(!strcmp(string(result, "price"), "104"));
    json_decref(result);

    json_t* candles = json_object_get(response, "bars");
    assert(!json_array_remove(candles, 40));
    result = check("insufficient_data", "stale");
    assert(!json_object_get(result, "rsi_bps"));
    assert(!strcmp(string(result, "price"), "103.9"));
    assert(json_integer_value(json_object_get(result, "close_ms")) == now_ms - hour_ms);
    assert(json_is_null(json_object_get(result, "levels")));
    json_decref(result);
    json_decref(response);

    response = series(-10, 0);
    result = check("short_scenario", "trend_confirmed");
    assert(!strcmp(string(json_object_get(result, "levels"), "side"), "short"));
    assert(strstr(string(result, "reason_text"), "нисходящий тренд"));
    assert(!strstr(string(result, "text"), "стоп"));
    json_decref(result);
    json_decref(response);

    response = series(10, 10000000);
    result = check("candidate", "trend_confirmed");
    assert(!strcmp(string(result, "spread_bps"), "<1"));
    assert(strstr(string(result, "text"), "спред <1 б.п."));
    json_decref(result);

    book = json_object_get(response, "book");
    assert(!json_object_set(book, "askPrice", json_object_get(book, "bidPrice")));
    result = check("candidate", "trend_confirmed");
    assert(!strcmp(string(result, "spread_bps"), "0"));
    json_decref(result);
    json_decref(response);
    response = NULL;

    assert(!setenv("ATLAS_FEED_TRANSPORT", "direct", 1));
    result = check("insufficient_data", "transport");
    assert(!feed_fixture && json_is_false(json_object_get(result, "fixture")));
    assert(!json_object_get(result, "price"));
    json_decref(result);

    int before = feed_calls;
    assert(!setenv("TELEGRAM_TRANSPORT", "direct", 1));
    assert(!setenv("ATLAS_FEED_TRANSPORT", "fixture", 1));
    result = check("insufficient_data", "disabled");
    assert(feed_calls == before);
    assert(!strstr(string(result, "text"), "ДЕМО"));
    json_decref(result);
    puts("market brief: closed candles, exact prices, spread, absent book, stale and fail-closed transport");
    return 0;
}
