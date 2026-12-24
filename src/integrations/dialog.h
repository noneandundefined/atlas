#pragma once

#include "storage/db.h"

#include <signal.h>

bool dialog_should_generate(const struct atlas_job* job);
bool dialog_generate(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                     const volatile sig_atomic_t* stopping);
