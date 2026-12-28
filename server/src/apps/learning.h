#pragma once

#include "storage/db.h"

#include <signal.h>

// Synchronous worker helpers. Inputs are borrowed until return. The worker
// owns the response, if any, and calls json_decref after committing it.
bool learning_handles(const struct atlas_job* job);
json_t* learning_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                       const volatile sig_atomic_t* stopping);
