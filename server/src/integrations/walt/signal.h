#pragma once

#include "integrations/walt/client.h"

// Synchronous executor-only helpers. Inputs are borrowed for the call;
// release returned JSON with json_decref. NULL indicates failure.
json_t* walt_candles(struct walt_client* client, json_t* arguments);
json_t* walt_market_quotes(json_t* contracts, json_t* overview, const char** error);
json_t* walt_select_signal(struct walt_client* client, const json_t* plan, json_t* contracts, json_t* overview);
