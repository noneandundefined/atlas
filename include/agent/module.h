#ifndef AGENT_MODULE_H
#define AGENT_MODULE_H

#include <stddef.h>
#include <stdint.h>

#define AGENT_ABI_V1 1u

enum agent_status
{
    AGENT_OK = 0,
    AGENT_INVALID = 1,
    AGENT_DENIED = 2,
    AGENT_CANCELLED = 3,
    AGENT_DEADLINE = 4,
    AGENT_UNAVAILABLE = 5,
    AGENT_LIMIT = 6,
    AGENT_PROTOCOL = 7
};

// Host callbacks run synchronously on the executor thread. All arguments are
// required and borrowed only for the current call. Byte lengths exclude NUL.
// The host copies emitted UTF-8 before return. No allocator crosses the ABI.
struct agent_sdk_v1
{
    uint32_t abi_version;
    uint32_t struct_size;
    int32_t (*cancelled)(void* context);
    int32_t (*progress)(void* context, const char* text, size_t length);
    int32_t (*result)(void* context, const char* json, size_t length, uint64_t cost_microusd);
};

// All strings are non-NULL and NUL-terminated. input_json and context are
// borrowed until run returns. deadline_ms is CLOCK_MONOTONIC in milliseconds.
struct agent_call_v1
{
    uint32_t abi_version;
    uint32_t struct_size;
    uint64_t job_id;
    uint64_t deadline_ms;
    const char* tool;
    const char* input_json;
    size_t input_size;
    void* context;
    const char* trace_id;
    const char* initiator;
    const char* scope;
    uint32_t dry_run;
    // Optional host projection for this tool. Borrowed UTF-8 on the same thread
    // until run returns. NULL with size zero if absent. Never free it.
    // Check struct_size before accessing this extension to v1.
    const char* snapshot_json;
    size_t snapshot_size;
};

// The static descriptor and SDK remain valid from init to shutdown. Lifecycle
// calls are serialized on one executor thread. run must poll cancelled during
// long operations. cancel receives the job ID for cleanup after interruption.
// shutdown joins every module thread before returning. No callback may escape run.
struct agent_module_v1
{
    uint32_t abi_version;
    uint32_t struct_size;
    const char* id;
    int32_t (*init)(const struct agent_sdk_v1* sdk);
    int32_t (*run)(const struct agent_call_v1* call);
    void (*cancel)(uint64_t job_id);
    void (*shutdown)(void);
};

// Library-owned static descriptor. NULL refuses activation. Never free it.
const struct agent_module_v1* agent_module_get_v1(void);

#endif
