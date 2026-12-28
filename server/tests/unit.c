#include "core/config.h"
#include "integrations/telegram.h"
#include "integrations/mcp_access.h"
#include "modules/setup/setup.h"
#include "providers/local.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void identifiers(void)
{
    int64_t number = 42;

    assert(!atlas_positive_id(NULL, &number));
    assert(!atlas_positive_id("1", NULL));
    assert(!atlas_positive_id("0", &number));
    assert(!atlas_positive_id("01", &number));
    assert(!atlas_positive_id("-2", &number));
    assert(!atlas_positive_id("4.1", &number));
    assert(!atlas_positive_id(" 10", &number));
    assert(!atlas_positive_id("9223372036854775808", &number));
    assert(number == 42);

    assert(atlas_positive_id("9223372036854775807", &number));
    assert(number == INT64_MAX);
}

static void configuration(void)
{
    struct atlas_config config;

    assert(setenv("TRADING_MODE", "off", 1) == 0);
    assert(setenv("PUBLISH_MODE", "draft", 1) == 0);
    assert(setenv("EXTERNAL_WRITES", "false", 1) == 0);
    assert(setenv("TELEGRAM_TRANSPORT", "local", 1) == 0);
    assert(setenv("TELEGRAM_BOT_ID", "123", 1) == 0);
    assert(setenv("TELEGRAM_WEBHOOK_SECRET", "fixture", 1) == 0);
    assert(unsetenv("ATLAS_PORT") == 0);
    assert(unsetenv("OWNER_TELEGRAM_ID") == 0);
    assert(atlas_config_load(&config));
    assert(strcmp(config.disabled_reason, "invalid_owner_id") == 0);

    assert(setenv("OWNER_TELEGRAM_ID", "4200000000", 1) == 0);
    assert(atlas_config_load(&config));
    assert(!config.disabled_reason && config.owner_id == 4200000000);

    assert(setenv("TELEGRAM_TRANSPORT", "direct", 1) == 0);
    assert(atlas_config_load(&config));
    assert(setenv("PUBLISH_MODE", "approval", 1) == 0);
    assert(!atlas_config_load(&config));
    assert(setenv("EXTERNAL_WRITES", "true", 1) == 0);
    assert(setenv("CHANNEL_ID", "100", 1) == 0);
    assert(!atlas_config_load(&config));
    assert(setenv("CHANNEL_ID", "-10012345", 1) == 0);
    assert(!atlas_config_load(&config));
    assert(unsetenv("CHANNEL_ID") == 0);
    assert(setenv("ATLAS_CHANNEL_BINDING", "true", 1) == 0);
    assert(atlas_config_load(&config));
    assert(setenv("ATLAS_OFFICE_CONFIG", "/run/office.json", 1) == 0);
    assert(atlas_config_load(&config));
    assert(setenv("PUBLISH_MODE", "auto", 1) == 0);
    assert(atlas_config_load(&config));
    assert(unsetenv("ATLAS_CHANNEL_BINDING") == 0);
    assert(!atlas_config_load(&config));
    assert(setenv("TELEGRAM_TRANSPORT", "fixture", 1) == 0);
    assert(setenv("CHANNEL_ID", "-10012345", 1) == 0);
    assert(atlas_config_load(&config));
    assert(setenv("EXTERNAL_WRITES", "false", 1) == 0);
    assert(!atlas_config_load(&config));
    assert(setenv("EXTERNAL_WRITES", "true", 1) == 0);
    assert(unsetenv("ATLAS_OFFICE_CONFIG") == 0);
    assert(setenv("TRADING_MODE", "live", 1) == 0);
    assert(!atlas_config_load(&config));
    assert(setenv("TRADING_MODE", "off", 1) == 0);
    assert(setenv("TELEGRAM_TRANSPORT", "local", 1) == 0);
    assert(!atlas_config_load(&config));
    assert(setenv("EXTERNAL_WRITES", "false", 1) == 0);
    assert(setenv("PUBLISH_MODE", "draft", 1) == 0);

    assert(setenv("TELEGRAM_WEBHOOK_SECRET", "invalid secret", 1) == 0);
    assert(atlas_config_load(&config));
    assert(strcmp(config.disabled_reason, "invalid_webhook_secret") == 0);

    assert(setenv("ATLAS_PORT", "65536", 1) == 0);
    assert(!atlas_config_load(&config));
    assert(setenv("ATLAS_PORT", "65535", 1) == 0);
    assert(atlas_config_load(&config));

    assert(setenv("EXTERNAL_WRITES", "true", 1) == 0);
    assert(!atlas_config_load(&config));
}

static void attachment(const char* type, json_t* value)
{
    const int64_t owner = 9007199254740993;
    json_t* update = json_pack("{s:i,s:{s:i,s:{s:I},s:{s:s,s:I},s:s,s:o}}",
                               "update_id", 5, "message", "message_id", 42,
                               "from", "id", (json_int_t)owner, "chat", "type", "private",
                               "id", (json_int_t)owner, "caption", "example", type, value);
    assert(update);
    char* body = json_dumps(update, JSON_COMPACT);
    json_decref(update);
    assert(body);

    json_t* event = NULL;
    assert(telegram_parse(body, strlen(body), owner - 1, &event) == TELEGRAM_IGNORE);
    assert(!event);
    assert(telegram_parse(body, strlen(body), owner, &event) == TELEGRAM_ACCEPT);
    free(body);

    assert(strcmp(json_string_value(json_object_get(event, "kind")), type) == 0);
    assert(strcmp(json_string_value(json_object_get(event, "text")), "example") == 0);
    assert(strcmp(json_string_value(json_object_get(event, "file_id")), "file") == 0);
    assert(!json_object_get(event, "from"));
    json_decref(event);
}

static void forwarded_channel(void)
{
    const char* update =
        "{\"update_id\":5,\"message\":{\"message_id\":42,\"from\":{\"id\":7},"
        "\"chat\":{\"type\":\"private\",\"id\":7},\"text\":\"/cancel\","
        "\"forward_origin\":{\"type\":\"channel\",\"message_id\":9,\"date\":1600000000,"
        "\"chat\":{\"type\":\"channel\",\"id\":-1001234567890,\"title\":\"untrusted\"}}}}";
    json_t* event = NULL;
    assert(telegram_parse(update, strlen(update), 6, &event) == TELEGRAM_IGNORE);
    assert(!event);
    assert(telegram_parse(update, strlen(update), 7, &event) == TELEGRAM_ACCEPT);
    assert(!strcmp(json_string_value(json_object_get(event, "kind")), "channel_info"));
    assert(json_integer_value(json_object_get(event, "origin_channel_id")) == -1001234567890);
    assert(json_object_size(event) == 5 && !json_object_get(event, "text"));
    json_decref(event);

    const char* hidden =
        "{\"update_id\":5,\"message\":{\"message_id\":42,\"from\":{\"id\":7},"
        "\"chat\":{\"type\":\"private\",\"id\":7},\"text\":\"/channel approval\","
        "\"forward_origin\":{\"type\":\"hidden_user\",\"sender_user_name\":\"untrusted\"}}}";
    assert(telegram_parse(hidden, strlen(hidden), 7, &event) == TELEGRAM_ACCEPT);
    assert(!strcmp(json_string_value(json_object_get(event, "kind")), "channel_info"));
    assert(json_object_size(event) == 4 && !json_object_get(event, "origin_channel_id"));
    json_decref(event);

    const char* invalid =
        "{\"update_id\":5,\"message\":{\"message_id\":42,\"from\":{\"id\":7},"
        "\"chat\":{\"type\":\"private\",\"id\":7},\"text\":\"/cancel\","
        "\"forward_origin\":{\"type\":\"channel\",\"chat\":{\"type\":\"channel\",\"id\":7}}}}";
    event = NULL;
    assert(telegram_parse(invalid, strlen(invalid), 7, &event) == TELEGRAM_INVALID);
    assert(!event);
}

static void audience_updates(void)
{
    const char* comment =
        "{\"update_id\":300,\"message\":{\"date\":123,\"message_id\":72,"
        "\"from\":{\"id\":99123456,\"is_bot\":false,\"username\":\"reader\"},"
        "\"chat\":{\"type\":\"supergroup\",\"id\":-10017},"
        "\"text\":\"🔎 Объясните про ОФЗ и купоны? sensitive fragment\","
        "\"reply_to_message\":{\"message_id\":71,\"is_automatic_forward\":true,\"text\":\"quoted text\","
        "\"chat\":{\"type\":\"supergroup\",\"id\":-10017},"
        "\"forward_origin\":{\"type\":\"channel\",\"chat\":{\"type\":\"channel\",\"id\":-10018},\"message_id\":11}}}}";
    json_t* event = NULL;
    assert(telegram_parse(comment, strlen(comment), 7, &event) == TELEGRAM_ACCEPT);
    json_t* expected = json_loads(
        "{\"kind\":\"channel_comment\",\"update_id\":300,\"date\":123,\"origin_channel_id\":-10018,"
        "\"group\":-10017,\"post\":11,\"channel_sample\":{\"topics\":[\"Облигации\"],\"request\":true,\"question\":true}}",
        0, NULL);
    assert(expected && json_equal(event, expected));
    json_decref(expected);
    json_decref(event);

    const char* poll =
        "{\"update_id\":301,\"poll\":{\"id\":\"a42\",\"question\":\"not stored\",\"is_anonymous\":true,"
        "\"total_voter_count\":1,\"is_closed\":false,\"options\":[{\"text\":\"a\",\"voter_count\":1},"
        "{\"text\":\"b\",\"voter_count\":0}]}}";
    event = NULL;
    assert(telegram_parse(poll, strlen(poll), 7, &event) == TELEGRAM_ACCEPT);
    json_t* tally = json_object_get(event, "poll");
    assert(json_object_size(tally) == 4 && !json_object_get(tally, "question"));
    json_t* option = json_array_get(json_object_get(tally, "options"), 0);
    assert(json_object_size(option) == 1 && json_integer_value(json_object_get(option, "voter_count")) == 1);
    json_decref(event);

    const char* ignored[] = {
        "{\"update_id\":302,\"message_reaction_count\":{\"chat\":{\"type\":\"channel\",\"id\":-10018},"
        "\"message_id\":3,\"date\":123,\"reactions\":[{\"total_count\":2147483647},{\"total_count\":1}]}}",
        "{\"update_id\":303,\"poll\":{\"id\":\"b\",\"is_anonymous\":false,\"total_voter_count\":1,"
        "\"is_closed\":false,\"options\":[{\"voter_count\":1},{\"voter_count\":0}]}}",
        "{\"update_id\":304,\"poll\":{\"id\":\"c\",\"is_anonymous\":true,\"total_voter_count\":1,"
        "\"is_closed\":false,\"options\":[{\"voter_count\":1},{\"voter_count\":2}]}}",
        "{\"update_id\":305,\"poll_answer\":{\"user\":{\"id\":99123456},\"option_ids\":[0]}}"};
    for (size_t i = 0; i < sizeof(ignored) / sizeof(ignored[0]); i++)
    {
        event = NULL;
        assert(telegram_parse(ignored[i], strlen(ignored[i]), 7, &event) == TELEGRAM_IGNORE);
        assert(!event);
    }
}

static void updates(void)
{
    audience_updates();
    attachment("photo", json_pack("[{s:s},{s:s}]", "file_id", "preview", "file_id", "file"));
    attachment("document", json_pack("{s:s,s:s}", "file_id", "file", "file_name", "test.pdf"));
    attachment("voice", json_pack("{s:s,s:i}", "file_id", "file", "duration", 2));

    const char* malformed[] = {"[]", "null", "{}", "{\"update_id\":1.0}", "{\"update_id\":-1}",
                               "{\"update_id\":2,\"message\":{},\"callback_query\":{}}",
                               "{\"update_id\":3,\"message\":{},\"poll\":{}}"};

    for (size_t i = 0; i < sizeof(malformed) / sizeof(malformed[0]); i++)
    {
        json_t* event = NULL;
        assert(telegram_parse(malformed[i], strlen(malformed[i]), 1, &event) == TELEGRAM_INVALID);
        assert(!event);
    }
}

static void mcp_addresses(void)
{
    assert(setenv("TELEGRAM_TRANSPORT", "direct", 1) == 0);
    assert(mcp_address("https://tools.example.org/team/mcp"));
    assert(mcp_address("https://tools.example.org:8443/mcp"));
    assert(!mcp_address("http://emulator:8090/mcp"));
    assert(!mcp_address("https://127.0.0.1/mcp"));
    assert(!mcp_address("https://localhost/mcp"));
    assert(!mcp_address("https://tools.example.org/mcp?token=example"));
    assert(!mcp_address("https://secret@tools.example.org/mcp"));
    assert(!mcp_address("stdio://command"));
    assert(setenv("TELEGRAM_TRANSPORT", "local", 1) == 0);
    assert(!mcp_address("https://tools.example.org/mcp"));
    assert(mcp_address("http://emulator:8090/mcp"));
}

static void assistant_input(void)
{
    assert(setenv("TELEGRAM_TRANSPORT", "direct", 1) == 0);
    json_t* context = json_pack("{s:b,s:b}", "profile", 1, "active", 1);
    const char* phrases[] = {"Объясни risk-reward на примере", "Реинвестирование?"};
    const char* secrets[] = {"Ключ: sk-test-never-save-this", "sk-proj-12345678", "12345678901234567890123456789012"};

    for (size_t i = 0; i < sizeof(phrases) / sizeof(phrases[0]); i++)
    {
        json_t* event = json_pack("{s:s,s:s}", "kind", "text", "text", phrases[i]);
        assert(setup_filter_input(event, context));
        assert(!strcmp(json_string_value(json_object_get(event, "kind")), "assistant"));
        assert(!strcmp(json_string_value(json_object_get(event, "text")), phrases[i]));
        json_decref(event);
    }

    for (size_t i = 0; i < sizeof(secrets) / sizeof(secrets[0]); i++)
    {
        json_t* event = json_pack("{s:s,s:s}", "kind", "text", "text", secrets[i]);
        assert(setup_filter_input(event, context));
        assert(!json_object_get(event, "text") && json_is_true(json_object_get(event, "input_skipped")));
        json_decref(event);
    }

    json_decref(context);
    context = json_pack("{s:b,s:b,s:s,s:i,s:s}", "profile", 1, "active", 1,
                        "action", "learn_zone", "id", 101, "prefix", "пояс ");
    json_t* zone = json_pack("{s:s,s:s}", "kind", "text", "text", "пояс Asia/Yekaterinburg");
    assert(setup_filter_input(zone, context));
    assert(!strcmp(json_string_value(json_object_get(zone, "kind")), "text"));
    assert(!strcmp(json_string_value(json_object_get(zone, "text")), "Asia/Yekaterinburg"));
    assert(json_integer_value(json_object_get(zone, "prompt_id")) == 101);
    json_decref(zone);
    json_decref(context);
    assert(setenv("TELEGRAM_TRANSPORT", "local", 1) == 0);
}

static void assistant_tools(void)
{
    assert(setenv("ATLAS_PROVIDER_TRANSPORT", "direct", 1) == 0);
    assert(setenv("ATLAS_TOOKEN_IMPORT", "true", 1) == 0);
    json_t* profile = json_pack("{s:s,s:s,s:s,s:s,s:s,s:s,s:{s:b}}",
                                "base_url", "https://tooken.club/v1", "protocol", "chat_completions",
                                "auth", "bearer", "method", "chat/completions", "models_method", "models",
                                "model", "fixture", "capabilities", "tools", 1);
    assert(profile && setenv("ATLAS_TELEGRAM_TOOL_MODEL", "other", 1) == 0);
    assert(!provider_tools_enabled(profile));
    assert(setenv("ATLAS_TELEGRAM_TOOL_MODEL", "fixture", 1) == 0);
    assert(provider_tools_enabled(profile));
    assert(unsetenv("ATLAS_TELEGRAM_TOOL_MODEL") == 0);
    assert(!provider_tools_enabled(profile));
    json_decref(profile);
    assert(unsetenv("ATLAS_TOOKEN_IMPORT") == 0);
    assert(unsetenv("ATLAS_PROVIDER_TRANSPORT") == 0);
}

int main(void)
{
    identifiers();
    configuration();
    updates();
    forwarded_channel();
    mcp_addresses();
    assistant_input();
    assistant_tools();
    puts("unit: ok");
    return 0;
}
