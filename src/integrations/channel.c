#include "integrations/bot_api.h"
#include "integrations/channel.h"
#include "integrations/http.h"
#include "providers/local.h"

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

static json_t* telegram(const struct channel_client* client, const char* method, json_t* body,
                        unsigned char* file, size_t size)
{
    const char* fixed = getenv("CHANNEL_ID");
    bool selected = channel_managed() ? client->binding > 0 : fixed && !strcmp(client->number, fixed);
    if (!selected || (bot_api_remote() && (!bot_api_publishing() || !strcmp(method, "verify"))))
    {
        json_decref(body);
        return NULL;
    }
    json_t* url = json_sprintf("http://emulator:8090/channel/%s", method);
    json_t* result = NULL;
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
        struct http_response response = bot_api_call(method, &request);
        if (response.status == 200 && json_is_true(json_object_get(response.body, "ok")))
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
    json_t* result = telegram(client, "getChatMemberCount", body, NULL, 0);
    json_int_t count = json_is_integer(result) ? json_integer_value(result) : -1;
    json_decref(result);
    return count;
}

bool channel_admin(const struct channel_client* client)
{
    json_t* body = json_pack("{s:I,s:I}", "chat_id", client->id, "user_id", client->bot);
    json_t* member = telegram(client, "getChatMember", body, NULL, 0);
    json_t* user = json_object_get(member, "user");
    bool allowed = json_integer_value(json_object_get(user, "id")) == client->bot &&
                   !strcmp(json_text(member, "status"), "administrator") && json_is_true(json_object_get(member, "can_post_messages"));
    json_decref(member);
    return allowed;
}

static json_t* send_photo(const struct channel_client* client, json_t* post)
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
        reply = telegram(client, "sendPhoto", body, data, (size_t)length);
    }
    free(data);
    return reply;
}

json_int_t channel_delivery(const struct channel_client* client, json_t* post, bool verify)
{
    json_t* result;
    if (verify)
    {
        json_t* body = json_pack("{s:{s:I},s:O,s:s,s:s}", "chat", "id", client->id,
                                 "message_id", json_object_get(post, "message_id"), "caption_hash", json_text(post, "caption_hash"),
                                 "media", json_text(post, "media"));
        result = telegram(client, "verify", body, NULL, 0);
    }
    else
    {
        result = send_photo(client, post);
    }
    json_int_t id = json_integer_value(json_object_get(result, "message_id"));
    json_t* chat = json_object_get(result, "chat");
    if (json_integer_value(json_object_get(chat, "id")) != client->id ||
        (verify && id != json_integer_value(json_object_get(post, "message_id"))))
    {
        id = 0;
    }
    json_decref(result);
    return id;
}
