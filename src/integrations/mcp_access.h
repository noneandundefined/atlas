#pragma once

#include <jansson.h>
#include <libpq-fe.h>
#include <stdbool.h>

// All inputs are borrowed, non-NULL for the duration of a synchronous call.
// Only the gateway receives owner-verified private input. The worker releases
// a successfully unsealed header with access_release. NULL means denied.
bool mcp_address(const char* url);
bool mcp_receive_key(PGconn* db, const json_t* event, const json_t* context, const char* capacity);
char* mcp_unseal(const char* url, unsigned char* sealed, int size);
bool mcp_callback_enabled(void);
// The optional issuer is compared with discovery metadata if supplied.
bool mcp_capture_code(PGconn* db, const char* state, const char* code, const char* issuer);
// Worker only. Store a sealed access token for this one pending job.
bool mcp_stage_token(PGconn* db, const char* job_id, const char* url, const char* token);
