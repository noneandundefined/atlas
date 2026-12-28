// Exercise the real poll loop and Bot API routing without a network implementation.
#define main poll_main
#include "../src/apps/telegram_poll.c"
#undef main

#include <assert.h>
#include <unistd.h>

static int polls;
static int forwards;

struct http_response http_post(const struct http_request* request)
{
    if (request->public_https)
    {
        const json_int_t offsets[] = {0, 9000000001, 9000000003};
        assert(!strcmp(request->url, "https://api.telegram.org/bot123:fixture_only/getUpdates"));
        assert(polls < 3 && json_integer_value(json_object_get(request->body, "offset")) == offsets[polls]);
        assert(json_integer_value(json_object_get(request->body, "timeout")) == 20);
        json_t* types = json_object_get(request->body, "allowed_updates");
        assert(json_array_size(types) == 7);
        assert(!strcmp(json_string_value(json_array_get(types, 3)), "channel_post"));
        assert(!strcmp(json_string_value(json_array_get(types, 4)), "edited_channel_post"));
        assert(!strcmp(json_string_value(json_array_get(types, 5)), "message_reaction_count"));
        assert(!strcmp(json_string_value(json_array_get(types, 6)), "poll"));
        polls++;

        if (polls == 3)
        {
            stop_requested(SIGTERM);
            return (struct http_response){.transport_error = 1};
        }

        json_t* batch = json_array();
        for (json_int_t id = offsets[polls - 1] ? offsets[polls - 1] : 9000000000; id <= 9000000002; id++)
        {
            assert(!json_array_append_new(batch, json_pack("{s:I}", "update_id", id)));
        }

        return (struct http_response){.status = 200, .body = json_pack("{s:b,s:o}", "ok", 1, "result", batch)};
    }

    assert(!strcmp(request->url, "http://gateway:8080/telegram/webhook"));
    assert(!strcmp(request->extra_header, "X-Telegram-Bot-Api-Secret-Token: test-only"));
    const json_int_t ids[] = {9000000000, 9000000001, 9000000001, 9000000002};
    assert(forwards < 4 && json_integer_value(json_object_get(request->body, "update_id")) == ids[forwards]);
    forwards++;
    if (forwards == 2)
    {
        return (struct http_response){.status = 503};
    }

    return (struct http_response){.status = 200, .body = json_pack("{s:b}", "ok", 1)};
}

int main(void)
{
    char path[] = "/tmp/atlas-poll-XXXXXX";
    int fd = mkstemp(path);
    const char sample[] = "123:fixture_only";
    assert(fd >= 0);
    assert(write(fd, sample, sizeof(sample) - 1) == (ssize_t)sizeof(sample) - 1);
    assert(close(fd) == 0);

    assert(!setenv("TELEGRAM_TRANSPORT", "direct", 1));
    assert(!setenv("TELEGRAM_BOT_TOKEN_FILE", path, 1));
    assert(!setenv("TELEGRAM_BOT_ID", "123", 1));
    assert(!setenv("OWNER_TELEGRAM_ID", "555", 1));
    assert(!setenv("TELEGRAM_WEBHOOK_SECRET", "test-only", 1));
    assert(!setenv("EXTERNAL_WRITES", "false", 1));
    assert(!setenv("TRADING_MODE", "off", 1));
    assert(!setenv("PUBLISH_MODE", "draft", 1));

    assert(!poll_main());
    assert(polls == 3 && forwards == 4);
    assert(!unlink(path));
    puts("Polling: 64-bit offset, committed prefix, retry and shutdown ok");
    return 0;
}
