#pragma once

#include "integrations/http.h"

bool bot_api_remote(void);
bool bot_api_ready(void);
bool bot_api_publishing(void);

// Synchronous in the calling worker. Borrow request and method (or file path)
// until return. Release response.body and response.download as for http_post.
struct http_response bot_api_call(const char* method, const struct http_request* request);
