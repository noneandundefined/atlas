#include "integrations/http.h"
#include "server/content.h"
#include "server/post_format.h"

#include <curl/curl.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct receipt
{
    const char* status;
    const char* reason;
    char id[129];
    int delay;
};

static bool configured(const char* key, const char* value)
{
    const char* current = getenv(key);
    return current && !strcmp(current, value);
}

static struct receipt failure(const char* reason)
{
    return (struct receipt){.status = "failed", .reason = reason};
}

static struct receipt rejected(const struct http_response* reply)
{
    if (reply->status == 429)
    {
        json_int_t retry = json_integer_value(json_object_get(
            json_object_get(reply->body, "parameters"), "retry_after"));
        if (retry < reply->retry_after)
        {
            retry = reply->retry_after;
        }

        if (retry > 86400)
        {
            return failure("rate_limit");
        }

        return (struct receipt){.status = "queued",
                                .reason = "rate_limit",
                                .delay = retry > 0 ? (int)retry : 60};
    }

    if (reply->status >= 400 && reply->status < 500 && reply->status != 408)
    {
        return failure("platform_rejected");
    }
    return (struct receipt){.status = "unknown", .reason = "unverified_delivery"};
}

static struct receipt telegram(json_t* item, const char* channel)
{
    const char* text = api_string(item, "text");
    json_t* entities = json_object_get(item, "entities");
    if (!text || (entities && !post_entities_valid(text, entities)))
    {
        return failure("invalid_entities");
    }

    json_t* urls = json_object_get(item, "source_urls");
    if (urls && !json_is_null(urls))
    {
        json_t* bytes = json_object_get(item, "body_bytes");
        if (!json_is_integer(bytes) || !post_append_links(text, entities, (size_t)json_integer_value(bytes), urls))
        {
            return failure("invalid_entities");
        }
    }

    const char* data = api_string(item, "file");
    const char* file = api_string(item, "file_name");
    const char* method = "sendMessage";
    unsigned char* bytes = NULL;
    int length = 0;
    if (data)
    {
        size_t encoded = strlen(data);
        if (!encoded || encoded % 4 || encoded > 16 * 1024 * 1024)
        {
            return failure("invalid_attachment");
        }

        method = file ? "sendDocument" : "sendPhoto";
        bytes = malloc(encoded);
        length = bytes ? EVP_DecodeBlock(bytes, (const unsigned char*)data,
                                         (int)encoded)
                       : -1;
        if (length <= 0)
        {
            free(bytes);
            return failure("invalid_attachment");
        }
        length -= (data[encoded - 1] == '=') + (data[encoded - 2] == '=');
    }

    const char* token = api_demo() ? "fixture" : api_bot_token();
    char url[512];
    const char* host =
        api_demo() ? "http://content-fixture:8101" : "https://api.telegram.org";
    int size =
        token ? snprintf(url, sizeof(url), "%s/bot%s/%s", host, token, method)
              : 0;
    if (size <= 0 || (size_t)size >= sizeof(url) || !channel)
    {
        free(bytes);
        return failure("telegram_disconnected");
    }

    json_t* body = json_pack("{s:s,s:s}", "chat_id", channel,
                             data ? "caption" : "text", text);
    if (!body ||
        (json_array_size(entities) && json_object_set(body, data ? "caption_entities" : "entities", entities)) ||
        (!data && json_array_size(urls) && json_object_set_new(body, "link_preview_options", json_pack("{s:b}", "is_disabled", 1))))
    {
        OPENSSL_cleanse(url, sizeof(url));
        json_decref(body);
        free(bytes);
        return failure("invalid_entities");
    }
    struct http_request request = {
        .url = url,
        .public_https = !api_demo(),
        .file = bytes,
        .file_size = (size_t)length,
        .file_field = file ? "document" : "photo",
        .file_name = file,
        .telegram_form = data != NULL,
        .literal_caption = true,
        .body = body,
    };
    struct http_response reply = http_post(&request);
    OPENSSL_cleanse(url, sizeof(url));
    json_decref(body);
    free(bytes);

    struct receipt receipt = rejected(&reply);
    json_t* result = json_object_get(reply.body, "result");
    json_t* chat = json_object_get(result, "chat");
    json_int_t message =
        json_integer_value(json_object_get(result, "message_id"));
    if (!reply.transport_error && reply.status == 200 &&
        json_is_true(json_object_get(reply.body, "ok")) && message > 0 &&
        json_integer_value(json_object_get(chat, "id")) ==
            strtoll(channel, NULL, 10))
    {
        int n = snprintf(receipt.id, sizeof(receipt.id), "%" JSON_INTEGER_FORMAT,
                         message);
        if (n > 0 && (size_t)n < sizeof(receipt.id))
        {
            receipt.status = "published";
            receipt.reason = NULL;
        }
    }

    json_decref(reply.body);
    free(reply.download);
    return receipt;
}

static struct receipt threads_request(json_t* item, const char* auth)
{
    const char* container = api_string(item, "container");
    const char* text = api_string(item, "text");
    if (!text || !*text || strlen(text) > 500 || api_string(item, "file"))
    {
        return failure("threads_text_only");
    }

    char url[160];
    const char* host =
        api_demo() ? "http://content-fixture:8101" : "https://graph.threads.com";
    int n = snprintf(url, sizeof(url), "%s/v1.0/me/%s", host,
                     container ? "threads_publish" : "threads");
    char* escaped = curl_easy_escape(NULL, container ? container : text, 0);
    json_t* form = escaped ? json_sprintf(container ? "creation_id=%s"
                                                    : "media_type=TEXT&text=%s",
                                          escaped)
                           : NULL;
    curl_free(escaped);
    if (!form || n <= 0 || (size_t)n >= sizeof(url))
    {
        json_decref(form);
        return failure("invalid_container");
    }

    struct http_request request = {
        .url = url,
        .public_https = !api_demo(),
        .form = json_string_value(form),
        .authorization = auth,
    };
    struct http_response reply = http_post(&request);
    json_decref(form);

    struct receipt receipt = rejected(&reply);
    const char* id = api_string(reply.body, "id");
    if (!reply.transport_error && reply.status >= 200 && reply.status < 300 &&
        !json_object_get(reply.body, "error") && id && *id &&
        strlen(id) < sizeof(receipt.id) &&
        strspn(id, "0123456789") == strlen(id))
    {
        memcpy(receipt.id, id, strlen(id) + 1);
        receipt.status = container ? "published" : "queued";
        receipt.reason = NULL;
        receipt.delay = container || api_demo() ? 0 : 30;
    }

    json_decref(reply.body);
    free(reply.download);
    return receipt;
}

static struct receipt threads(PGconn* db, json_t* item)
{
    if (api_demo())
    {
        return threads_request(item, "Authorization: Bearer fixture");
    }

    char* secret = api_secret(db, "threads");
    if (!secret)
    {
        return failure("threads_disconnected");
    }

    const char* revision = api_string(item, "threads_rev");
    json_t* same = api_query(
        db,
        "SELECT to_jsonb(available AND encode(sha256(sealed),'hex')=$1) FROM "
        "credentials WHERE name='threads'",
        1, &revision);
    char auth[8192];
    int n = snprintf(auth, sizeof(auth), "Authorization: Bearer %s", secret);
    OPENSSL_cleanse(secret, strlen(secret));
    free(secret);

    struct receipt result =
        json_is_true(same) && n > 0 && (size_t)n < sizeof(auth)
            ? threads_request(item, auth)
            : failure("threads_disconnected");
    OPENSSL_cleanse(auth, sizeof(auth));
    json_decref(same);
    return result;
}

void content_deliver(PGconn* db)
{
    bool transport = !api_demo() || configured("ATLAS_CONTENT_FIXTURE", "true");
    const char* args[] = {api_demo() ? "true" : "false", transport ? "true" : "false"};
    // Send to the same destination that content_claim checked against the approved version.
    json_t* item = api_query(
        db, "SELECT content_claim($1::bool,publishing AND $2::bool,automatic AND $2::bool,channel_id) "
            "|| jsonb_build_object('destination',channel_id) FROM owner_preferences",
        2, args);
    if (!json_is_object(item))
    {
        json_decref(item);
        return;
    }

    const char* channel = api_string(item, "channel");
    struct receipt receipt =
        !strcmp(channel, "telegram") ? telegram(item, api_string(item, "destination")) : threads(db, item);
    char number[32];
    char delay[16];
    int id_size = snprintf(number, sizeof(number), "%" JSON_INTEGER_FORMAT,
                           json_integer_value(json_object_get(item, "id")));
    int delay_size = snprintf(delay, sizeof(delay), "%d", receipt.delay);
    if (id_size > 0 && (size_t)id_size < sizeof(number) && delay_size > 0 &&
        (size_t)delay_size < sizeof(delay))
    {
        const char* values[] = {number, channel,
                                receipt.status, *receipt.id ? receipt.id : NULL,
                                receipt.reason, delay};
        api_exec(db, "SELECT content_receipt($1::bigint,$2,$3,$4,$5,$6::int)", 6,
                 values);
    }
    json_decref(item);
}
