#include "server/oidc.h"
#include "integrations/http.h"

#include <openssl/core_names.h>
#include <openssl/evp.h>
#include <openssl/param_build.h>
#include <openssl/rsa.h>

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum
{
    MAX_TOKEN = 16384,
    MAX_JWKS = 65536
};

json_t* oidc_challenge(struct api_request* r)
{
    if (json_object_size(r->body))
    {
        return api_error(r, 400, "unexpected_challenge_fields");
    }

    char nonce[65];
    char digest[65];
    if (!api_random(nonce) || !api_digest(nonce, digest))
    {
        return NULL;
    }

    json_t* stored = api_query(r->db, "SELECT to_json(oidc_offer($1))", 1, (const char*[]){digest});
    if (!stored)
    {
        return NULL;
    }

    bool accepted = json_is_true(stored);
    json_decref(stored);
    if (!accepted)
    {
        return api_error(r, 429, "challenge_limit");
    }

    return json_pack("{s:s,s:s,s:i}", "nonce", nonce, "client_id", getenv("TELEGRAM_BOT_ID"), "expires_in", 300);
}

static bool equals(json_t* data, const char* field, const char* expected)
{
    const char* value = api_string(data, field);
    return value && expected && !strcmp(value, expected);
}

// JWS uses unpadded base64url. Reject alternate spellings of the final byte.
static unsigned char* decode(const char* segment, size_t length, int* size)
{
    static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    if (!segment || !length || length > MAX_TOKEN || length % 4 == 1)
    {
        return NULL;
    }

    size_t padding = (4 - length % 4) % 4;
    unsigned char* encoded = malloc(length + padding);
    unsigned char* decoded = malloc(length + padding);
    if (!encoded || !decoded)
    {
        free(encoded);
        free(decoded);
        return NULL;
    }

    for (size_t i = 0; i < length; i++)
    {
        const char* digit = strchr(alphabet, segment[i]);
        if (!digit || !*digit || (i + 1 == length && ((digit - alphabet) & ((1 << (padding * 2)) - 1))))
        {
            free(encoded);
            free(decoded);
            return NULL;
        }

        encoded[i] = (unsigned char)segment[i];
        if (segment[i] == '-')
        {
            encoded[i] = '+';
        }
        else if (segment[i] == '_')
        {
            encoded[i] = '/';
        }
    }

    memset(encoded + length, '=', padding);
    int bytes = EVP_DecodeBlock(decoded, encoded, (int)(length + padding));
    free(encoded);
    if (bytes <= (int)padding)
    {
        free(decoded);
        return NULL;
    }

    *size = bytes - (int)padding;
    return decoded;
}

static json_t* decode_object(const char* segment, size_t length)
{
    int size;
    unsigned char* data = decode(segment, length, &size);
    json_t* object = data ? json_loadb((char*)data, (size_t)size, JSON_REJECT_DUPLICATES, NULL) : NULL;
    free(data);
    if (!json_is_object(object))
    {
        json_decref(object);
        return NULL;
    }

    return object;
}

static json_t* fetch_keys(void)
{
    struct http_request request = {
        .url = api_demo() ? "http://oidc:8103/jwks" : "https://oauth.telegram.org/.well-known/jwks.json",
        .get = true,
        .public_https = !api_demo(),
        .json_limit = MAX_JWKS};
    struct http_response response = http_post(&request);
    free(response.download);

    json_t* keys = json_object_get(response.body, "keys");
    json_t* result = NULL;
    if (!response.transport_error && !response.invalid && response.status == 200 &&
        json_array_size(keys) > 0 && json_array_size(keys) <= 64)
    {
        result = json_incref(keys);
    }

    json_decref(response.body);
    return result;
}

static json_t* select_key(json_t* keys, const char* kid)
{
    json_t* found = NULL;
    size_t index;
    json_t* key;
    json_array_foreach(keys, index, key)
    {
        if (equals(key, "kid", kid))
        {
            if (found)
            {
                return NULL;
            }
            found = key;
        }
    }

    json_t* ops = json_object_get(found, "key_ops");
    if (!equals(found, "kty", "RSA") || !equals(found, "alg", "RS256") ||
        (json_object_get(found, "use") && !equals(found, "use", "sig")) ||
        (ops && (json_array_size(ops) != 1 || !json_is_string(json_array_get(ops, 0)) ||
                 strcmp(json_string_value(json_array_get(ops, 0)), "verify"))))
    {
        return NULL;
    }

    return json_deep_copy(found);
}

static json_t* signing_key(const char* kid)
{
    // One refresh in flight. Unknown key IDs cannot force per-request fetches.
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static json_t* keys;
    static time_t expires;
    static time_t retry;
    static bool fetching;
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) || pthread_mutex_lock(&lock))
    {
        return NULL;
    }

    json_t* key = now.tv_sec < expires ? select_key(keys, kid) : NULL;
    if (key || fetching || now.tv_sec < retry)
    {
        pthread_mutex_unlock(&lock);
        return key;
    }

    fetching = true;
    retry = now.tv_sec + 15;
    pthread_mutex_unlock(&lock);

    json_t* fresh = fetch_keys();
    if (pthread_mutex_lock(&lock))
    {
        json_decref(fresh);
        return NULL;
    }

    fetching = false;
    if (fresh)
    {
        json_decref(keys);
        keys = fresh;
        expires = now.tv_sec + 300;
        key = select_key(keys, kid);
    }

    pthread_mutex_unlock(&lock);
    return key;
}

static BIGNUM* public_parameter(json_t* key, const char* name, size_t limit)
{
    const char* value = api_string(key, name);
    if (!value || strlen(value) > limit)
    {
        return NULL;
    }

    int length;
    unsigned char* raw = decode(value, strlen(value), &length);
    BIGNUM* number = raw && raw[0] ? BN_bin2bn(raw, length, NULL) : NULL;
    free(raw);
    return number;
}

static EVP_PKEY* import_key(json_t* key)
{
    BIGNUM* n = public_parameter(key, "n", 1366);
    BIGNUM* e = public_parameter(key, "e", 12);
    OSSL_PARAM_BLD* builder = OSSL_PARAM_BLD_new();
    OSSL_PARAM* params = NULL;
    EVP_PKEY_CTX* ctx = EVP_PKEY_CTX_new_from_name(NULL, "RSA", NULL);
    EVP_PKEY* pub = NULL;
    if (ctx && n && BN_num_bits(n) >= 2048 && e && builder &&
        OSSL_PARAM_BLD_push_BN(builder, OSSL_PKEY_PARAM_RSA_N, n) &&
        OSSL_PARAM_BLD_push_BN(builder, OSSL_PKEY_PARAM_RSA_E, e))
    {
        params = OSSL_PARAM_BLD_to_param(builder);
        if (!params || EVP_PKEY_fromdata_init(ctx) != 1 ||
            EVP_PKEY_fromdata(ctx, &pub, EVP_PKEY_PUBLIC_KEY, params) != 1)
        {
            EVP_PKEY_free(pub);
            pub = NULL;
        }
    }

    EVP_PKEY_CTX_free(ctx);
    OSSL_PARAM_free(params);
    OSSL_PARAM_BLD_free(builder);
    BN_free(e);
    BN_free(n);
    return pub;
}

static bool verify_signature(const char* token, const char* boundary, json_t* header)
{
    const char* kid = api_string(header, "kid");
    if (!kid || !*kid || strlen(kid) > 128 || !equals(header, "alg", "RS256") ||
        (json_object_get(header, "typ") && !equals(header, "typ", "JWT")) ||
        json_object_get(header, "crit") || json_object_get(header, "b64") ||
        json_object_get(header, "jku") || json_object_get(header, "jwk") || json_object_get(header, "x5u"))
    {
        return false;
    }

    int size = 0;
    unsigned char* signature = decode(boundary + 1, strlen(boundary + 1), &size);
    if (!signature || size < 256 || size > 1024)
    {
        free(signature);
        return false;
    }

    json_t* jwk = signing_key(kid);
    EVP_PKEY* key = jwk ? import_key(jwk) : NULL;
    json_decref(jwk);
    EVP_MD_CTX* context = EVP_MD_CTX_new();
    EVP_PKEY_CTX* verify = NULL;
    bool ok = key && EVP_PKEY_get_size(key) == size && context &&
              EVP_DigestVerifyInit(context, &verify, EVP_sha256(), NULL, key) == 1 &&
              EVP_PKEY_CTX_set_rsa_padding(verify, RSA_PKCS1_PADDING) == 1 &&
              EVP_DigestVerify(context, signature, (size_t)size, (const unsigned char*)token, (size_t)(boundary - token)) == 1;
    EVP_MD_CTX_free(context);
    EVP_PKEY_free(key);
    free(signature);
    return ok;
}

static bool consume_challenge(PGconn* db, json_t* claims)
{
    const char* nonce = api_string(claims, "nonce");
    const char* subject = api_string(claims, "sub");
    json_int_t now = time(NULL);
    json_int_t issued = json_integer_value(json_object_get(claims, "iat"));
    json_int_t expires = json_integer_value(json_object_get(claims, "exp"));
    if (now <= 0 || issued < now - 300 || issued > now + 30 || expires <= now || expires <= issued ||
        !equals(claims, "iss", "https://oauth.telegram.org") || !equals(claims, "aud", getenv("TELEGRAM_BOT_ID")) ||
        !subject || !*subject || strlen(subject) > 255 || !nonce || strlen(nonce) != 64 ||
        strspn(nonce, "0123456789abcdef") != 64 || json_integer_value(json_object_get(claims, "id")) <= 0)
    {
        return false;
    }

    char digest[65];
    char stamp[32];
    int written = snprintf(stamp, sizeof(stamp), "%" JSON_INTEGER_FORMAT, issued);
    if (written <= 0 || (size_t)written >= sizeof(stamp) || !api_digest(nonce, digest))
    {
        return false;
    }

    // DELETE ... RETURNING is the single winner under concurrent submissions.
    json_t* used = api_query(db,
                             "DELETE FROM oidc_challenges WHERE digest=$1 AND expires_at>clock_timestamp() "
                             "AND issued_at<=to_timestamp($2::bigint+30) RETURNING 'true'",
                             2, (const char*[]){digest, stamp});
    bool ok = json_is_true(used);
    json_decref(used);
    return ok;
}

json_t* oidc_user(struct api_request* r, char proof[65])
{
    const char* token = api_string(r->body, "id_token");
    if (!token || json_object_size(r->body) != 1 || strlen(token) > MAX_TOKEN)
    {
        return NULL;
    }

    const char* first = strchr(token, '.');
    const char* last = first ? strchr(first + 1, '.') : NULL;
    if (!last || first == token || first + 1 == last || strchr(last + 1, '.'))
    {
        return NULL;
    }

    json_t* header = decode_object(token, (size_t)(first - token));
    bool ok = header && verify_signature(token, last, header);
    json_decref(header);
    if (!ok || !api_digest(token, proof))
    {
        return NULL;
    }

    json_t* claims = decode_object(first + 1, (size_t)(last - first - 1));
    json_t* user = NULL;
    if (claims && consume_challenge(r->db, claims))
    {
        const char* name = api_string(claims, "given_name");
        const char* username = api_string(claims, "preferred_username");
        const char* picture = api_string(claims, "picture");
        if (!name)
        {
            name = api_string(claims, "name");
        }

        user = json_pack("{s:O,s:s?,s:s?,s:s?}", "id", json_object_get(claims, "id"),
                         "first_name", name, "username", username, "photo_url", picture);
    }

    json_decref(claims);
    return user;
}
