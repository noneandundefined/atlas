#pragma once

#include "storage/db.h"

#include <signal.h>

typedef json_t* (*office_renderer)(PGconn*, const struct atlas_config*, const struct atlas_job*,
                                   const volatile sig_atomic_t*, json_t*);

bool office_plan_request(const struct atlas_job* job);

// Called synchronously by the normal worker. Inputs are borrowed. Caller
// releases the result with json_decref, NULL indicates a storage failure.
json_t* office_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                     const volatile sig_atomic_t* stopping, office_renderer renderer);
