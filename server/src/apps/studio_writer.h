#pragma once

#include "storage/db.h"

// Synchronous worker call. All three inputs are borrowed and required.
// Release the script with json_decref. NULL means no request or no usable result.
json_t* studio_write_script(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
