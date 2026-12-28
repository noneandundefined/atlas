#include "integrations/http.h"
#include "core/config.h"

#include <curl/curl.h>
#include <netinet/in.h>
#include <stdint.h>
#include <sys/socket.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

enum
{
    MAX_EVENT = 32768
};

struct transfer
{
    const struct http_request* request;
    struct http_response response;
    char* bytes;
    size_t used;
    size_t total;
    bool is_json;
    bool mcp_stream;
    size_t line_start;
    CURL* curl;
};

static long timeout(const char* key, long fallback)
{
    int64_t number;
    return atlas_positive_id(getenv(key), &number) && number <= 120000 ? (long)number : fallback;
}

long http_model_timeout_ms(bool image)
{
    const char* key = image ? "ATLAS_IMAGE_TIMEOUT_MS" : "ATLAS_MODEL_TIMEOUT_MS";
    int64_t number;
    if (atlas_positive_id(getenv(key), &number) && number <= 900000)
    {
        return (long)number;
    }
    return image ? 420000L : 300000L;
}

// Inspect the actual address selected by curl, including every DNS retry.
// Only public IPv4 unicast is supported on the external transport.
static curl_socket_t public_socket(void* context, curlsocktype purpose, struct curl_sockaddr* address)
{
    (void)context;
    if (purpose != CURLSOCKTYPE_IPCXN || address->family != AF_INET ||
        address->addrlen < sizeof(struct sockaddr_in))
    {
        return CURL_SOCKET_BAD;
    }

    struct sockaddr_in target;
    memcpy(&target, &address->addr, sizeof(target));
    uint32_t ip = ntohl(target.sin_addr.s_addr);
    unsigned a = ip >> 24;
    unsigned b = (ip >> 16) & 255;
    unsigned c = (ip >> 8) & 255;

    if (!a || a == 10 || a == 127 || a >= 224 ||
        (a == 100 && b >= 64 && b < 128) || (a == 169 && b == 254) ||
        (a == 172 && b >= 16 && b < 32) || (a == 192 && b == 168) ||
        (a == 192 && b == 0 && (c == 0 || c == 2)) ||
        (a == 192 && b == 88 && c == 99) ||
        (a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) ||
        (a == 203 && b == 0 && c == 113) || ip == 0xa83f8110 /* Azure platform endpoint */)
    {
        return CURL_SOCKET_BAD;
    }

    return socket(address->family, address->socktype, address->protocol);
}

static int check_cancel(void* data, curl_off_t down, curl_off_t received,
                        curl_off_t up, curl_off_t sent)
{
    (void)down;
    (void)received;
    (void)up;
    (void)sent;
    struct transfer* t = data;

    if (t->request->progress && !t->request->progress(t->request->context))
    {
        t->response.cancelled = true;
        return 1;
    }

    return 0;
}

// A buffered model can be completely silent for minutes. Wake the worker
// before even a one-second lease expires and observe cancellation while idle.
static CURLcode perform_model(struct transfer* transfer)
{
    CURLM* multi = curl_multi_init();
    if (!multi || curl_multi_add_handle(multi, transfer->curl) != CURLM_OK)
    {
        if (multi)
        {
            curl_multi_cleanup(multi);
        }
        return CURLE_FAILED_INIT;
    }

    CURLcode result = CURLE_FAILED_INIT;
    int pending = 0;
    while (curl_multi_perform(multi, &pending) == CURLM_OK)
    {
        if (!pending)
        {
            int remaining;
            CURLMsg* message = curl_multi_info_read(multi, &remaining);
            if (message && message->msg == CURLMSG_DONE)
            {
                result = message->data.result;
            }
            break;
        }
        if (check_cancel(transfer, 0, 0, 0, 0))
        {
            result = CURLE_ABORTED_BY_CALLBACK;
            break;
        }
        if (curl_multi_poll(multi, NULL, 0, 200, NULL) != CURLM_OK)
        {
            break;
        }
    }

    curl_multi_remove_handle(multi, transfer->curl);
    curl_multi_cleanup(multi);
    return result;
}

static size_t read_header(char* line, size_t width, size_t count, void* context)
{
    struct transfer* t = context;
    size_t size = width * count;

    if (t->request->session_id && size >= 15 && !strncasecmp(line, "Mcp-Session-Id:", 15))
    {
        size_t start = 15;
        size_t end = size;
        while (start < end && line[start] == ' ')
        {
            start++;
        }
        while (end > start && (line[end - 1] == '\r' || line[end - 1] == '\n'))
        {
            end--;
        }

        if (end == start || end - start > 256 || t->request->session_id[0])
        {
            return 0;
        }
        for (size_t i = start; i < end; i++)
        {
            if (line[i] < '!' || line[i] > '~')
            {
                return 0;
            }
        }

        memcpy(t->request->session_id, line + start, end - start);
        t->request->session_id[end - start] = 0;
    }

    if (size >= 17 && !strncasecmp(line, "Content-Type:", 13))
    {
        size_t start = 13;
        while (start < size && line[start] == ' ')
        {
            start++;
        }

        t->is_json = size - start >= 16 && !strncasecmp(line + start, "application/json", 16);
        t->mcp_stream = t->request->mcp && size - start >= 17 && !strncasecmp(line + start, "text/event-stream", 17);
    }

    if (size > 12 && !strncasecmp(line, "Retry-After:", 12))
    {
        size_t i = 12;
        int delay = 0;

        while (i < size && line[i] == ' ')
        {
            i++;
        }

        while (i < size && line[i] >= '0' && line[i] <= '9' && delay < 86400)
        {
            delay = delay * 10 + line[i++] - '0';
        }

        t->response.retry_after = delay;
    }

    return size;
}

static bool dispatch_line(struct transfer* t)
{
    if (t->used && t->bytes[t->used - 1] == '\r')
    {
        t->used--;
    }

    t->bytes[t->used] = '\0';
    t->used = 0;

    if (!strncmp(t->bytes, ":", 1) || !strncmp(t->bytes, "event:", 6) || !*t->bytes)
    {
        return true;
    }

    if (strncmp(t->bytes, "data:", 5) || t->response.complete)
    {
        return false;
    }

    const char* payload = t->bytes + 5;

    if (*payload == ' ')
    {
        payload++;
    }

    if (!strcmp(payload, "[DONE]"))
    {
        t->response.complete = true;
        return true;
    }

    json_t* event = json_loads(payload, JSON_REJECT_DUPLICATES, NULL);
    if (t->request->usage)
    {
        t->request->usage(t->request->profile, event, &t->response.input_tokens, &t->response.output_tokens);
    }

    const char* text = t->request->decode ? t->request->decode(t->request->profile, event, &t->response.complete) : json_string_value(json_object_get(event, "delta"));
    bool ok = text && (!*text || t->request->chunk(t->request->context, text));

    json_decref(event);
    return ok;
}

// Collapse SSE data lines in place. Progress notifications may precede the
// matching response, and the server may keep the stream open after it.
static bool mcp_line(struct transfer* t)
{
    size_t start = t->line_start;
    if (t->used > start && t->bytes[t->used - 1] == '\r')
    {
        t->used--;
    }

    size_t length = t->used - start;
    t->used = start;
    if (!length && start)
    {
        json_t* value = json_loadb(t->bytes, start, JSON_REJECT_DUPLICATES, NULL);
        t->used = 0;
        if (json_is_object(value) && json_object_get(value, "id") && !json_object_get(value, "method") &&
            json_equal(json_object_get(value, "id"), json_object_get(t->request->body, "id")))
        {
            t->response.body = value;
            t->response.complete = true;
            return false;
        }
        json_decref(value);
    }
    else if (length >= 5 && !memcmp(t->bytes + start, "data:", 5))
    {
        size_t offset = length > 5 && t->bytes[start + 5] == ' ' ? 6 : 5;
        memmove(t->bytes + start, t->bytes + start + offset, length - offset);
        t->used += length - offset;
        t->bytes[t->used++] = '\n';
    }

    t->line_start = t->used;
    return true;
}

static size_t receive(char* data, size_t width, size_t count, void* context)
{
    struct transfer* t = context;
    size_t length = width * count;

    size_t limit = t->request->download_limit ? t->request->download_limit : HTTP_RESPONSE_BYTES;
    if (t->request->json_limit)
    {
        limit = t->request->json_limit;
    }
    if (length > limit - t->total ||
        curl_easy_getinfo(t->curl, CURLINFO_RESPONSE_CODE, &t->response.status) != CURLE_OK)
    {
        t->response.invalid = true;
        return 0;
    }

    t->total += length;

    if (t->mcp_stream && t->response.status == 200)
    {
        for (size_t i = 0; i < length; i++)
        {
            if (data[i] != '\n')
            {
                t->bytes[t->used++] = data[i];
            }
            else if (!mcp_line(t))
            {
                return 0;
            }
        }
        return length;
    }

    if (!t->request->chunk || t->response.status != 200 || t->is_json)
    {
        memcpy(t->bytes + t->used, data, length);
        t->used += length;
        return length;
    }

    for (size_t i = 0; i < length; i++)
    {
        if (data[i] == '\n')
        {
            if (!dispatch_line(t))
            {
                t->response.invalid = true;
                return 0;
            }
        }
        else if (t->used >= MAX_EVENT || !data[i])
        {
            t->response.invalid = true;
            return 0;
        }
        else
        {
            t->bytes[t->used++] = data[i];
        }
    }

    return length;
}

static size_t read_file(char* buffer, size_t size, size_t count, void* context)
{
    const struct http_request* request = context;
    if (!size || !count || count > SIZE_MAX / size)
    {
        return CURL_READFUNC_ABORT;
    }

    size_t capacity = size * count;
    size_t used = request->file_read(request->file_source, buffer, capacity);
    return used <= capacity ? used : CURL_READFUNC_ABORT;
}

static bool multipart(curl_mime* mime, const struct http_request* request, const char* body)
{
    if (request->image_request)
    {
        const char* fields[] = {"model", "prompt", "size", "output_format"};
        for (size_t i = 0; i < sizeof(fields) / sizeof(fields[0]); i++)
        {
            const char* value = json_string_value(json_object_get(request->body, fields[i]));
            curl_mimepart* part = curl_mime_addpart(mime);
            if (!part || !value || curl_mime_name(part, fields[i]) != CURLE_OK ||
                curl_mime_data(part, value, CURL_ZERO_TERMINATED) != CURLE_OK)
            {
                return false;
            }
        }
        curl_mimepart* file = curl_mime_addpart(mime);
        return file && curl_mime_name(file, "image") == CURLE_OK &&
               curl_mime_filename(file, "original.png") == CURLE_OK &&
               curl_mime_type(file, "image/png") == CURLE_OK &&
               curl_mime_data(file, request->file, request->file_size) == CURLE_OK;
    }

    if (request->transcription_form)
    {
        curl_mimepart* model = curl_mime_addpart(mime);
        curl_mimepart* file = curl_mime_addpart(mime);
        const char* id = json_string_value(json_object_get(request->body, "model"));
        return model && file && id && curl_mime_name(model, "model") == CURLE_OK &&
               curl_mime_data(model, id, CURL_ZERO_TERMINATED) == CURLE_OK &&
               curl_mime_name(file, "file") == CURLE_OK && curl_mime_filename(file, "voice.wav") == CURLE_OK &&
               curl_mime_type(file, "audio/wav") == CURLE_OK &&
               curl_mime_data(file, request->file, request->file_size) == CURLE_OK;
    }

    if (request->telegram_form)
    {
        const char* fields[] = {"chat_id", "caption", "message_thread_id", "reply_markup", "caption_entities",
                                "width", "height", "duration", "supports_streaming", "local_id"};
        for (size_t i = 0; i < sizeof(fields) / sizeof(fields[0]); i++)
        {
            json_t* item = json_object_get(request->body, fields[i]);
            if (i >= 2 && !item)
            {
                continue;
            }

            char* encoded = json_is_string(item) ? NULL : json_dumps(item, JSON_ENCODE_ANY | JSON_COMPACT);
            const char* value = encoded ? encoded : json_string_value(item);
            curl_mimepart* part = curl_mime_addpart(mime);
            bool ok = part && value && curl_mime_name(part, fields[i]) == CURLE_OK &&
                      curl_mime_data(part, value, CURL_ZERO_TERMINATED) == CURLE_OK;
            free(encoded);
            if (!ok)
            {
                return false;
            }
        }

        curl_mimepart* file = curl_mime_addpart(mime);
        if (!file || curl_mime_name(file, request->file_field ? request->file_field : "photo") != CURLE_OK ||
            curl_mime_filename(file, request->file_name ? request->file_name : "cover.png") != CURLE_OK ||
            (request->file_type && curl_mime_type(file, request->file_type) != CURLE_OK))
        {
            return false;
        }

        if (request->file_read)
        {
            return curl_mime_data_cb(file, (curl_off_t)request->file_size, read_file, NULL, NULL, (void*)request) == CURLE_OK;
        }

        return curl_mime_data(file, request->file, request->file_size) == CURLE_OK;
    }

    curl_mimepart* metadata = curl_mime_addpart(mime);
    curl_mimepart* file = curl_mime_addpart(mime);

    return metadata && file && curl_mime_name(metadata, "payload_json") == CURLE_OK &&
           curl_mime_data(metadata, body, CURL_ZERO_TERMINATED) == CURLE_OK &&
           curl_mime_name(file, request->file_field ? request->file_field : "document") == CURLE_OK &&
           curl_mime_filename(file, request->file_name ? request->file_name : "attachment.bin") == CURLE_OK &&
           curl_mime_data(file, request->file, request->file_size) == CURLE_OK;
}

struct http_response http_post(const struct http_request* request)
{
    struct transfer t = {.request = request};
    if ((request->file_read && (!request->telegram_form || !request->file_size || request->file_size > 50000000 ||
                                request->file || request->get || request->form || request->image_request || request->transcription_form)) ||
        (request->video_download && (!request->get || !request->authorization || !request->model_request)) ||
        request->download_limit > (request->video_download ? 24u : 4u) * 1024 * 1024 ||
        (request->download_limit && request->chunk) ||
        request->json_limit > 6 * 1024 * 1024 ||
        (request->json_limit && (request->download_limit || (request->chunk && request->json_limit < MAX_EVENT))))
    {
        t.response.invalid = true;
        return t.response;
    }

    t.curl = curl_easy_init();
    size_t limit = request->download_limit ? request->download_limit : HTTP_RESPONSE_BYTES;
    t.bytes = malloc((request->json_limit ? request->json_limit : limit) + 1);
    char* encoded = request->get || request->form ? NULL : json_dumps(request->body, JSON_COMPACT);
    curl_mime* mime = NULL;
    struct curl_slist* headers = NULL;

    if ((!request->get && !request->form && !encoded) || !t.curl || !t.bytes)
    {
        goto cleanup;
    }

    if (request->authorization)
    {
        headers = curl_slist_append(NULL, request->authorization);

        if (!headers)
        {
            goto cleanup;
        }
    }

    if (request->extra_header)
    {
        struct curl_slist* extended = curl_slist_append(headers, request->extra_header);
        if (!extended)
        {
            goto cleanup;
        }

        headers = extended;
    }

    const char* name;
    json_t* value;
    json_object_foreach(request->headers, name, value)
    {
        json_t* line = json_sprintf("%s: %s", name, json_string_value(value));
        struct curl_slist* extended = line ? curl_slist_append(headers, json_string_value(line)) : NULL;
        json_decref(line);
        if (!extended)
        {
            goto cleanup;
        }

        headers = extended;
    }

    if (request->mcp)
    {
        struct curl_slist* extended = curl_slist_append(headers, "Accept: application/json, text/event-stream");
        if (!extended)
        {
            goto cleanup;
        }

        headers = extended;
        const char* version = "MCP-Protocol-Version: 2025-11-25";
        if (request->mcp_version && !strcmp(request->mcp_version, "2025-06-18"))
        {
            version = "MCP-Protocol-Version: 2025-06-18";
        }
        else if (request->mcp_version && !strcmp(request->mcp_version, "2025-03-26"))
        {
            version = "MCP-Protocol-Version: 2025-03-26";
        }
        extended = curl_slist_append(headers, version);

        if (!extended)
        {
            goto cleanup;
        }

        headers = extended;
    }

    if (request->get)
    {
        if (curl_easy_setopt(t.curl, CURLOPT_HTTPGET, 1L))
        {
            goto cleanup;
        }
    }
    else if (request->file || request->file_read)
    {
        mime = curl_mime_init(t.curl);

        if (!mime || !multipart(mime, request, encoded) ||
            curl_easy_setopt(t.curl, CURLOPT_MIMEPOST, mime) != CURLE_OK)
        {
            goto cleanup;
        }
    }
    else
    {
        struct curl_slist* extended = curl_slist_append(headers, request->form ? "Content-Type: application/x-www-form-urlencoded" : "Content-Type: application/json");

        if (!extended)
        {
            goto cleanup;
        }

        headers = extended;

        if (curl_easy_setopt(t.curl, CURLOPT_POSTFIELDS, request->form ? request->form : encoded) != CURLE_OK)
        {
            goto cleanup;
        }
    }

    CURL* curl = t.curl;

    if (request->public_https &&
        (curl_easy_setopt(curl, CURLOPT_IPRESOLVE, CURL_IPRESOLVE_V4) ||
         curl_easy_setopt(curl, CURLOPT_OPENSOCKETFUNCTION, public_socket)))
    {
        goto cleanup;
    }

    if (request->public_page &&
        (!request->public_https || !request->get || request->authorization || request->headers ||
         request->method || request->form || request->file || request->body ||
         curl_easy_setopt(curl, CURLOPT_ACCEPT_ENCODING, "") ||
         curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 1L) ||
         curl_easy_setopt(curl, CURLOPT_MAXREDIRS, 4L) ||
         curl_easy_setopt(curl, CURLOPT_REDIR_PROTOCOLS_STR, "https") ||
         curl_easy_setopt(curl, CURLOPT_DISALLOW_USERNAME_IN_URL, 1L)))
    {
        goto cleanup;
    }

    long deadline = request->model_request ? http_model_timeout_ms(request->image_request) : timeout("REQUEST_TIMEOUT_MS", 15000);
    if (request->file_read)
    {
        deadline = timeout("ATLAS_STUDIO_UPLOAD_MS", 90000);
    }
    if (request->public_page && deadline > 9000L)
    {
        deadline = 9000L;
    }

    if ((request->method && curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, request->method)) ||
        curl_easy_setopt(curl, CURLOPT_URL, request->url) ||
        curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers) ||
        curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, request->public_https ? "https" : "http,https") ||
        curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, 1L) ||
        curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, 2L) ||
        (request->ca_file && curl_easy_setopt(curl, CURLOPT_CAINFO, request->ca_file)) ||
        curl_easy_setopt(curl, CURLOPT_PROXY, "") ||
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L) ||
        curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT_MS, timeout("CONNECT_TIMEOUT_MS", 1500)) ||
        curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, deadline) ||
        curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, read_header) ||
        curl_easy_setopt(curl, CURLOPT_HEADERDATA, &t) ||
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, receive) ||
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, &t) ||
        curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, check_cancel) ||
        curl_easy_setopt(curl, CURLOPT_XFERINFODATA, &t) ||
        curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L))
    {
        goto cleanup;
    }

    t.response.transport_error = (int)(request->model_request ? perform_model(&t) : curl_easy_perform(curl));
    if (t.response.transport_error == CURLE_SSL_CONNECT_ERROR && request->public_https)
    {
        long request_size = -1;
        curl_off_t uploaded = -1;
        t.response.handshake_before_request =
            curl_easy_getinfo(curl, CURLINFO_REQUEST_SIZE, &request_size) == CURLE_OK && request_size == 0 &&
            curl_easy_getinfo(curl, CURLINFO_SIZE_UPLOAD_T, &uploaded) == CURLE_OK && uploaded == 0;
    }
    if (t.response.transport_error == CURLE_WRITE_ERROR && t.mcp_stream && t.response.complete)
    {
        t.response.transport_error = 0;
        goto cleanup;
    }
    if (t.response.transport_error != CURLE_OK ||
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &t.response.status) != CURLE_OK)
    {
        t.response.status = 0;
        goto cleanup;
    }

    if (request->download_limit)
    {
        t.response.download = t.bytes;
        t.response.download_size = t.used;
        t.bytes = NULL;
    }
    else if (request->chunk && t.response.status == 200 && !t.is_json)
    {
        t.response.invalid = !t.response.complete || t.used != 0;
    }
    else if (!t.mcp_stream)
    {
        t.response.body = json_loadb(t.bytes, t.used, JSON_REJECT_DUPLICATES, NULL);
    }

cleanup:
    curl_easy_cleanup(t.curl);
    curl_mime_free(mime);
    curl_slist_free_all(headers);
    free(encoded);
    free(t.bytes);
    return t.response;
}
