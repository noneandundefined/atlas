#pragma once

#include "storage/db.h"

#include <signal.h>

typedef json_t* (*editorial_renderer)(PGconn*, const struct atlas_config*, const struct atlas_job*,
                                      const volatile sig_atomic_t*, json_t*);

// Normal worker only. Inputs are borrowed. Caller releases the owned response
// with json_decref. NULL indicates failure to finish the operation.
json_t* editorial_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                        const volatile sig_atomic_t* stopping, editorial_renderer render);
