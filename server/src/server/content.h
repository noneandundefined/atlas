#pragma once

#include "server/api.h"

// Synchronous on the request or scheduler thread. Input strings are required
// and borrowed. If note is supplied, free(*note) even on a failed draft.
// error optionally receives a static validation code. Free a successful draft with json_decref.
json_t* content_write_post(PGconn* db, const char* task, const char* mode, const char* article,
                           const char* instruction, char** note, const char** error);

// All pointers are borrowed for a single call. No database or request data
// outlives the caller's thread. Helpers return new JSON references or NULL.
json_t* content_helper(const char* script, json_t* input);
json_t* content_news(struct api_request* r);
json_t* content_refresh(struct api_request* r);
json_t* content_automations(struct api_request* r);
json_t* content_result(struct api_request* r, json_t* result);
bool content_key(json_t* data);
bool content_positive(json_t* data, const char* field);
void content_deliver(PGconn* db);
