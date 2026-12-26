#pragma once

#include "storage/db.h"

#include <signal.h>

// Synchronous worker call. Borrow inputs. Caller decrefs the returned object
// and *usage on both success and failure. Errors are fixed, non-secret strings.
json_t* content_generate(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                         const volatile sig_atomic_t* stopping, const char* task, const char* instruction,
                         json_t* input, json_t** usage, const char** error);
