#include "providers/adapter.h"
#include "providers/local.h"

#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

// The file is selected exclusively by deployment. Never derive paths from chat.
json_t* adapter_convert(const json_t* profile, uint32_t operation, const json_t* input)
{
    const char* file = getenv("ATLAS_PROVIDER_ADAPTER");
    if (!file || *file != '/' || !json_is_object(input))
    {
        return NULL;
    }

    void* handle = dlopen(file, RTLD_LOCAL | RTLD_NOW);
    if (!handle)
    {
        return NULL;
    }

    const struct agent_provider_v1* (*entry)(void) = NULL;
    void* symbol = dlsym(handle, "agent_provider_get_v1");
    _Static_assert(sizeof(entry) == sizeof(symbol), "POSIX function pointer size");
    memcpy(&entry, &symbol, sizeof(entry));
    const struct agent_provider_v1* api = entry ? entry() : NULL;
    json_t* result = NULL;

    if (api && api->abi_version == 1 && api->struct_size >= sizeof(*api) && api->id &&
        !strcmp(api->id, json_text(profile, "adapter")) && api->transform)
    {
        const size_t capacity = 256 * 1024;
        char* output = malloc(capacity);
        char* bytes = json_dumps(input, JSON_COMPACT);

        if (output && bytes)
        {
            size_t length = api->transform(operation, bytes, strlen(bytes), output, capacity);
            if (length && length <= capacity)
            {
                result = json_loadb(output, length, JSON_REJECT_DUPLICATES, NULL);
            }
        }

        free(bytes);
        free(output);
    }

    dlclose(handle);
    if (!json_is_object(result))
    {
        json_decref(result);
        return NULL;
    }

    return result;
}
