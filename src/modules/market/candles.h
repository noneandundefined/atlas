#pragma once

#include <jansson.h>
#include <stdbool.h>
#include <stdint.h>

// Borrowed, non-NULL input for a synchronous worker call. The result owns
// its normalized data. Release it with json_decref. NULL indicates bad input.
// now_ms is UTC Unix time in milliseconds, used only for the live clock check.
json_t* market_normalize(const json_t* raw, const char* symbol, const char* interval,
                         bool demo, int64_t now_ms, size_t warmup);
