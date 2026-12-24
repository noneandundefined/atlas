#pragma once

#include "integrations/http.h"

#include <libchttpx.h>
#include <time.h>

#define WALT_READ "perps.readonly"
#define WALT_TRADE "perps.trade"

// One account per executor. Only the executor loop touches this state.
// Grants never cross the process boundary into the job queue or responses.
struct walt_client
{
    bool fixture;
    bool trading;
    bool authorized;
    bool revoked;
    bool restricted;
    bool incompatible;
    bool lost_session;
    bool (*alive)(void*);
    void* context;
    const char* endpoint;
    const char* issuer;
    json_t* discovery;
    json_t* client_id;
    json_t* tokens;
    json_t* catalog;
    json_t* prepared;
    json_int_t preview_job;
    time_t expiry;
    char session[257];
    int request_id;
};

// Synchronous executor calls. All pointers borrowed, non-NULL except optional
// read arguments. Return values are owned (json_decref), NULL means failure
// except walt_connect where NULL means the grant is ready for verification.
bool walt_listen(chttpx_app_t* app);
json_t* walt_connect(struct walt_client* client, bool trading);
bool walt_authorize(struct walt_client* client);
void walt_clear(struct walt_client* client, bool revoke);
json_t* walt_request(struct walt_client* client, struct http_request* request);
json_t* walt_read(struct walt_client* client, const char* symbol);
json_t* walt_prepare(struct walt_client* client, json_t* arguments);
// Only on the fixture transport with an active trade grant. The caller
// must commit the reservation for preview_job before consuming it.
json_t* walt_inspect(struct walt_client* client);
bool walt_executable(struct walt_client* client);
void walt_execute(struct walt_client* client);
