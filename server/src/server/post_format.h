#pragma once

#include <jansson.h>
#include <stdbool.h>
#include <stddef.h>

// Synchronous, thread-local operations. All inputs are required and borrowed
// until return. Text arguments are NUL-terminated UTF-8.
// Only model output uses the tag parser. On success the caller owns the
// {text, entities} result and releases it with json_decref. NULL on failure.
json_t* post_format(const char* raw);

// Manual text stays literal. Entity offsets and lengths are UTF-16 code units.
bool post_entities_valid(const char* text, const json_t* entities);

// Delivery thread only. Append text_link spans for the approved source URLs,
// after body_bytes bytes of UTF-8. Discard the mutable array on failure.
bool post_append_links(const char* text, json_t* entities, size_t body_bytes, const json_t* urls);
