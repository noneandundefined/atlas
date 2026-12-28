#include "providers/tooken.h"
#include "providers/local.h"
#include "providers/policy.h"

#include "storage/seal.h"

#include <openssl/crypto.h>
#include <stdlib.h>
#include <string.h>

enum
{
    MAX_KEY = 1024
};

bool tooken_enabled(void)
{
    const char* setting = getenv("ATLAS_TOOKEN_IMPORT");
    return setting && !strcmp(setting, "true");
}

bool tooken_chat_profile(const json_t* profile)
{
    return tooken_enabled() && provider_direct() &&
           !strcmp(json_text(profile, "base_url"), "https://tooken.club/v1") &&
           !strcmp(json_text(profile, "protocol"), "chat_completions") &&
           !strcmp(json_text(profile, "auth"), "bearer") &&
           !strcmp(json_text(profile, "method"), "chat/completions") &&
           !strcmp(json_text(profile, "models_method"), "models") &&
           !json_is_true(json_object_get(profile, "local"));
}

// Never change the stored chat profile or grant its model access to photos.
// The temporary profile cannot carry user-defined endpoints or headers.
static json_t* vision_settings(const char* ref)
{
    if (!*ref)
    {
        return NULL;
    }

    return json_pack("{s:s,s:s,s:s,s:s,s:s,s:s,s:s,s:b,s:b,s:{s:b,s:b}}",
                     "base_url", "https://tooken.club/v1", "protocol", "responses",
                     "method", "responses", "models_method", "models", "auth", "bearer",
                     "model", "gpt-6.1-terra", "secret_ref", ref,
                     "stream", 0, "vision", 1, "capabilities", "vision", 1, "stream", 0);
}

json_t* tooken_vision_profile(const json_t* analytics)
{
    if (!tooken_chat_profile(analytics) || !provider_permitted(analytics))
    {
        return NULL;
    }

    return vision_settings(json_text(analytics, "secret_ref"));
}

bool tooken_vision_permitted(const json_t* profile)
{
    if (!tooken_enabled() || !provider_direct() || strcmp(json_text(profile, "protocol"), "responses") ||
        strcmp(json_text(profile, "base_url"), "https://tooken.club/v1"))
    {
        return false;
    }

    json_t* entry = provider_entry("https://tooken.club/v1", "chat_completions");
    json_t* expected = tooken_chat_profile(entry) ? vision_settings(json_text(profile, "secret_ref")) : NULL;
    bool ok = expected && json_equal(expected, profile);
    json_decref(expected);
    json_decref(entry);
    return ok;
}

bool tooken_profile(const json_t* profile)
{
    return tooken_chat_profile(profile) || tooken_vision_permitted(profile);
}

json_t* tooken_models(void)
{
    const char* path = getenv("ATLAS_MODEL_PRICES");
    json_t* rates = path && *path ? json_load_file(path, JSON_REJECT_DUPLICATES, NULL) : NULL;
    json_t* models = json_array();
    size_t i;
    json_t* rate;

    json_array_foreach(rates, i, rate)
    {
        if (!strcmp(json_text(rate, "base_url"), "https://tooken.club/v1") &&
            !json_object_get(rate, "image_microusd") &&
            *json_text(rate, "model") && json_array_append(models, json_object_get(rate, "model")))
        {
            json_decref(models);
            models = NULL;
            break;
        }
    }

    json_decref(rates);
    return models;
}

static bool transform(bool encrypt, unsigned char* sealed, unsigned char* plain, int length)
{
    return length >= 16 && seal_transform("https://tooken.club/v1", encrypt, sealed, plain, length, MAX_KEY);
}

static bool valid_key(const char* text, size_t size)
{
    const char* alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
    return size >= 16 && size <= MAX_KEY && !strncmp(text, "tc_live_", 8) &&
           strspn(text, alphabet) == size;
}

bool tooken_receive(PGconn* db, const json_t* event, const json_t* context, const char* queue_limit)
{
    if (!db || !tooken_enabled() || strcmp(json_text(context, "action"), "tooken_input"))
    {
        return false;
    }

    const char* text = json_text(event, "text");
    size_t size = json_string_length(json_object_get(event, "text"));
    const char* state = "invalid";
    unsigned char sealed[SEAL_HEADER + MAX_KEY + 16];
    int bytes = 0;

    if (!strcmp(text, "/cancel"))
    {
        state = "cancelled";
    }
    else if (!strcmp(json_text(event, "kind"), "text") && valid_key(text, size))
    {
        unsigned char plain[MAX_KEY];
        memcpy(plain, text, size);
        bool ok = transform(true, sealed, plain, (int)size);
        OPENSSL_cleanse(plain, sizeof(plain));
        state = ok ? "saved" : "unavailable";
        bytes = ok ? SEAL_HEADER + (int)size : 0;
    }

    json_t* receipt = json_pack("{s:O,s:O,s:O,s:s,s:s,s:O}", "update_id", json_object_get(event, "update_id"),
                                "topic_id", json_object_get(event, "topic_id"), "message_id", json_object_get(event, "message_id"),
                                "kind", "text", "tooken_key", state, "tooken_menu", json_object_get(context, "id"));
    char* encoded = receipt ? json_dumps(receipt, JSON_COMPACT) : NULL;
    json_decref(receipt);
    char* prompt = json_dumps(json_object_get(context, "id"), JSON_ENCODE_ANY);
    if (!encoded || !prompt)
    {
        free(encoded);
        free(prompt);
        return false;
    }

    const char* args[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID"), encoded, queue_limit,
                          prompt, bytes ? (const char*)sealed : NULL};
    int lengths[] = {0, 0, 0, 0, 0, bytes};
    int formats[] = {0, 0, 0, 0, 0, 1};
    PGresult* result = PQexecParams(db, "SELECT accept_tooken($1,$2,$3,$4,$5,$6::bytea)",
                                    6, NULL, args, lengths, formats, 0);
    bool ok = result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1;
    PQclear(result);
    free(encoded);
    free(prompt);
    return ok;
}

bool tooken_credentials(const json_t* profile, json_t* items, char* secret)
{
    if (!tooken_profile(profile))
    {
        return false;
    }

    const char* names[] = {"connect_timeout", "options", NULL};
    const char* settings[] = {"2", "-c statement_timeout=2500", NULL};
    PGconn* db = PQconnectdbParams(names, settings, 0);
    if (!db || PQstatus(db) != CONNECTION_OK)
    {
        PQfinish(db);
        return false;
    }

    const char* args[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID"), json_text(profile, "secret_ref")};
    const char* lookup = "SELECT sealed FROM tooken_keys WHERE bot_id=$1 AND owner_id=$2 AND secret_ref::text=$3";
    const char* list = "SELECT secret_ref::text FROM tooken_keys WHERE bot_id=$1 AND owner_id=$2";
    PGresult* result = PQexecParams(db, secret ? lookup : list, secret ? 3 : 2, NULL, args, NULL, NULL, secret ? 1 : 0);
    PQfinish(db);
    bool ok = result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1;
    if (ok && secret)
    {
        int length = PQgetlength(result, 0, 0) - SEAL_HEADER;
        unsigned char* sealed = (unsigned char*)PQgetvalue(result, 0, 0);
        ok = transform(false, sealed, (unsigned char*)secret, length);
        if (ok)
        {
            secret[length] = 0;
            ok = valid_key(secret, (size_t)length);
        }
    }
    else if (ok)
    {
        json_t* item = json_pack("{s:s,s:s,s:b}", "label", "Tooken Club · из чата",
                                 "secret_ref", PQgetvalue(result, 0, 0), "stored", 1);
        ok = item && !json_array_append_new(items, item);
    }

    PQclear(result);
    return ok;
}
