#include "apps/automation.h"
#include "providers/local.h"

#include <stdlib.h>
#include <string.h>

static const char* instruction =
    "Добавь новую автоматизацию командой /automate имя ЧЧ:ММ команда текст.\n"
    "Пример — /automate morning 09:00 lesson Сводка дня\n"
    "Покажу пробный результат и права до включения. /automations — список, /rollback имя — откат.";

static json_t* notice(const char* text)
{
    return json_pack("{s:s,s:[]}", "text", text, "buttons");
}

static bool catalog_handles(const struct atlas_job* job)
{
    if (!strcmp(job->action, "auto_function"))
    {
        return true;
    }
    if (*job->action || !json_object_size(job->profile) || strcmp(json_text(job->event, "kind"), "text"))
    {
        return false;
    }

    const char* text = json_text(job->event, "text");
    const char* commands[] = {"/catalog", "/function", "/try", "/use", NULL};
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

bool automation_handles(const struct atlas_job* job)
{
    if (catalog_handles(job) || !strncmp(job->action, "auto_", 5) || !strcmp(json_text(job->event, "kind"), "automation"))
    {
        return true;
    }

    if (*job->action || !json_object_size(job->profile) || strcmp(json_text(job->event, "kind"), "text"))
    {
        return false;
    }

    const char* text = json_text(job->event, "text");
    return !strcmp(text, "Добавь новую автоматизацию") || !strcmp(text, "/automations") ||
           !strcmp(text, "/automate") || !strncmp(text, "/automate ", 10) ||
           !strcmp(text, "/rollback") || !strncmp(text, "/rollback ", 10);
}

static bool valid_name(const char* name)
{
    const char* letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    return name && *name && strchr(letters, *name) && strlen(name) <= 32 &&
           strspn(name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") == strlen(name);
}

static bool valid_time(const char* text)
{
    return text && strlen(text) == 5 && text[2] == ':' && strspn(text, "0123456789") == 2 &&
           strspn(text + 3, "0123456789") == 2 && strncmp(text, "24", 2) < 0 && text[3] < '6';
}

static json_t* draft(const char* text)
{
    if (strlen(text) > 1024 || strpbrk(text, "\r\n\t"))
    {
        return NULL;
    }

    char buffer[1025];
    memcpy(buffer, text, strlen(text) + 1);
    char* rest = NULL;
    char* name = strtok_r(buffer, " ", &rest);
    char* time = strtok_r(NULL, " ", &rest);
    char* tool = strtok_r(NULL, " ", &rest);
    if (!valid_name(name) || !valid_time(time) || !tool || !rest || !*rest || strlen(rest) > 500)
    {
        return NULL;
    }

    const char* command = *tool == '/' ? tool + 1 : tool;
    if (!*command || strlen(command) > 64 || strspn(command, "abcdefghijklmnopqrstuvwxyz0123456789_.-") != strlen(command))
    {
        return NULL;
    }

    return json_pack("{s:s,s:s,s:s,s:s,s:{s:s}}", "op", "draft", "name", name,
                     "time", time, "tool", command, "input", "text", rest);
}

static json_t* find_entry(json_t* menu, json_t* expected, const char* command)
{
    size_t i;
    json_t* entry;
    json_array_foreach(menu, i, entry)
    {
        if (expected ? json_equal(entry, expected) : !strcmp(command, json_text(entry, "command")))
        {
            return entry;
        }
    }

    return NULL;
}

static json_t* run(struct registry* active, struct registry_call* call, PGconn* db,
                   const struct atlas_config* config, const struct atlas_job* job, json_t* entry, json_t* spec)
{
    const char* name = json_text(entry, "tool");
    const char* version = json_text(entry, "version");
    if (!db_tool_begin(db, config, job, name, version, call->dry_run))
    {
        return notice("Вызов уже начат или версия недоступна. Проверь /automations.");
    }

    json_t* result = NULL;
    uint64_t cost = 0;
    int32_t status = registry_run(active, call, name, json_object_get(spec, "input"), &result, &cost);
    const char* outcome = status == AGENT_OK ? json_text(result, "text") : registry_error(status);
    if (!*outcome)
    {
        outcome = "Инструмент завершил работу.";
    }

    json_t* reply = json_pack("{s:s,s:i,s:b,s:I}", "text", outcome, "tool_status", (int)status,
                              "retryable", false, "cost_microusd", (json_int_t)cost);
    bool personal = json_is_true(json_object_get(spec, "personal"));
    if (reply && call->dry_run && status == AGENT_OK)
    {
        char* permissions = json_dumps(json_object_get(entry, "permissions"), JSON_COMPACT);
        json_t* summary = permissions ? json_sprintf("Пробный запуск %s %s\nПрава — %s\nСтоимость пробы — %lld мкUSD\nРезультат — %s",
                                                     name, version, permissions, (long long)cost, outcome)
                                      : NULL;
        free(permissions);
        if (!summary || json_object_set_new(reply, "text", summary) || json_object_set(spec, "entry", entry) ||
            json_object_set(reply, personal ? "catalog" : "automation", spec))
        {
            json_decref(reply);
            reply = NULL;
        }
    }
    else if (reply && personal)
    {
        if (json_object_set(reply, "catalog", spec))
        {
            json_decref(reply);
            reply = NULL;
        }
    }
    else if (reply && !call->dry_run && json_object_set_new(reply, "automatic_result", json_true()))
    {
        json_decref(reply);
        reply = NULL;
    }

    json_decref(result);
    return reply;
}

static json_t* catalog_reply(struct registry* active, struct registry_call* call, PGconn* db,
                             const struct atlas_config* config, const struct atlas_job* job)
{
    json_t* spec = db_catalog(db, config, job);
    if (!spec || json_object_get(spec, "text"))
    {
        return spec;
    }

    const char* op = json_text(spec, "op");
    bool invoke = !strcmp(op, "run") || !strcmp(op, "test") || !strcmp(op, "draft");
    json_t* reply = NULL;
    if (invoke || !strcmp(op, "enable"))
    {
        call->initiator = "personal";
        call->dry_run = strcmp(op, "run") != 0;
        json_t* menu = registry_personal_menu(active, call);
        json_t* entry = find_entry(menu, json_object_get(spec, "entry"), json_text(spec, "tool"));
        if (!entry)
        {
            reply = notice("Инструмент, версия или права недоступны. Проверь /catalog и /modules.");
        }
        else if (invoke)
        {
            reply = run(active, call, db, config, job, entry, spec);
        }
        else
        {
            reply = json_pack("{s:O}", "catalog", spec);
        }
        json_decref(menu);
    }
    else
    {
        reply = json_pack("{s:O}", "catalog", spec);
    }
    json_decref(spec);
    return reply;
}

json_t* automation_reply(struct registry* active, struct registry_call* call, PGconn* db,
                         const struct atlas_config* config, const struct atlas_job* job)
{
    const char* text = json_text(job->event, "text");
    if (catalog_handles(job))
    {
        return catalog_reply(active, call, db, config, job);
    }
    if (!strcmp(text, "/automations"))
    {
        return json_pack("{s:{s:s}}", "automation", "op", "list");
    }
    if (!strncmp(text, "/rollback ", 10) && valid_name(text + 10))
    {
        return json_pack("{s:{s:s,s:s}}", "automation", "op", "rollback", "name", text + 10);
    }
    if (!strcmp(job->action, "auto_cancel"))
    {
        return notice("Черновик не подключён.");
    }

    bool activation = !strcmp(job->action, "auto_enable");
    bool scheduled = !strcmp(json_text(job->event, "kind"), "automation");
    if (!activation && !scheduled && strncmp(text, "/automate ", 10))
    {
        return notice(instruction);
    }

    call->initiator = "automation";
    call->dry_run = !scheduled;
    json_t* menu = registry_automation_menu(active, call);
    if (activation)
    {
        json_t* entry = find_entry(menu, job->selection, "");
        json_t* reply = entry ? json_pack("{s:{s:s,s:O}}", "automation", "op", "enable", "entry", entry)
                              : notice("Права или версия изменились. Повтори /automate.");
        json_decref(menu);
        return reply;
    }

    json_t* spec = scheduled ? db_automation(db, config, job) : draft(text + 10);
    if (!spec || (scheduled && !json_is_object(json_object_get(spec, "entry"))))
    {
        json_decref(menu);
        json_decref(spec);
        return notice(scheduled ? "Запуск остановлен. Проверь активную версию через /automations." : instruction);
    }

    json_t* entry = find_entry(menu, json_object_get(spec, "entry"), json_text(spec, "tool"));
    json_t* reply;
    if (entry)
    {
        reply = run(active, call, db, config, job, entry, spec);
    }
    else if (scheduled)
    {
        reply = notice("Автоматизация остановлена. Инструмент, версия или разрешения изменились.");
    }
    else
    {
        reply = json_pack("{s:{s:s,s:s,s:s,s:s,s:s}}", "automation", "op", "spec",
                          "name", json_text(spec, "name"), "time", json_text(spec, "time"),
                          "tool", json_text(spec, "tool"), "input", json_text(json_object_get(spec, "input"), "text"));
    }

    json_decref(spec);
    json_decref(menu);
    return reply;
}
