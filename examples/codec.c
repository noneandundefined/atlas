#include <agent/provider.h>

#include <string.h>

// This gateway calls the request field "question". Replies already use the SDK
// format {"answer": ...} or {"delta": ...}. Keep JSON escaping intact.
static size_t convert(uint32_t operation, const char* input, size_t length, char* output, size_t capacity)
{
    if (operation != AGENT_PROVIDER_REQUEST)
    {
        if (length > capacity)
        {
            return 0;
        }

        memcpy(output, input, length);
        return length;
    }

    const char* field = strstr(input, "\"prompt\":");
    if (!field || length + 2 > capacity)
    {
        return 0;
    }

    size_t prefix = (size_t)(field - input);
    memcpy(output, input, prefix);
    memcpy(output + prefix, "\"question\":", 11);
    memcpy(output + prefix + 11, field + 9, length - prefix - 9);
    return length + 2;
}

const struct agent_provider_v1* agent_provider_get_v1(void)
{
    static const struct agent_provider_v1 adapter = {1, sizeof(adapter), "question", convert};
    return &adapter;
}
