#pragma once

#include <jansson.h>
#include <stdbool.h>
#include <stdint.h>

// Synchronous worker call. The symbol and progress context are borrowed.
// The required symbol is BASEUSDT and now_ms is UTC Unix time in milliseconds.
// Progress is required. A false result cancels the read and returns NULL.
// On success the caller owns the summary and releases it with json_decref.
// Unavailable or stale data is represented by status/reason and Russian text.
json_t* market_brief_read(const char* symbol, int64_t now_ms, bool (*progress)(void*), void* context);

// Pure synchronous calculation. The required snapshot is borrowed and comes
// from market_normalize. The caller owns the summary and releases it with
// json_decref. NULL indicates invalid input or allocation failure.
json_t* market_brief_snapshot(const json_t* snapshot);
