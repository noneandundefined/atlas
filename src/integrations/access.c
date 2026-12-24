#include "integrations/access.h"

#include <fcntl.h>
#include <jansson.h>
#include <openssl/crypto.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static bool matches(json_t* data, const char* key, const char* expected)
{
    const char* value = json_string_value(json_object_get(data, key));
    return value && expected && !strcmp(value, expected);
}

static char* authorization(const char* type, const char* id, const char* token, json_t* record)
{
    if (!strcmp(type, "office") && !strcmp(id, "trello"))
    {
        const char* key = json_string_value(json_object_get(record, "consumer_key"));
        const char* alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
        if (!key || !*key || strlen(key) > 128 || strspn(key, alphabet) != strlen(key))
        {
            return NULL;
        }
        const char pattern[] = "Authorization: OAuth oauth_consumer_key=\"%s\", oauth_token=\"%s\"";
        size_t capacity = sizeof(pattern) + strlen(key) + strlen(token);
        char* header = malloc(capacity);
        if (header)
        {
            int length = snprintf(header, capacity, pattern, key, token);
            if (length < 0 || (size_t)length >= capacity)
            {
                free(header);
                return NULL;
            }
        }
        return header;
    }

    const char* prefix = !strcmp(type, "office") && !strcmp(id, "figma") ? "X-Figma-Token: " : "Authorization: Bearer ";
    size_t length = strlen(prefix) + strlen(token) + 1;
    char* header = malloc(length);
    if (header)
    {
        memcpy(header, prefix, strlen(prefix));
        memcpy(header + strlen(prefix), token, strlen(token) + 1);
    }
    return header;
}

char* access_header(const char* type, const char* id, const char* resource)
{
    const char* dir = getenv("ATLAS_CONNECTOR_VAULT");
    const char* alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
    if (!dir || *dir != '/' || !id || !*id || strspn(id, alphabet) != strlen(id) || !resource ||
        strncmp(resource, "https://", 8) || strpbrk(resource, "?#@\\ \t\r\n"))
    {
        return NULL;
    }

    char path[1024];
    int n = snprintf(path, sizeof(path), "%s/%s-%s.json", dir, type, id);
    if (n < 0 || (size_t)n >= sizeof(path))
    {
        return NULL;
    }

    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0)
    {
        return NULL;
    }

    struct stat meta;
    char data[16385] = {0};
    ssize_t size = -1;
    if (!fstat(fd, &meta) && S_ISREG(meta.st_mode) && meta.st_uid == geteuid() &&
        !(meta.st_mode & 0077) && meta.st_size > 0 && meta.st_size < (off_t)sizeof(data))
    {
        size = read(fd, data, sizeof(data));
    }
    close(fd);

    json_t* record = size > 0 && size == meta.st_size ? json_loadb(data, (size_t)size, JSON_REJECT_DUPLICATES, NULL) : NULL;
    OPENSSL_cleanse(data, sizeof(data));
    const char* token = json_string_value(json_object_get(record, "access_token"));
    char* header = NULL;
    if (matches(record, "resource", resource) && matches(record, "connection", id) &&
        matches(record, "type", type) && matches(record, "owner", getenv("OWNER_TELEGRAM_ID")) &&
        matches(record, "bot", getenv("TELEGRAM_BOT_ID")) &&
        json_integer_value(json_object_get(record, "expires")) > time(NULL) + 5 &&
        token && *token && strlen(token) <= 8192 && strspn(token, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~+/=") == strlen(token))
    {
        header = authorization(type, id, token, record);
    }

    json_decref(record);
    return header;
}

void access_release(char* header)
{
    if (header)
    {
        OPENSSL_cleanse(header, strlen(header));
        free(header);
    }
}
