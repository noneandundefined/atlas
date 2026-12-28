#pragma once

#include "integrations/http.h"
#include "server/api.h"

// Synchronous worker call. All arguments are borrowed. Same response ownership as http_post.
struct http_response chat_stream_post(PGconn* db, const char* id, const struct http_request* request);
json_t* chat_stream_read(struct api_request* r);
