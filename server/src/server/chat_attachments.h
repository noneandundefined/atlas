#pragma once

#include "server/api.h"

// API thread. Borrows the request and returns an owned response as in api_query.
json_t* chat_enqueue(struct api_request* r);

// Worker only. Claims and removes the current job's private bytes. All inputs
// are borrowed and required. Returns an owned content array (json_decref) or
// NULL with a static public error code. No attachment is copied into history.
json_t* chat_attachment_content(PGconn* db, const char* id, const char* prompt, const char** error);
