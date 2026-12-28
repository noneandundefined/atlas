#include "providers/policy.h"
#include "providers/local.h"
#include "providers/tooken.h"

#include <curl/curl.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

bool provider_direct(void)
{
    const char* mode = getenv("ATLAS_PROVIDER_TRANSPORT");
    return mode && !strcmp(mode, "direct");
}

static bool identifier(const char* value)
{
    return *value && strlen(value) <= 64 &&
           strspn(value, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") == strlen(value);
}

bool provider_path(const char* path)
{
    return *path && *path != '/' && strlen(path) <= 200 &&
           !strstr(path, "..") && !strstr(path, "//") && !strstr(path, "./") &&
           strspn(path, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.+/") == strlen(path);
}

bool provider_base(const char* base, bool local)
{
    if (!base || strlen(base) > 240 ||
        (strncmp(base, "https://", 8) && (!local || strncmp(base, "http://", 7))) ||
        strpbrk(base, "@?#\\ \r\n\t%") || strstr(base, "..") || strstr(base, "/./"))
    {
        return false;
    }

    const char* start = strstr(base, "://") + 3;
    const char* path = strchr(start, '/');
    if (*start == '/' || (path && path[1] && !provider_path(path + 1)))
    {
        return false;
    }

    CURLU* parsed = curl_url();
    char* host = NULL;
    bool ok = parsed && curl_url_set(parsed, CURLUPART_URL, base, 0) == CURLUE_OK &&
              curl_url_get(parsed, CURLUPART_HOST, &host, 0) == CURLUE_OK &&
              *host && strspn(host, "abcdefghijklmnopqrstuvwxyz0123456789.-") == strlen(host);

    if (ok && !local)
    {
        const char* dot = strrchr(host, '.');
        ok = dot && dot != host && strlen(dot + 1) >= 2 &&
             strspn(dot + 1, "abcdefghijklmnopqrstuvwxyz") == strlen(dot + 1) &&
             strcmp(dot, ".local") && strcmp(dot, ".internal") && strcmp(dot, ".localhost");
    }

    curl_free(host);
    curl_url_cleanup(parsed);
    return ok;
}

bool provider_address(const char* url)
{
    return provider_base(url, false);
}

static bool header_name(const char* name)
{
    return identifier(name) && ((!strncasecmp(name, "x-", 2) && name[2]) ||
                                !strcasecmp(name, "api-key") || !strcasecmp(name, "openai-organization") ||
                                !strcasecmp(name, "openai-project") || !strcasecmp(name, "anthropic-version"));
}

static bool headers_valid(json_t* headers, const char* auth)
{
    if (!headers)
    {
        return true;
    }

    if (!json_is_object(headers) || json_object_size(headers) > 8)
    {
        return false;
    }

    const char* name;
    json_t* field;
    json_object_foreach(headers, name, field)
    {
        const char* value = json_string_value(field);
        bool public = !strcasecmp(name, "X-Team") || !strcasecmp(name, "X-Project-ID") ||
                      !strcasecmp(name, "X-Tenant-ID") || !strcasecmp(name, "X-Client-Version") ||
                      !strcasecmp(name, "OpenAI-Organization") || !strcasecmp(name, "OpenAI-Project") ||
                      !strcasecmp(name, "anthropic-version");
        if (!public || !strcasecmp(name, auth) || !value || !*value || strlen(value) > 160 ||
            strspn(value, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ._:/-") != strlen(value))
        {
            return false;
        }
    }

    return true;
}

static const char* options[] = {
    "name", "protocol", "base_url", "auth", "header", "headers", "local", "method", "models_method",
    "prompt_field", "reply_field", "delta_field", "error_field", "usage_field", "input_field", "output_field",
    "max_tokens", "stream", "adapter", "system_field", "tools", "history_field", "image_model", "vision", "speech_model"};

static bool valid_option(const char* key, json_t* value)
{
    for (size_t i = 0; i < sizeof(options) / sizeof(options[0]); i++)
    {
        if (strcmp(options[i], key))
        {
            continue;
        }

        if (!strcmp(key, "local") || !strcmp(key, "stream") || !strcmp(key, "tools") || !strcmp(key, "vision"))
        {
            return json_is_boolean(value);
        }

        if (!strcmp(key, "headers"))
        {
            return json_is_object(value);
        }

        if (!strcmp(key, "max_tokens"))
        {
            return json_integer_value(value) > 0 && json_integer_value(value) <= PROVIDER_MAX_CONFIGURED_OUTPUT;
        }

        const char* text = json_string_value(value);
        if (!text || !*text)
        {
            return false;
        }

        if (!strcmp(key, "name") || !strcmp(key, "base_url"))
        {
            return strlen(text) <= 240 && !strpbrk(text, "\r\n");
        }

        if (!strcmp(key, "image_model") || !strcmp(key, "speech_model"))
        {
            return strlen(text) <= 160 && provider_path(text);
        }

        if (strstr(key, "method"))
        {
            return provider_path(text);
        }

        return identifier(text);
    }

    return false;
}

static bool normalize(json_t* item)
{
    const char* key;
    json_t* value;
    json_object_foreach(item, key, value)
    {
        if (!valid_option(key, value))
        {
            return false;
        }
    }

    const char* protocol = json_text(item, "protocol");
    const char* base = json_text(item, "base_url");
    bool local = json_is_true(json_object_get(item, "local"));
    if (!*json_text(item, "name") || !provider_base(base, local) || base[strlen(base) - 1] == '/')
    {
        return false;
    }

    const char* method = "generate";
    const char* header = NULL;
    if (!strcmp(protocol, "chat_completions"))
    {
        method = "chat/completions";
    }
    else if (!strcmp(protocol, "responses"))
    {
        method = "responses";
    }
    else if (!strcmp(protocol, "gemini"))
    {
        method = "models";
        header = "x-goog-api-key";
    }
    else if (!strcmp(protocol, "anthropic"))
    {
        method = "messages";
        header = "x-api-key";
    }
    else if (strcmp(protocol, "json") && (strcmp(protocol, "adapter") || !*json_text(item, "adapter")))
    {
        return false;
    }

    if ((!json_object_get(item, "method") && json_object_set_new(item, "method", json_string(method))) ||
        (!json_object_get(item, "models_method") && json_object_set_new(item, "models_method", json_string("models"))) ||
        (!json_object_get(item, "auth") && json_object_set_new(item, "auth", json_string(header ? "header" : "bearer"))))
    {
        return false;
    }

    if (!json_object_get(item, "max_tokens") && !tooken_chat_profile(item) &&
        json_object_set_new(item, "max_tokens", json_integer(1024)))
    {
        return false;
    }

    const char* auth = json_text(item, "auth");
    if (!strcmp(auth, "header"))
    {
        if (header && !json_object_get(item, "header") && json_object_set_new(item, "header", json_string(header)))
        {
            return false;
        }

        if (!header_name(json_text(item, "header")))
        {
            return false;
        }
    }
    else if (strcmp(auth, "bearer") && (strcmp(auth, "none") || !local))
    {
        return false;
    }

    if (json_is_true(json_object_get(item, "tools")) &&
        (!strcmp(protocol, "json") || !strcmp(protocol, "adapter")))
    {
        return false;
    }

    return (!strncmp(base, "https://", 8) || !strcmp(auth, "none")) &&
           headers_valid(json_object_get(item, "headers"), json_text(item, "header"));
}

json_t* local_catalog(void)
{
    const char* path = getenv("ATLAS_PROVIDER_CATALOG");
    const char* mode = getenv("ATLAS_PROVIDER_TRANSPORT");
    if (mode && *mode && strcmp(mode, "fixture") && !provider_direct())
    {
        return NULL;
    }

    if (provider_direct() && (!path || !*path))
    {
        return NULL;
    }

    json_t* catalog = json_load_file(path && *path ? path : "deploy/local-providers.json",
                                     JSON_REJECT_DUPLICATES, NULL);
    if (!json_array_size(catalog) || json_array_size(catalog) > 50)
    {
        json_decref(catalog);
        return NULL;
    }

    size_t i;
    json_t* item;
    json_array_foreach(catalog, i, item)
    {
        if (!json_is_object(item) || !normalize(item))
        {
            json_decref(catalog);
            return NULL;
        }

        for (size_t j = 0; j < i; j++)
        {
            json_t* other = json_array_get(catalog, j);
            if (!strcmp(json_text(other, "base_url"), json_text(item, "base_url")) &&
                !strcmp(json_text(other, "protocol"), json_text(item, "protocol")))
            {
                json_decref(catalog);
                return NULL;
            }
        }
    }

    return catalog;
}

json_t* provider_entry(const char* base, const char* protocol)
{
    json_t* catalog = local_catalog();
    json_t* match = NULL;
    size_t index;
    json_t* item;

    json_array_foreach(catalog, index, item)
    {
        if (!strcmp(json_text(item, "base_url"), base) && !strcmp(json_text(item, "protocol"), protocol))
        {
            match = json_incref(item);
            break;
        }
    }

    json_decref(catalog);
    return match;
}

bool provider_configure(json_t* profile)
{
    const char* base = json_text(profile, "base_url");
    const char* protocol = json_text(profile, "protocol");
    json_t* entry = provider_entry(base, protocol);
    if (provider_direct() && tooken_enabled() && !tooken_profile(entry))
    {
        json_decref(entry);
        return false;
    }

    if (!entry && !provider_direct() && provider_address(base))
    {
        entry = json_pack("{s:s,s:s,s:s}", "name", json_text(profile, "name"), "base_url", base,
                          "protocol", protocol);
        if (!entry || !normalize(entry))
        {
            json_decref(entry);
            return false;
        }
    }

    if (!entry)
    {
        return false;
    }

    json_object_del(entry, "name");
    for (size_t i = 3; i < sizeof(options) / sizeof(options[0]); i++)
    {
        json_object_del(profile, options[i]);
    }

    bool ok = !json_object_update(profile, entry);
    json_decref(entry);
    return ok;
}

bool provider_permitted(const json_t* profile)
{
    if (!provider_direct())
    {
        return provider_address(json_text(profile, "base_url"));
    }

    if (tooken_vision_permitted(profile))
    {
        return true;
    }

    json_t* expected = json_copy((json_t*)profile);
    bool ok = expected && provider_configure(expected);

    // Migration 063 stamped this default onto existing snapshots. Accept just
    // that historical difference when the current catalog sets no output cap.
    if (ok && tooken_chat_profile(expected) && !json_object_get(expected, "max_tokens") &&
        json_integer_value(json_object_get(profile, "max_tokens")) == 4096)
    {
        ok = !json_object_set_new(expected, "max_tokens", json_integer(4096));
    }

    ok = ok && json_equal(expected, profile);
    json_decref(expected);
    return ok;
}

json_int_t provider_output_limit(const json_t* profile)
{
    json_int_t limit = json_integer_value(json_object_get(profile, "max_tokens"));
    if (!limit)
    {
        return tooken_profile(profile) ? 0 : 1024;
    }

    if (limit == 4096 && tooken_chat_profile(profile))
    {
        json_t* entry = provider_entry(json_text(profile, "base_url"), json_text(profile, "protocol"));
        if (entry && !json_object_get(entry, "max_tokens"))
        {
            limit = 0;
        }
        json_decref(entry);
    }
    return limit;
}
