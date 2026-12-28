#include "server/chat_stream.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

struct chat_stream
{
    PGconn* db;
    const char* id;
    long next_check;
    size_t published;
    size_t length;
    char text[65536 + 1];
};

// Publish the first fragment immediately. Coalesce bursts of tokens, and keep checking
// cancellation during silent periods, including the wait for the first token.
static bool progress(void* context)
{
    struct chat_stream* stream = context;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    long ms = now.tv_sec * 1000 + now.tv_nsec / 1000000;
    bool changed = stream->published != stream->length;
    if (ms < stream->next_check && !(changed && !stream->published))
    {
        return true;
    }

    stream->next_check = ms + 100;
    json_t* active;
    if (changed)
    {
        const char* args[] = {stream->id, stream->text + stream->published};
        active = api_query(stream->db,
                           "UPDATE chat SET reply=coalesce(reply,'') || $2 WHERE id=$1 AND status='running' RETURNING to_json(true)",
                           2, args);
        stream->published = stream->length;
    }
    else
    {
        active = api_query(stream->db, "SELECT to_json(true) FROM chat WHERE id=$1 AND status='running'", 1, &stream->id);
    }

    bool running = json_is_true(active);
    json_decref(active);
    return running;
}

static bool append(void* context, const char* text)
{
    struct chat_stream* stream = context;
    size_t length = strlen(text);
    if (length >= sizeof(stream->text) - stream->length)
    {
        return false;
    }

    memcpy(stream->text + stream->length, text, length + 1);
    stream->length += length;
    return progress(stream);
}

static const char* decode(const json_t* profile, json_t* event, bool* done)
{
    (void)profile;
    (void)done;
    if (!json_is_object(event) || json_object_get(event, "error"))
    {
        return NULL;
    }

    json_t* choices = json_object_get(event, "choices");
    if (!json_array_size(choices) && json_is_object(json_object_get(event, "usage")))
    {
        return "";
    }

    json_t* delta = json_object_get(json_array_get(choices, 0), "delta");
    if (!json_is_object(delta) || json_object_get(delta, "tool_calls"))
    {
        return NULL;
    }

    json_t* content = json_object_get(delta, "content");
    return !content || json_is_null(content) ? "" : json_string_value(content);
}

static void usage(const json_t* profile, json_t* event, json_int_t* input, json_int_t* output)
{
    (void)profile;
    json_t* counts = json_object_get(event, "usage");
    json_t* in = json_object_get(counts, "prompt_tokens");
    json_t* out = json_object_get(counts, "completion_tokens");
    if (json_is_integer(in) && json_is_integer(out))
    {
        *input = json_integer_value(in);
        *output = json_integer_value(out);
    }
}

struct http_response chat_stream_post(PGconn* db, const char* id, const struct http_request* request)
{
    struct chat_stream stream = {.db = db, .id = id};
    struct http_request call = *request;
    if (json_object_set_new(call.body, "stream", json_true()) ||
        json_object_set_new(call.body, "stream_options", json_pack("{s:b}", "include_usage", 1)) ||
        !progress(&stream))
    {
        return (struct http_response){.invalid = true};
    }

    call.chunk = append;
    call.progress = progress;
    call.decode = decode;
    call.usage = usage;
    call.context = &stream;
    call.json_limit = 4 * 1024 * 1024;
    struct http_response response = http_post(&call);
    // Providers that ignore stream=true can return a single JSON completion.
    if (response.body || response.status != 200 || response.invalid || !response.complete || !stream.length)
    {
        return response;
    }

    response.body = json_pack("{s:[{s:{s:s}}]}", "choices", "message", "content", stream.text);
    if (response.input_tokens || response.output_tokens)
    {
        json_object_set_new(response.body, "usage", json_pack("{s:I,s:I}", "prompt_tokens", response.input_tokens, "completion_tokens", response.output_tokens));
    }
    return response;
}

json_t* chat_stream_read(struct api_request* r)
{
    const char* id = api_string(r->body, "request_id");
    const char* offset = api_string(r->body, "offset");
    if (!id || strlen(id) != 36 || !offset || !*offset || strlen(offset) > 5 ||
        offset[strspn(offset, "0123456789")] || strtoul(offset, NULL, 10) > 65536)
    {
        return api_error(r, 400, "invalid_input");
    }

    // PostgreSQL offsets count Unicode code points, so a response never cuts through a UTF-8 character.
    json_t* result = api_query(r->db,
                               "SELECT jsonb_build_object('status',status,'delta',substr(coalesce(reply,''),$2::int+1),"
                               "'offset',length(coalesce(reply,''))) || CASE WHEN attachment_digest IS NULL THEN '{}'::jsonb "
                               "ELSE jsonb_build_object('attachments',attachments,'attachment_error',attachment_error) END FROM chat "
                               "WHERE request_id=CASE WHEN pg_input_is_valid($1,'uuid') THEN $1::text::uuid END",
                               2, (const char*[]){id, offset});
    return json_is_null(result) ? api_error(r, 404, "message_not_found") : result;
}
