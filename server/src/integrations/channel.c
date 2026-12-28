#include "integrations/bot_api.h"
#include "integrations/channel.h"
#include "integrations/http.h"
#include "integrations/markdown.h"
#include "providers/local.h"
#include "storage/video.h"

#include <curl/curl.h>
#include <openssl/evp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

bool channel_managed(void)
{
    const char* transport = getenv("TELEGRAM_TRANSPORT");
    const char* test = getenv("ATLAS_TEST_ASSISTANT");
    return (transport && !strcmp(transport, "direct")) || (test && !strcmp(test, "1"));
}

json_t* channel_target(struct channel_client* client, PGconn* db, const struct atlas_config* config,
                       const struct atlas_job* job)
{
    json_t* result;
    if (channel_managed())
    {
        const char* transport = getenv("TELEGRAM_TRANSPORT");
        bool direct = transport && !strcmp(transport, "direct");
        json_t* request = json_pack("{s:s,s:b,s:b}", "op", "target", "managed", 1, "direct", direct);
        result = request ? db_publication(db, config, job, request) : NULL;
        json_decref(request);
        if (!result || json_object_get(result, "text"))
        {
            return result;
        }
        client->binding = json_integer_value(json_object_get(result, "binding"));
        if (client->binding <= 0)
        {
            json_decref(result);
            return NULL;
        }
    }
    else
    {
        const char* channel = getenv("CHANNEL_ID");
        int64_t number;
        if (!channel || strncmp(channel, "-100", 4) || !channel[4] || !atlas_positive_id(channel + 1, &number))
        {
            return json_pack("{s:s}", "text",
                             "Канал не подключён. Для настройки спроси «Как подключить канал?». "
                             "Уже можно написать «Придумай пост для канала» и обсудить текст здесь.");
        }
        result = json_pack("{s:I}", "channel", (json_int_t)-number);
    }

    json_int_t id = json_integer_value(json_object_get(result, "channel"));
    int n = snprintf(client->number, sizeof(client->number), "%lld", (long long)id);
    if (n <= 4 || (size_t)n >= sizeof(client->number) || strncmp(client->number, "-100", 4))
    {
        json_decref(result);
        return NULL;
    }
    client->id = id;
    return result;
}

static json_t* feed_address(json_t* feed, const char* day, bool direct)
{
    const char* address = json_text(feed, "address");
    const char* query = json_text(feed, "query");
    const char demo[] = "https://news.example.org/";
    if (strncmp(address, "https://", 8) || strpbrk(address, "@?#\\\r\n ") ||
        (!direct && strncmp(address, demo, sizeof(demo) - 1)))
    {
        return NULL;
    }

    char* encoded = curl_easy_escape(NULL, query, 0);
    if (!encoded)
    {
        return NULL;
    }

    json_t* url;
    if (direct)
    {
        url = json_sprintf("%s%s%s", address, *query ? "?q=" : "", encoded);
    }
    else
    {
        url = json_sprintf("http://emulator:8090/channel/feed/%s?day=%s&q=%s",
                           address + sizeof(demo) - 1, day, encoded);
    }
    curl_free(encoded);
    return url;
}

json_t* channel_feed(const struct channel_client* client, json_t* feed, const char* day)
{
    const char* mode = getenv("ATLAS_FEED_TRANSPORT");
    bool direct = mode && !strcmp(mode, "direct");
    const char* transport = getenv("TELEGRAM_TRANSPORT");
    if (!direct && ((mode && strcmp(mode, "fixture")) || (transport && !strcmp(transport, "direct"))))
    {
        return NULL;
    }

    json_t* url = feed_address(feed, day, direct);
    if (!url)
    {
        return NULL;
    }

    struct http_request request = {
        .url = json_string_value(url),
        .get = true,
        .download_limit = 128 * 1024,
        .public_https = direct,
        .extra_header = "User-Agent: Atlas",
        .progress = client->running,
        .context = client->context,
    };
    struct http_response response = http_post(&request);
    json_t* data = NULL;
    if (response.status == 200 && response.download_size && !memchr(response.download, 0, response.download_size))
    {
        data = json_stringn(response.download, response.download_size);
    }
    free(response.download);
    json_decref(response.body);
    json_decref(url);
    return data;
}

// Descriptions can echo private data. Only fixed diagnostic codes leave this layer.
static const char* rejection_detail(const struct http_response* response)
{
    const char* reason = json_text(response->body, "description");
    if (response->status == 429)
    {
        return "rate_limit";
    }

    if (response->status == 401 || response->status == 403 || strstr(reason, "not enough rights") ||
        strstr(reason, "CHAT_WRITE_FORBIDDEN") || strstr(reason, "chat not found"))
    {
        return "access";
    }

    if (strstr(reason, "entities") || strstr(reason, "entity") || strstr(reason, "URL"))
    {
        return "format";
    }

    if (strstr(reason, "too long") || strstr(reason, "too big"))
    {
        return "size";
    }

    return "bad_request";
}

static void record_response(struct channel_receipt* receipt, const struct http_response* response)
{
    receipt->http_status = response->status;
    receipt->transport_error = response->transport_error;
    receipt->failure_code = "unconfirmed";
    receipt->detail = "invalid_reply";
    if (response->cancelled)
    {
        receipt->detail = "cancelled";
        return;
    }

    if (response->transport_error)
    {
        receipt->detail = "transport";
        return;
    }

    // Neither an intermediary's status code alone nor a server error
    // establishes that Telegram declined the write.
    long status = response->status;
    if (!response->invalid && (status == 400 || status == 401 || status == 403 || status == 429) &&
        json_is_false(json_object_get(response->body, "ok")) &&
        json_integer_value(json_object_get(response->body, "error_code")) == status &&
        !json_object_get(response->body, "result"))
    {
        receipt->failure_code = "telegram_rejected";
        receipt->detail = rejection_detail(response);
    }
}

static json_t* telegram(const struct channel_client* client, const char* method, json_t* body,
                        unsigned char* file, size_t size, struct channel_receipt* receipt)
{
    const char* fixed = getenv("CHANNEL_ID");
    bool selected = channel_managed() ? client->binding > 0 : fixed && !strcmp(client->number, fixed);
    // The report verifies this binding and its read permission in the database.
    // Never use the read exception for a delivery, an edit or a legacy channel.
    bool read_members = channel_managed() && !strcmp(method, "getChatMemberCount");
    if (!selected || (bot_api_remote() && ((!read_members && !bot_api_publishing()) || !strcmp(method, "verify"))))
    {
        if (receipt)
        {
            receipt->detail = "policy";
        }
        json_decref(body);
        return NULL;
    }

    json_t* url = json_sprintf("http://emulator:8090/channel/%s", method);
    json_t* result = NULL;
    if (receipt)
    {
        receipt->detail = body && url ? "preflight" : "payload";
    }

    if (body && url && client->running(client->context))
    {
        struct http_request request = {
            .url = json_string_value(url),
            .body = body,
            .file = file,
            .file_size = size,
            .telegram_form = file != NULL,
            .literal_caption = true,
            .progress = client->running,
            .context = client->context,
        };
        bool video = !strcmp(method, "sendVideo");
        struct http_response response = video ? db_video_send(client->video_db, client->bot, NULL,
                                                              json_object_get(body, "studio"), &request, false)
                                              : bot_api_call(method, &request);
        if (receipt)
        {
            record_response(receipt, &response);
            if (video && response.invalid && !response.status && !response.transport_error)
            {
                receipt->failure_code = "not_sent";
                receipt->detail = "invalid_artifact";
            }
        }
        if (!response.invalid && response.status == 200 && json_is_true(json_object_get(response.body, "ok")))
        {
            result = json_incref(json_object_get(response.body, "result"));
        }
        json_decref(response.body);
    }
    json_decref(url);
    json_decref(body);
    return result;
}

json_int_t channel_members(const struct channel_client* client)
{
    json_t* body = json_pack("{s:I}", "chat_id", client->id);
    json_t* result = telegram(client, "getChatMemberCount", body, NULL, 0, NULL);
    json_int_t count = json_is_integer(result) ? json_integer_value(result) : -1;
    json_decref(result);
    return count;
}

bool channel_admin(const struct channel_client* client)
{
    json_t* body = json_pack("{s:I,s:I}", "chat_id", client->id, "user_id", client->bot);
    json_t* member = telegram(client, "getChatMember", body, NULL, 0, NULL);
    json_t* user = json_object_get(member, "user");
    bool allowed = json_integer_value(json_object_get(user, "id")) == client->bot &&
                   !strcmp(json_text(member, "status"), "administrator") && json_is_true(json_object_get(member, "can_post_messages"));
    json_decref(member);
    return allowed;
}

static json_t* send_photo(const struct channel_client* client, json_t* post, struct channel_receipt* receipt)
{
    const char* encoded = json_text(post, "image");
    size_t size = strlen(encoded);
    if (size < 12 || size > 6 * 1024 * 1024 || size % 4)
    {
        return NULL;
    }
    unsigned char* data = malloc(size);
    if (!data)
    {
        return NULL;
    }
    int length = EVP_DecodeBlock(data, (const unsigned char*)encoded, (int)size);
    length -= (encoded[size - 1] == '=') + (encoded[size - 2] == '=');

    json_t* reply = NULL;
    if (length > 8 && !memcmp(data, "\x89PNG\r\n\x1a\n", 8))
    {
        json_t* body = json_pack("{s:s,s:s}", "chat_id", client->number, "caption", json_text(post, "caption"));
        bool styled = !strcmp(json_text(post, "send_format"), "caption");
        if (body && (!styled || telegram_markdown(body, true)))
        {
            reply = telegram(client, "sendPhoto", body, data, (size_t)length, receipt);
        }
        else
        {
            json_decref(body);
        }
    }
    free(data);
    return reply;
}

// Only a single, anonymous choice is supported. Never forward a command,
// a recipient or other optional Bot API fields from the prepared draft.
static json_t* poll_request(json_int_t target, json_t* poll)
{
    json_t* options = json_object_get(poll, "options");
    const char* type = json_text(poll, "type");
    bool quiz = !strcmp(type, "quiz");
    if ((!quiz && strcmp(type, "regular")) || !json_is_true(json_object_get(poll, "is_anonymous")) ||
        !*json_text(poll, "question") || json_array_size(options) < 2 || json_array_size(options) > 12)
    {
        return NULL;
    }

    size_t i;
    json_t* choice;
    json_array_foreach(options, i, choice)
    {
        if (json_object_size(choice) != 1 || !*json_text(choice, "text"))
        {
            return NULL;
        }
    }

    json_t* body = json_pack("{s:I,s:s,s:O,s:s,s:b}", "chat_id", target, "question", json_text(poll, "question"),
                             "options", options, "type", type, "is_anonymous", 1);
    if (!quiz || !body)
    {
        return body;
    }

    json_t* ids = json_object_get(poll, "correct_option_ids");
    json_t* answer = json_array_get(ids, 0);
    if (json_array_size(ids) != 1 || !json_is_integer(answer) || json_integer_value(answer) < 0 ||
        (size_t)json_integer_value(answer) >= json_array_size(options) || !*json_text(poll, "explanation") ||
        json_object_set(body, "correct_option_ids", ids) ||
        json_object_set(body, "explanation", json_object_get(poll, "explanation")))
    {
        json_decref(body);
        return NULL;
    }
    return body;
}

static bool matching_poll(json_t* poll, json_t* sent, struct channel_receipt* receipt)
{
    const char* id = json_text(sent, "id");
    size_t length = strlen(id);
    json_t* actual = json_object_get(sent, "options");
    json_t* expected = json_object_get(poll, "options");
    if (!length || length >= sizeof(receipt->poll_id) || length != json_string_length(json_object_get(sent, "id")) ||
        !json_is_true(json_object_get(sent, "is_anonymous")) || json_array_size(actual) != json_array_size(expected) ||
        strcmp(json_text(sent, "type"), json_text(poll, "type")) ||
        strcmp(json_text(sent, "question"), json_text(poll, "question")) ||
        (!strcmp(json_text(poll, "type"), "quiz") &&
         !json_equal(json_object_get(sent, "correct_option_ids"), json_object_get(poll, "correct_option_ids"))))
    {
        return false;
    }

    size_t i;
    json_t* option;
    json_array_foreach(expected, i, option)
    {
        if (strcmp(json_text(option, "text"), json_text(json_array_get(actual, i), "text")))
        {
            return false;
        }
    }
    memcpy(receipt->poll_id, id, length + 1);
    return true;
}

struct channel_receipt channel_delivery(const struct channel_client* client, json_t* post, bool verify)
{
    struct channel_receipt receipt = {.failure_code = "not_sent", .detail = "payload"};
    json_t* result = NULL;
    bool poll = !strcmp(json_text(post, "send_format"), "poll");
    if (poll)
    {
        json_t* body = poll_request(client->id, json_object_get(post, "poll"));
        if (body && verify && json_object_set(body, "message_id", json_object_get(post, "message_id")))
        {
            json_decref(body);
            return receipt;
        }
        result = telegram(client, verify ? "verify" : "sendPoll", body, NULL, 0, &receipt);
    }
    else if (verify)
    {
        json_t* body = json_pack("{s:{s:I},s:O,s:s,s:s}", "chat", "id", client->id,
                                 "message_id", json_object_get(post, "message_id"), "caption_hash", json_text(post, "caption_hash"),
                                 "media", json_text(post, "media"));
        result = telegram(client, "verify", body, NULL, 0, &receipt);
    }
    else if (!strcmp(json_text(post, "send_format"), "video"))
    {
        if (!client->video_db || !client->running || !channel_admin(client))
        {
            receipt.detail = "access";
            return receipt;
        }

        json_t* body = json_pack("{s:I,s:O,s:O}", "chat_id", client->id, "caption", json_object_get(post, "caption"),
                                 "studio", json_object_get(post, "studio"));
        result = telegram(client, "sendVideo", body, NULL, 0, &receipt);
    }
    else if (!strcmp(json_text(post, "send_format"), "article"))
    {
        json_t* body = json_pack("{s:I,s:s,s:{s:b}}", "chat_id", client->id, "text", json_text(post, "caption"),
                                 "link_preview_options", "is_disabled", 1);
        if (body && telegram_markdown(body, false))
        {
            result = telegram(client, "sendMessage", body, NULL, 0, &receipt);
        }
        else
        {
            json_decref(body);
        }
    }
    else
    {
        result = send_photo(client, post, &receipt);
    }

    json_int_t id = json_integer_value(json_object_get(result, "message_id"));
    json_t* chat = json_object_get(result, "chat");
    if (result && json_integer_value(json_object_get(chat, "id")) != client->id)
    {
        receipt.detail = "chat_mismatch";
    }
    else if (id > 0 && (!verify || id == json_integer_value(json_object_get(post, "message_id"))) &&
             (!poll || matching_poll(json_object_get(post, "poll"), json_object_get(result, "poll"), &receipt)))
    {
        receipt.message_id = id;
        receipt.failure_code = "";
        receipt.detail = "";
    }
    json_decref(result);

    if (!receipt.message_id && !verify)
    {
        fprintf(stderr, "{\"service\":\"worker\",\"event\":\"channel_delivery\",\"http_status\":%ld,"
                        "\"curl_code\":%d,\"failure\":\"%s\",\"detail\":\"%s\"}\n",
                receipt.http_status, receipt.transport_error, receipt.failure_code, receipt.detail);
    }

    return receipt;
}
