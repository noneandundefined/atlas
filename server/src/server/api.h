#pragma once

#include <jansson.h>
#include <libchttpx.h>
#include <libpq-fe.h>
#include <stdbool.h>

// All members are borrowed by the synchronous handler on this thread only.
// No callback may retain request memory or the connection beyond its return.
struct api_request
{
    PGconn* db;
    json_t* body;
    bool mini;
    int status;
    const char* session;
    const char* path;
    chttpx_response_t* response;
    bool streaming;
};

struct api_route
{
    const char* method;
    const char* path;
    json_t* (*handle)(struct api_request*);
};

extern const struct api_route owner_routes[];
extern const struct api_route preferences_routes[];
extern const struct api_route ai_routes[];
extern const struct api_route market_routes[];
extern const struct api_route content_routes[];
extern const struct api_route media_routes[];
extern const struct api_route integration_routes[];

void market_tick(PGconn* db);
bool market_start(void);
void market_stop(void);
void content_tick(PGconn* db);
void media_tick(PGconn* db);
void owner_tick(PGconn* db);
void ai_tick(PGconn* db);
void integration_tick(PGconn* db);

// Handlers and query/cache reads return owned JSON (json_decref), NULL on failure.
// File paths and MIME strings are borrowed for the call. Only server-owned paths.
json_t* api_error(struct api_request* r, int status, const char* code);
json_t* api_file(struct api_request* r, const char* path, const char* mime);
json_t* api_query(PGconn* db, const char* sql, int n, const char* const* args);
bool api_exec(PGconn* db, const char* sql, int n, const char* const* args);
const char* api_string(json_t* object, const char* key);
bool api_demo(void);
bool preferences_init(PGconn* db);
bool preferences_publish(PGconn* db, bool automatic);
const char* api_bot_token(void);
bool api_notify(PGconn* db, const char* kind, const char* summary, const char* target);
json_t* api_cache_get(const char* key);
bool api_cache_set(const char* key, json_t* value, int ttl);
bool api_cache_lock(const char* key, int ttl);

// Callers own returned NUL-terminated strings. Cleanse secrets before free.
// Passing NULL as value revokes a secret. Other inputs borrowed and required.
char* api_secret(PGconn* db, const char* name);
// For access checks only, include a credential that failed the last probe.
char* api_probe_secret(PGconn* db, const char* name);
bool api_store_secret(PGconn* db, const char* name, const char* value);
char* api_generate(PGconn* db, const char* task, const char* prompt);
// Synchronous, borrowed callback and context. Return false to cancel. Free the result with free().
char* api_generate_monitored(PGconn* db, const char* task, const char* prompt, bool (*progress)(void*), void* context);
char* api_image(PGconn* db, const char* prompt);
json_t* api_login(struct api_request* r);
bool api_session(struct api_request* r, const char* authorization);
bool api_configure(bool need_bot);
PGconn* api_connect(void);
// Both buffers are required, caller-owned and used only during the call.
void api_hex32(const unsigned char bytes[32], char hex[65]);
bool api_random(char hex[65]);
bool api_digest(const char* value, char hex[65]);
bool api_valid_token(const char* secret);
