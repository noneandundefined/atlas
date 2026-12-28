#pragma once

#include "integrations/http.h"

bool bot_api_remote(void);
bool bot_api_ready(void);
bool bot_api_publishing(void);

// For the first private delivery attempt only. All arguments are borrowed
// until return. No I/O. Ambiguous failures and HTTP responses return false.
bool bot_api_unsent(const struct http_response* response);

// Synchronous in the calling worker. Borrow request and method (or file path)
// until return. Release response.body and response.download as for http_post.
struct http_response bot_api_call(const char* method, const struct http_request* request);

enum bot_api_edit
{
    BOT_API_EDIT_REQUESTED,
    BOT_API_EDIT_UNCHANGED,
    BOT_API_EDIT_FALLBACK
};

// Same ownership as bot_api_call. request is the complete sendMessage fallback.
// allow_send must be false after an ambiguous edit. mode is required and
// reports which operation produced the returned response.
struct http_response bot_api_edit_text(const struct http_request* request, json_int_t message_id,
                                       bool allow_send, enum bot_api_edit* mode);
