#include "market.h"
#include "candles.h"
#include "strategy.h"
#include "integrations/spot.h"
#include "integrations/dialog.h"
#include "providers/local.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

enum price_source
{
    SOURCE_OFF,
    SOURCE_FIXTURE,
    SOURCE_DIRECT
};

static enum price_source price_source(void)
{
    const char* mode = getenv("ATLAS_MARKET_TRANSPORT");
    if (mode && !strcmp(mode, "direct"))
    {
        return SOURCE_DIRECT;
    }

    const char* transport = getenv("TELEGRAM_TRANSPORT");
    const char* enabled = getenv("ENABLE_MARKET_DEMO");
    if ((mode && strcmp(mode, "fixture")) || (enabled && strcmp(enabled, "true")) ||
        (transport && !strcmp(transport, "direct")))
    {
        return SOURCE_OFF;
    }

    // A test assistant must opt in to fixtures separately from the emulator.
    const char* test = getenv("ATLAS_TEST_ASSISTANT");
    if (test && !strcmp(test, "1") && (!mode || !enabled || !transport || strcmp(transport, "local")))
    {
        return SOURCE_OFF;
    }

    return SOURCE_FIXTURE;
}

static bool spot_command(const char* text)
{
    const char* commands[] = {"/market", "/signal", "/watch", "/unwatch", "/size", "/backtest", "/paper",
                              "/results", "/trades", "/capital", "/portfolio", "/positions", "/position", "/close", "/history", "/journal", NULL};
    size_t length = strcspn(text, " ");
    for (size_t i = 0; commands[i]; i++)
    {
        if (length == strlen(commands[i]) && !strncmp(text, commands[i], length))
        {
            return true;
        }
    }

    return false;
}

static bool stop_command(const char* text)
{
    return !strncmp(text, "/unwatch ", 9) || !strncmp(text, "/paper stop ", 12);
}

enum market_route market_route(const struct atlas_job* job, bool assistant)
{
    const char* kind = json_text(job->event, "kind");
    const char* text = json_text(job->event, "text");
    bool typed = !*job->action && !strcmp(kind, "text");
    if (!strncmp(job->action, "sample_", 7) || (typed && !strcmp(text, "/signal demo")))
    {
        return assistant ? MARKET_WALLET_ONLY : MARKET_UNHANDLED;
    }

    bool scheduled = !strcmp(kind, "scan") || !strcmp(kind, "paper");
    bool button = !strcmp(job->action, "signal_card") || !strcmp(job->action, "market_view") || !strcmp(job->action, "market");
    bool shortcut = !assistant && typed && (!strcmp(text, "Проверить рынок") || !strcmp(text, "Дай сигнал"));
    if (!scheduled && !button && !shortcut && !(typed && spot_command(text)))
    {
        return MARKET_UNHANDLED;
    }

    // Existing subscriptions can still be stopped after public quotes are disabled.
    if (assistant && price_source() == SOURCE_OFF && !scheduled && !(typed && stop_command(text)))
    {
        return MARKET_WALLET_ONLY;
    }

    return json_object_size(job->profile) ? MARKET_SPOT : MARKET_UNHANDLED;
}

struct market_request
{
    PGconn* db;
    const struct atlas_config* config;
    const struct atlas_job* job;
    const volatile sig_atomic_t* stopping;
    time_t expiry;
    int64_t next_check;
    bool demo;
    json_int_t frame;
};

static bool running(void* opaque)
{
    struct market_request* ctx = opaque;
    struct timespec now;
    if (*ctx->stopping || clock_gettime(CLOCK_MONOTONIC, &now) || now.tv_sec >= ctx->expiry)
    {
        return false;
    }

    int64_t ms = (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
    if (ms >= ctx->next_check)
    {
        if (!db_renew(ctx->db, ctx->config, ctx->job))
        {
            return false;
        }

        ctx->next_check = ms + 200;
    }

    return true;
}

static bool options(const struct atlas_job* job, char symbol[21], const char** interval)
{
    const char* text = json_text(job->event, "text");
    const char* pair = "BTCUSDT";
    *interval = "1h";

    if (!strcmp(job->action, "market_view"))
    {
        pair = json_text(job->selection, "symbol");
        *interval = json_text(job->selection, "interval");
    }
    else if (!strncmp(text, "/market ", 8))
    {
        pair = text + 8;
        const char* space = strchr(pair, ' ');
        if (space)
        {
            *interval = space + 1;
        }
    }

    size_t n = strcspn(pair, " ");
    if (n < 5 || n > 20 || strspn(pair, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") != n)
    {
        return false;
    }

    memcpy(symbol, pair, n);
    symbol[n] = 0;

    return !strcmp(*interval, "15m") || !strcmp(*interval, "1h") || !strcmp(*interval, "4h");
}

static json_t* choices(const char* pair, const char* interval)
{
    const char* labels[] = {"🔄 Обновить график", "15 минут", "1 час", "4 часа"};
    const char* frames[] = {interval, "15m", "1h", "4h"};
    json_t* keys = json_array();

    for (size_t i = 0; i < 4; i++)
    {
        if (i && !strcmp(frames[i], interval))
        {
            continue;
        }

        json_t* item = json_pack("{s:s,s:s,s:{s:s,s:s}}", "text", labels[i], "action", "market_view",
                                 "selection", "symbol", pair, "interval", frames[i]);
        if (!item || json_array_append_new(keys, item))
        {
            json_decref(keys);
            return NULL;
        }
    }

    return keys;
}

static json_t* read_snapshot(struct market_request* ctx, const char* pair, const char* interval, bool history)
{
    struct timespec now;
    json_t* raw = spot_read(ctx->demo, pair, interval, ctx->frame, history, running, ctx);
    if (!running(ctx) || clock_gettime(CLOCK_REALTIME, &now))
    {
        json_decref(raw);
        return NULL;
    }

    int64_t local_ms = (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
    json_t* data = market_normalize(raw, pair, interval, ctx->demo, local_ms, 40);
    enum db_sample sample = data ? DB_SAMPLE_OK : DB_SAMPLE_FAILED;
    if (data && !strcmp(json_text(data, "reason"), "stale"))
    {
        sample = DB_SAMPLE_STALE;
    }

    db_connection_sample(ctx->db, ctx->config, "market", sample);
    json_decref(raw);
    return data;
}

struct explanation
{
    struct market_request* ctx;
    struct dialog_timer* timer;
    char text[1024];
    size_t size;
};

static bool explain_running(void* opaque)
{
    struct explanation* explanation = opaque;
    struct market_request* ctx = explanation->ctx;
    return running(ctx) && dialog_thinking(ctx->db, ctx->config, ctx->job, ctx->stopping,
                                           explanation->timer, "Готовлю пояснение к сигналу…");
}

static bool explain_chunk(void* opaque, const char* text)
{
    struct explanation* explanation = opaque;
    size_t size = strlen(text);
    if (size >= sizeof(explanation->text) - explanation->size)
    {
        return false;
    }

    memcpy(explanation->text + explanation->size, text, size + 1);
    explanation->size += size;
    return true;
}

// The model can select a factual interpretation, never change the levels or
// emit instructions. Only public, precomputed facts leave this process.
static json_t* explain(struct market_request* ctx, json_t* d)
{
    json_t* a = json_object_get(d, "indicators");
    int trend = (int)json_integer_value(json_object_get(a, "trend"));
    const char* facts = trend > 0 ? "Быстрая EMA выше медленной. Рост может замедлиться, если цена вернётся под среднюю." : "Быстрая EMA ниже медленной. При отскоке снижение может прерваться.";
    const char* costs = "Комиссия и проскальзывание уменьшают результат. При скачке цены выход может оказаться хуже стопа.";
    const char* lag = "Сигнал опирается на закрытие свечи. К моменту входа цена уже может уйти от уровня.";
    json_t* profile = json_object_get(ctx->job->task_profiles, "analytics");
    if (!profile || !json_is_true(json_object_get(json_object_get(profile, "capabilities"), "chat")))
    {
        return json_pack("{s:s,s:b}", "risk", facts, "selected", 0);
    }

    int started = db_model_begin(ctx->db, ctx->config, ctx->job);
    if (started <= 0)
    {
        return started ? NULL : json_pack("{s:s}", "text", "Повторный вызов модели остановлен.");
    }

    json_t* prompt = json_sprintf("Atlas signal v1. RSI в сотых долях — %lld. Направление — %d. "
                                  "Выбери одно пояснение основного риска. Верни только его код trend, costs или lag. "
                                  "trend — %s costs — %s lag — %s",
                                  (long long)json_integer_value(json_object_get(a, "rsi_bps")), trend, facts, costs, lag);
    if (!prompt)
    {
        return NULL;
    }

    ctx->expiry += (http_model_timeout_ms(false) + 999) / 1000;
    struct explanation response = {.ctx = ctx, .timer = dialog_timer_open(ctx->job)};
    struct http_request request = {.progress = explain_running, .chunk = explain_chunk, .context = &response};
    struct provider_turn turn = {0};
    const char* error = provider_turn(profile, json_string_value(prompt), &request, &turn);
    dialog_timer_close(response.timer);
    json_decref(prompt);
    json_decref(turn.call);

    if (running(ctx))
    {
        db_connection_sample(ctx->db, ctx->config, "model", error ? DB_SAMPLE_FAILED : DB_SAMPLE_OK);
    }

    const char* choice = error ? "" : response.text;
    const char* risk = NULL;
    if (!strcmp(choice, "trend"))
    {
        risk = facts;
    }
    else if (!strcmp(choice, "costs") || !strcmp(choice, "lag"))
    {
        risk = !strcmp(choice, "costs") ? costs : lag;
    }

    return json_pack("{s:s,s:b,s:o}", "risk", risk ? risk : lag, "selected", risk != NULL,
                     "usage", provider_usage(&turn));
}

// One button press checks a bounded, server-selected list. Every candidate
// must pass the same freshness, spread and strategy checks as a single quote.
static json_t* next_signal(struct market_request* ctx, json_t* plan, json_t** selected)
{
    json_t* pairs = json_object_get(plan, "pairs");
    const char* interval = json_text(plan, "interval");
    size_t count = json_array_size(pairs);
    if (!count || count > 6)
    {
        return NULL;
    }

    size_t checked = 0;
    for (size_t i = 0; i < count && running(ctx); i++)
    {
        const char* pair = json_string_value(json_array_get(pairs, i));
        if (!pair || strlen(pair) > 20 || strspn(pair, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") != strlen(pair))
        {
            return NULL;
        }

        json_t* data = read_snapshot(ctx, pair, interval, false);
        if (!data || strcmp(json_text(data, "reason"), "ready"))
        {
            json_decref(data);
            continue;
        }

        json_t* decision = market_decide(data, &market_default_rules, json_array_size(json_object_get(data, "candles")), false);
        if (!decision)
        {
            json_decref(data);
            return NULL;
        }

        if (!strcmp(json_text(decision, "status"), "candidate"))
        {
            *selected = decision;
            return data;
        }
        checked++;
        json_decref(decision);
        json_decref(data);
    }

    // Missing quotes are distinct from a valid observation without a setup.
    const char* result = checked ? "Среди проверенных пар подходящих условий нет." : "Свежие котировки недоступны.";
    json_t* message = json_sprintf("%s%s Проверено пар %zu из %zu. Можно попросить «Следующий сигнал» позже.",
                                   ctx->demo ? "Синтетические данные. " : "", result, checked, count);
    if (message)
    {
        json_object_set_new(plan, "text", message);
    }
    return NULL;
}

static json_t* analyze(struct market_request* ctx, market_renderer render, json_t* plan)
{
    const char* op = json_text(plan, "op");
    if (json_object_get(plan, "text"))
    {
        return json_incref(plan);
    }
    if (!strcmp(op, "local") || !strcmp(op, "wallet") || !strcmp(op, "results") || !strcmp(op, "inactive"))
    {
        return json_pack("{s:O}", "signal_request", plan);
    }

    json_t* data = json_incref(json_object_get(plan, "snapshot"));
    bool stored = data != NULL;
    if (stored && !ctx->demo && strcmp(json_text(json_object_get(data, "instrument"), "mode"), "direct"))
    {
        json_decref(data);
        return json_pack("{s:s}", "text", "Эта карточка из другого источника. Запроси свежий сигнал.");
    }

    json_t* decision = NULL;
    int64_t next_draft = 0;
    if (!data)
    {
        if (!dialog_stage(ctx->db, ctx->config, ctx->job, ctx->stopping, &next_draft, "Проверяю котировки…"))
        {
            return NULL;
        }
        ctx->frame = json_integer_value(json_object_get(plan, "frame"));
        if (json_object_get(plan, "pairs"))
        {
            data = next_signal(ctx, plan, &decision);
            if (!data)
            {
                json_t* message = json_object_get(plan, "text");
                return message ? json_pack("{s:O}", "text", message) : NULL;
            }
        }
        else
        {
            data = read_snapshot(ctx, json_text(plan, "symbol"), json_text(plan, "interval"), !strcmp(op, "backtest"));
        }
    }
    if (!strcmp(op, "scan") && strcmp(json_text(data, "reason"), "ready"))
    {
        // A missing price cannot satisfy the watch threshold.
        json_object_del(plan, "side");
    }
    if (!data)
    {
        const char* source = ctx->demo ? "Демо" : "Binance Spot";
        json_t* warning = json_sprintf("%s · %s · %s\nСнимок недоступен. Проверь инструмент и источник. Сигнал не рассчитан.",
                                       source, json_text(plan, "symbol"), json_text(plan, "interval"));
        return json_pack("{s:o,s:O}", "text", warning, "signal_request", plan);
    }

    if (!dialog_stage(ctx->db, ctx->config, ctx->job, ctx->stopping, &next_draft, "Проверяю условия стратегии…"))
    {
        json_decref(decision);
        json_decref(data);
        return NULL;
    }
    if (stored)
    {
        decision = json_incref(json_object_get(plan, "decision"));
    }
    if (!decision)
    {
        decision = market_decide(data, &market_default_rules, json_array_size(json_object_get(data, "candles")), false);
    }

    bool compact = !ctx->demo || json_is_true(json_object_get(plan, "compact"));
    if (compact && !stored && (!strcmp(op, "signal") || !strcmp(op, "scan")) &&
        json_object_set_new(decision, "compact", json_true()))
    {
        json_decref(decision);
        json_decref(data);
        return NULL;
    }

    json_t* input = json_pack("{s:O,s:O,s:s}", "market", data, "decision", decision, "op", op);
    json_t* reply = NULL;
    json_t* explanation = NULL;
    json_t* replay = NULL;
    if (!input)
    {
        goto cleanup;
    }

    if (!strcmp(op, "explain"))
    {
        explanation = explain(ctx, decision);
        if (!explanation || json_object_set(input, "explanation", explanation))
        {
            goto cleanup;
        }
    }
    if (!strcmp(op, "backtest"))
    {
        struct market_rules rules = market_default_rules;
        rules.delay_bars = (int)json_integer_value(json_object_get(plan, "delay"));
        rules.cash_benchmark = !strcmp(json_text(plan, "benchmark"), "cash");
        replay = market_replay(data, &rules);
        if (replay && json_object_set(input, "replay", replay))
        {
            goto cleanup;
        }
    }

    if (!strcmp(op, "stream") || !strcmp(op, "stream_start") ||
        !strcmp(op, "watch") || !strcmp(op, "size") || !strcmp(op, "follow"))
    {
        reply = json_object();
    }
    else
    {
        if (!dialog_stage(ctx->db, ctx->config, ctx->job, ctx->stopping, &next_draft, "Собираю результаты анализа…"))
        {
            goto cleanup;
        }
        reply = render(ctx->db, ctx->config, ctx->job, ctx->stopping, input);
    }
    if (!reply || json_object_set(reply, "signal_request", plan) ||
        json_object_set(reply, "decision", decision) ||
        (!stored && json_object_set(reply, "market_snapshot", data)) ||
        (replay && json_object_set(reply, "replay", replay)) ||
        (json_object_get(explanation, "usage") && json_object_set(reply, "usage", json_object_get(explanation, "usage"))))
    {
        json_decref(reply);
        reply = NULL;
    }

cleanup:
    json_decref(replay);
    json_decref(explanation);
    json_decref(input);
    json_decref(decision);
    json_decref(data);
    return reply;
}

json_t* market_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                     const volatile sig_atomic_t* stopping, market_renderer render)
{
    enum price_source source = price_source();
    const char* text = json_text(job->event, "text");
    bool disabled = source == SOURCE_OFF;
    if (disabled && !strcmp(json_text(job->event, "kind"), "scan"))
    {
        return json_pack("{s:s,s:{s:s}}", "text", "Источник котировок отключён. Сигнал не рассчитан. Проверь /watch.",
                         "signal_request", "op", "scan");
    }
    if (disabled && !strcmp(json_text(job->event, "kind"), "paper"))
    {
        return json_pack("{s:{s:s}}", "signal_request", "op", "local");
    }
    if (disabled && strcmp(text, "/watch") && !stop_command(text))
    {
        return json_pack("{s:s}", "text", "Раздел рынка отключён.");
    }

    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now))
    {
        return NULL;
    }

    struct market_request ctx = {db, config, job, stopping, now.tv_sec + 30, -1, source == SOURCE_FIXTURE, 0};
    if (strcmp(job->action, "market_view") && strcmp(text, "/market") && strncmp(text, "/market ", 8))
    {
        json_t* plan = db_signal(db, config, job);
        json_t* reply = plan ? analyze(&ctx, render, plan) : NULL;
        json_decref(plan);
        return reply;
    }

    char pair[21];
    const char* interval;
    if (!options(job, pair, &interval))
    {
        return json_pack("{s:s}", "text", "Пример — /market BTCUSDT 1h. Интервалы — 15m, 1h, 4h.");
    }

    json_t* data = read_snapshot(&ctx, pair, interval, false);
    if (!data)
    {
        return json_pack("{s:s}", "text", "Снимок недоступен. Проверь инструмент и источник. Данные не использованы.");
    }

    json_t* request = json_pack("{s:O}", "market", data);
    json_t* reply = request ? render(db, config, job, stopping, request) : NULL;
    json_decref(request);

    if (reply && (json_object_set(reply, "market_snapshot", data) ||
                  json_object_set_new(reply, "buttons", choices(pair, interval))))
    {
        json_decref(reply);
        reply = NULL;
    }

    json_decref(data);
    return reply;
}
