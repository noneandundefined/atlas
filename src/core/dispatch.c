#include "core/registry_internal.h"
#include "core/workflow.h"
#include "integrations/mcp.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

struct execution
{
    const struct registry_call* call;
    struct registry* registry;
    uint64_t cost;
    unsigned remaining;
    json_t* output;
};

uint64_t registry_clock_ms(void)
{
    struct timespec time;

    if (clock_gettime(CLOCK_MONOTONIC, &time))
    {
        return UINT64_MAX;
    }

    return (uint64_t)time.tv_sec * 1000 + (uint64_t)time.tv_nsec / 1000000;
}

static int32_t stopped(void* context)
{
    struct execution* state = context;
    const struct registry_call* call = state->call;

    if (registry_clock_ms() >= call->deadline_ms)
    {
        return AGENT_DEADLINE;
    }

    return call->cancelled && call->cancelled(call->context) ? AGENT_CANCELLED : AGENT_OK;
}

static bool alive(void* context)
{
    return stopped(context) == AGENT_OK;
}

static int32_t progress(void* context, const char* text, size_t size)
{
    struct execution* state = context;
    const struct registry_call* call = state->call;

    if (!text || size > 512 || !size)
    {
        return AGENT_INVALID;
    }

    int32_t status = stopped(context);

    if (status == AGENT_OK && call->progress)
    {
        call->progress(call->context, text, size);
    }

    return status;
}

static int32_t emit(void* context, const char* json, size_t size, uint64_t cost)
{
    struct execution* state = context;

    if (!json || !size || state->output)
    {
        return AGENT_INVALID;
    }

    if (size > 65536 || cost > state->call->budget_microusd - state->cost)
    {
        return AGENT_LIMIT;
    }

    state->output = json_loadb(json, size, JSON_REJECT_DUPLICATES, NULL);
    state->cost += cost;
    return state->output ? AGENT_OK : AGENT_PROTOCOL;
}

const struct agent_sdk_v1 registry_sdk = {
    .abi_version = AGENT_ABI_V1,
    .struct_size = sizeof(struct agent_sdk_v1),
    .cancelled = stopped,
    .progress = progress,
    .result = emit,
};

static bool permitted(const struct registry_call* call, const struct registered_module* m)
{
    return m->enabled && call && call->role && !strcmp(call->role, "owner") &&
           registry_subset(json_object_get(m->manifest, "permissions"), call->permissions);
}

static bool available(struct registry* r, const struct registry_call* call, struct registered_module* m)
{
    if (!permitted(call, m) || (!strcmp(m->kind, "mcp") && call->connection_allowed &&
                                !call->connection_allowed(call->context, m->id)))
    {
        return false;
    }

    size_t i;
    json_t* item;

    json_array_foreach(json_object_get(m->manifest, "requires"), i, item)
    {
        for (size_t j = 0; j < r->module_count; j++)
        {
            if (!strcmp(r->modules[j].id, json_string_value(item)) &&
                !available(r, call, &r->modules[j]))
            {
                return false;
            }
        }
    }

    return true;
}

static bool connection_allowed(void* context, const char* id)
{
    struct execution* state = context;
    const struct registry_call* call = state->call;
    return call->connection_allowed && call->connection_allowed(call->context, id);
}

static struct mcp_connection connection_for(struct execution* state, struct registered_module* module)
{
    json_t* servers = json_object_get(state->registry->policy, "mcp_servers");
    json_t* server = json_object_get(servers, module->id);
    return (struct mcp_connection){
        .id = module->id,
        .endpoint = registry_string(server, "endpoint"),
        .read_only = json_is_true(json_object_get(server, "read_only")),
        .context = state,
        .alive = alive,
        .authorized = connection_allowed,
    };
}

json_t* registry_connections(struct registry* r, const struct registry_call* call)
{
    json_t* connections = json_object();
    for (size_t i = 0; r && i < r->module_count; i++)
    {
        struct registered_module* module = &r->modules[i];
        if (strcmp(module->kind, "mcp") || !permitted(call, module))
        {
            continue;
        }

        bool enabled = call->connection_allowed && call->connection_allowed(call->context, module->id);
        if (json_object_set_new(connections, module->id, json_boolean(enabled)))
        {
            json_decref(connections);
            return NULL;
        }
    }

    return connections;
}

json_t* registry_discover(struct registry* r, const struct registry_call* call, const char* id)
{
    struct execution state = {.registry = r, .call = call};
    json_t* catalog = NULL;
    json_t* matches = json_array();
    for (size_t i = 0; r && i < r->tool_count; i++)
    {
        struct registered_tool* tool = &r->tools[i];
        if (!tool->remote || strcmp(tool->module->id, id) || !available(r, call, tool->module))
        {
            continue;
        }

        if (!catalog)
        {
            struct mcp_connection connection = connection_for(&state, tool->module);
            catalog = mcp_discover(&connection);
            if (!catalog)
            {
                json_decref(matches);
                return NULL;
            }
        }

        if (mcp_matches(catalog, tool->remote, tool->input, tool->output) &&
            json_array_append_new(matches, json_string(tool->name)))
        {
            json_decref(matches);
            matches = NULL;
            break;
        }
    }

    json_decref(catalog);
    return matches;
}

json_t* registry_menu(struct registry* r, const struct registry_call* call)
{
    json_t* menu = json_array();

    for (size_t i = 0; r && i < r->tool_count; i++)
    {
        struct registered_tool* tool = &r->tools[i];

        if (tool->command && available(r, call, tool->module))
        {
            json_t* manifest = tool->module->manifest;
            json_t* entry = json_pack("{s:s,s:s,s:s,s:s,s:s,s:O}", "command", tool->command,
                                      "tool", tool->name, "module", tool->module->id,
                                      "kind", tool->module->kind, "version", registry_string(manifest, "version"),
                                      "permissions", json_object_get(manifest, "permissions"));
            json_t* schedules = json_object_get(manifest, "schedules");
            if (schedules && json_object_set(entry, "schedules", schedules))
            {
                json_decref(entry);
                json_decref(menu);
                return NULL;
            }

            if (!entry || json_array_append_new(menu, entry))
            {
                json_decref(menu);
                return NULL;
            }
        }
    }

    return menu;
}

static json_t* filtered_menu(struct registry* r, const struct registry_call* call, const char* grant)
{
    json_t* menu = registry_menu(r, call);
    json_t* allowed = r ? json_object_get(r->policy, grant) : NULL;

    for (size_t i = json_array_size(menu); i > 0; i--)
    {
        json_t* entry = json_array_get(menu, i - 1);
        const char* name = registry_string(entry, "tool");
        struct registered_tool* tool = registry_lookup(r, name);
        if (!tool || !registry_has(allowed, name))
        {
            json_array_remove(menu, i - 1);
            continue;
        }

        if (json_object_set(entry, "parameters", tool->input))
        {
            json_decref(menu);
            return NULL;
        }
    }

    return menu;
}

json_t* registry_model_menu(struct registry* r, const struct registry_call* call)
{
    return filtered_menu(r, call, "model_tools");
}

json_t* registry_automation_menu(struct registry* r, const struct registry_call* call)
{
    return filtered_menu(r, call, "automation_tools");
}

json_t* registry_personal_menu(struct registry* r, const struct registry_call* call)
{
    return filtered_menu(r, call, "personal_tools");
}

json_t* registry_due(struct registry* r, const struct registry_call* call)
{
    json_t* due = json_array();

    for (size_t i = 0; r && i < r->module_count; i++)
    {
        struct registered_module* m = &r->modules[i];

        if (!available(r, call, m))
        {
            continue;
        }

        size_t index;
        json_t* schedule;
        json_array_foreach(json_object_get(m->manifest, "schedules"), index, schedule)
        {
            uint64_t start = (uint64_t)json_integer_value(json_object_get(schedule, "start_utc"));
            uint64_t interval = (uint64_t)json_integer_value(json_object_get(schedule, "every_seconds"));
            if (call->planned_utc >= start && (call->planned_utc - start) % interval == 0 &&
                json_array_append(due, schedule))
            {
                json_decref(due);
                return NULL;
            }
        }
    }

    return due;
}

static int32_t invoke(struct execution* state, const char* name, json_t* input, json_t** result);

static int32_t run_workflow(struct execution* state, json_t* spec, json_t* input, json_t** result)
{
    json_t* steps = json_object();
    size_t i;
    json_t* step;
    int32_t status = AGENT_OK;

    if (!steps)
    {
        return AGENT_UNAVAILABLE;
    }

    json_array_foreach(json_object_get(spec, "steps"), i, step)
    {
        json_t* condition = json_object_get(step, "when");

        if (condition)
        {
            json_t* value = workflow_bind(condition, input, steps);
            bool valid = json_is_boolean(value);
            bool run = json_is_true(value);
            json_decref(value);

            if (!valid)
            {
                status = AGENT_INVALID;
                break;
            }

            if (!run)
            {
                continue;
            }
        }

        json_t* args = workflow_bind(json_object_get(step, "args"), input, steps);
        json_t* output = NULL;
        status = invoke(state, registry_string(step, "tool"), args, &output);
        json_decref(args);

        if (status != AGENT_OK)
        {
            break;
        }

        if (json_object_set_new(steps, registry_string(step, "id"), output))
        {
            status = AGENT_UNAVAILABLE;
            break;
        }
    }

    if (status == AGENT_OK)
    {
        *result = workflow_bind(json_object_get(spec, "output"), input, steps);
    }

    json_decref(steps);
    return status;
}

static int32_t run_native(struct execution* state, struct registered_tool* tool, json_t* input, json_t** result)
{
    char* encoded = json_dumps(input, JSON_COMPACT);

    if (!encoded)
    {
        return AGENT_UNAVAILABLE;
    }

    const struct registry_call* call = state->call;
    json_t* projection = call->snapshot ? call->snapshot(call->context, tool->name,
                                                         json_object_get(tool->module->manifest, "permissions"), input)
                                        : NULL;
    char* snapshot = projection ? json_dumps(projection, JSON_COMPACT) : NULL;
    json_decref(projection);

    struct agent_call_v1 request = {
        .abi_version = AGENT_ABI_V1,
        .struct_size = sizeof(request),
        .job_id = call->job_id,
        .deadline_ms = call->deadline_ms,
        .tool = tool->name,
        .input_json = encoded,
        .input_size = strlen(encoded),
        .context = state,
        .trace_id = call->trace_id,
        .initiator = call->initiator,
        .scope = call->scope,
        .dry_run = call->dry_run,
        .snapshot_json = snapshot,
        .snapshot_size = snapshot ? strlen(snapshot) : 0,
    };

    int32_t status = tool->module->api->run(&request);
    free(snapshot);
    free(encoded);

    if (status == AGENT_CANCELLED || status == AGENT_DEADLINE || !alive(state))
    {
        tool->module->api->cancel(call->job_id);
    }

    *result = state->output;
    state->output = NULL;
    return status;
}

static int32_t invoke(struct execution* state, const char* name, json_t* input, json_t** result)
{
    int32_t status = stopped(state);

    if (status != AGENT_OK)
    {
        return status;
    }

    if (!state->remaining)
    {
        return AGENT_LIMIT;
    }

    state->remaining--;
    struct registered_tool* tool = registry_lookup(state->registry, name);

    if (!tool || !available(state->registry, state->call, tool->module))
    {
        return AGENT_DENIED;
    }

    if (!schema_accepts(tool->input, input))
    {
        return AGENT_INVALID;
    }

    json_t* output = NULL;

    if (tool->workflow)
    {
        status = run_workflow(state, tool->workflow, input, &output);
    }
    else if (tool->remote)
    {
        json_t* allowed = json_object_get(state->registry->policy, "connection_permissions");

        if (state->call->dry_run || !strcmp(state->call->initiator, "automation") ||
            !strcmp(state->call->initiator, "personal") || !registry_subset(json_object_get(tool->module->manifest, "permissions"), allowed))
        {
            return AGENT_DENIED;
        }

        struct mcp_connection connection = connection_for(state, tool->module);
        output = mcp_invoke(&connection, tool->remote, tool->input, tool->output, input);
        status = output ? AGENT_OK : AGENT_UNAVAILABLE;
    }
    else
    {
        if (state->call->dry_run && !registry_has(json_object_get(state->registry->policy, "preview_tools"), name))
        {
            return AGENT_DENIED;
        }

        status = run_native(state, tool, input, &output);
    }

    int32_t interruption = stopped(state);

    if (interruption != AGENT_OK)
    {
        status = interruption;
    }

    if (status == AGENT_OK && !schema_accepts(tool->output, output))
    {
        status = AGENT_PROTOCOL;
    }

    if (status != AGENT_OK)
    {
        json_decref(output);
        return status;
    }

    *result = output;
    return AGENT_OK;
}

int32_t registry_run(struct registry* r, const struct registry_call* call, const char* tool,
                     json_t* input, json_t** result, uint64_t* cost)
{
    if (!r || !call || !tool || !result || !cost || !call->scope || !call->trace_id || !call->initiator)
    {
        return AGENT_INVALID;
    }

    if (!strcmp(call->initiator, "automation") &&
        !registry_has(json_object_get(r->policy, "automation_tools"), tool))
    {
        return AGENT_DENIED;
    }

    if (!strcmp(call->initiator, "personal") &&
        !registry_has(json_object_get(r->policy, "personal_tools"), tool))
    {
        return AGENT_DENIED;
    }

    if (!strcmp(call->initiator, "timer"))
    {
        json_t* due = registry_due(r, call);
        bool allowed = false;
        size_t index;
        json_t* item;
        json_array_foreach(due, index, item)
        {
            if (!strcmp(tool, registry_string(item, "tool")) && json_equal(input, json_object_get(item, "input")))
            {
                allowed = true;
                break;
            }
        }

        json_decref(due);
        if (!allowed)
        {
            return AGENT_DENIED;
        }
    }

    struct execution state = {.registry = r, .call = call, .remaining = 32};
    int32_t code = invoke(&state, tool, input, result);
    *cost = state.cost;
    return code;
}

const char* registry_error(int32_t status)
{
    static const char* messages[] = {"Готово", "Проверь параметры команды.", "Доступ к инструменту закрыт.",
                                     "Вызов отменён.", "Время выполнения истекло.", "Сервис недоступен.",
                                     "Лимит вызова исчерпан.", "Неверный формат результата."};
    return status >= 0 && status <= AGENT_PROTOCOL ? messages[status] : "Ошибка модуля.";
}
