#pragma once

#include "storage/db.h"

#include <signal.h>

bool materials_handles(const struct atlas_job* job);
// Worker thread only. Arguments are borrowed. Release the reply with json_decref.
json_t* materials_reply(PGconn* db, const struct atlas_config* config,
                        const struct atlas_job* job, const volatile sig_atomic_t* stopping);
// Same lifetime as materials_reply. The internal rendering request is borrowed.
json_t* materials_render(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                         const volatile sig_atomic_t* stopping, json_t* request);
