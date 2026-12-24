#include "integrations/bot_api.h"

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
    return bot_api_remote() && setting("PUBLISH_MODE", "approval") && setting("EXTERNAL_WRITES", "true");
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

    if (bot_api_remote() && call.file)
    {
        call.telegram_form = true;
    }
    return http_post(&call);
}
