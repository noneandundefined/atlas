#pragma once

#include <jansson.h>
#include <stdbool.h>

// Worker thread. Configuration, context and function arguments are borrowed
// for the call. All JSON results are owned by the caller, NULL on failure.
struct office_client
{
    json_t* settings;
    bool direct;
    bool writes;
    bool (*allowed)(void* context, const char* service, bool write);
    bool (*running)(void* context);
    void* context;
};

json_t* office_targets(struct office_client* client);
json_t* office_item(struct office_client* client, json_t* item, bool create, const char* move);
json_t* office_read(struct office_client* client, const char* service, const char* value);
