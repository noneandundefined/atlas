#pragma once

#include <jansson.h>
#include <stdbool.h>

// Synchronously format text or caption on the worker's private JSON copy.
// The caller owns body (non-NULL) and discards it on failure.
bool telegram_markdown(json_t* body, bool caption);
