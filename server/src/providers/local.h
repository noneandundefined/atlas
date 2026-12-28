#pragma once

#include "integrations/http.h"

const char* provider_error(const char* code);
const char* provider_recovery(const char* code);
json_t* local_catalog(void);
const char* json_text(const json_t* object, const char* field);
bool provider_address(const char* url);
// Synchronously rechecks the model-specific tool grant on a borrowed profile.
bool provider_tools_enabled(const json_t* profile);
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
    const json_t* steps;
    // Optional borrowed array of metadata-free JPEGs, base64 without a data URL prefix.
    json_t* vision;
    json_int_t spent_microusd;
    json_int_t spent_tokens;
    // Receive one complete response for structured decisions, never a partial stream.
    bool buffered;
    // Ask compatible providers for one JSON object. The caller still validates the result.
    bool json_output;
    json_t* call;
    json_int_t input_tokens;
    json_int_t output_tokens;
    json_int_t cost_microusd;
    bool estimated;
};

const char* provider_probe_metered(json_t* profile, struct provider_turn* turn);
json_t* provider_usage(const struct provider_turn* turn);

// Synchronous on the worker. Reads wav_size bytes from a borrowed buffer.
// Caller releases *text with json_decref. It is NULL on failure.
const char* provider_transcribe(const json_t* profile, const void* wav, size_t wav_size,
                                const struct http_request* callbacks, json_t** text, struct provider_turn* usage);

// Synchronous on the worker. Source is optional base64 PNG. The caller owns
// the returned JSON string in *image and releases it with json_decref.
const char* provider_image(const json_t* profile, const char* prompt, const char* source,
                           const struct http_request* callbacks, json_t** image, struct provider_turn* usage);

// tools and system are optional and borrowed. Initialize outputs to zero.
// On return release call with json_decref, including if the caller cancelled.
const char* provider_turn(const json_t* profile, const char* text, const struct http_request* stream,
                          struct provider_turn* turn);
