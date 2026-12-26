#pragma once

#include <jansson.h>
#include <stdbool.h>
#include <stdint.h>

// Exact decimal string to nonnegative units of 10^-8. Borrowed inputs;
// value is written only on success. No allocation or shared state.
bool market_units(const json_t* field, int64_t* value);

// Each borrowed row has UTC start in ms, four decimal OHLC strings,
// nullable volume and inclusive UTC end in ms. The caller owns the returned
// series (json_decref). Only closed candles are eligible for a decision.
json_t* market_mark_series(json_t* rows, const char* interval, int64_t now_ms, int64_t step);

// Borrowed, non-NULL input for a synchronous worker call. The result owns
// its normalized data. Release it with json_decref. NULL indicates bad input.
// now_ms is UTC Unix time in milliseconds, used only for the live clock check.
json_t* market_normalize(const json_t* raw, const char* symbol, const char* interval,
                         bool demo, int64_t now_ms, size_t warmup);
