#pragma once

#include <jansson.h>
#include <libpq-fe.h>
#include <stdbool.h>

// All inputs are borrowed for a synchronous call. The gateway passes only
// owner-verified private text. The database receives a receipt and sealed bytes.
bool tooken_enabled(void);
bool tooken_chat_profile(const json_t* profile);
bool tooken_profile(const json_t* profile);
// Borrow a verified analytics profile. The returned, one-request Responses
// profile uses the same origin and secret reference. Release with json_decref.
json_t* tooken_vision_profile(const json_t* analytics);
bool tooken_vision_permitted(const json_t* profile);
// Local model IDs for this origin. Release the array with json_decref.
json_t* tooken_models(void);
bool tooken_receive(PGconn* db, const json_t* event, const json_t* context, const char* queue_limit);

// With secret == NULL, append public metadata to the caller's array. Otherwise
// resolve only the requested reference. The adapter wipes its 1026-byte buffer.
bool tooken_credentials(const json_t* profile, json_t* items, char* secret);
