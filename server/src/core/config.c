#include "core/config.h"

#include <stdlib.h>
#include <string.h>

bool atlas_positive_id(const char* text, int64_t* value)
{
    if (!text || !value || *text < '1' || *text > '9')
    {
        return false;
    }

    int64_t number = 0;

    for (; *text; text++)
    {
        int digit = *text - '0';

        if (digit < 0 || digit > 9 || number > (INT64_MAX - digit) / 10)
        {
            return false;
        }

        number = number * 10 + digit;
    }

    *value = number;
    return true;
}

static bool allowed(const char* name, const char* expected)
{
    const char* value = getenv(name);
    return !value || strcmp(value, expected) == 0;
}

static bool valid_secret(const char* value)
{
    const char* alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
    return value && *value && strlen(value) <= 256 && strspn(value, alphabet) == strlen(value);
}

static const char* limit(const char* name, const char* fallback, int64_t max)
{
    const char* value = getenv(name);
    int64_t number;

    if (!value)
    {
        return fallback;
    }

    return atlas_positive_id(value, &number) && number <= max ? value : NULL;
}

bool atlas_config_load(struct atlas_config* config)
{
    const char* office = getenv("ATLAS_OFFICE_CONFIG");
    const char* writes = getenv("EXTERNAL_WRITES");
    bool office_writes = office && *office == '/' && writes && !strcmp(writes, "true");
    if (office && *office && *office != '/')
    {
        return false;
    }

    const char* transport = getenv("TELEGRAM_TRANSPORT");
    bool remote = transport && (!strcmp(transport, "direct") || !strcmp(transport, "fixture"));
    const char* channel = getenv("CHANNEL_ID");
    int64_t channel_id;
    bool managed = (transport && !strcmp(transport, "direct")) ||
                   (getenv("ATLAS_TEST_ASSISTANT") && allowed("ATLAS_TEST_ASSISTANT", "1"));
    bool bound = managed && getenv("ATLAS_CHANNEL_BINDING") && allowed("ATLAS_CHANNEL_BINDING", "true") &&
                 (allowed("PUBLISH_MODE", "approval") || allowed("PUBLISH_MODE", "auto"));
    bool legacy = !managed && (allowed("PUBLISH_MODE", "approval") || allowed("PUBLISH_MODE", "auto")) && channel &&
                  !strncmp(channel, "-100", 4) && channel[4] && atlas_positive_id(channel + 1, &channel_id);
    bool publishing = remote && writes && !strcmp(writes, "true") && getenv("PUBLISH_MODE") && (bound || legacy);

    if (!config || !allowed("TRADING_MODE", "off") || (!remote && !allowed("TELEGRAM_TRANSPORT", "local")) ||
        (!publishing && (!allowed("PUBLISH_MODE", "draft") || (!allowed("EXTERNAL_WRITES", "false") && !office_writes))))
    {
        return false;
    }

    const char* port = getenv("ATLAS_PORT");
    int64_t number = 8080;

    if (port && (!atlas_positive_id(port, &number) || number > UINT16_MAX))
    {
        return false;
    }

    const char* bind = getenv("ATLAS_BIND");

    *config = (struct atlas_config){
        .bind_address = bind ? bind : "127.0.0.1",
        .port = (uint16_t)number,
        .webhook_secret = getenv("TELEGRAM_WEBHOOK_SECRET"),
        .lease_seconds = limit("JOB_LEASE_SECONDS", "30", 3600),
        .max_attempts = limit("JOB_MAX_ATTEMPTS", "3", 100),
        .button_ttl = limit("BUTTON_TTL_SECONDS", "900", 86400),
        .queue_limit = limit("JOB_QUEUE_LIMIT", "1000", 1000000),
        .private_assistant = managed,
    };

    if (!config->lease_seconds || !config->max_attempts || !config->button_ttl || !config->queue_limit)
    {
        return false;
    }

    if (!atlas_positive_id(getenv("OWNER_TELEGRAM_ID"), &config->owner_id))
    {
        config->disabled_reason = "invalid_owner_id";
    }
    else if (!atlas_positive_id(getenv("TELEGRAM_BOT_ID"), &config->bot_id))
    {
        config->disabled_reason = "invalid_bot_id";
    }
    else if (!valid_secret(config->webhook_secret))
    {
        config->disabled_reason = "invalid_webhook_secret";
    }

    return true;
}
