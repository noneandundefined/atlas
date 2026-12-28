#include "server/api.h"
#include "server/oidc.h"
#include "server/login_code.h"

#include <curl/curl.h>
#include <openssl/crypto.h>
#include <openssl/hmac.h>

#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static char token[256];
static bool demo;

bool api_demo(void)
{
    return demo;
}

const char* api_bot_token(void)
{
    return token;
}

static bool positive_id(const char* id)
{
    if (!id || !*id || *id == '0' || id[strspn(id, "0123456789")])
    {
        return false;
    }

    errno = 0;
    intmax_t value = strtoimax(id, NULL, 10);
    return !errno && value > 0 && value <= INT64_MAX;
}

bool api_configure(bool need_bot)
{
    const char* mode = getenv("ATLAS_ENV");
    const char* bot = getenv("TELEGRAM_BOT_ID");
    const char* owner = getenv("OWNER_TELEGRAM_ID");
    if (!positive_id(owner) || !positive_id(bot) || !mode ||
        (strcmp(mode, "demo") && strcmp(mode, "private")))
    {
        return false;
    }

    demo = !strcmp(mode, "demo");
    if (!need_bot)
    {
        return true;
    }

    FILE* file = fopen(demo ? "/run/atlas-bot/telegram" : "/run/secrets/telegram", "r");
    if (!file)
    {
        return false;
    }

    size_t n = fread(token, 1, sizeof(token), file);
    bool ok = !ferror(file) && n < sizeof(token);
    fclose(file);
    if (!ok)
    {
        return false;
    }

    token[strcspn(token, "\r\n")] = 0;
    size_t prefix = strlen(bot);
    return !strncmp(token, bot, prefix) && token[prefix] == ':' &&
           strlen(token + prefix + 1) >= 16 &&
           !token[prefix + 1 + strspn(token + prefix + 1, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")];
}

static bool add_field(json_t* fields, const char* name, const char* value)
{
    if (!name || !*name || strlen(name) > 64 || name[strspn(name, "abcdefghijklmnopqrstuvwxyz0123456789_")] ||
        !value || strpbrk(value, "\r\n") || json_object_get(fields, name) || json_object_size(fields) >= 32)
    {
        return false;
    }

    return json_object_set_new(fields, name, json_string(value)) == 0;
}

static bool decode_init_data(json_t* fields, const char* value)
{
    if (!value || !*value || strlen(value) > 16384)
    {
        return false;
    }

    char* encoded = strdup(value);
    if (!encoded)
    {
        return false;
    }

    for (char* p = encoded; *p; p++)
    {
        if (*p == '+')
        {
            *p = ' ';
        }
    }

    bool ok = true;
    char* next = encoded;
    while (ok && next)
    {
        char* pair = next;
        next = strchr(pair, '&');
        if (next)
        {
            *next++ = '\0';
        }

        char* split = strchr(pair, '=');
        if (!split)
        {
            ok = false;
            break;
        }

        *split++ = 0;
        int n = 0;
        char* decoded = curl_easy_unescape(NULL, split, 0, &n);
        ok = decoded && strlen(decoded) == (size_t)n && add_field(fields, pair, decoded);
        curl_free(decoded);
    }

    free(encoded);
    return ok;
}

static bool widget_data(json_t* fields, json_t* body)
{
    const char* name;
    json_t* value;
    json_object_foreach(body, name, value)
    {
        char number[32];
        const char* raw = json_string_value(value);
        if (json_is_integer(value))
        {
            int n = snprintf(number, sizeof(number), "%" JSON_INTEGER_FORMAT, json_integer_value(value));
            if (n <= 0 || (size_t)n >= sizeof(number))
            {
                return false;
            }
            raw = number;
        }

        if (!add_field(fields, name, raw))
        {
            return false;
        }
    }

    return true;
}

static int order(const void* a, const void* b)
{
    return strcmp(*(const char* const*)a, *(const char* const*)b);
}

static bool verify(json_t* fields, bool mini)
{
    const char* hash = api_string(fields, "hash");
    const char* date = api_string(fields, "auth_date");
    if (!hash || strlen(hash) != 64 || hash[strspn(hash, "0123456789abcdef")] || !positive_id(date))
    {
        return false;
    }

    int64_t now = time(NULL);
    int64_t issued = strtoll(date, NULL, 10);
    if (issued < now - 300 || issued > now + 30)
    {
        return false;
    }

    const char* keys[32];
    size_t count = 0;
    const char* name;
    json_t* field;
    json_object_foreach(fields, name, field)
    {
        if (strcmp(name, "hash"))
        {
            keys[count++] = name;
        }
    }

    qsort(keys, count, sizeof(*keys), order);
    char check[16385];
    size_t used = 0;
    for (size_t i = 0; i < count; i++)
    {
        int n = snprintf(check + used, sizeof(check) - used, "%s%s=%s",
                         i ? "\n" : "", keys[i], api_string(fields, keys[i]));
        if (n < 0 || (size_t)n >= sizeof(check) - used)
        {
            return false;
        }
        used += (size_t)n;
    }

    unsigned char key[32];
    unsigned char signature[32];
    unsigned char expected[32];
    for (size_t i = 0; i < 32; i++)
    {
        char byte[3] = {hash[i * 2], hash[i * 2 + 1], 0};
        expected[i] = (unsigned char)strtol(byte, NULL, 16);
    }

    bool ok = mini ? HMAC(EVP_sha256(), "WebAppData", 10, (unsigned char*)token, strlen(token), key, NULL) != NULL
                   : EVP_Digest(token, strlen(token), key, NULL, EVP_sha256(), NULL) == 1;
    ok = ok && HMAC(EVP_sha256(), key, 32, (unsigned char*)check, used, signature, NULL) &&
         !CRYPTO_memcmp(signature, expected, 32);
    OPENSSL_cleanse(key, sizeof(key));
    return ok;
}

static json_t* issue(struct api_request* r, json_t* user, const char* proof)
{
    char session[65];
    char digest[65];
    if (!api_random(session) || !api_digest(session, digest))
    {
        return NULL;
    }

    const char* avatar = api_string(user, "photo_url");
    if (avatar && strncmp(avatar, "https://", 8))
    {
        avatar = NULL;
    }

    const char* args[] = {digest, proof, r->mini ? "true" : "false", api_string(user, "first_name"),
                          api_string(user, "username"), avatar};
    json_t* result = api_query(r->db,
                               "WITH issued AS (INSERT INTO sessions(digest,proof,mini,expires_at) "
                               "VALUES($1,$2,$3,now()+interval '8 hours') ON CONFLICT DO NOTHING RETURNING expires_at) "
                               "UPDATE installation SET telegram_name=$4,telegram_username=$5,telegram_avatar=$6 FROM issued "
                               "RETURNING jsonb_build_object('expires_at',issued.expires_at,'mini',$3::boolean)",
                               6, args);

    if (json_is_null(result))
    {
        return api_error(r, 409, "login_replayed");
    }
    if (!result || json_object_set_new(result, "token", json_string(session)))
    {
        json_decref(result);
        return NULL;
    }

    OPENSSL_cleanse(session, sizeof(session));
    return result;
}

static json_t* oidc_login(struct api_request* r)
{
    char proof[65];
    json_t* user = oidc_user(r, proof);
    if (!user)
    {
        return api_error(r, 401, "invalid_telegram_login");
    }

    json_int_t id = json_integer_value(json_object_get(user, "id"));
    bool allowed = id == strtoll(getenv("OWNER_TELEGRAM_ID"), NULL, 10);
    json_t* answer = allowed ? issue(r, user, proof) : api_error(r, 403, "owner_only");
    json_decref(user);
    return answer;
}

json_t* api_login(struct api_request* r)
{
    if (!strcmp(r->path, "/api/v1/auth/code/request") || !strcmp(r->path, "/api/v1/auth/code/verify"))
    {
        return login_code_handle(r);
    }

    if (!strcmp(r->path, "/api/v1/auth/challenge"))
    {
        if (login_code_enabled())
        {
            if (json_object_size(r->body))
            {
                return api_error(r, 400, "unexpected_challenge_fields");
            }

            return json_pack("{s:s}", "method", "telegram_code");
        }

        return oidc_challenge(r);
    }

    if (!strcmp(r->path, "/api/v1/auth/oidc"))
    {
        return oidc_login(r);
    }

    r->mini = !strcmp(r->path, "/api/v1/auth/mini");
    json_t* fields = json_object();
    bool ok = fields && (r->mini ? decode_init_data(fields, api_string(r->body, "initData"))
                                 : widget_data(fields, r->body));
    if (!ok || !verify(fields, r->mini))
    {
        json_decref(fields);
        return api_error(r, 401, "invalid_telegram_login");
    }

    const char* data = api_string(fields, "user");
    json_t* user = r->mini ? (data ? json_loads(data, JSON_REJECT_DUPLICATES, NULL) : NULL)
                           : json_incref(fields);
    const char* owner = getenv("OWNER_TELEGRAM_ID");
    const char* id = api_string(user, "id");
    bool allowed = r->mini ? json_integer_value(json_object_get(user, "id")) == strtoll(owner, NULL, 10)
                           : id && !strcmp(id, owner);
    char proof[65];
    json_t* answer = allowed && api_digest(api_string(fields, "hash"), proof)
                         ? issue(r, user, proof)
                         : api_error(r, 403, "owner_only");
    json_decref(user);
    json_decref(fields);
    return answer;
}

bool api_session(struct api_request* r, const char* authorization)
{
    if (!authorization || strncmp(authorization, "Bearer ", 7) || strlen(authorization + 7) != 64)
    {
        return false;
    }

    char digest[65];
    if (!api_digest(authorization + 7, digest))
    {
        return false;
    }

    json_t* mini = api_query(r->db,
                             "SELECT to_json(mini) FROM sessions WHERE digest=$1 AND NOT revoked AND expires_at>now()",
                             1, (const char*[]){digest});
    r->mini = json_is_true(mini);
    bool ok = json_is_boolean(mini);
    json_decref(mini);
    r->session = authorization + 7;
    return ok;
}
