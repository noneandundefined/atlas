#include "modules/office/office.h"
#include "integrations/office.h"
#include "integrations/bot_api.h"
#include "integrations/channel.h"
#include "integrations/dialog.h"
#include "providers/local.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

struct operation
{
    PGconn* db;
    const struct atlas_config* config;
    const struct atlas_job* job;
    const volatile sig_atomic_t* stopping;
    time_t deadline;
    time_t renewed;
    office_renderer renderer;
};

static json_t* step(struct operation* ctx, json_t* request)
{
    json_t* result = request ? db_office(ctx->db, ctx->config, ctx->job, request) : NULL;
    json_decref(request);
    return result;
}

static bool running(void* opaque)
{
    struct operation* ctx = opaque;
    struct timespec now;
    if (*ctx->stopping || clock_gettime(CLOCK_MONOTONIC, &now) || now.tv_sec >= ctx->deadline)
    {
        return false;
    }
    if (now.tv_sec != ctx->renewed)
    {
        ctx->renewed = now.tv_sec;
        return db_renew(ctx->db, ctx->config, ctx->job);
    }
    return true;
}

static bool allowed(void* opaque, const char* service, bool write)
{
    if (!running(opaque))
    {
        return false;
    }
    json_t* answer = step(opaque, json_pack("{s:s,s:s,s:b}", "op", "allow", "service", service, "write", write));
    bool ok = json_is_true(json_object_get(answer, "allowed"));
    json_decref(answer);
    return ok;
}

static json_t* render(struct operation* ctx, json_t* input)
{
    return ctx->renderer(ctx->db, ctx->config, ctx->job, ctx->stopping, input);
}

static json_t* report(struct operation* ctx, json_t* snapshot, const char* format, json_int_t id)
{
    if (!snapshot || json_object_get(snapshot, "text"))
    {
        return json_incref(snapshot);
    }
    json_t* request = json_pack("{s:O,s:s}", "report", snapshot, "format", format);
    json_t* reply = request ? render(ctx, request) : NULL;
    json_decref(request);
    if (!json_object_get(reply, "material") && !strcmp(format, "png"))
    {
        json_decref(reply);
        json_t* summary = json_string("График недоступен.");
        json_t* line;
        size_t i;
        json_array_foreach(json_object_get(snapshot, "lines"), i, line)
        {
            if (!summary || !json_is_string(line))
            {
                json_decref(summary);
                return NULL;
            }
            json_t* next = json_sprintf("%s\n%s", json_string_value(summary), json_string_value(line));
            json_decref(summary);
            summary = next;
        }
        reply = json_pack("{s:o}", "text", summary);
    }

    if (json_object_get(reply, "material") || !strcmp(format, "png"))
    {
        json_t* buttons = json_pack("[{s:s,s:s,s:{s:I}},{s:s,s:s,s:{s:I}}]",
                                    "text", "PDF", "action", "report_pdf", "selection", "id", id,
                                    "text", "XLSX", "action", "report_xlsx", "selection", "id", id);
        if (!buttons || json_object_set_new(reply, "buttons", buttons))
        {
            json_decref(reply);
            return NULL;
        }
    }
    return reply;
}

static json_t* audience(struct operation* ctx)
{
    bool managed = channel_managed();
    bool remote = bot_api_remote();
    bool publishing = bot_api_publishing();
    const char* mode = remote ? getenv("TELEGRAM_TRANSPORT") : "local";
    json_t* source = json_pack("{s:s,s:b,s:b}", "mode", mode, "managed", managed, "publishing", publishing);
    if (!source || (!managed && !publishing))
    {
        return source;
    }

    struct channel_client client = {.bot = ctx->config->bot_id, .context = ctx, .running = running};
    json_t* selected = channel_target(&client, ctx->db, ctx->config, ctx->job);
    json_decref(selected);
    if (!client.id)
    {
        return source;
    }

    if (json_object_set_new(source, "channel", json_integer(client.id)) ||
        json_object_set_new(source, "binding", json_integer(client.binding)))
    {
        json_decref(source);
        return NULL;
    }

    json_t* check = step(ctx, json_pack("{s:s,s:O}", "op", "audience", "audience", source));
    bool permitted = json_is_true(json_object_get(check, "allowed"));
    json_decref(check);
    if (!permitted)
    {
        return source;
    }

    json_int_t members = channel_members(&client);
    if (json_object_set_new(source, "count", json_integer(members)))
    {
        json_decref(source);
        return NULL;
    }
    return source;
}

static json_t* synchronize(struct office_client* client, json_t* command)
{
    struct operation* ctx = client->context;
    json_t* items = json_object_get(command, "items");
    int64_t next_draft = 0;
    if (!dialog_stage(ctx->db, ctx->config, ctx->job, ctx->stopping, &next_draft, "Проверяю, что изменилось в задачах…"))
    {
        return NULL;
    }
    json_t* checked = json_array();
    if (!checked)
    {
        return NULL;
    }

    size_t i;
    json_t* item;
    json_array_foreach(items, i, item)
    {
        if (!running(ctx))
        {
            break;
        }
        json_t* answer = step(ctx, office_item(client, item, false, NULL));
        if (answer && json_array_append(checked, json_object_get(item, "job_id")))
        {
            json_decref(answer);
            json_decref(checked);
            return NULL;
        }
        json_decref(answer);
    }

    if (!json_is_true(json_object_get(command, "report")))
    {
        json_t* summary = json_sprintf("Сверено задач — %zu из %zu в выборке. Стадии — /report day.",
                                       json_array_size(checked), json_array_size(items));
        json_decref(checked);
        return json_pack("{s:o}", "text", summary);
    }

    if (!dialog_stage(ctx->db, ctx->config, ctx->job, ctx->stopping, &next_draft, "Собираю отчёт…"))
    {
        json_decref(checked);
        return NULL;
    }
    json_t* snapshot = step(ctx, json_pack("{s:s,s:O,s:o,s:o}", "op", "snapshot",
                                           "weekly", json_object_get(command, "weekly"),
                                           "checked", checked, "audience", audience(ctx)));
    json_t* reply = report(ctx, snapshot, "png", ctx->job->id);
    json_decref(snapshot);
    return reply;
}

static json_t* execute(struct office_client* client, json_t* command)
{
    struct operation* ctx = client->context;
    if (!command || json_object_get(command, "text") || json_object_get(command, "initiative"))
    {
        return json_incref(command);
    }
    if (json_object_get(command, "items"))
    {
        return synchronize(client, command);
    }
    if (json_object_get(command, "service"))
    {
        json_t* result = office_read(client, json_text(command, "service"), json_text(command, "value"));
        if (json_object_get(result, "preview"))
        {
            json_t* reply = render(ctx, result);
            if (json_object_get(reply, "material"))
            {
                json_decref(result);
                return reply;
            }
            json_decref(reply);
            json_object_del(result, "preview");
        }
        return result ? result : json_pack("{s:s}", "text", "Нет данных. Проверь /services, права и размер запроса.");
    }

    json_t* item = json_object_get(command, "item");
    if (!allowed(ctx, json_text(item, "service"), false))
    {
        return json_pack("{s:s}", "text", "Сервис выключен. Проверь /services.");
    }
    json_t* change = office_item(client, item, json_is_true(json_object_get(command, "fresh")),
                                 json_string_value(json_object_get(command, "move")));
    json_t* reply = step(ctx, change);
    if (!reply)
    {
        return json_pack("{s:s}", "text", "Результат неизвестен. Повтори исходную команду с тем же ключом для сверки. Повторное создание заблокировано.");
    }
    if (!client->direct)
    {
        json_object_set_new(reply, "text", json_sprintf("Демо · %s", json_text(reply, "text")));
    }
    return reply;
}

bool office_plan_request(const struct atlas_job* job)
{
    const char* text = json_text(job->event, "text");
    return !strcmp(job->action, "idea_plan") ||
           (!*job->action && json_object_size(job->profile) && !strcmp(json_text(job->event, "kind"), "text") &&
            (!strncmp(text, "/insights decide plan ", 22) || !strcmp(text, "/services") ||
             !strcmp(text, "/sync ideas on") || !strcmp(text, "/sync ideas off")));
}

json_t* office_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                     const volatile sig_atomic_t* stopping, office_renderer renderer)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now))
    {
        return NULL;
    }
    struct operation ctx = {db, config, job, stopping, now.tv_sec + 20, 0, renderer};
    if (!strncmp(job->action, "report_", 7))
    {
        json_int_t id = json_integer_value(json_object_get(job->selection, "id"));
        json_t* snapshot = step(&ctx, json_pack("{s:s,s:I}", "op", "export", "id", id));
        json_t* reply = report(&ctx, snapshot, job->action + 7, id);
        json_decref(snapshot);
        return reply;
    }

    const char* path = getenv("ATLAS_OFFICE_CONFIG");
    bool direct = path && *path;
    const char* writes = getenv("EXTERNAL_WRITES");
    struct office_client client = {
        .settings = json_load_file(direct ? path : "deploy/office.json", JSON_REJECT_DUPLICATES, NULL),
        .direct = direct,
        .writes = !direct || (writes && !strcmp(writes, "true")),
        .context = &ctx,
        .allowed = allowed,
        .running = running,
    };
    json_t* command = step(&ctx, json_pack("{s:s,s:o,s:b,s:b}", "op", "prepare", "targets", office_targets(&client), "fixture", !direct,
                                           "idea_board", office_plan_request(job)));
    json_t* reply = execute(&client, command);
    if (json_is_integer(json_object_get(json_object_get(command, "item"), "idea_id")) && reply)
    {
        json_object_set_new(reply, "text", json_sprintf("Добавил задачу в план проекта.\n%s", json_text(reply, "text")));
    }
    json_decref(command);
    json_decref(client.settings);
    return reply;
}
