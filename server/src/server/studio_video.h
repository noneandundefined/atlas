#pragma once

#include "server/api.h"

// Returns the native shot length, or zero for unsupported models or runtimes.
int studio_shot_seconds(const char* model, json_int_t seconds);

// Called on the media worker. db and task are borrowed. Adds the validated
// plan to task and stores the clips in its artifact directory. Returns a
// static issue code on failure or NULL when the clips are ready to edit.
const char* studio_video_render(PGconn* db, json_t* task);
