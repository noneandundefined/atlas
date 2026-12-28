#include "integrations/bot_api.h"
#include "integrations/buttons.h"
#include "integrations/markdown.h"

#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool setting(const char* name, const char* value)
{
    const char* current = getenv(name);
    return current && !strcmp(current, value);
}

bool bot_api_remote(void)
{
    return setting("TELEGRAM_TRANSPORT", "direct") || setting("TELEGRAM_TRANSPORT", "fixture");
}

bool bot_api_publishing(void)
{
    return bot_api_remote() && setting("EXTERNAL_WRITES", "true") &&
           (setting("PUBLISH_MODE", "approval") || setting("PUBLISH_MODE", "auto"));
}

bool bot_api_unsent(const struct http_response* response)
{
    if (!response || response->status || response->cancelled || response->invalid)
    {
        return false;
    }

    return response->transport_error == CURLE_COULDNT_RESOLVE_HOST ||
           response->transport_error == CURLE_COULDNT_CONNECT ||
           (response->transport_error == CURLE_SSL_CONNECT_ERROR && response->handshake_before_request);
}

enum
{
    TOKEN_CAPACITY = 256
};

static bool read_token(char token[TOKEN_CAPACITY])
{
    const char* path = getenv("TELEGRAM_BOT_TOKEN_FILE");
    const char* id = getenv("TELEGRAM_BOT_ID");
    if (!path || *path != '/' || !id || !*id)
    {
        return false;
    }

    FILE* file = fopen(path, "rb");
    if (!file)
    {
        return false;
    }
    size_t length = fread(token, 1, TOKEN_CAPACITY, file);
    bool ok = feof(file) && !ferror(file);
    if (fclose(file) || !ok || length >= TOKEN_CAPACITY || memchr(token, 0, length))
    {
        return false;
    }

    while (length && (token[length - 1] == '\n' || token[length - 1] == '\r'))
    {
        length--;
    }
    token[length] = 0;
    size_t prefix = strlen(id);
    const char* alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
    return length > prefix + 1 && !strncmp(token, id, prefix) && token[prefix] == ':' &&
           strspn(token + prefix + 1, alphabet) == length - prefix - 1;
}

bool bot_api_ready(void)
{
    char token[TOKEN_CAPACITY];
    return !setting("TELEGRAM_TRANSPORT", "direct") || read_token(token);
}

struct http_response bot_api_call(const char* method, const struct http_request* request)
{
    struct http_request call = *request;
    char url[1024];
    if (call.get && (!*method || *method == '/' || strstr(method, "..") || strstr(method, "//") ||
                     strspn(method, "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_-./") != strlen(method)))
    {
        return (struct http_response){0};
    }

    if (setting("TELEGRAM_TRANSPORT", "direct"))
    {
        char token[TOKEN_CAPACITY];
        if (!read_token(token))
        {
            return (struct http_response){0};
        }

        int n = snprintf(url, sizeof(url), "https://api.telegram.org/%sbot%s/%s",
                         call.get ? "file/" : "", token, method);
        if (n <= 0 || (size_t)n >= sizeof(url))
        {
            return (struct http_response){0};
        }
        call.url = url;
        call.public_https = true;
    }
    else if (call.get)
    {
        int n = snprintf(url, sizeof(url), "http://emulator:8090/file/%s", method);
        if (n <= 0 || (size_t)n >= sizeof(url))
        {
            return (struct http_response){0};
        }
        call.url = url;
    }

    if (bot_api_remote() && (call.file || call.file_read))
    {
        call.telegram_form = true;
    }

    bool caption = !strcmp(method, "sendPhoto") || !strcmp(method, "sendDocument") ||
                   !strcmp(method, "sendVideo") || !strcmp(method, "editMessageCaption");
    bool text = !strcmp(method, "sendMessage") || !strcmp(method, "editMessageText") || !strcmp(method, "sendMessageDraft");
    if (call.get || !call.body || (!caption && !text))
    {
        return http_post(&call);
    }

    // Keep outbox data, conversation history and the streamed buffer intact.
    call.body = json_copy(request->body);
    if (!call.body || !telegram_buttons(call.body) ||
        (!call.literal_caption && !telegram_markdown(call.body, caption)))
    {
        json_decref(call.body);
        return (struct http_response){.invalid = true};
    }

    // Keep source links clickable without appending a third-party card to
    // a private answer. An explicit caller preference takes precedence.
    bool message = !strcmp(method, "sendMessage") || !strcmp(method, "editMessageText");
    if (message && !json_object_get(call.body, "link_preview_options") &&
        !json_object_get(call.body, "disable_web_page_preview") &&
        json_object_set_new(call.body, "link_preview_options", json_pack("{s:b}", "is_disabled", 1)))
    {
        json_decref(call.body);
        return (struct http_response){.invalid = true};
    }

    struct http_response response = http_post(&call);
    json_decref(call.body);
    return response;
}

struct http_response bot_api_edit_text(const struct http_request* request, json_int_t message_id,
                                       bool allow_send, enum bot_api_edit* mode)
{
    *mode = BOT_API_EDIT_REQUESTED;
    struct http_request edit = *request;
    edit.url = "http://emulator:8090/editMessageText";
    edit.body = json_copy(request->body);
    if (message_id <= 0 || !edit.body || json_object_set_new(edit.body, "message_id", json_integer(message_id)))
    {
        json_decref(edit.body);
        return (struct http_response){.invalid = true};
    }

    json_object_del(edit.body, "message_thread_id");
    struct http_response response = bot_api_call("editMessageText", &edit);
    json_decref(edit.body);

    // Never send another copy on an ambiguous outcome or a rate limit.
    const char* reason = json_string_value(json_object_get(response.body, "description"));
    if (response.transport_error || response.status != 400 || !reason ||
        !json_is_false(json_object_get(response.body, "ok")) ||
        json_integer_value(json_object_get(response.body, "error_code")) != 400)
    {
        return response;
    }

    if (strstr(reason, "message is not modified"))
    {
        *mode = BOT_API_EDIT_UNCHANGED;
    }
    else if (allow_send && (strstr(reason, "message to edit not found") || strstr(reason, "message can't be edited") ||
                            strstr(reason, "there is no text in the message to edit")))
    {
        *mode = BOT_API_EDIT_FALLBACK;
        json_decref(response.body);
        return bot_api_call("sendMessage", request);
    }

    return response;
}
