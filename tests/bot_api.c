#include "integrations/bot_api.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// This binary has no network implementation. Verify the final request after
// transport selection, including the restricted Telegram download origin.
static const char* expected;

struct http_response http_post(const struct http_request* request)
{
    assert(expected && request->public_https);
    assert(!strcmp(request->url, expected));
    assert(!request->file || request->telegram_form);
    expected = NULL;
    return (struct http_response){.status = 200};
}

int main(void)
{
    char path[] = "/tmp/atlas-bot-XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    const char sample[] = "123:fixture_only\n";
    assert(write(fd, sample, sizeof(sample) - 1) == (ssize_t)sizeof(sample) - 1);
    assert(close(fd) == 0);

    assert(setenv("TELEGRAM_TRANSPORT", "direct", 1) == 0);
    assert(setenv("TELEGRAM_BOT_TOKEN_FILE", path, 1) == 0);
    assert(setenv("TELEGRAM_BOT_ID", "124", 1) == 0);
    assert(!bot_api_ready());
    assert(setenv("TELEGRAM_BOT_ID", "123", 1) == 0);
    assert(bot_api_ready());

    struct http_request request = {.url = "http://emulator:8090/sendPhoto", .file = "fixture"};
    expected = "https://api.telegram.org/bot123:fixture_only/sendPhoto";
    assert(bot_api_call("sendPhoto", &request).status == 200);
    assert(!expected);

    request = (struct http_request){.get = true};
    assert(!bot_api_call("../invalid", &request).status);
    assert(!bot_api_call("https://example.org", &request).status);
    expected = "https://api.telegram.org/file/bot123:fixture_only/documents/file_2.pdf";
    assert(bot_api_call("documents/file_2.pdf", &request).status == 200);
    assert(!expected);

    assert(unlink(path) == 0);
    assert(!bot_api_ready());
    assert(!bot_api_call("documents/file_2.pdf", &request).status);
    puts("Bot API: fixed origin, numeric bot binding, file paths and missing secret ok");
    return 0;
}
