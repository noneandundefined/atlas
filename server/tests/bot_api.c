#include "integrations/bot_api.h"

#include <assert.h>
#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// This binary has no network implementation. Verify the final request after
// transport selection, including the restricted Telegram download origin.
static const char* expected;
static json_t* delivered;

struct http_response http_post(const struct http_request* request)
{
    assert(expected && request->public_https);
    assert(!strcmp(request->url, expected));
    assert(!request->file || request->telegram_form);
    delivered = json_incref(request->body);
    expected = NULL;
    return (struct http_response){.status = 200};
}

static void check_entity(json_t* entities, size_t index, const char* type, int offset, int length)
{
    json_t* item = json_array_get(entities, index);
    assert(!strcmp(json_string_value(json_object_get(item, "type")), type));
    assert(json_integer_value(json_object_get(item, "offset")) == offset);
    assert(json_integer_value(json_object_get(item, "length")) == length);
}

static void check_delivery(const char* method, const char* source, const char* visible, bool caption, bool literal)
{
    const char* field = caption ? "caption" : "text";
    char url[128];
    int n = snprintf(url, sizeof(url), "https://api.telegram.org/bot123:fixture_only/%s", method);
    assert(n > 0 && (size_t)n < sizeof(url));
    expected = url;
    struct http_request request = {
        .body = json_pack("{s:i,s:s}", "chat_id", 9, field, source),
        .file = caption ? "fixture" : NULL,
        .literal_caption = literal,
    };

    json_decref(delivered);
    delivered = NULL;
    assert(bot_api_call(method, &request).status == 200);
    assert(!expected && delivered);
    assert(!strcmp(json_string_value(json_object_get(delivered, field)), visible));
    assert(!json_object_get(delivered, "parse_mode"));
    json_t* preview = json_object_get(delivered, "link_preview_options");
    if (!strcmp(method, "sendMessage") || !strcmp(method, "editMessageText"))
    {
        assert(json_is_true(json_object_get(preview, "is_disabled")));
    }
    else
    {
        assert(!preview);
    }
    assert(!strcmp(json_string_value(json_object_get(request.body, field)), source));
    assert(json_object_size(request.body) == 2);
    json_decref(request.body);
}

static void check_markdown(void)
{
    check_delivery("sendMessage", "📊 **Рынок 🚀** и _риск_ ~~нет~~ `a_b <>&`",
                   "📊 Рынок 🚀 и риск нет a_b <>&", false, false);
    json_t* entities = json_object_get(delivered, "entities");
    assert(json_array_size(entities) == 4);
    check_entity(entities, 0, "bold", 3, 8);
    check_entity(entities, 1, "italic", 14, 4);
    check_entity(entities, 2, "strikethrough", 19, 3);
    check_entity(entities, 3, "code", 23, 7);

    check_delivery("sendMessageDraft", "## **Сводка**\n**Данные** · **ещё",
                   "Сводка\nДанные · **ещё", false, false);
    entities = json_object_get(delivered, "entities");
    assert(json_array_size(entities) == 2);
    check_entity(entities, 0, "bold", 0, 6);
    check_entity(entities, 1, "bold", 7, 6);

    check_delivery("editMessageText", "```c\nx ** y\n```\n[Сайт](https://example.org/a_b)",
                   "x ** y\nСайт", false, false);
    entities = json_object_get(delivered, "entities");
    check_entity(entities, 0, "pre", 0, 6);
    check_entity(entities, 1, "text_link", 7, 4);
    assert(!strcmp(json_string_value(json_object_get(json_array_get(entities, 1), "url")), "https://example.org/a_b"));

    check_delivery("sendMessage", "> ***Важно***\n📈**Цена**", "Важно\n📈Цена", false, false);
    entities = json_object_get(delivered, "entities");
    check_entity(entities, 0, "blockquote", 0, 5);
    check_entity(entities, 1, "bold", 0, 5);
    check_entity(entities, 2, "italic", 0, 5);
    check_entity(entities, 3, "bold", 8, 4);

    const char* plain = "2 * 3 * 4 · 2*3*4 · a_b_c · **нет пары · <b>x</b> [текст](javascript:alert)";
    check_delivery("sendMessage", plain, plain, false, false);
    assert(!json_object_get(delivered, "entities"));
    const char* auth = "https://example.org/?code_challenge=a_b_c&state=__literal__";
    check_delivery("sendMessage", auth, auth, false, false);
    assert(!json_object_get(delivered, "entities"));

    check_delivery("sendPhoto", "**Итоги**", "Итоги", true, false);
    check_entity(json_object_get(delivered, "caption_entities"), 0, "bold", 0, 5);
    check_delivery("sendDocument", "*Пример*", "Пример", true, false);
    check_entity(json_object_get(delivered, "caption_entities"), 0, "italic", 0, 6);
    check_delivery("sendPhoto", "**дословно**", "**дословно**", true, true);
    assert(!json_object_get(delivered, "caption_entities"));
    check_delivery("sendVideo", "**Проба**", "Проба", true, false);
    check_entity(json_object_get(delivered, "caption_entities"), 0, "bold", 0, 5);
    check_delivery("sendVideo", "**Проба**", "**Проба**", true, true);
    assert(!json_object_get(delivered, "caption_entities"));

    char large[4097];
    memset(large, 'a', 4091);
    memcpy(large + 4091, "**b**", 6);
    char visible[4093];
    memset(visible, 'a', 4091);
    memcpy(visible + 4091, "b", 2);
    check_delivery("sendMessage", large, visible, false, false);
    check_entity(json_object_get(delivered, "entities"), 0, "bold", 4091, 1);
    json_decref(delivered);
    delivered = NULL;
}

static void check_thinking(void)
{
    const char* html = "<tg-thinking>⚙️ Проверяю условия сигнала в Wallet…</tg-thinking>";
    struct http_request request = {
        .body = json_pack("{s:i,s:I,s:b,s:{s:s}}", "chat_id", 9, "draft_id", (json_int_t)5000000000,
                          "can_stop", 1, "rich_message", "html", html),
    };
    expected = "https://api.telegram.org/bot123:fixture_only/sendRichMessageDraft";
    assert(bot_api_call("sendRichMessageDraft", &request).status == 200);
    assert(!expected && delivered);
    assert(json_integer_value(json_object_get(delivered, "draft_id")) == 5000000000);
    assert(json_is_true(json_object_get(delivered, "can_stop")));
    assert(!strcmp(json_string_value(json_object_get(json_object_get(delivered, "rich_message"), "html")), html));
    json_decref(delivered);
    delivered = NULL;
    json_decref(request.body);
}

static void check_buttons(void)
{
    json_t* body = json_pack("{s:s,s:{s:[[{s:s,s:s},{s:s,s:s}],[{s:s,s:s}],"
                             "[{s:s,s:s},{s:s,s:s}],[{s:s,s:s}]]}}",
                             "text", "**Черновик**", "reply_markup", "inline_keyboard",
                             "text", "Одобрить", "callback_data", "approval-1",
                             "text", "Отменить", "callback_data", "cancel-2",
                             "text", "🔄 Обновить график", "callback_data", "chart-3",
                             "text", "Лонг", "callback_data", "long-4",
                             "text", "Шорт", "callback_data", "short-5",
                             "text", "Настроить торговлю", "callback_data", "settings-6");
    json_t* original = json_deep_copy(body);
    struct http_request request = {.body = body};
    expected = "https://api.telegram.org/bot123:fixture_only/sendMessage";
    assert(bot_api_call("sendMessage", &request).status == 200);
    assert(!expected && delivered && json_equal(body, original));

    json_t* rows = json_object_get(json_object_get(delivered, "reply_markup"), "inline_keyboard");
    json_t* first = json_array_get(rows, 0);
    json_t* approve = json_array_get(first, 0);
    json_t* cancel = json_array_get(first, 1);
    json_t* refresh = json_array_get(json_array_get(rows, 1), 0);
    json_t* buy = json_array_get(json_array_get(rows, 2), 0);
    json_t* sell = json_array_get(json_array_get(rows, 2), 1);
    json_t* settings = json_array_get(json_array_get(rows, 3), 0);
    assert(!strcmp(json_string_value(json_object_get(approve, "text")), "✅ Одобрить"));
    assert(!strcmp(json_string_value(json_object_get(approve, "callback_data")), "approval-1"));
    assert(!strcmp(json_string_value(json_object_get(cancel, "text")), "✖️ Отменить"));
    assert(!strcmp(json_string_value(json_object_get(cancel, "callback_data")), "cancel-2"));
    assert(!strcmp(json_string_value(json_object_get(refresh, "text")), "🔄 Обновить график"));
    assert(!strcmp(json_string_value(json_object_get(buy, "text")), "↗️ Лонг"));
    assert(!strcmp(json_string_value(json_object_get(buy, "callback_data")), "long-4"));
    assert(!strcmp(json_string_value(json_object_get(sell, "text")), "↘️ Шорт"));
    assert(!strcmp(json_string_value(json_object_get(sell, "callback_data")), "short-5"));
    assert(!strcmp(json_string_value(json_object_get(settings, "text")), "⚙️ Настроить торговлю"));
    assert(!strcmp(json_string_value(json_object_get(settings, "callback_data")), "settings-6"));
    assert(!strcmp(json_string_value(json_object_get(delivered, "text")), "Черновик"));
    json_decref(delivered);
    delivered = NULL;
    json_decref(original);
    json_decref(body);
}

int main(void)
{
    struct http_response failure = {.transport_error = CURLE_SSL_CONNECT_ERROR};
    assert(!bot_api_unsent(&failure));
    failure.handshake_before_request = true;
    assert(bot_api_unsent(&failure));
    failure.transport_error = CURLE_OPERATION_TIMEDOUT;
    assert(!bot_api_unsent(&failure));
    failure.transport_error = CURLE_COULDNT_CONNECT;
    assert(bot_api_unsent(&failure));
    failure.status = 502;
    assert(!bot_api_unsent(&failure));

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
    check_markdown();
    check_thinking();
    check_buttons();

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
