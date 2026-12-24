#pragma once

#include "storage/db.h"

#include <signal.h>

// Runs on the worker thread and commits the validated result. All arguments
// are required and borrowed until return. No model text is streamed to chat.
bool initiative_review(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                       const volatile sig_atomic_t* stopping);
