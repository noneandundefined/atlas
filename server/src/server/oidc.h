#pragma once

#include "server/api.h"

// Synchronous on the current HTTP thread. The request is required and borrowed.
// Release the returned object with json_decref. NULL indicates failure.
json_t* oidc_challenge(struct api_request* r);

// Consume a valid challenge once and return the verified Telegram profile.
// The caller supplies 65 bytes for the NUL-terminated proof digest. It must
// still enforce OWNER_TELEGRAM_ID before issuing a non-Mini-App session.
json_t* oidc_user(struct api_request* r, char proof[65]);
