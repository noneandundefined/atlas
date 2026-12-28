#include "brief.h"
#include "candles.h"
#include "strategy.h"
#include "integrations/spot.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static const char venue[] = "Binance Spot";
static const char interval[] = "1h";
static const char fixture_note[] = "ДЕМО · синтетические данные\n\n";

static const char* text(const json_t* object, const char* key)
{
    const char* value = json_string_value(json_object_get(object, key));
    return value ? value : "";
}

static bool supported(const char* symbol)
{
    if (!symbol)
    {
        return false;
    }

    size_t len = strlen(symbol);
    return len >= 5 && len <= 19 && !strcmp(symbol + len - 4, "USDT") &&
           strspn(symbol, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") == len;
}

static json_t* summary(const char* symbol, bool demo, const char* status, const char* reason)
{
    return json_pack("{s:s,s:s,s:s,s:b,s:s,s:s}", "symbol", symbol, "venue", venue, "interval", interval,
                     "fixture", demo, "status", status, "reason", reason);
}

static const char* conclusion(const char* reason, const char* side)
{
    if (!strcmp(reason, "trend_confirmed"))
    {
        return !strcmp(side, "short")
                   ? "По закрытым свечам виден нисходящий тренд."
                   : "По закрытым свечам подтверждён восходящий тренд.";
    }

    static const struct
    {
        const char* code;
        const char* message;
    } reasons[] = {
        {"spread", "Спред превышает предел стратегии. Вход по этому снимку пропускаю."},
        {"volume", "В закрытой свече нулевой объём. Оснований для входа нет."},
        {"weak_trend", "Нет согласованного сигнала по EMA, RSI и диапазону свечей."},
        {"costs", "С учётом расходов и шага цены расчётные уровни не проходят проверку стратегии."},
        {"unavailable", "Недостаточно данных об объёме или лучших заявках. Ликвидность не подтверждена."},
        {"stale", "Последнего ожидаемого закрытия ещё нет. По старым данным вход не оцениваю."},
        {"gap", "В закрытых свечах есть пропуск. Индикаторы и уровни не подтверждены."},
        {"session_closed", "Спотовый инструмент сейчас закрыт для торговли."},
        {"clock_skew", "Время площадки не удалось сверить. Свежесть данных не подтверждена."},
        {"warmup", "Для расчёта не хватает 40 последовательных закрытых свечей."},
        {"event", "Фильтр рыночных событий блокирует вход."},
        {"transport", "Не удалось получить подтверждённые свечи и стакан площадки."},
        {"disabled", "Источник спотовых данных выключен."},
    };

    for (size_t i = 0; i < sizeof(reasons) / sizeof(*reasons); i++)
    {
        if (!strcmp(reasons[i].code, reason))
        {
            return reasons[i].message;
        }
    }

    return "Площадка вернула неполные или несовместимые данные. Условия входа не подтверждены.";
}

static json_t* number(int64_t value, int64_t scale, int digits)
{
    char buffer[48];
    if (value < 0 || scale <= 0)
    {
        return NULL;
    }

    int n = snprintf(buffer, sizeof(buffer), "%lld.%0*lld", (long long)(value / scale),
                     digits, (long long)(value % scale));
    if (n <= 0 || (size_t)n >= sizeof(buffer))
    {
        return NULL;
    }
    while (buffer[n - 1] == '0')
    {
        n--;
    }
    if (buffer[n - 1] == '.')
    {
        n--;
    }
    buffer[n] = '\0';
    return json_string(buffer);
}

static json_t* price(int64_t ticks, int64_t step)
{
    if (ticks < 0 || step <= 0 || ticks > INT64_MAX / step)
    {
        return NULL;
    }
    return number(ticks * step, 100000000, 8);
}

static json_t* atr_price(int64_t units, int64_t step, int64_t precision)
{
    if (units < 0 || precision <= 0 || precision > 1000)
    {
        return NULL;
    }
    int64_t ticks = units / precision + (units % precision >= (precision + 1) / 2);
    if (!ticks && units)
    {
        json_t* tick = price(1, step);
        json_t* result = tick ? json_sprintf("<%s", json_string_value(tick)) : NULL;
        json_decref(tick);
        return result;
    }
    return price(ticks, step);
}

static json_t* levels(const json_t* input, int64_t step)
{
    if (!json_is_object(input))
    {
        return json_null();
    }

    json_t* out = json_pack("{s:s}", "side", text(input, "side"));
    const char* keys[] = {"entry", "stop", "target"};
    for (size_t i = 0; i < sizeof(keys) / sizeof(*keys); i++)
    {
        json_t* value = json_object_get(input, keys[i]);
        if (!json_is_integer(value) || json_object_set_new(out, keys[i], price(json_integer_value(value), step)))
        {
            json_decref(out);
            return NULL;
        }
    }
    return out;
}

static json_t* format(const json_t* brief, bool concise)
{
    json_t* observed = json_object_get(brief, "close_ms");
    const char* close = text(brief, "price");
    const char* demo = json_is_true(json_object_get(brief, "fixture")) ? fixture_note : "";
    char stamp[32] = "";
    struct tm utc;
    time_t timestamp = (time_t)(json_integer_value(observed) / 1000);
    bool dated = json_is_integer(observed) && gmtime_r(&timestamp, &utc) &&
                 strftime(stamp, sizeof(stamp), "%d.%m.%Y %H:%M UTC", &utc);
    json_t* market = dated && *close ? json_sprintf("\nЗакрытие %s USDT · %s", close, stamp) : json_string("");
    if (concise)
    {
        json_t* out = market ? json_sprintf("%s%s · 1 ч%s", demo, venue, json_string_value(market)) : NULL;
        json_decref(market);
        return out;
    }

    json_t* rsi = json_object_get(brief, "rsi_bps");
    json_t* rsi_text = json_is_integer(rsi) ? number(json_integer_value(rsi), 100, 2) : json_string("—");
    bool got_rsi_text = rsi_text != NULL;
    const char* atr = text(brief, "atr");
    const char* spread = text(brief, "spread_bps");
    json_t* indicators = json_string("");
    if (rsi_text && (json_is_integer(rsi) || *atr || *close || *spread))
    {
        json_decref(indicators);
        indicators = json_sprintf("\nRSI 14 %s · ATR 14 %s%s · спред %s%s", json_string_value(rsi_text),
                                  *atr ? atr : "нет данных", *atr ? " USDT" : "",
                                  *spread ? spread : "не подтверждён", *spread ? " б.п." : "");
    }
    json_decref(rsi_text);

    json_t* out = market && indicators && got_rsi_text
                      ? json_sprintf("%s**Условия рынка · %s**\n%s · 1 ч%s%s",
                                     demo, text(brief, "symbol"), venue, json_string_value(market),
                                     json_string_value(indicators))
                      : NULL;
    json_decref(indicators);
    json_decref(market);
    return out;
}

static json_t* finish(json_t* brief)
{
    json_t* scenario = json_object_get(brief, "levels");
    const char* reason = conclusion(text(brief, "reason"), text(scenario, "side"));
    if (!brief || json_object_set_new(brief, "reason_text", json_string(reason)) ||
        json_object_set_new(brief, "text", format(brief, false)) ||
        json_object_set_new(brief, "compact", format(brief, true)))
    {
        json_decref(brief);
        return NULL;
    }
    return brief;
}

json_t* market_brief_snapshot(const json_t* snapshot)
{
    json_t* instrument = json_object_get(snapshot, "instrument");
    const char* symbol = text(instrument, "contract");
    const char* frame = text(json_object_get(snapshot, "parameters"), "interval");
    int64_t step = json_integer_value(json_object_get(instrument, "step_units"));
    bool demo = !strcmp(text(instrument, "mode"), "fixture");
    if (!supported(symbol) || strcmp(frame, interval) || step <= 0 || strcmp(text(instrument, "venue"), venue))
    {
        return NULL;
    }

    json_t* candles = json_object_get(snapshot, "candles");
    size_t count = json_array_size(candles);
    json_t* decision = market_decide(snapshot, &market_default_rules, count, false);
    if (!decision)
    {
        return NULL;
    }

    json_t* scenario = json_object_get(decision, "levels");
    const char* side = text(scenario, "side");
    const char* status = !strcmp(side, "short") ? "short_scenario" : text(decision, "status");
    json_t* brief = summary(symbol, demo, status, text(decision, "reason"));
    json_t* out_levels = levels(scenario, step);
    json_t* latest = json_array_get(candles, count ? count - 1 : 0);
    json_t* close_field = json_object_get(snapshot, "closed_ms");
    int64_t closed = json_integer_value(close_field);
    int64_t close = json_integer_value(json_array_get(latest, 4));
    bool has_close = closed >= INT64_C(1000000000000) && closed < INT64_C(9999999999999) && close > 0;
    json_t* indicators = json_object_get(decision, "indicators");
    int64_t atr = json_integer_value(json_object_get(indicators, "atr"));
    int64_t precision = json_integer_value(json_object_get(indicators, "precision"));
    json_t* rsi = json_object_get(indicators, "rsi_bps");
    json_t* book = json_object_get(json_object_get(snapshot, "metrics"), "liquidity");
    json_t* spread_field = json_object_get(book, "spread_ticks");
    int64_t spread = json_integer_value(spread_field);
    int64_t bid = json_integer_value(json_object_get(book, "bid"));
    int64_t ask = json_integer_value(json_object_get(book, "ask"));
    bool has_book = !strcmp(text(snapshot, "reason"), "ready") && json_is_integer(spread_field) &&
                    bid > 0 && ask >= bid && spread == ask - bid && spread <= INT64_MAX / 1000000 && close > 0;
    int64_t spread_hundredths = has_book ? spread * 1000000 / close : 0;

    bool error = json_object_set_new(brief, "levels", out_levels) ||
                 json_object_set(brief, "observed_ms", json_object_get(snapshot, "observed_ms")) ||
                 (has_close && (json_object_set_new(brief, "close_ms", json_integer(closed + 1)) ||
                                json_object_set_new(brief, "price", price(close, step)))) ||
                 (precision && (json_object_set(brief, "rsi_bps", rsi) ||
                                json_object_set_new(brief, "atr", atr_price(atr, step, precision)))) ||
                 (has_book && json_object_set_new(brief, "spread_bps",
                                                  ask > bid && !spread_hundredths ? json_string("<1") : number(spread_hundredths, 100, 2)));
    json_decref(decision);
    if (error)
    {
        json_decref(brief);
        return NULL;
    }
    return finish(brief);
}

json_t* market_brief_read(const char* symbol, int64_t now_ms, bool (*progress)(void*), void* context)
{
    if (!supported(symbol) || now_ms <= 0 || !progress || !progress(context))
    {
        return NULL;
    }

    const char* transport = getenv("ATLAS_FEED_TRANSPORT");
    const char* telegram = getenv("TELEGRAM_TRANSPORT");
    bool direct = transport && !strcmp(transport, "direct");
    bool demo = transport && !strcmp(transport, "fixture") && (!telegram || strcmp(telegram, "direct"));
    if (!direct && !demo)
    {
        return finish(summary(symbol, false, "insufficient_data", "disabled"));
    }

    json_t* raw = spot_read(demo, symbol, interval, 0, false, progress, context);
    if (!progress(context))
    {
        json_decref(raw);
        return NULL;
    }
    if (!raw)
    {
        return finish(summary(symbol, demo, "insufficient_data", "transport"));
    }
    json_t* snapshot = market_normalize(raw, symbol, interval, demo, now_ms, 40);
    json_decref(raw);
    if (!snapshot)
    {
        return finish(summary(symbol, demo, "insufficient_data", "schema"));
    }
    json_t* result = market_brief_snapshot(snapshot);
    json_decref(snapshot);
    return result;
}
