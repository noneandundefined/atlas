#pragma once

#include "storage/db.h"

// Synchronous worker calls. Borrowed arguments, optional legacy summary.
// The caller releases returned replies with json_decref. NULL on failure.
json_t* mcp_setup_menu(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, const char* legacy);
json_t* mcp_walt_menu(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
json_t* mcp_setup_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, bool deleted);
