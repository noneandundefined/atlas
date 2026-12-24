#pragma once

#include <jansson.h>
#include <stdbool.h>

// Worker only. Arguments are borrowed for one synchronous request. Feed text
// is owned by the caller (json_decref), NULL on failure. Zero means no receipt.
struct channel_client
{
    json_int_t id;
    json_int_t bot;
    const char* number;
    bool (*running)(void*);
    void* context;
};

json_t* channel_feed(const struct channel_client* client, json_t* feed, const char* day);
bool channel_admin(const struct channel_client* client);
json_int_t channel_delivery(const struct channel_client* client, json_t* post, bool verify);
