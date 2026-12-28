#pragma once

#include <stdbool.h>
#include <stdint.h>

struct atlas_config
{
    const char* bind_address;
    uint16_t port;
    int64_t owner_id;
    int64_t bot_id;
    const char* webhook_secret;
    const char* disabled_reason;
    const char* lease_seconds;
    const char* max_attempts;
    const char* button_ttl;
    const char* queue_limit;
    bool private_assistant;
};

bool atlas_positive_id(const char* text, int64_t* value);
bool atlas_config_load(struct atlas_config* config);
