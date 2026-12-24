#include <agent/module.h>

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
        call->abi_version != AGENT_ABI_V1 || strcmp(call->tool, "echo.repeat"))
    {
        return AGENT_INVALID;
    }

    if (host->cancelled(call->context))
    {
        return AGENT_CANCELLED;
    }

    const char* stage = "Проверяю текст";
    int32_t status = host->progress(call->context, stage, strlen(stage));

    if (status != AGENT_OK)
    {
        return status;
    }

    return host->result(call->context, call->input_json, call->input_size, 0);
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
#ifdef TEST_BAD_ABI
        .abi_version = 999,
#else
        .abi_version = AGENT_ABI_V1,
#endif
        .struct_size = sizeof(module),
        .id = "echo",
        .init = initialize,
        .run = run,
        .cancel = cancel,
        .shutdown = shutdown_module,
    };

    return &module;
}
