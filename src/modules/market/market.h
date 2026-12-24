#pragma once

#include "storage/db.h"

#include <signal.h>

// Invoked synchronously. The renderer borrows the request until return and
// transfers ownership of its reply to market_reply, or returns NULL on error.
typedef json_t* (*market_renderer)(PGconn*, const struct atlas_config*, const struct atlas_job*,
                                   const volatile sig_atomic_t*, json_t*);

// Synchronous worker call. All pointers borrowed and non-NULL. The worker
// releases the result with json_decref. NULL indicates a lost lease or error.
json_t* market_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                     const volatile sig_atomic_t* stopping, market_renderer render);
