#pragma once

#include "storage/db.h"

#include <signal.h>

// Worker thread. All arguments are required and borrowed for the synchronous
// call. Only the dispatcher owns and waits for render process groups.
bool studio_command(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, bool fast);
int studio_dispatch(const struct atlas_config* config, const volatile sig_atomic_t* stopping);
