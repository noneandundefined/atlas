#include <agent/module.h>

#include "lesson.h"

#include <stdlib.h>
#include <string.h>

static const struct agent_sdk_v1* host;

static int32_t initialize(const struct agent_sdk_v1* sdk)
{
    if (!sdk || sdk->abi_version != AGENT_ABI_V1 || sdk->struct_size < sizeof(*sdk) ||
        !sdk->result || !sdk->cancelled)
    {
        return AGENT_PROTOCOL;
    }
    host = sdk;
    return AGENT_OK;
}

static int32_t generate(const struct agent_call_v1* call)
{
    if (!host || !call || call->abi_version != AGENT_ABI_V1 || call->struct_size < sizeof(*call) ||
        !call->tool || !call->input_json)
    {
        return AGENT_INVALID;
    }

    int32_t status = host->cancelled(call->context);
    if (status != AGENT_OK)
    {
        return status;
    }
    json_t* input = json_loadb(call->input_json, call->input_size, JSON_REJECT_DUPLICATES, NULL);
    const char* text = json_string_value(json_object_get(input, "text"));
    if (!text)
    {
        json_decref(input);
        return AGENT_INVALID;
    }

    const char prefix[] = "кратко ";
    bool compact = !strncmp(text, prefix, sizeof(prefix) - 1);
    json_t* sections = lesson_sections(call->tool, compact ? text + sizeof(prefix) - 1 : text);
    json_decref(input);
    if (!sections)
    {
        return AGENT_UNAVAILABLE;
    }

    if (call->initiator && !strcmp(call->initiator, "personal") && json_array_size(sections) == 1)
    {
        json_decref(sections);
        return AGENT_INVALID;
    }

    json_t* rendered = lesson_export(sections, compact);
    const char* source = !strcmp(call->tool, "education.validate_lesson") ? "Черновик модели. Сверены структура и ответы."
                                                                          : "Учебный пример. Арифметика по условиям задачи.";
    json_t* reply = json_pack("{s:o,s:o,s:s}", "text", rendered, "sections", sections, "source", source);
    char* encoded = reply ? json_dumps(reply, JSON_COMPACT) : NULL;
    json_decref(reply);
    if (!encoded)
    {
        return AGENT_UNAVAILABLE;
    }
    status = host->cancelled(call->context);
    if (status == AGENT_OK)
    {
        status = host->result(call->context, encoded, strlen(encoded), 0);
    }
    free(encoded);
    return status;
}

static void cancel(uint64_t job_id)
{
    // All state is local to the synchronous call.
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
        .id = "education",
        .init = initialize,
        .run = generate,
        .cancel = cancel,
        .shutdown = shutdown_module,
    };
    return &module;
}
