#include "server/login_code.h"
#include "integrations/http.h"

#include <openssl/crypto.h>
#include <openssl/hmac.h>
#include <openssl/rand.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum
{
    CODE_DIGITS = 8,
    CHALLENGE_LENGTH = 64
};

bool login_code_enabled(void)
{
    const char* setting = getenv("ATLAS_TELEGRAM_CODE_LOGIN");
    return setting && !strcmp(setting, "true");
}

static bool generate_code(char code[CODE_DIGITS + 1])
{
    size_t written = 0;
    while (written < CODE_DIGITS)
    {
        unsigned char bytes[CODE_DIGITS];
        if (RAND_priv_bytes(bytes, sizeof(bytes)) != 1)
        {
            return false;
        }

        for (size_t i = 0; i < sizeof(bytes) && written < CODE_DIGITS; i++)
        {
            // Discard the incomplete group so each decimal digit is equally likely.
            if (bytes[i] < 250)
            {
                code[written++] = (char)('0' + bytes[i] % 10);
            }
        }

        OPENSSL_cleanse(bytes, sizeof(bytes));
    }

    code[written] = '\0';
    return true;
}

// The database sees neither the browser's random challenge nor an unkeyed
// digest of the short code. Changing the bot token also invalidates pending codes.
static bool code_digest(const char* challenge, const char* code, char hex[65])
{
    const char* token = api_bot_token();
    unsigned char input[CHALLENGE_LENGTH + CODE_DIGITS];
    memcpy(input, challenge, CHALLENGE_LENGTH);
    memcpy(input + CHALLENGE_LENGTH, code, CODE_DIGITS);

    unsigned char digest[32];
    bool ok = HMAC(EVP_sha256(), token, (int)strlen(token), input, sizeof(input), digest, NULL) != NULL;
    OPENSSL_cleanse(input, sizeof(input));
    if (!ok)
    {
        return false;
    }

    api_hex32(digest, hex);
    OPENSSL_cleanse(digest, sizeof(digest));
    return true;
}

static bool send_code(const char* code)
{
    const char* owner = getenv("OWNER_TELEGRAM_ID");
    char text[512];
    int length = snprintf(text, sizeof(text),
                          "%s — код входа в Atlas.\n\nДействует 5 минут. Никому его не сообщайте. "
                          "Если вы не запрашивали код, проигнорируйте сообщение.",
                          code);
    if (length <= 0 || (size_t)length >= sizeof(text))
    {
        return false;
    }

    json_t* body = json_pack("{s:s,s:s,s:b,s:{s:[[{s:s,s:{s:s}}]]}}",
                             "chat_id", owner, "text", text, "protect_content", 1,
                             "reply_markup", "inline_keyboard", "text", "Скопировать код", "copy_text", "text", code);
    OPENSSL_cleanse(text, sizeof(text));
    if (!body)
    {
        return false;
    }

    char url[384];
    length = snprintf(url, sizeof(url), "%s/bot%s/sendMessage",
                      api_demo() ? "http://fixture:8100" : "https://api.telegram.org",
                      api_demo() ? "fixture" : api_bot_token());
    if (length <= 0 || (size_t)length >= sizeof(url))
    {
        json_decref(body);
        return false;
    }

    struct http_request request = {.url = url, .body = body, .public_https = !api_demo(), .json_limit = 16384};
    struct http_response response = http_post(&request);
    OPENSSL_cleanse(url, sizeof(url));
    json_decref(body);

    json_t* result = json_object_get(response.body, "result");
    json_t* chat = json_object_get(result, "chat");
    const char* type = api_string(chat, "type");
    bool delivered = response.status == 200 && json_is_true(json_object_get(response.body, "ok")) &&
                     json_integer_value(json_object_get(result, "message_id")) > 0 &&
                     type && !strcmp(type, "private") &&
                     json_integer_value(json_object_get(chat, "id")) == strtoll(owner, NULL, 10);
    json_decref(response.body);
    free(response.download);
    return delivered;
}

static json_t* request_code(struct api_request* r)
{
    if (json_object_size(r->body))
    {
        return api_error(r, 400, "invalid_input");
    }

    char challenge[65];
    char browser_hash[65];
    char code[CODE_DIGITS + 1];
    char hash[65];
    json_t* answer = NULL;
    if (!api_random(challenge) || !api_digest(challenge, browser_hash) ||
        !generate_code(code) || !code_digest(challenge, code, hash))
    {
        goto cleanup;
    }

    json_t* reserved = api_query(r->db, "SELECT to_json(telegram_login_reserve($1,$2))",
                                 2, (const char*[]){browser_hash, hash});
    if (!json_is_boolean(reserved))
    {
        json_decref(reserved);
        goto cleanup;
    }

    bool allowed = json_is_true(reserved);
    json_decref(reserved);
    if (!allowed)
    {
        answer = api_error(r, 429, "code_rate_limit");
        goto cleanup;
    }

    if (!send_code(code))
    {
        // Never retry an ambiguous send or return the corresponding challenge.
        answer = api_error(r, 502, "code_delivery_failed");
        goto cleanup;
    }

    answer = json_pack("{s:s,s:i,s:i}", "challenge", challenge, "expires_in", 300, "retry_after", 60);

cleanup:
    OPENSSL_cleanse(code, sizeof(code));
    OPENSSL_cleanse(challenge, sizeof(challenge));
    return answer;
}

static json_t* verify_code(struct api_request* r)
{
    const char* challenge = api_string(r->body, "challenge");
    const char* code = api_string(r->body, "code");
    if (json_object_size(r->body) != 2 || !challenge || !code ||
        strlen(challenge) != CHALLENGE_LENGTH || strspn(challenge, "0123456789abcdef") != CHALLENGE_LENGTH ||
        strlen(code) != CODE_DIGITS || strspn(code, "0123456789") != CODE_DIGITS)
    {
        return api_error(r, 400, "invalid_input");
    }

    char browser_hash[65];
    char hash[65];
    char session[65];
    char session_hash[65];
    if (!api_digest(challenge, browser_hash) || !code_digest(challenge, code, hash) ||
        !api_random(session) || !api_digest(session, session_hash))
    {
        OPENSSL_cleanse(session, sizeof(session));
        return NULL;
    }

    json_t* result = api_query(r->db, "SELECT telegram_login_redeem($1,$2,$3)",
                               3, (const char*[]){browser_hash, hash, session_hash});
    const char* error = api_string(result, "error");
    if (error)
    {
        r->status = !strcmp(error, "code_expired") ? 410 : 401;
    }
    else if (!api_string(result, "expires_at") || json_object_set_new(result, "token", json_string(session)))
    {
        json_decref(result);
        result = NULL;
    }

    OPENSSL_cleanse(session, sizeof(session));
    return result;
}

json_t* login_code_handle(struct api_request* r)
{
    if (!login_code_enabled())
    {
        return api_error(r, 404, "unknown_action");
    }

    if (!strcmp(r->path, "/api/v1/auth/code/request"))
    {
        return request_code(r);
    }

    return verify_code(r);
}
