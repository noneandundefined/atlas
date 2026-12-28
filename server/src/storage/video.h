#pragma once

#include "integrations/http.h"

#include <libpq-fe.h>

// Synchronous on the worker connection. All inputs are borrowed. For a private
// delivery job_id is a required NUL-terminated decimal ID. For an approved
// channel delivery job_id is NULL and request->progress must recheck the job.
// The caller releases response.body with json_decref. No download is returned.
struct http_response db_video_send(PGconn* db, json_int_t bot_id, const char* job_id,
                                   json_t* studio, const struct http_request* request, bool document);
