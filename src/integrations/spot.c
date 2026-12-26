#include "integrations/spot.h"
#include "integrations/http.h"

#include <string.h>

static json_t* fetch(bool demo, json_t* path, bool (*running)(void*), void* context)
{
    const char* root = demo ? "http://emulator:8090/market" : "https://data-api.binance.vision";
    json_t* url = path ? json_sprintf("%s/api/v3/%s", root, json_string_value(path)) : NULL;
    json_decref(path);
    if (!url || !running(context))
    {
        json_decref(url);
        return NULL;
    }

    struct http_request request = {
        .url = json_string_value(url),
        .get = true,
        .public_https = !demo,
        .progress = running,
        .context = context,
    };
    struct http_response response = http_post(&request);
    json_decref(url);
    if (response.status != 200 || response.transport_error || response.invalid ||
        response.cancelled || json_object_get(response.body, "code"))
    {
        json_decref(response.body);
        return NULL;
    }
    return response.body;
}

static bool extend_history(json_t* bars, bool demo, const char* symbol, const char* interval,
                           bool (*running)(void*), void* context)
{
    json_int_t cursor = json_integer_value(json_array_get(json_array_get(bars, 0), 0));
    for (unsigned page = 0; page < 2; page++)
    {
        if (cursor <= 0)
        {
            return false;
        }

        json_t* path = json_sprintf("klines?symbol=%s&interval=%s&limit=100&endTime=%lld",
                                    symbol, interval, (long long)cursor - 1);
        json_t* earlier = fetch(demo, path, running, context);
        size_t count = json_array_size(earlier);
        json_int_t start = json_integer_value(json_array_get(json_array_get(earlier, 0), 0));
        if (!json_is_array(earlier) || count > 100 || (count && (start <= 0 || start >= cursor)) ||
            json_array_extend(bars, earlier))
        {
            json_decref(earlier);
            return false;
        }
        json_decref(earlier);
        if (count < 100)
        {
            break;
        }
        cursor = start;
    }
    return true;
}

json_t* spot_read(bool demo, const char* symbol, const char* interval, json_int_t frame, bool history,
                  bool (*running)(void*), void* context)
{
    if (!symbol || !interval || !running || strlen(symbol) < 5 || strlen(symbol) > 20 ||
        strspn(symbol, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") != strlen(symbol) ||
        (strcmp(interval, "15m") && strcmp(interval, "1h") && strcmp(interval, "4h")))
    {
        return NULL;
    }

    json_t* metadata = fetch(demo, json_sprintf("exchangeInfo?symbol=%s", symbol), running, context);
    if (!metadata)
    {
        return NULL;
    }

    // Sample exchange time before requesting klines. A candle that closes
    // while the request is in flight must wait for the next snapshot.
    bool stream = demo && frame > 0;
    json_t* clock = fetch(demo, stream ? json_sprintf("time?frame=%lld", (long long)frame) : json_string("time"), running, context);
    json_t* path = stream ? json_sprintf("klines?symbol=%s&interval=%s&limit=101&frame=%lld", symbol, interval, (long long)frame)
                          : json_sprintf("klines?symbol=%s&interval=%s&limit=101", symbol, interval);
    json_t* bars = clock ? fetch(demo, path,
                                 running, context)
                         : NULL;
    if (!clock)
    {
        json_decref(path);
    }
    if (!bars || (history && !extend_history(bars, demo, symbol, interval, running, context)))
    {
        json_decref(bars);
        json_decref(metadata);
        json_decref(clock);
        return NULL;
    }
    path = stream ? json_sprintf("ticker/bookTicker?symbol=%s&frame=%lld", symbol, (long long)frame)
                  : json_sprintf("ticker/bookTicker?symbol=%s", symbol);
    json_t* book = fetch(demo, path, running, context);
    return json_pack("{s:o,s:o,s:o,s:o}", "metadata", metadata, "clock", clock, "bars", bars,
                     "book", book ? book : json_null());
}
