#pragma once

#include "server/api.h"

bool login_code_enabled(void);

// Synchronous on the HTTP thread. The request and its DB connection are borrowed
// for this call. On success or an API error, release the result with json_decref.
// NULL indicates an internal failure.
json_t* login_code_handle(struct api_request* r);
