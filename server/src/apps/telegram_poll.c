#include "core/config.h"
#include "integrations/bot_api.h"

#include <curl/curl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static volatile sig_atomic_t stopping;

static void stop_requested(int signal_number)
{
    (void)signal_number;
    stopping = 1;
}

static bool running(void* data)
{
    (void)data;
    return !stopping;
}

static bool accepted(const struct http_response* response)
{
    return !response->transport_error && response->status == 200 && json_is_true(json_object_get(response->body, "ok"));
}

static bool forward_update(json_t* update, const char* header)
{
    struct http_request request = {
        .url = "http://gateway:8080/telegram/webhook",
        .body = update,
        .extra_header = header,
        .progress = running,
    };
    struct http_response response = http_post(&request);
    bool ok = accepted(&response);

    // Permanently malformed events must not block later messages.
    if (!response.transport_error && (response.status == 400 || response.status == 413))
    {
        fputs("telegram-poll: invalid update discarded\n", stderr);
        ok = true;
    }

    json_decref(response.body);
    free(response.download);
    return ok;
}

// Advance only past the committed prefix. After a crash the gateway deduplicates
// the last unacknowledged update by bot and update number.
static bool forward_batch(json_t* batch, const char* header, json_int_t* offset)
{
    if (!json_is_array(batch))
    {
        return false;
    }

    size_t i;
    json_t* item;
    json_array_foreach(batch, i, item)
    {
        json_t* value = json_object_get(item, "update_id");
        json_int_t id = json_integer_value(value);
        if (stopping || !json_is_integer(value) || id < *offset || id >= INT64_MAX || !forward_update(item, header))
        {
            return false;
        }
        *offset = id + 1;
    }

    return true;
}

static int poll_updates(const char* header)
{
    json_int_t offset = 0;
    unsigned backoff = 1;
    while (!stopping)
    {
        json_t* body = json_pack("{s:I,s:i,s:i,s:[s,s,s,s,s,s,s]}", "offset", offset, "timeout", 20, "limit", 5,
                                 "allowed_updates", "message", "callback_query", "stopped_message_generation",
                                 "channel_post", "edited_channel_post", "message_reaction_count", "poll");
        if (!body)
        {
            return 1;
        }

        struct http_request request = {.body = body, .progress = running, .json_limit = 2 * 1024 * 1024};
        struct http_response response = bot_api_call("getUpdates", &request);
        json_decref(body);
        bool ok = accepted(&response) && forward_batch(json_object_get(response.body, "result"), header, &offset);
        json_int_t retry = json_integer_value(json_object_get(json_object_get(response.body, "parameters"), "retry_after"));
        json_decref(response.body);
        free(response.download);

        if (ok || stopping)
        {
            backoff = 1;
            continue;
        }
        if (response.status == 409 || response.status == 401 || response.status == 404)
        {
            fputs(response.status == 409 ? "telegram-poll: conflict, check webhook or other poller\n"
                                         : "telegram-poll: check the token file and bot ID\n",
                  stderr);
            return 1;
        }

        unsigned wait = retry > 0 && retry <= 86400 ? (unsigned)retry : backoff;
        if (backoff < 32)
        {
            backoff *= 2;
        }
        fputs("telegram-poll: temporary failure, retry scheduled\n", stderr);
        while (wait-- && !stopping)
        {
            struct timespec delay = {.tv_sec = 1};
            nanosleep(&delay, NULL);
        }
    }

    return 0;
}

int main(void)
{
    struct atlas_config config;
    const char* mode = getenv("TELEGRAM_TRANSPORT");
    if (!atlas_config_load(&config) || config.disabled_reason || !mode || strcmp(mode, "direct") ||
        !bot_api_ready() || bot_api_publishing())
    {
        fputs("telegram-poll: invalid private bot configuration\n", stderr);
        return 1;
    }

    char header[320];
    int written = snprintf(header, sizeof(header), "X-Telegram-Bot-Api-Secret-Token: %s", config.webhook_secret);
    if (written <= 0 || (size_t)written >= sizeof(header) || curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK)
    {
        return 1;
    }

    signal(SIGTERM, stop_requested);
    signal(SIGINT, stop_requested);
    int status = poll_updates(header);
    curl_global_cleanup();
    return status;
}
