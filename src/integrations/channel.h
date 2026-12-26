#pragma once

#include "storage/db.h"

#include <jansson.h>
#include <stdbool.h>

// Worker only. Arguments are borrowed for one synchronous request. Feed text
// is owned by the caller (json_decref), NULL on failure. Zero means no receipt.
struct channel_client
{
    json_int_t id;
    json_int_t bot;
    char number[32];
    json_int_t binding;
    bool (*running)(void*);
    void* context;
};

bool channel_managed(void);
// Worker thread. Borrows all inputs. Fills the destination only for a valid
// active binding. Returns an owned result or diagnostic (json_decref), NULL
// on database or allocation failure.
json_t* channel_target(struct channel_client* client, PGconn* db, const struct atlas_config* config,
                       const struct atlas_job* job);
json_t* channel_feed(const struct channel_client* client, json_t* feed, const char* day);
bool channel_admin(const struct channel_client* client);
// Synchronous, borrowed client. Returns -1 if the member count is unavailable.
json_int_t channel_members(const struct channel_client* client);
json_int_t channel_delivery(const struct channel_client* client, json_t* post, bool verify);
