#pragma once

#include "integrations/walt/client.h"

// Executor thread only. Arguments are borrowed and required. A sealed login
// is caller-owned (json_decref), NULL means the grant cannot be persisted.
json_t* walt_seal_grant(struct walt_client* client, json_int_t space, json_int_t login);

// Restore only the client id and refresh token into a cleared client. The
// caller must still check the issuer, refresh the grant and verify read access.
bool walt_open_grant(struct walt_client* client, const json_t* record);
