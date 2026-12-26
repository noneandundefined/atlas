#include "core/config.h"
#include "integrations/telegram.h"
#include "integrations/mcp_access.h"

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
    assert(!atlas_config_load(&config));
    assert(unsetenv("ATLAS_CHANNEL_BINDING") == 0);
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

static void updates(void)
{
    attachment("photo", json_pack("[{s:s},{s:s}]", "file_id", "preview", "file_id", "file"));
    attachment("document", json_pack("{s:s,s:s}", "file_id", "file", "file_name", "test.pdf"));
    attachment("voice", json_pack("{s:s,s:i}", "file_id", "file", "duration", 2));

    const char* malformed[] = {"[]", "null", "{}", "{\"update_id\":1.0}", "{\"update_id\":-1}",
                               "{\"update_id\":2,\"message\":{},\"callback_query\":{}}"};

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

int main(void)
{
    identifiers();
    configuration();
    updates();
    forwarded_channel();
    mcp_addresses();
    puts("unit: ok");
    return 0;
}
