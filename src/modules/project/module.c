#include <agent/module.h>

#include <jansson.h>
#include <stdlib.h>
#include <string.h>

static const struct agent_sdk_v1* host;

static int32_t initialize(const struct agent_sdk_v1* sdk)
{
    if (!sdk || sdk->abi_version != AGENT_ABI_V1 || sdk->struct_size < sizeof(*sdk))
    {
        return AGENT_PROTOCOL;
    }

    host = sdk;
    return AGENT_OK;
}

static int32_t run(const struct agent_call_v1* call)
{
    if (!host || !call || call->struct_size < sizeof(*call) ||
        call->abi_version != AGENT_ABI_V1 || strcmp(call->tool, "project.summary"))
    {
        return AGENT_INVALID;
    }
    if (!call->snapshot_json || !call->snapshot_size)
    {
        return AGENT_DENIED;
    }
    if (host->cancelled(call->context))
    {
        return AGENT_CANCELLED;
    }

    json_t* counts = json_loadb(call->snapshot_json, call->snapshot_size, JSON_REJECT_DUPLICATES, NULL);
    json_t* lines = json_string("Текущий проект");
    const char* label;
    json_t* number;
    json_object_foreach(counts, label, number)
    {
        json_t* next = lines && json_is_integer(number) && json_integer_value(number) >= 0
                           ? json_sprintf("%s · %s — %" JSON_INTEGER_FORMAT, json_string_value(lines), label, json_integer_value(number))
                           : NULL;
        json_decref(lines);
        lines = next;
    }

    json_t* result = lines && json_object_size(counts) ? json_pack("{s:O}", "text", lines) : NULL;
    char* encoded = result ? json_dumps(result, JSON_COMPACT) : NULL;
    int32_t status = encoded ? host->result(call->context, encoded, strlen(encoded), 0) : AGENT_PROTOCOL;

    free(encoded);
    json_decref(result);
    json_decref(lines);
    json_decref(counts);
    return status;
}

static void cancel(uint64_t job_id)
{
    (void)job_id;
}

static void shutdown_module(void)
{
    host = NULL;
}

const struct agent_module_v1* agent_module_get_v1(void)
{
    static const struct agent_module_v1 module = {
        .abi_version = AGENT_ABI_V1,
        .struct_size = sizeof(module),
        .id = "project",
        .init = initialize,
        .run = run,
        .cancel = cancel,
        .shutdown = shutdown_module,
    };
    return &module;
}
