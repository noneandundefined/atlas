#pragma once

#include "integrations/http.h"

json_t* local_catalog(void);
const char* json_text(const json_t* object, const char* field);
bool provider_address(const char* url);
json_t* provider_keys(const json_t* profile);
json_t* provider_models(const json_t* profile);
// On success the candidate receives capabilities for this exact model.
const char* provider_probe(json_t* profile);
const char* provider_generate(const json_t* profile, const char* text, const struct http_request* stream);

struct provider_turn
{
    const char* system;
    const json_t* tools;
    const json_t* memory;
    json_t* call;
    json_int_t input_tokens;
    json_int_t output_tokens;
    json_int_t cost_microusd;
    bool estimated;
};

const char* provider_probe_metered(json_t* profile, struct provider_turn* turn);
json_t* provider_usage(const struct provider_turn* turn);

// tools and system are optional and borrowed. Initialize outputs to zero.
// On return release call with json_decref, including if the caller cancelled.
const char* provider_turn(const json_t* profile, const char* text, const struct http_request* stream,
                          struct provider_turn* turn);
