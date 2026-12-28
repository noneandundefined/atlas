#pragma once

#include "storage/db.h"

#include <signal.h>

bool tools_handles(const struct atlas_job* job);
json_t* tools_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                    const volatile sig_atomic_t* stopping);
void tools_shutdown(void);

// Only server-approved local previews. Caller releases definitions and results.
json_t* tools_for_dialog(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                         json_t* definitions, json_t* request);

// Internal trusted command. Arguments borrowed for this call. The caller
// releases both the reply and the optional structured result with json_decref.
json_t* tools_command(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                      const char* module, const char* command, json_t** output);
