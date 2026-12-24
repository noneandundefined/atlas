#pragma once

#include "storage/db.h"

bool tools_handles(const struct atlas_job* job);
json_t* tools_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
void tools_shutdown(void);

// Internal trusted command. Arguments borrowed for this call. The caller
// releases both the reply and the optional structured result with json_decref.
json_t* tools_command(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                      const char* module, const char* command, json_t** output);
