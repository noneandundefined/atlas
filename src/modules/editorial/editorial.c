#include "modules/editorial/editorial.h"
#include "integrations/channel.h"
#include "providers/local.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

struct edition
{
    PGconn* db;
    const struct atlas_config* config;
    const struct atlas_job* job;
    const volatile sig_atomic_t* stopping;
    editorial_renderer render;
    struct channel_client client;
    time_t deadline;
    time_t checked;
};

static bool running(void* context)
{
    struct edition* e = context;
    struct timespec now;
    if (*e->stopping || clock_gettime(CLOCK_MONOTONIC, &now) || now.tv_sec >= e->deadline)
    {
        return false;
    }
    if (e->checked == now.tv_sec)
    {
        return true;
    }

    e->checked = now.tv_sec;
    return db_renew(e->db, e->config, e->job);
}

// Each step commits its state before the next network exchange.
static json_t* step(struct edition* e, json_t* request)
{
    json_t* reply = NULL;
    if (request && !json_object_set_new(request, "channel", json_integer(e->client.id)))
    {
        reply = db_publication(e->db, e->config, e->job, request);
    }
    json_decref(request);
    return reply;
}

static bool allowed(struct edition* e, json_t* task)
{
    json_t* permit = step(e, json_pack("{s:s,s:O,s:O}", "op", "allowed", "revision",
                                       json_object_get(task, "revision"), "feeds", json_object_get(task, "feeds")));
    bool ok = json_is_true(json_object_get(permit, "allowed"));
    json_decref(permit);
    return ok;
}

static json_t* collect(struct edition* e, json_t* task, bool check)
{
    if (check && (json_is_true(json_object_get(task, "lesson")) ||
                  json_is_true(json_object_get(task, "statistics"))))
    {
        json_t* request = json_copy(task);
        bool admin = running(e) && channel_admin(&e->client);
        if (!request || json_object_set_new(request, "admin", json_boolean(admin)) ||
            json_object_set_new(request, "items", json_array()) || json_object_set_new(request, "failed", json_array()))
        {
            json_decref(request);
            return NULL;
        }
        return step(e, request);
    }

    json_t* feeds = json_object_get(task, "feeds");
    if (json_array_size(feeds) > 8)
    {
        return json_pack("{s:s}", "text", "За один выпуск проверяю до восьми источников. Убери лишние через /editor remove.");
    }

    json_t* input = json_pack("{s:[]}", "feeds");
    size_t i;
    json_t* feed;
    json_array_foreach(feeds, i, feed)
    {
        if (!input || !running(e) || !allowed(e, task))
        {
            json_decref(input);
            return json_pack("{s:s}", "text", "Сбор остановлен. Проверь время и разрешённые источники.");
        }

        json_t* data = channel_feed(&e->client, feed, json_text(task, "day"));
        json_t* item = json_pack("{s:O,s:s,s:o}", "id", json_object_get(feed, "id"), "kind",
                                 json_text(feed, "kind"), "data", data ? data : json_null());
        if (!item || json_array_append_new(json_object_get(input, "feeds"), item))
        {
            json_decref(input);
            return NULL;
        }
    }

    json_t* parsed = e->render(e->db, e->config, e->job, e->stopping, input);
    json_decref(input);
    json_t* results = json_object_get(parsed, "collection");
    if (!json_is_array(json_object_get(results, "items")) || !json_is_array(json_object_get(results, "failed")))
    {
        json_decref(parsed);
        return json_pack("{s:s}", "text", "Разбор источников недоступен. Отправка остановлена.");
    }

    bool admin = check && running(e) && channel_admin(&e->client);
    json_t* request = json_copy(task);
    if (!request || json_object_update(request, results) || json_object_set_new(request, "admin", json_boolean(admin)))
    {
        json_decref(request);
        request = NULL;
    }
    json_decref(parsed);
    return step(e, request);
}

static json_t* cover(struct edition* e, json_t* task)
{
    json_t* command = json_sprintf("/%s %s", json_text(task, "theme"), json_text(task, "title"));
    json_t* input = json_pack("{s:o}", "text", command);
    json_t* output = input ? e->render(e->db, e->config, e->job, e->stopping, input) : NULL;
    json_decref(input);
    json_t* image = json_object_get(json_object_get(output, "material"), "data");
    if (!image)
    {
        json_decref(output);
        return json_pack("{s:s}", "text", "Обложка не подготовлена. Выпуск пропущен.");
    }

    json_t* request = json_pack("{s:s,s:O,s:O}", "op", "store", "image", image, "spec", task);
    json_decref(output);
    return step(e, request);
}

static json_t* perform(struct edition* e, json_t* task)
{
    const char* op = json_text(task, "op");
    bool check = !strcmp(op, "check");
    if (check || !strcmp(op, "collect"))
    {
        return collect(e, task, check);
    }
    if (!strcmp(op, "render"))
    {
        return cover(e, task);
    }
    if (!strcmp(op, "approve"))
    {
        return step(e, json_incref(task));
    }

    bool verify = !strcmp(op, "verify");
    if (verify || !strcmp(op, "send"))
    {
        json_int_t message = channel_delivery(&e->client, task, verify);
        return step(e, json_pack("{s:s,s:O,s:I}", "op", verify ? "verified" : "receipt",
                                 "id", json_object_get(task, "id"), "message_id", message));
    }
    return NULL;
}

json_t* editorial_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                        const volatile sig_atomic_t* stopping, editorial_renderer render)
{
    const char* channel = getenv("CHANNEL_ID");
    int64_t number;
    if (!channel || strncmp(channel, "-100", 4) || !channel[4] || !atlas_positive_id(channel + 1, &number))
    {
        return json_pack("{s:s}", "text", "В конфигурации не указан числовой CHANNEL_ID канала.");
    }

    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now))
    {
        return NULL;
    }

    struct edition e = {
        .db = db,
        .config = config,
        .job = job,
        .stopping = stopping,
        .render = render,
        .deadline = now.tv_sec + 45,
        .client = {.id = -number, .number = channel, .bot = config->bot_id, .running = running, .context = &e},
    };
    json_t* task = step(&e, json_pack("{s:s}", "op", "start"));
    for (int i = 0; i < 7 && task && !json_object_get(task, "text"); i++)
    {
        json_t* next = perform(&e, task);
        json_decref(task);
        task = next;
    }
    if (!json_object_get(task, "text"))
    {
        json_decref(task);
        return NULL;
    }
    return task;
}
