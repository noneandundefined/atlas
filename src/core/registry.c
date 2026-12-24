#include "core/registry_internal.h"
#include "core/workflow.h"

#include <dirent.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

const char* registry_string(json_t* object, const char* key)
{
    const char* value = json_string_value(json_object_get(object, key));
    return value ? value : "";
}

bool registry_has(json_t* array, const char* text)
{
    size_t index;
    json_t* item;

    json_array_foreach(array, index, item)
    {
        if (json_is_string(item) && !strcmp(json_string_value(item), text))
        {
            return true;
        }
    }

    return false;
}

bool registry_subset(json_t* required, json_t* granted)
{
    if (!json_is_array(required) || !json_is_array(granted))
    {
        return false;
    }

    size_t index;
    json_t* item;

    json_array_foreach(required, index, item)
    {
        if (!json_string_length(item) || !registry_has(granted, json_string_value(item)))
        {
            return false;
        }
    }

    return true;
}

static struct registered_module* module_by_id(struct registry* r, const char* id)
{
    for (size_t i = 0; i < r->module_count; i++)
    {
        if (!strcmp(r->modules[i].id, id))
        {
            return &r->modules[i];
        }
    }

    return NULL;
}

struct registered_tool* registry_lookup(struct registry* r, const char* name)
{
    for (size_t i = 0; i < r->tool_count; i++)
    {
        if (!strcmp(r->tools[i].name, name))
        {
            return &r->tools[i];
        }
    }

    return NULL;
}

static bool identifier(const char* name)
{
    return *name >= 'a' && *name <= 'z' && strlen(name) <= 48 &&
           strspn(name, "abcdefghijklmnopqrstuvwxyz_0123456789") == strlen(name);
}

static bool module_file(char path[768], const char* root, const char* name, bool directory)
{
    if (!*name || *name == '/' || strstr(name, "..") || strchr(name, '\\'))
    {
        return false;
    }

    int length = snprintf(path, 768, "%s/%s", root, name);
    struct stat info;

    if (length <= 0 || length >= 768 || lstat(path, &info))
    {
        return false;
    }

    return directory ? S_ISDIR(info.st_mode) : S_ISREG(info.st_mode) && info.st_size <= 1024 * 1024;
}

static json_t* read_file(struct registered_module* m, const char* name, bool workflow)
{
    char path[768];

    if (!module_file(path, m->directory, name, false))
    {
        return NULL;
    }

    return workflow ? workflow_read(path) : json_load_file(path, JSON_REJECT_DUPLICATES, NULL);
}

static bool inspect(struct registry* r, const char* directory)
{
    struct registered_module next = {0};

    if (strlen(directory) >= sizeof(next.directory))
    {
        return false;
    }

    memcpy(next.directory, directory, strlen(directory) + 1);
    json_t* manifest = read_file(&next, "manifest.json", false);
    next.manifest = manifest;
    next.id = registry_string(manifest, "id");
    next.kind = registry_string(manifest, "kind");
    next.enabled = json_is_true(json_object_get(manifest, "enabled"));
    const char* version = registry_string(manifest, "version");
    char tail;
    json_t* roles = json_object_get(manifest, "roles");
    json_t* grants = json_object_get(json_object_get(r->policy, "grants"), next.id);
    json_t* required = json_object_get(manifest, "requires");
    json_t* commands = json_object_get(manifest, "commands");

    if (!identifier(next.id) || !json_is_boolean(json_object_get(manifest, "enabled")) ||
        sscanf(version, "%6d.%6d.%6d%c", &next.version[0], &next.version[1], &next.version[2], &tail) != 3 ||
        strspn(version, "0123456789.") != strlen(version) ||
        (strcmp(next.kind, "workflow") && strcmp(next.kind, "native") && strcmp(next.kind, "mcp")) ||
        !registry_has(roles, "owner") || json_array_size(roles) != 1 || !json_is_array(required) ||
        (commands && !json_is_array(commands)) || !json_array_size(json_object_get(manifest, "tools")) ||
        !registry_subset(json_object_get(manifest, "permissions"), grants))
    {
        json_decref(manifest);
        return false;
    }

    const char* field;
    json_t* item;
    const char* allowed[] = {"id", "kind", "roles", "enabled", "permissions", "requires", "tools",
                             "version", "commands", "settings_schema", "settings", "schedules", "events"};

    json_object_foreach(manifest, field, item)
    {
        bool known = false;

        for (size_t i = 0; i < sizeof(allowed) / sizeof(allowed[0]); i++)
        {
            if (!strcmp(field, allowed[i]))
            {
                known = true;
            }
        }

        if (!known)
        {
            json_decref(manifest);
            return false;
        }
    }

    struct registered_module* current = module_by_id(r, next.id);

    if (current)
    {
        for (size_t i = 0; i < 3; i++)
        {
            if (next.version[i] < current->version[i])
            {
                json_decref(manifest);
                return true;
            }

            if (next.version[i] > current->version[i])
            {
                json_decref(current->manifest);
                *current = next;
                return true;
            }
        }

        json_decref(manifest);
        return false;
    }

    if (r->module_count == MODULE_LIMIT)
    {
        json_decref(manifest);
        return false;
    }

    r->modules[r->module_count++] = next;
    return true;
}

static bool register_tools(struct registry* r, struct registered_module* m)
{
    json_t* schema_name = json_object_get(m->manifest, "settings_schema");
    if (schema_name)
    {
        json_t* schema = read_file(m, registry_string(m->manifest, "settings_schema"), false);
        bool valid = schema_valid(schema) && schema_accepts(schema, json_object_get(m->manifest, "settings"));
        json_decref(schema);

        if (!valid)
        {
            return false;
        }
    }

    json_t* item;
    size_t index;
    json_array_foreach(json_object_get(m->manifest, "tools"), index, item)
    {
        const char* name = registry_string(item, "name");
        size_t length = strlen(m->id);

        if (r->tool_count >= TOOL_LIMIT || registry_lookup(r, name) ||
            strncmp(name, m->id, length) || name[length] != '.' || !identifier(name + length + 1) ||
            json_integer_value(json_object_get(item, "version")) != 1)
        {
            return false;
        }

        struct registered_tool* tool = &r->tools[r->tool_count++];
        tool->module = m;
        tool->name = name;
        tool->input = read_file(m, registry_string(item, "input_schema"), false);
        tool->output = read_file(m, registry_string(item, "output_schema"), false);

        if (!schema_valid(tool->input) || !schema_valid(tool->output))
        {
            return false;
        }

        if (!strcmp(m->kind, "workflow"))
        {
            tool->workflow = read_file(m, registry_string(item, "workflow"), true);

            if (!workflow_valid(tool->workflow, name))
            {
                return false;
            }
        }
        else if (!strcmp(m->kind, "mcp"))
        {
            tool->remote = registry_string(item, "remote");
            json_t* server = json_object_get(json_object_get(r->policy, "mcp_servers"), m->id);
            json_t* permissions = json_object_get(m->manifest, "permissions");
            if (!*registry_string(server, "endpoint") ||
                !registry_has(json_object_get(server, "tools"), tool->remote) ||
                !registry_has(json_object_get(r->policy, "mcp_tools"), tool->remote) ||
                !registry_subset(permissions, json_object_get(server, "permissions")) ||
                !registry_subset(permissions, json_object_get(r->policy, "connection_permissions")))
            {
                return false;
            }
        }
    }

    json_array_foreach(json_object_get(m->manifest, "commands"), index, item)
    {
        const char* name = registry_string(item, "name");
        struct registered_tool* tool = registry_lookup(r, registry_string(item, "tool"));

        if (!identifier(name) || !tool || tool->module != m || tool->command ||
            !strcmp(name, "start") || !strcmp(name, "providers") || !strcmp(name, "cancel") ||
            !strcmp(name, "modules") || !strcmp(name, "help") ||
            !strcmp(name, "preview") || !strcmp(name, "disable") || !strcmp(name, "mcp") ||
            !strcmp(name, "service") || !strcmp(name, "services") || !strcmp(name, "board") ||
            !strcmp(name, "task") || !strcmp(name, "move") || !strcmp(name, "sync") ||
            !strcmp(name, "event") || !strcmp(name, "sheet") || !strcmp(name, "drive") ||
            !strcmp(name, "figma") || !strcmp(name, "report") || !strcmp(name, "reports") ||
            !strcmp(name, "channel") || !strcmp(name, "post") || !strcmp(name, "archive") || !strcmp(name, "feed") ||
            !strcmp(name, "editor") || !strcmp(name, "rubric") ||
            !strcmp(name, "catalog") || !strcmp(name, "function") || !strcmp(name, "try") || !strcmp(name, "use") ||
            !strcmp(name, "running") || !strcmp(name, "retime") || !strcmp(name, "actions") ||
            !strcmp(name, "results") || !strcmp(name, "trades") || !strcmp(name, "status") || !strcmp(name, "walt") ||
            !strcmp(name, "watch") || !strcmp(name, "unwatch") || !strcmp(name, "size") ||
            !strcmp(name, "portfolio") || !strcmp(name, "capital") || !strcmp(name, "position") ||
            !strcmp(name, "positions") || !strcmp(name, "close") || !strcmp(name, "history") ||
            !strcmp(name, "journal") || !strcmp(name, "paper") || !strcmp(name, "backtest") ||
            !strcmp(name, "market") || !strcmp(name, "signal") || !strcmp(name, "learn") ||
            !strcmp(name, "automate") || !strcmp(name, "automations") || !strcmp(name, "rollback"))
        {
            return false;
        }

        for (size_t i = 0; i < r->tool_count; i++)
        {
            if (r->tools[i].command && !strcmp(r->tools[i].command, name))
            {
                return false;
            }
        }

        tool->command = name;
    }

    json_t* schedules = json_object_get(m->manifest, "schedules");
    if (schedules && (!json_is_array(schedules) || json_array_size(schedules) > 16))
    {
        return false;
    }

    json_array_foreach(schedules, index, item)
    {
        struct registered_tool* tool = registry_lookup(r, registry_string(item, "tool"));
        if (!tool || tool->module != m || !tool->workflow ||
            json_integer_value(json_object_get(item, "every_seconds")) <= 0 ||
            !json_is_integer(json_object_get(item, "start_utc")) ||
            json_integer_value(json_object_get(item, "start_utc")) < 0 ||
            !schema_accepts(tool->input, json_object_get(item, "input")))
        {
            return false;
        }
    }

    return true;
}

static bool dependencies(struct registry* r, struct registered_module* m)
{
    if (m->visited)
    {
        return m->visited == 2;
    }

    m->visited = 1;
    json_t* required = json_object_get(m->manifest, "requires");
    size_t index;
    json_t* item;

    json_array_foreach(required, index, item)
    {
        if (!json_is_string(item))
        {
            return false;
        }

        struct registered_module* child = module_by_id(r, json_string_value(item));

        if (!child || !dependencies(r, child))
        {
            return false;
        }
    }

    for (size_t i = 0; i < r->tool_count; i++)
    {
        struct registered_tool* tool = &r->tools[i];

        if (tool->module != m || !tool->workflow)
        {
            continue;
        }

        json_array_foreach(json_object_get(tool->workflow, "steps"), index, item)
        {
            struct registered_tool* target = registry_lookup(r, registry_string(item, "tool"));
            if (!target || !registry_has(required, target->module->id) ||
                !registry_subset(json_object_get(target->module->manifest, "permissions"),
                                 json_object_get(m->manifest, "permissions")))
            {
                return false;
            }
        }
    }

    m->visited = 2;
    return true;
}

static bool load_native(struct registry* r, struct registered_module* m)
{
    char path[768];
#ifdef __APPLE__
    const char* library = "module.dylib";
#else
    const char* library = "module.so";
#endif

    if (!registry_has(json_object_get(r->policy, "trusted_native"), m->id) ||
        !module_file(path, m->directory, library, false))
    {
        return false;
    }

    m->handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);

    if (!m->handle)
    {
        return false;
    }

    void* symbol = dlsym(m->handle, "agent_module_get_v1");
    const struct agent_module_v1* (*entry)(void);
    _Static_assert(sizeof(entry) == sizeof(symbol), "POSIX function pointer size");
    memcpy(&entry, &symbol, sizeof(entry));
    m->api = entry ? entry() : NULL;

    if (!m->api || m->api->abi_version != AGENT_ABI_V1 || m->api->struct_size < sizeof(*m->api) ||
        !m->api->id || strcmp(m->api->id, m->id) || !m->api->init || !m->api->run ||
        !m->api->cancel || !m->api->shutdown)
    {
        return false;
    }

    m->initialized = m->api->init(&registry_sdk) == AGENT_OK;
    return m->initialized;
}

void registry_free(struct registry* r)
{
    if (!r)
    {
        return;
    }

    for (size_t i = 0; i < r->tool_count; i++)
    {
        json_decref(r->tools[i].input);
        json_decref(r->tools[i].output);
        json_decref(r->tools[i].workflow);
    }

    while (r->module_count)
    {
        struct registered_module* m = &r->modules[--r->module_count];

        if (m->initialized)
        {
            m->api->shutdown();
        }

        if (m->handle)
        {
            dlclose(m->handle);
        }

        json_decref(m->manifest);
    }

    json_decref(r->policy);
    free(r);
}

bool registry_load(struct registry** active, const char* root, json_t* policy, char* error, size_t capacity)
{
    if (!active || !root || !json_is_object(policy) || !error || !capacity)
    {
        return false;
    }

    struct registry* next = calloc(1, sizeof(*next));
    DIR* dir = opendir(root);
    const char* module = "registry";
    const char* field = "directory";
    bool ok = false;

    if (!next || !dir)
    {
        goto end;
    }

    next->policy = json_deep_copy(policy);
    struct dirent* child;

    while ((child = readdir(dir)))
    {
        if (child->d_name[0] == '.')
        {
            continue;
        }

        char path[768];

        if (!module_file(path, root, child->d_name, true))
        {
            continue;
        }

        if (!inspect(next, path))
        {
            module = child->d_name;
            field = "manifest";
            goto end;
        }
    }

    for (size_t i = 0; i < next->module_count; i++)
    {
        struct registered_module* m = &next->modules[i];
        module = m->id;
        field = "tools/commands/schema";

        if (!register_tools(next, m))
        {
            goto end;
        }
    }

    for (size_t i = 0; i < next->module_count; i++)
    {
        struct registered_module* m = &next->modules[i];
        module = m->id;
        field = "requires/steps";

        if (!dependencies(next, m))
        {
            goto end;
        }
    }

    for (size_t i = 0; i < next->module_count; i++)
    {
        struct registered_module* m = &next->modules[i];
        module = m->id;
        field = "native.abi_version";

        struct registered_module* old = *active ? module_by_id(*active, m->id) : NULL;

        if (strcmp(m->kind, "native"))
        {
            continue;
        }

        if (old && old->initialized)
        {
            // Never initialize the same shared object twice during a workflow reload.
            if (strcmp(old->directory, m->directory) || !json_equal(old->manifest, m->manifest) ||
                !registry_has(json_object_get(next->policy, "trusted_native"), m->id))
            {
                field = "native.restart_required";
                goto end;
            }

            continue;
        }

        if (!load_native(next, m))
        {
            goto end;
        }
    }

    for (size_t i = 0; i < next->module_count; i++)
    {
        struct registered_module* m = &next->modules[i];

        if (!m->initialized && !strcmp(m->kind, "native"))
        {
            struct registered_module* old = module_by_id(*active, m->id);
            m->api = old->api;
            m->handle = old->handle;
            m->initialized = true;
            old->initialized = false;
            old->handle = NULL;
        }
    }

    ok = true;

end:
    if (!ok)
    {
        int count = snprintf(error, capacity, "%s.%s", module, field);
        if (count < 0 || (size_t)count >= capacity)
        {
            error[0] = '\0';
        }

        registry_free(next);
    }
    else
    {
        registry_free(*active);
        *active = next;
        error[0] = '\0';
    }

    if (dir)
    {
        closedir(dir);
    }

    return ok;
}

const char* registry_version(struct registry* r, const char* id)
{
    struct registered_module* m = r && id ? module_by_id(r, id) : NULL;
    return m ? registry_string(m->manifest, "version") : "";
}

bool registry_enable(struct registry* r, const char* id, bool enabled)
{
    struct registered_module* m = r && id ? module_by_id(r, id) : NULL;

    if (!m)
    {
        return false;
    }

    m->enabled = enabled;
    return true;
}
