#pragma once

#include <jansson.h>
#include <stdbool.h>

// URLs and bodies are newly owned, release with json_decref. Decoded strings
// are borrowed from the supplied model response until the caller releases it.
json_t* protocol_url(const json_t* profile, bool stream);
json_t* protocol_body(const json_t* profile, const char* text, bool stream);
const char* protocol_text(const json_t* profile, json_t* response);
const char* protocol_delta(const json_t* profile, json_t* event, bool* done);
json_t* protocol_request(const json_t* profile, const char* text, bool stream,
                         const char* system, const json_t* tools);
// Synchronously modifies the borrowed request. Zero leaves the provider default intact.
bool protocol_limit_output(const json_t* profile, json_t* request, json_int_t limit);
// Modifies the borrowed request in place only for known JSON mode endpoints.
bool protocol_json_output(const json_t* profile, json_t* body);
json_t* protocol_tool(const json_t* profile, json_t* response);
bool protocol_history(const json_t* profile, json_t* body, const json_t* memory);
bool protocol_steps(const json_t* profile, json_t* body, const json_t* steps);
void protocol_usage(const json_t* profile, json_t* body, json_int_t* input, json_int_t* output);
