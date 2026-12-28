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

// Only the arithmetic preview is available to the SDK. No message can start
// a render or approve a destination through a model's tool invocation.
static int32_t run(const struct agent_call_v1* call)
{
    if (!host || !call || call->struct_size < sizeof(*call) ||
        call->abi_version != AGENT_ABI_V1 || strcmp(call->tool, "studio.balance"))
    {
        return AGENT_INVALID;
    }

    if (host->cancelled(call->context))
    {
        return AGENT_CANCELLED;
    }

    json_t* input = json_loadb(call->input_json, call->input_size, JSON_REJECT_DUPLICATES, NULL);
    const char* text = json_string_value(json_object_get(input, "text"));
    long terms[4] = {0};

    for (size_t i = 0; i < 4; i++)
    {
        if (!text || *text < '1' || *text > '9' || strspn(text, "0123456789") > 6)
        {
            json_decref(input);
            return AGENT_INVALID;
        }

        char* end;
        terms[i] = strtol(text, &end, 10);
        if (*end != (i < 3 ? ' ' : '\0'))
        {
            json_decref(input);
            return AGENT_INVALID;
        }
        text = end + 1;
    }

    json_decref(input);
    if (terms[0] + terms[2] > 16)
    {
        return AGENT_LIMIT;
    }

    long gain = terms[0] * terms[1];
    long loss = terms[2] * terms[3];
    json_t* result = json_pack("{s:o}", "text",
                               json_sprintf("Учебный пример без комиссий · %ld − %ld = %ld коп.", gain, loss, gain - loss));
    char* encoded = result ? json_dumps(result, JSON_COMPACT) : NULL;
    int32_t status = encoded ? host->result(call->context, encoded, strlen(encoded), 0) : AGENT_PROTOCOL;

    free(encoded);
    json_decref(result);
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
        .id = "studio",
        .init = initialize,
        .run = run,
        .cancel = cancel,
        .shutdown = shutdown_module,
    };
    return &module;
}
