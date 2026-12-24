#pragma once

#include <jansson.h>
#include <stdbool.h>

// Borrowed UTF-8 strings and objects for the duration of a worker invocation.
// The caller owns the returned reply. NULL indicates failure.
bool memory_handles(const char* action, const char* text);
json_t* memory_reply(const char* action, const char* text, json_t* selection, json_t* memory);
