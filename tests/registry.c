#include "core/registry.h"
#include "core/workflow.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void report(void* context, const char* text, size_t size)
{
    assert(text && size > 0);
    unsigned* updates = context;
    (*updates)++;
}

static bool cancel(void* context)
{
    return context != NULL;
}

static void rejected(struct registry** active, const char* root, json_t* policy, const char* path,
                     json_t* replacement)
{
    char error[128];
    struct registry* before = *active;
    json_t* original = json_load_file(path, 0, NULL);
    assert(original && replacement);
    assert(!json_dump_file(replacement, path, 0));
    assert(!registry_load(active, root, policy, error, sizeof(error)));
    assert(*active == before && *error);
    assert(!json_dump_file(original, path, 0));
    json_decref(original);
    json_decref(replacement);
}

int main(int argc, char** argv)
{
    assert(argc == 4);
    json_t* policy = json_load_file(argv[3], 0, NULL);
    struct registry* active = NULL;
    unsigned updates = 0;
    struct registry_call call = {
        .job_id = 12,
        .trace_id = "fixture",
        .initiator = "owner",
        .scope = "test",
        .role = "owner",
        .deadline_ms = registry_clock_ms() + 5000,
        .permissions = json_object_get(policy, "owner_permissions"),
        .progress = report,
        .context = &updates,
        .dry_run = true,
    };
    json_t* empty = registry_menu(active, &call);
    assert(empty && !json_array_size(empty));
    json_decref(empty);

    char error[128];
    assert(registry_load(&active, argv[1], policy, error, sizeof(error)));
    json_t* menu = registry_menu(active, &call);
    assert(json_array_size(menu) == 3);
    json_decref(menu);

    json_t* input = json_pack("{s:s}", "text", "Проверка");
    json_t* output = NULL;
    uint64_t cost = 1;
    assert(registry_run(active, &call, "lesson.preview", input, &output, &cost) == AGENT_OK);
    assert(updates == 2 && cost == 0 && json_equal(input, output));
    json_decref(output);

    call.initiator = "personal";
    menu = registry_personal_menu(active, &call);
    assert(json_array_size(menu) == 2);
    json_decref(menu);
    assert(registry_run(active, &call, "remote.repeat", input, &output, &cost) == AGENT_DENIED);

    call.initiator = "timer";
    call.planned_utc = 1001;
    assert(registry_run(active, &call, "lesson.preview", input, &output, &cost) == AGENT_DENIED);
    call.planned_utc = 87400;
    assert(registry_run(active, &call, "lesson.preview", input, &output, &cost) == AGENT_OK);
    json_decref(output);
    assert(registry_run(active, &call, "echo.repeat", input, &output, &cost) == AGENT_DENIED);
    call.initiator = "owner";

    assert(registry_run(active, &call, "education.preview", input, &output, &cost) == AGENT_DENIED);
    assert(registry_enable(active, "education", true));
    assert(registry_run(active, &call, "education.preview", input, &output, &cost) == AGENT_OK);
    assert(json_equal(input, output));
    json_decref(output);

    call.role = "guest";
    assert(registry_run(active, &call, "echo.repeat", input, &output, &cost) == AGENT_DENIED);
    call.role = "owner";
    call.cancelled = cancel;
    assert(registry_run(active, &call, "echo.repeat", input, &output, &cost) == AGENT_CANCELLED);
    call.cancelled = NULL;
    call.deadline_ms = 1;
    assert(registry_run(active, &call, "echo.repeat", input, &output, &cost) == AGENT_DEADLINE);
    call.deadline_ms = registry_clock_ms() + 5000;
    assert(registry_run(active, &call, "remote.repeat", input, &output, &cost) == AGENT_DENIED);
    assert(registry_run(active, &call, "echo.repeat", json_true(), &output, &cost) == AGENT_INVALID);

    assert(registry_enable(active, "echo", false));
    json_t* due = registry_due(active, &call);
    assert(due && !json_array_size(due));
    json_decref(due);
    assert(registry_run(active, &call, "echo.repeat", input, &output, &cost) == AGENT_DENIED);
    assert(registry_run(active, &call, "lesson.preview", input, &output, &cost) == AGENT_DENIED);
    menu = registry_menu(active, &call);
    assert(json_array_size(menu) == 1);
    json_decref(menu);
    assert(registry_enable(active, "echo", true));

    struct registry* bad = NULL;
    assert(!registry_load(&bad, argv[2], policy, error, sizeof(error)));
    assert(!bad && strstr(error, "abi_version"));

    char manifest[768];
    char schema[768];
    assert(snprintf(manifest, sizeof(manifest), "%s/lesson/manifest.json", argv[1]) < (int)sizeof(manifest));
    assert(snprintf(schema, sizeof(schema), "%s/lesson/text.json", argv[1]) < (int)sizeof(schema));
    rejected(&active, argv[1], policy, schema, json_pack("{s:s}", "type", "bad"));
    json_t* changed = json_load_file(manifest, 0, NULL);
    assert(!json_object_set_new(changed, "requires", json_pack("[s]", "absent")));
    rejected(&active, argv[1], policy, manifest, changed);
    changed = json_load_file(manifest, 0, NULL);
    assert(!json_object_set_new(changed, "requires", json_pack("[s,s]", "echo", "lesson")));
    rejected(&active, argv[1], policy, manifest, changed);
    changed = json_load_file(manifest, 0, NULL);
    assert(!json_object_set_new(json_array_get(json_object_get(changed, "commands"), 0), "name", json_string("echo")));
    rejected(&active, argv[1], policy, manifest, changed);

    changed = json_load_file(manifest, 0, NULL);
    assert(!json_object_set_new(changed, "version", json_string("1.1.0")));
    assert(!json_dump_file(changed, manifest, 0));
    json_decref(changed);
    assert(registry_load(&active, argv[1], policy, error, sizeof(error)));
    assert(!strcmp(registry_version(active, "lesson"), "1.1.0"));
    assert(registry_run(active, &call, "lesson.preview", input, &output, &cost) == AGENT_OK);
    assert(json_equal(input, output));
    json_decref(output);
    json_decref(input);
    registry_free(active);
    json_decref(policy);
    puts("registry: empty, native, workflow, permissions, deadline, cancellation, reload and rollback ok");
    return 0;
}
