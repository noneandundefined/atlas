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
    bool interactive;
    bool allow_trading;
    bool allow_auto;
    bool trading;
    bool ready_to_trade;
    bool autonomous;
    bool prepared_auto;
    bool authorized;
    bool revoked;
    bool restricted;
    bool incompatible;
    bool lost_session;
    bool (*alive)(void*);
    // Optional executor callback. False before fetching candles, true before analysis.
    void (*signal_stage)(void* context, bool checking);
    void* context;
    const char* endpoint;
    const char* issuer;
    const char* login_stage;
    const char* protocol_version;
    json_t* discovery;
    json_t* client_id;
    json_t* tokens;
    json_t* catalog;
    // Executor-owned pair of the exact reviewed arguments and Walt's
    // original reply. Discard both on expiry, consumption or disconnect.
    json_t* prepared;
    json_int_t login_job;
    json_int_t preview_job;
    json_int_t preview_until;
    time_t expiry;
    char session[257];
    int request_id;
};

// Synchronous executor calls. All pointers borrowed, non-NULL except optional
// read arguments. Return values are owned (json_decref), NULL means failure
// except walt_connect where NULL means the grant is ready for verification.
bool walt_listen(chttpx_app_t* app);
bool walt_login_ready(void);
// Executor thread only. Copies a local, non-sensitive status for the browser.
// NULL means the login was superseded or the commit was not confirmed.
void walt_login_finish(const char* message);
json_t* walt_connect(struct walt_client* client, bool trading);
bool walt_authorize(struct walt_client* client);
bool walt_verify_access(struct walt_client* client);
// Executor thread. Read a borrowed Unix seconds/milliseconds integer or
// ISO-8601 UTC string. NULL and invalid times return 0. No owned storage.
json_int_t walt_time_ms(json_t* value);
void walt_clear(struct walt_client* client, bool revoke);
json_t* walt_request(struct walt_client* client, struct http_request* request);
json_t* walt_read(struct walt_client* client, const char* symbol);
// Empty symbol requests every contract. Never return a partial set as complete.
json_t* walt_orders(struct walt_client* client, const char* symbol);
json_t* walt_signal(struct walt_client* client, const json_t* plan);
json_t* walt_prepare(struct walt_client* client, json_t* arguments, bool wallet_amount);
// Both trade scopes and local limits must permit execution. The caller
// commits the reservation for preview_job before consuming it. Execution
// returns an owned order identifier, or NULL for an unknown result.
json_t* walt_inspect(struct walt_client* client, json_t* arguments, bool wallet_amount);
bool walt_executable(struct walt_client* client, bool automatic);
json_t* walt_execute(struct walt_client* client, bool automatic);
