#pragma once

#include <jansson.h>
#include <stdbool.h>
#include <stddef.h>

enum
{
    HTTP_RESPONSE_BYTES = 256 * 1024
};

struct http_request
{
    const char* url;
    const char* authorization;
    const char* extra_header;
    json_t* headers;
    const char* ca_file;
    bool public_https;
    bool get;
    const char* method;
    bool mcp;
    const char* mcp_version;
    // Optional borrowed, already percent-encoded form. Never a URL.
    const char* form;
    // Optional caller-owned 257-byte buffer for the MCP initialization response.
    char* session_id;
    json_t* body;
    const void* file;
    size_t file_size;
    const char* file_name;
    const char* file_field;
    // Alternative to file. Borrowed synchronous reader, exactly file_size
    // bytes in total. Return SIZE_MAX on error, 0 at EOF. No redirects.
    size_t (*file_read)(void* source, char* buffer, size_t capacity);
    void* file_source;
    const char* file_type;
    bool telegram_form;
    // Signed-off public text and the matching owner preview must stay identical.
    bool literal_caption;
    bool transcription_form;
    bool image_request;
    bool public_page;
    // Only metered generation. API probes and ordinary HTTP keep their shorter deadline.
    bool model_request;
    bool video_download;
    size_t download_limit;
    size_t json_limit;
    bool (*progress)(void* context);
    bool (*chunk)(void* context, const char* text);
    const char* (*decode)(const json_t* profile, json_t* event, bool* done);
    void (*usage)(const json_t* profile, json_t* event, json_int_t* input, json_int_t* output);
    const json_t* profile;
    void* context;
};

struct http_response
{
    long status;
    int transport_error;
    // True only when a failed TLS handshake sent no HTTP request or upload.
    bool handshake_before_request;
    int retry_after;
    bool cancelled;
    bool invalid;
    bool complete;
    json_int_t input_tokens;
    json_int_t output_tokens;
    json_t* body;
    void* download;
    size_t download_size;
};

// Per generation, in milliseconds. Use the same limit for enclosing job timers.
long http_model_timeout_ms(bool image);

// Synchronous. Request data and callbacks are borrowed for this call.
// The caller must json_decref(response.body) and free(response.download).
// Both are optional. A binary download is exactly download_size bytes.
struct http_response http_post(const struct http_request* request);
