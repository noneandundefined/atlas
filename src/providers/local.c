#include "providers/local.h"
#include "providers/protocol.h"
#include "providers/policy.h"
#include "providers/budget.h"

#include <openssl/crypto.h>

#include <curl/curl.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

const char* json_text(const json_t* object, const char* field)
{
    const char* value = json_string_value(json_object_get(object, field));
    return value ? value : "";
}

static json_t* read_vault(void)
{
    const char* path = getenv("ATLAS_KEY_FILE");

    if (!path)
    {
        return json_array();
    }

    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);

    if (fd < 0)
    {
        return json_array();
    }

    struct stat info;
    json_t* items = NULL;

    if (!fstat(fd, &info) && S_ISREG(info.st_mode) && !(info.st_mode & 0077) &&
        info.st_uid == geteuid() && info.st_size <= 1024 * 1024)
    {
        items = json_loadfd(fd, JSON_REJECT_DUPLICATES, NULL);
    }

    close(fd);
    return items;
}

static bool credential_file(const char* name, char secret[1026])
{
    const char* root = getenv("ATLAS_CREDENTIALS_DIR");
    if (!root || *root != '/' || !*name || strlen(name) > 64 ||
        strspn(name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") != strlen(name))
    {
        return false;
    }

    int dir = open(root, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (dir < 0)
    {
        return false;
    }

    int fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    close(dir);
    if (fd < 0)
    {
        return false;
    }

    struct stat info;
    bool ok = !fstat(fd, &info) && S_ISREG(info.st_mode) && info.st_uid == geteuid() &&
              !(info.st_mode & 0077) && info.st_size > 0 && info.st_size <= 1025 &&
              read(fd, secret, 1026) == info.st_size;
    close(fd);
    if (!ok)
    {
        return false;
    }

    size_t n = (size_t)info.st_size;
    if (secret[n - 1] == '\n')
    {
        n--;
    }

    secret[n] = 0;
    for (size_t i = 0; i < n; i++)
    {
        if (secret[i] < '!' || secret[i] > '~')
        {
            return false;
        }
    }

    return n && n <= 1024;
}

// The vault only supplies labels and references outside this adapter. A demo
// reference cannot be used by the direct transport, even after reconfiguration.
static json_t* credentials(const json_t* profile, char* secret)
{
    const char* base = json_text(profile, "base_url");
    const char* ref = json_text(profile, "secret_ref");
    bool direct = provider_direct();
    if (!provider_permitted(profile))
    {
        return NULL;
    }

    if (direct && !strcmp(json_text(profile, "auth"), "none"))
    {
        if (secret && strcmp(ref, "local-anonymous"))
        {
            return NULL;
        }

        return json_pack("[{s:s,s:s}]", "label", "Без ключа", "secret_ref", "local-anonymous");
    }

    json_t* result = json_array();
    json_t* catalog = local_catalog();
    json_t* vault = read_vault();
    bool valid = !secret;
    if (!result || !catalog || !json_is_array(vault))
    {
        goto fail;
    }

    size_t index;
    json_t* entry;
    json_array_foreach(catalog, index, entry)
    {
        if (!direct && !strcmp(json_text(entry, "base_url"), base))
        {
            json_t* item = json_pack("{s:s,s:s,s:s,s:b}", "base_url", base,
                                     "secret_ref", "fixture-default", "label", "Демонстрационный ключ",
                                     "demo", 1);
            if (!item || json_array_append_new(vault, item))
            {
                goto fail;
            }
            break;
        }
    }

    json_array_foreach(vault, index, entry)
    {
        const char* id = json_text(entry, "secret_ref");
        const char* label = json_text(entry, "label");
        const char* file = json_text(entry, "credential");
        bool demo = json_is_true(json_object_get(entry, "demo")) ||
                    !strcmp(json_text(entry, "secret"), "atlas-local-fixture");
        if (strcmp(json_text(entry, "base_url"), base) || !*id || !*label ||
            (direct ? !*file || demo : !demo))
        {
            continue;
        }

        if (secret && !strcmp(ref, id))
        {
            if (direct)
            {
                valid = credential_file(file, secret);
            }
            else
            {
                memcpy(secret, "atlas-local-fixture", sizeof("atlas-local-fixture"));
                valid = true;
            }
        }

        json_t* item = json_pack("{s:s,s:s}", "label", label, "secret_ref", id);
        if (!item || json_array_append_new(result, item))
        {
            goto fail;
        }
    }

    if (!valid)
    {
        goto fail;
    }

    json_decref(vault);
    json_decref(catalog);
    return result;

fail:
    json_decref(vault);
    json_decref(catalog);
    json_decref(result);
    return NULL;
}

json_t* provider_keys(const json_t* profile)
{
    return credentials(profile, NULL);
}

static struct http_response send_request(const json_t* profile, struct http_request* request, bool list)
{
    struct http_response response = {.status = 401};
    char secret[1026] = {0};
    char authorization[1120] = {0};
    json_t* keys = credentials(profile, secret);
    if (!keys)
    {
        goto cleanup;
    }

    bool direct = provider_direct();
    const char* auth = json_text(profile, "auth");
    const char* protocol = json_text(profile, "protocol");
    const char* header = json_text(profile, "header");
    if (!direct)
    {
        header = "";
        if (!list && !strcmp(protocol, "gemini"))
        {
            header = "x-goog-api-key";
        }
        else if (!list && !strcmp(protocol, "anthropic"))
        {
            header = "x-api-key";
        }

        auth = *header ? "header" : "bearer";
    }

    if (*secret)
    {
        const char* name = !strcmp(auth, "header") ? header : "Authorization";
        const char* prefix = !strcmp(auth, "header") ? "" : "Bearer ";
        int n = snprintf(authorization, sizeof(authorization), "%s: %s%s", name, prefix, secret);
        if (n <= 0 || (size_t)n >= sizeof(authorization))
        {
            goto cleanup;
        }

        request->authorization = authorization;
    }

    if (direct)
    {
        request->public_https = !json_is_true(json_object_get(profile, "local"));
        request->headers = json_object_get(profile, "headers");
        const char* ca = getenv("ATLAS_PROVIDER_CA");
        request->ca_file = ca && *ca ? ca : NULL;
    }

    if (!strcmp(protocol, "anthropic") && !json_object_get(request->headers, "anthropic-version"))
    {
        request->extra_header = "anthropic-version: 2023-06-01";
    }

    response = http_post(request);

cleanup:
    OPENSSL_cleanse(secret, sizeof(secret));
    OPENSSL_cleanse(authorization, sizeof(authorization));
    json_decref(keys);
    return response;
}

json_t* provider_models(const json_t* profile)
{
    bool direct = provider_direct();
    json_t* url = direct ? json_sprintf("%s/%s", json_text(profile, "base_url"), json_text(profile, "models_method")) : json_string("http://emulator:8090/models");
    if (!url || !provider_permitted(profile))
    {
        json_decref(url);
        return json_array();
    }

    json_t* entry = direct ? NULL : provider_entry(json_text(profile, "base_url"), json_text(profile, "protocol"));
    json_t* body = direct ? NULL : json_pack("{s:s}", "name", json_text(entry, "name"));
    json_decref(entry);
    struct http_request request = {.url = json_string_value(url), .body = body, .get = direct};
    struct http_response response = send_request(profile, &request, true);
    bool gemini = !strcmp(json_text(profile, "protocol"), "gemini");
    json_t* models = json_object_get(response.body, direct && !gemini ? "data" : "models");
    json_t* result = json_array();
    if (response.status == 200 && !json_object_get(response.body, "error"))
    {
        size_t index;
        json_t* item;
        json_array_foreach(models, index, item)
        {
            const char* id = direct ? json_text(item, gemini ? "name" : "id") : json_string_value(item);
            if (id && gemini && !strncmp(id, "models/", 7))
            {
                id += 7;
            }

            if (id && *id && strlen(id) <= 160 && !strpbrk(id, "\r\n\t?#@ ") &&
                json_array_append_new(result, json_string(id)))
            {
                json_decref(result);
                result = NULL;
                break;
            }
        }
    }

    json_decref(url);
    json_decref(response.body);
    json_decref(body);
    return result;
}

static json_t* capabilities(const json_t* profile, const json_t* response)
{
    // The local service declares its streaming mode in the neutral probe.
    // Only the adapter decides which features it can expose to the caller.
    json_t* streaming = provider_direct() ? json_object_get(profile, "stream") : json_object_get(response, "atlas_streaming");
    if (!json_is_boolean(streaming))
    {
        streaming = json_null();
    }

    bool tools = provider_direct() ? json_is_true(json_object_get(profile, "tools")) : json_is_true(json_object_get(response, "atlas_tools"));
    return json_pack("{s:b,s:O,s:b,s:n,s:n,s:n,s:n}",
                     "chat", 1, "stream", streaming, "tools", tools,
                     "json_schema", "vision", "images", "audio");
}

static const char* generate(const json_t* profile, const char* text, const struct http_request* stream,
                            json_t** features, struct provider_turn* turn)
{
    if (!provider_permitted(profile))
    {
        return "address";
    }

    json_t* known = json_object_get(profile, "capabilities");
    bool tools = turn && json_array_size(turn->tools);
    if (tools && !json_is_true(json_object_get(known, "tools")))
    {
        return "tools";
    }

    // Tool arguments are decoded only from a complete, validated response.
    bool streaming = stream && !tools && !json_is_false(json_object_get(known, "stream"));
    json_t* endpoint = protocol_url(profile, streaming);
    json_t* body = protocol_request(profile, text, streaming, turn ? turn->system : NULL, turn ? turn->tools : NULL);
    const char* url = json_string_value(endpoint);
    if (!provider_direct() && url)
    {
        const char* path = strchr(url + 8, '/');
        json_t* local = path ? json_sprintf("http://emulator:8090%s", path) : NULL;
        json_decref(endpoint);
        endpoint = local;
    }
    if (!body || !endpoint || (turn && !protocol_history(profile, body, turn->memory)))
    {
        json_decref(body);
        json_decref(endpoint);
        return "format";
    }

    struct model_budget budget;
    if (!budget_prepare(&budget, profile, body))
    {
        json_decref(body);
        json_decref(endpoint);
        return "budget";
    }

    struct http_request request = stream ? *stream : (struct http_request){0};
    if (!streaming)
    {
        request.chunk = NULL;
    }

    request.url = json_string_value(endpoint);
    request.body = body;
    request.decode = protocol_delta;
    request.usage = protocol_usage;
    request.profile = profile;

    struct http_response response = send_request(profile, &request, false);
    json_decref(endpoint);
    protocol_usage(profile, response.body, &response.input_tokens, &response.output_tokens);
    bool within_limit = budget_account(&budget, response.input_tokens, response.output_tokens);
    if (turn)
    {
        turn->input_tokens = response.input_tokens ? response.input_tokens : budget.input_limit;
        turn->output_tokens = response.output_tokens ? response.output_tokens : budget.output_limit;
        turn->cost_microusd = budget.cost;
        turn->estimated = budget.estimated;
    }

    const char* error = NULL;

    switch (response.status)
    {
    case 200:
        if (!within_limit)
        {
            error = "budget";
            break;
        }

        if (!streaming || response.body)
        {
            if (tools)
            {
                turn->call = protocol_tool(profile, response.body);
                if (turn->call)
                {
                    break;
                }
            }

            const char* answer = protocol_text(profile, response.body);
            if (!answer || !*answer || (stream && !stream->chunk(stream->context, answer)))
            {
                error = "format";
            }
            else if (features)
            {
                *features = capabilities(profile, response.body);
                if (!*features)
                {
                    error = "format";
                }
            }
        }
        else if (!response.complete || response.invalid)
        {
            error = "format";
        }
        break;
    case 400:
        error = "address";
        break;
    case 401:
        error = "key";
        break;
    case 403:
        error = "access";
        break;
    case 404:
        error = "model";
        break;
    case 429:
        error = "quota";
        break;
    default:
        if (response.transport_error == CURLE_PEER_FAILED_VERIFICATION ||
            response.transport_error == CURLE_SSL_CACERT_BADFILE)
        {
            error = "certificate";
        }
        else
        {
            error = response.invalid ? "format" : "network";
        }
        break;
    }

    json_decref(response.body);
    json_decref(body);
    return error;
}

json_t* provider_usage(const struct provider_turn* turn)
{
    return json_pack("{s:I,s:I,s:I,s:b}", "input", turn->input_tokens, "output", turn->output_tokens,
                     "microusd", turn->cost_microusd, "estimated", turn->estimated);
}

const char* provider_probe(json_t* profile)
{
    return provider_probe_metered(profile, NULL);
}

const char* provider_probe_metered(json_t* profile, struct provider_turn* turn)
{
    json_t* features = NULL;
    const char* error = generate(profile, provider_direct() ? "Reply with only pong" : "ping", NULL, &features, turn);
    if (error)
    {
        return error;
    }

    return json_object_set_new(profile, "capabilities", features) ? "format" : NULL;
}

const char* provider_generate(const json_t* profile, const char* text, const struct http_request* stream)
{
    return provider_turn(profile, text, stream, NULL);
}

const char* provider_turn(const json_t* profile, const char* text, const struct http_request* stream,
                          struct provider_turn* turn)
{
    if (!stream || !stream->chunk)
    {
        return "format";
    }

    return generate(profile, text, stream, NULL, turn);
}
