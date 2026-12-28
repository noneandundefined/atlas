#pragma once

#include <jansson.h>
#include <stdbool.h>

// Called before persisting a text update. context describes the current owner/topic.
bool setup_filter_input(json_t* event, const json_t* context);
// True for personal Telegram and for explicitly isolated assistant tests.
bool setup_assistant_enabled(void);
bool setup_needs_model(const char* action);
// The worker borrows the active profile (or NULL) for this call. No key is passed.
// The returned receipt is owned by the caller. Release with json_decref.
json_t* setup_tooken_receipt(const char* state, bool deleted, const json_t* profile);
json_t* setup_reply(json_t* event, const char* action, json_t* selection, json_t* profile);
json_t* setup_saved(json_t* saved, const char* action, json_t* selection, json_t* event);
