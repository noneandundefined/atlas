#pragma once

#include <jansson.h>
#include <stdbool.h>

// Called before persisting a text update. context describes the current owner/topic.
bool setup_filter_input(json_t* event, const json_t* context);
bool setup_needs_model(const char* action);
const char* setup_error(const char* code);
json_t* setup_reply(json_t* event, const char* action, json_t* selection, json_t* profile);
json_t* setup_saved(json_t* saved, const char* action, json_t* selection, json_t* event);
