#pragma once

#include <jansson.h>
#include <stdbool.h>

// Worker thread. Values and progress context are borrowed until return.
// Returns an owned response set (json_decref), or NULL on transport failure.
// Public quotes only. The destination is fixed by the selected transport.
// frame selects a deterministic fixture event. Zero is the static fixture.
json_t* spot_read(bool demo, const char* symbol, const char* interval, json_int_t frame, bool history,
                  bool (*running)(void*), void* context);
