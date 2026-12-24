#ifndef AGENT_PROVIDER_H
#define AGENT_PROVIDER_H

#include <stddef.h>
#include <stdint.h>

enum agent_provider_operation
{
    AGENT_PROVIDER_REQUEST = 1,
    AGENT_PROVIDER_RESPONSE = 2,
    AGENT_PROVIDER_EVENT = 3
};

// The host invokes transform synchronously on the worker thread. All arguments
// are non-NULL. Input and output belong to the host only for this invocation.
// Write a UTF-8 JSON object; return its byte length excluding NUL, or 0 on error.
// Neither party frees the other's memory. No credentials enter the codec.
struct agent_provider_v1
{
    uint32_t abi_version;
    uint32_t struct_size;
    const char* id;
    size_t (*transform)(uint32_t operation, const char* input, size_t length,
                        char* output, size_t capacity);
};

// Static library-owned descriptor, including its non-NULL, NUL-terminated id.
// Return NULL to decline loading. The host never frees this pointer.
const struct agent_provider_v1* agent_provider_get_v1(void);

#endif
