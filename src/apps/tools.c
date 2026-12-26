#include "apps/tools.h"
#include "apps/mcp_setup.h"
#include "apps/automation.h"
#include "core/registry.h"
#include "core/workflow.h"
#include "providers/local.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The executor is single-threaded. Swaps and dlclose only happen between jobs.
static struct registry* active;
static json_t* policy;

struct tool_context
{
    PGconn* db;
    const struct atlas_config* config;
    const struct atlas_job* job;
    uint64_t next_check;
    uint64_t deadline;
    bool stopped;
    json_t** output;
};

static bool cancelled(void* data)
{
    struct tool_context* context = data;
    uint64_t now = registry_clock_ms();

    if (!context->stopped && now >= context->next_check)
    {
        context->stopped = !db_renew(context->db, context->config, context->job);
        context->next_check = now + 150;
    }

    return context->stopped;
}

void tools_shutdown(void)
{
    registry_free(active);
    active = NULL;
    json_decref(policy);
    policy = NULL;
}

static bool refresh(PGconn* db, const struct atlas_config* config)
{
    const char* root = getenv("ATLAS_MODULE_ROOT");
    const char* file = getenv("ATLAS_MODULE_POLICY");

    if (!root || !file)
    {
        return false;
    }

    json_t* next = json_load_file(file, JSON_REJECT_DUPLICATES, NULL);
    char reason[192] = {0};

    if (!next)
    {
        return false;
    }

    if (!registry_load(&active, root, next, reason, sizeof(reason)))
    {
        json_decref(next);
        fputs("{\"service\":\"worker\",\"event\":\"registry_rejected\"}\n", stderr);

        if (!active)
        {
            return false;
        }
    }
    else
    {
        json_decref(policy);
        policy = next;
    }

    json_t* decisions = db_decisions(db, config);
    if (!decisions)
    {
        return false;
    }

    const char* id;
    json_t* decision;
    json_object_foreach(decisions, id, decision)
    {
        bool approved = !strcmp(registry_version(active, id), json_text(decision, "version")) &&
                        json_is_true(json_object_get(decision, "enabled"));
        registry_enable(active, id, approved);
    }

    json_decref(decisions);
    return true;
}

bool tools_handles(const struct atlas_job* job)
{
    const char* text = json_text(job->event, "text");

    if (automation_handles(job) || !strncmp(job->action, "tool_", 5) || (!*job->action && !strcmp(text, "/mcp")))
    {
        return true;
    }

    return !*job->action && *text == '/' && strcmp(text, "/start") && strcmp(text, "/help") &&
           strcmp(text, "/providers") && strcmp(text, "/cancel") && json_object_size(job->profile);
}

static json_t* notice(const char* text)
{
    return json_pack("{s:s,s:[]}", "text", text, "buttons");
}

static json_t* project_snapshot(void* data, const char* tool, json_t* permissions, json_t* input)
{
    struct tool_context* context = data;
    if (strcmp(tool, "project.summary") || json_array_size(permissions) != 1 ||
        !json_is_string(json_array_get(permissions, 0)) ||
        strcmp(json_string_value(json_array_get(permissions, 0)), "project.read") || cancelled(data))
    {
        return NULL;
    }

    return db_project_summary(context->db, context->config, context->job, input);
}

static bool connection_allowed(void* data, const char* id)
{
    struct tool_context* context = data;
    return db_connection_allowed(context->db, context->config, context->job, id);
}

static json_t* connections(struct registry_call* call, const char* text)
{
    json_t* servers = registry_connections(active, call);
    if (!servers)
    {
        return NULL;
    }

    json_t* reply = NULL;
    if (!strcmp(text, "/mcp"))
    {
        json_t* list = json_string("Подключения MCP");
        const char* id;
        json_t* enabled;
        json_object_foreach(servers, id, enabled)
        {
            json_t* next = list ? json_sprintf("%s\n%s · %s", json_string_value(list), id,
                                               json_is_true(enabled) ? "включено" : "отключено")
                                : NULL;
            json_decref(list);
            list = next;
        }
        struct tool_context* context = call->context;
        reply = list ? mcp_setup_menu(context->db, context->config, context->job,
                                      json_object_size(servers) ? json_string_value(list) : NULL)
                     : NULL;
        json_decref(list);
    }
    else
    {
        const char* name = strrchr(text, ' ') + 1;
        json_t* enabled = json_object_get(servers, name);
        if (!enabled)
        {
            reply = notice("Нет такого разрешённого подключения. Проверь /mcp.");
        }
        else if (!strncmp(text, "/mcp list ", 10) && name == text + 10)
        {
            json_t* matches = json_is_true(enabled) ? registry_discover(active, call, name) : NULL;
            if (json_array_size(matches))
            {
                char* items = json_dumps(matches, JSON_COMPACT);
                json_t* result = items ? json_sprintf("Проверенные инструменты %s — %s", name, items) : NULL;
                free(items);
                reply = result ? json_pack("{s:o}", "text", result) : NULL;
            }
            else
            {
                reply = notice(json_is_false(enabled) ? "Подключение отключено." : "Нет проверенных инструментов. Проверь доступ, версию сервера и схемы.");
            }
            json_decref(matches);
        }
        else if ((!strncmp(text, "/mcp on ", 8) && name == text + 8) ||
                 (!strncmp(text, "/mcp off ", 9) && name == text + 9))
        {
            bool enable = name == text + 8;
            reply = json_pack("{s:s,s:{s:s,s:b}}", "text", enable ? "Подключение включено." : "Подключение отключено.",
                              "mcp_change", "id", name, "enabled", enable);
        }
        else
        {
            reply = notice("Используй /mcp list имя, /mcp off имя или /mcp on имя.");
        }
    }

    json_decref(servers);
    return reply;
}

static json_t* tools_menu(json_t* menu)
{
    json_t* reply = notice(json_array_size(menu) ? "Инструменты. Нажми для примера или отправь /команда текст."
                                                 : "Нет включённых инструментов.");
    size_t i;
    json_t* entry;

    json_array_foreach(menu, i, entry)
    {
        json_t* label = json_sprintf("/%s", json_text(entry, "command"));
        json_t* button = label ? json_pack("{s:o,s:s,s:O}", "text", label, "action", "tool_run",
                                           "selection", entry)
                               : NULL;

        if (!button || json_array_append_new(json_object_get(reply, "buttons"), button))
        {
            json_decref(reply);
            return NULL;
        }
    }

    return reply;
}

static json_t* decision(const char* id, const char* version, bool enabled)
{
    return json_pack("{s:s,s:[],s:{s:s,s:s,s:b}}", "text",
                     enabled ? "Версия включена." : "Модуль отключён.", "buttons", "decision",
                     "module", id, "version", version, "enabled", enabled);
}

static json_t* output_message(json_t* entry, bool preview, int32_t status, json_t* result, uint64_t cost)
{
    const char* text = status == AGENT_OK ? json_text(result, "text") : registry_error(status);

    if (!*text)
    {
        text = "Инструмент завершил работу.";
    }

    json_t* reply = json_pack("{s:s,s:i,s:b,s:I}", "text", text, "tool_status", (int)status,
                              "retryable", status == AGENT_UNAVAILABLE, "cost_microusd", (json_int_t)cost);

    if (reply && preview && status == AGENT_OK)
    {
        char* permissions = json_dumps(json_object_get(entry, "permissions"), JSON_COMPACT);
        json_t* schedule = json_object_get(entry, "schedules");
        char* times = schedule ? json_dumps(schedule, JSON_COMPACT | JSON_SORT_KEYS) : NULL;
        json_t* summary = NULL;

        if (permissions && (!schedule || times))
        {
            summary = json_sprintf("Пробный запуск %s %s\n%s\nПрава %s\nСтоимость %lld мкUSD\nРасписание %s",
                                   json_text(entry, "module"), json_text(entry, "version"),
                                   text, permissions, (long long)cost, times ? times : "не задано");
        }

        free(times);
        free(permissions);

        if (!summary || json_object_set_new(reply, "text", summary) ||
            json_object_set_new(reply, "buttons", json_pack("[{s:s,s:s,s:O}]", "text", "Включить версию", "action", "tool_approve", "selection", entry)))
        {
            json_decref(reply);
            return NULL;
        }
    }

    return reply;
}

static json_t* execute(struct tool_context* context, struct registry_call* call,
                       json_t* entry, json_t* input)
{
    const char* name = json_text(entry, "tool");
    const char* version = json_text(entry, "version");

    if (!db_tool_begin(context->db, context->config, context->job, name, version, call->dry_run))
    {
        return notice("Версия или разрешение изменились. Открой /modules.");
    }

    json_t* result = NULL;
    uint64_t cost = 0;
    int32_t status = registry_run(active, call, name, input, &result, &cost);
    json_t* reply = output_message(entry, call->dry_run, status, result, cost);

    if (context->output && reply && status == AGENT_OK)
    {
        *context->output = json_incref(result);
    }
    json_decref(result);
    return reply;
}

static bool model_running(void* data)
{
    struct tool_context* context = data;
    return registry_clock_ms() < context->deadline && !cancelled(data);
}

static bool ignore_text(void* data, const char* text)
{
    (void)text;
    return model_running(data);
}

static json_t* model_proposal(json_t* entry, json_t* args)
{
    json_t* schema = json_object_get(entry, "parameters");
    json_t* fields = json_object_get(schema, "properties");
    size_t bytes = json_dumpb(args, NULL, 0, JSON_COMPACT);
    if (!json_is_object(args) || !bytes || bytes > 1536)
    {
        return notice("Проверь формат и длину аргументов. Действий нет.");
    }

    const char* key;
    json_t* value;
    json_object_foreach(args, key, value)
    {
        if (!schema_accepts(json_object_get(fields, key), value))
        {
            return notice("Аргументы не соответствуют схеме. Действий нет.");
        }
    }

    size_t i;
    json_t* required;
    json_array_foreach(json_object_get(schema, "required"), i, required)
    {
        const char* name = json_string_value(required);
        json_t* arg = json_object_get(args, name);
        if (arg && (!json_is_string(arg) || json_string_length(arg)))
        {
            continue;
        }

        const char* type = json_text(json_object_get(fields, name), "type");
        json_t* question = !strcmp(name, "text") && !strcmp(type, "string")
                               ? json_string("Какой текст передать? Отправь «текст …».")
                               : json_sprintf("Укажи %s (%s). Отправь «текст …», для значений кроме строк используй JSON.", name, type);
        return question ? json_pack("{s:o,s:s,s:{s:O,s:O,s:s},s:[{s:s,s:s}]}",
                                    "text", question, "prompt", "tool_argument", "selection",
                                    "entry", entry, "arguments", args, "field", name,
                                    "buttons", "text", "Отмена", "action", "tool_decline")
                        : NULL;
    }

    char* encoded = json_dumps(args, JSON_COMPACT | JSON_SORT_KEYS);
    json_t* summary = encoded ? json_sprintf("Выполнить %s версии %s один раз?\nАргументы\n%s",
                                             json_text(entry, "tool"), json_text(entry, "version"), encoded)
                              : NULL;
    free(encoded);
    return summary ? json_pack("{s:o,s:[{s:s,s:s,s:{s:O,s:O}},{s:s,s:s}]}",
                               "text", summary, "buttons", "text", "Выполнить", "action", "tool_confirm",
                               "selection", "entry", entry, "arguments", args,
                               "text", "Отмена", "action", "tool_decline")
                   : NULL;
}

static json_t* model_definitions(json_t* menu)
{
    json_t* definitions = json_array();
    size_t i;
    json_t* entry;
    json_array_foreach(menu, i, entry)
    {
        json_t* schema = json_object_get(entry, "parameters");
        json_t* description = json_sprintf("%s v%s", json_text(entry, "tool"), json_text(entry, "version"));
        json_t* tool = json_pack("{s:s,s:o,s:O}", "name", json_text(entry, "command"),
                                 "description", description, "parameters", schema);
        if (!tool || json_array_append_new(definitions, tool))
        {
            json_decref(definitions);
            return NULL;
        }
    }

    return definitions;
}

// Ordinary chat may compute local previews. MCP and mutating tools always
// require a separate flow. Reload grants before every call, even mid-turn.
json_t* tools_for_dialog(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                         json_t* definitions, json_t* request)
{
    if (!refresh(db, config))
    {
        return NULL;
    }

    char scope[96];
    int n = snprintf(scope, sizeof(scope), "%lld/%lld/%lld", (long long)config->bot_id,
                     (long long)config->owner_id, (long long)json_integer_value(json_object_get(job->event, "topic_id")));
    if (n <= 0 || (size_t)n >= sizeof(scope))
    {
        return NULL;
    }

    struct tool_context context = {.db = db, .config = config, .job = job};
    struct registry_call call = {
        .job_id = (uint64_t)job->id,
        .trace_id = job->trace_id,
        .initiator = "model",
        .scope = scope,
        .role = "owner",
        .deadline_ms = registry_clock_ms() + 5000,
        .permissions = json_object_get(policy, "owner_permissions"),
        .context = &context,
        .cancelled = cancelled,
        .snapshot = project_snapshot,
        .dry_run = true,
    };

    json_t* menu = registry_model_menu(active, &call);
    for (size_t index = json_array_size(menu); index > 0; index--)
    {
        json_t* entry = json_array_get(menu, index - 1);
        json_t* permissions = json_object_get(entry, "permissions");
        size_t i;
        json_t* item;
        bool approved = false;
        json_array_foreach(json_object_get(policy, "preview_tools"), i, item)
        {
            if (json_equal(item, json_object_get(entry, "tool")))
            {
                approved = true;
                break;
            }
        }
        const char* permission = json_string_value(json_array_get(permissions, 0));
        if (!approved || json_array_size(permissions) != 1 || !permission ||
            (strcmp(permission, "text.read") && strcmp(permission, "project.read")))
        {
            json_array_remove(menu, index - 1);
        }
    }

    json_t* choices = model_definitions(menu);
    if (!request)
    {
        json_decref(menu);
        return choices;
    }

    json_t* result = NULL;
    size_t i;
    json_t* entry;
    json_array_foreach(menu, i, entry)
    {
        if (strcmp(json_text(entry, "command"), json_text(request, "name")) ||
            !json_equal(choices, definitions) || cancelled(&context))
        {
            continue;
        }

        uint64_t cost = 0;
        int32_t status = registry_run(active, &call, json_text(entry, "tool"),
                                      json_object_get(request, "arguments"), &result, &cost);
        if (status != AGENT_OK || cost || json_dumpb(result, NULL, 0, JSON_COMPACT) > 8192)
        {
            json_decref(result);
            result = NULL;
        }
        break;
    }

    json_decref(choices);
    json_decref(menu);
    return result;
}

// One selection request per turn. Only a separate owner confirmation can run
// one registry call. Text from the model is never interpreted as an action.
static json_t* model_select(struct tool_context* context, json_t* menu, const char* prompt)
{
    const json_t* profile = context->job->profile;
    if (!*prompt || strlen(prompt) > 1024)
    {
        return notice("Напиши /ask и короткое описание задачи.");
    }

    if (!json_is_true(json_object_get(json_object_get(profile, "capabilities"), "tools")))
    {
        return notice(provider_error("tools"));
    }

    json_t* definitions = model_definitions(menu);
    if (!json_array_size(definitions) || json_array_size(definitions) > 24)
    {
        json_decref(definitions);
        return notice("Проверь доступные инструменты в /modules.");
    }

    struct http_request request = {.progress = model_running, .chunk = ignore_text, .context = context};
    struct provider_turn turn = {
        .system = "Choose one supplied tool. Do not invent missing arguments. Never claim execution.",
        .tools = definitions,
    };

    const char* error = provider_turn(profile, prompt, &request, &turn);
    if (!context->stopped)
    {
        db_connection_sample(context->db, context->config, "model", error ? DB_SAMPLE_FAILED : DB_SAMPLE_OK);
    }

    if (error || !turn.call || !model_running(context))
    {
        json_decref(definitions);
        json_decref(turn.call);
        if (error && !strcmp(error, "key"))
        {
            return json_pack("{s:b}", "wait_for_key", 1);
        }

        return json_pack("{s:s,s:o,s:b}", "text", error ? provider_error(error) : "Инструмент не выбран. Действий нет.",
                         "usage", provider_usage(&turn), "model_error", error != NULL);
    }

    const char* name = json_text(turn.call, "name");
    json_t* args = json_object_get(turn.call, "arguments");
    json_t* reply = NULL;
    size_t i;
    json_t* tool;
    json_array_foreach(definitions, i, tool)
    {
        if (strcmp(name, json_text(tool, "name")))
        {
            continue;
        }

        size_t j;
        json_t* entry;
        json_array_foreach(menu, j, entry)
        {
            if (!strcmp(name, json_text(entry, "command")))
            {
                reply = model_proposal(entry, args);
                break;
            }
        }
        break;
    }

    json_decref(definitions);
    json_decref(turn.call);
    if (!reply)
    {
        reply = notice("Предложение не прошло проверку. Действий нет.");
    }

    if (json_object_set_new(reply, "usage", provider_usage(&turn)))
    {
        json_decref(reply);
        return NULL;
    }

    return reply;
}

static json_t* model_continue(struct tool_context* context, struct registry_call* call, json_t* menu)
{
    const struct atlas_job* job = context->job;
    bool confirm = !strcmp(job->action, "tool_confirm");
    json_t* expected = json_object_get(job->selection, "entry");
    json_t* args = json_object_get(job->selection, "arguments");
    size_t i;
    json_t* entry;
    json_array_foreach(menu, i, entry)
    {
        if (json_equal(entry, expected))
        {
            if (!confirm)
            {
                const char* name = json_text(job->selection, "field");
                const char* text = json_text(job->event, "text");
                json_t* schema = json_object_get(entry, "parameters");
                json_t* field = json_object_get(json_object_get(schema, "properties"), name);
                json_t* value = !strcmp(json_text(field, "type"), "string")
                                    ? json_string(text)
                                    : json_loads(text, JSON_DECODE_ANY | JSON_REJECT_DUPLICATES, NULL);
                if (!value || json_object_set_new(args, name, value))
                {
                    return notice("Не удалось прочитать значение. Повтори /ask.");
                }
                return model_proposal(entry, args);
            }

            call->initiator = "model";
            return execute(context, call, entry, args);
        }
    }

    return notice("Инструмент или его версия недоступны. Повтори /ask.");
}

static json_t* dispatch(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                        const char* module_id, const char* command_text, json_t** output)
{
    if (!refresh(db, config))
    {
        return notice("Реестр инструментов недоступен.");
    }

    struct tool_context context = {.db = db, .config = config, .job = job, .output = output};
    const char* text = command_text;
    if (!text)
    {
        text = *job->action ? "" : json_text(job->event, "text");
    }
    bool preview = !strncmp(text, "/preview ", 9);
    bool approve = !strcmp(job->action, "tool_approve");
    const char* requested = approve ? json_text(job->selection, "module") : "";
    char module[49] = {0};
    char scope[96];
    int written = snprintf(scope, sizeof(scope), "%lld/%lld/%lld", (long long)config->bot_id,
                           (long long)config->owner_id,
                           (long long)json_integer_value(json_object_get(job->event, "topic_id")));

    if (written <= 0 || (size_t)written >= sizeof(scope))
    {
        return NULL;
    }

    if (!strncmp(text, "/disable ", 9))
    {
        const char* id = text + 9;
        const char* version = registry_version(active, id);
        return *version ? decision(id, version, false) : notice("Неизвестный модуль.");
    }

    if (preview)
    {
        size_t length = strcspn(text + 9, " ");
        if (!length || length >= sizeof(module))
        {
            return notice("Используй /preview имя_модуля текст");
        }

        memcpy(module, text + 9, length);
        requested = module;
    }

    if ((preview || approve) && !registry_enable(active, requested, true))
    {
        return notice("Версия модуля недоступна.");
    }

    struct registry_call call = {
        .job_id = (uint64_t)job->id,
        .trace_id = job->trace_id,
        .initiator = *job->action ? "button" : "command",
        .role = "owner",
        .scope = scope,
        .deadline_ms = registry_clock_ms() + 10000,
        .budget_microusd = 0,
        .permissions = json_object_get(policy, "owner_permissions"),
        .context = &context,
        .cancelled = cancelled,
        .connection_allowed = connection_allowed,
        .snapshot = project_snapshot,
        .dry_run = preview,
    };

    if (!strcmp(text, "/mcp") || !strncmp(text, "/mcp ", 5))
    {
        return connections(&call, text);
    }

    if (automation_handles(job))
    {
        return automation_reply(active, &call, db, config, job);
    }

    bool select = !strncmp(text, "/ask ", 5) || !strcmp(text, "/ask");
    bool pending = !strcmp(job->action, "tool_confirm") || !strcmp(job->action, "tool_argument");
    if (!strcmp(job->action, "tool_decline"))
    {
        return notice("Действие отменено.");
    }

    if (select || pending)
    {
        context.deadline = call.deadline_ms;
        json_t* choices = registry_model_menu(active, &call);
        json_t* result = select ? model_select(&context, choices, text[4] ? text + 5 : "") : model_continue(&context, &call, choices);
        json_decref(choices);
        return result;
    }

    json_t* menu = registry_menu(active, &call);
    json_t* reply = NULL;

    if (!strcmp(text, "/modules"))
    {
        reply = tools_menu(menu);
    }
    else
    {
        size_t index;
        json_t* entry;
        const char* command = *text == '/' ? text + 1 : "";
        size_t length = strcspn(command, " ");
        const char* argument = strchr(preview ? text + 9 : command, ' ');

        json_array_foreach(menu, index, entry)
        {
            const char* name = json_text(entry, "command");
            bool matches = length == strlen(name) && !strncmp(command, name, length);

            if (module_id)
            {
                matches = matches && !strcmp(module_id, json_text(entry, "module"));
            }
            else if (preview)
            {
                matches = !strcmp(requested, json_text(entry, "module"));
            }
            else if (*job->action)
            {
                matches = json_equal(entry, job->selection);
            }

            if (matches)
            {
                if (approve)
                {
                    reply = decision(requested, json_text(entry, "version"), true);
                }
                else
                {
                    json_t* input = json_pack("{s:s}", "text", argument ? argument + 1 : "Проверка");
                    reply = input ? execute(&context, &call, entry, input) : NULL;
                    json_decref(input);
                }
                break;
            }
        }
    }

    json_decref(menu);
    return reply ? reply : notice("Команда отключена или устарела. Открой /modules.");
}

json_t* tools_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    return dispatch(db, config, job, NULL, NULL, NULL);
}

json_t* tools_command(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                      const char* module, const char* command, json_t** output)
{
    *output = NULL;
    return dispatch(db, config, job, module, command, output);
}
