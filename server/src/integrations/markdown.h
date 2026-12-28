#pragma once

#include <jansson.h>
#include <stdbool.h>

// Synchronously format text or caption on the worker's private JSON copy.
// The caller owns body (non-NULL) and discards it on failure.
bool telegram_markdown(json_t* body, bool caption);

// Synchronously prepare one private text send on the caller's JSON copy.
// The caller discards the copy on failure. All pointers are required.
// Offsets are UTF-16 units in the rendered answer. On success ranges is
// an owned JSON array of visible source byte intervals, release with json_decref.
bool telegram_message_part(json_t* body, int start, int* end, bool* last, json_t** ranges);
