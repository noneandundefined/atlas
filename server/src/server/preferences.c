#include "server/api.h"
#include "integrations/http.h"

#include <openssl/crypto.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

static bool configured(const char* key, const char* expected)
{
    const char* value = getenv(key);
    return value && !strcmp(value, expected);
}

static bool channel_valid(const char* value)
{
    if (!value || value[0] != '-' || strlen(value) != 14 || strspn(value + 1, "0123456789") != 13)
    {
        return false;
    }

    long long id = strtoll(value, NULL, 10);
    return id >= -1997852516352LL && id <= -1000000000001LL;
}

static bool positive_number(const char* text, size_t limit)
{
    return text && *text >= '1' && *text <= '9' && strlen(text) <= limit &&
           !text[strspn(text, "0123456789")];
}

// Links are parsed locally. Only an @username or numeric chat_id is sent to the Bot API.
static json_t* channel_target(const char* input)
{
    if (!input || !*input || strlen(input) > 512 || strpbrk(input, " \t\r\n\\"))
    {
        return NULL;
    }
    if (channel_valid(input))
    {
        return json_integer(strtoll(input, NULL, 10));
    }

    char path[513];
    const char* name = input;
    if (*name == '@')
    {
        name++;
    }
    else
    {
        if (!strncasecmp(name, "https://", 8))
        {
            name += 8;
        }
        else if (!strncasecmp(name, "http://", 7))
        {
            name += 7;
        }
        if (strncasecmp(name, "t.me/", 5))
        {
            return NULL;
        }

        name += 5;
        size_t length = strcspn(name, "?#");
        memcpy(path, name, length);
        path[length] = 0;
        if (length && path[length - 1] == '/')
        {
            path[--length] = 0;
        }
        if (!length || path[0] == '/' || path[length - 1] == '/' || strstr(path, "//"))
        {
            return NULL;
        }

        bool private_post = !strncmp(path, "c/", 2);
        char* cursor = NULL;
        name = strtok_r(path + (private_post || !strncmp(path, "s/", 2) ? 2 : 0), "/", &cursor);
        char* post = strtok_r(NULL, "/", &cursor);
        char* nested = strtok_r(NULL, "/", &cursor);
        if (!name || (post && !positive_number(post, 10)) ||
            (nested && (!positive_number(nested, 10) || strtok_r(NULL, "/", &cursor))))
        {
            return NULL;
        }
        if (private_post)
        {
            if (!post || !positive_number(name, 12))
            {
                return NULL;
            }
            // https://core.telegram.org/api/bots/ids#supergroup-channel-ids
            long long id = strtoll(name, NULL, 10);
            return id <= 997852516352LL ? json_integer(-1000000000000LL - id) : NULL;
        }
    }

    const char* valid = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_";
    if (!*name || strlen(name) > 32 || name[strspn(name, valid)] || !strcasecmp(name, "joinchat"))
    {
        return NULL;
    }
    return json_sprintf("@%s", name);
}

static json_t* telegram_lookup(const char* method, json_t* body, bool* denied)
{
    char url[384];
    int n = snprintf(url, sizeof(url), "%s/bot%s/%s",
                     api_demo() ? "http://fixture:8100" : "https://api.telegram.org",
                     api_demo() ? "fixture" : api_bot_token(), method);
    if (!body || n <= 0 || (size_t)n >= sizeof(url))
    {
        OPENSSL_cleanse(url, sizeof(url));
        json_decref(body);
        return NULL;
    }

    struct http_response response = http_post(&(struct http_request){.url = url, .body = body, .public_https = !api_demo()});
    OPENSSL_cleanse(url, sizeof(url));
    json_decref(body);
    json_t* result = NULL;
    *denied = response.status == 400 || response.status == 403;
    if (response.status == 200 && json_is_true(json_object_get(response.body, "ok")))
    {
        result = json_incref(json_object_get(response.body, "result"));
    }
    json_decref(response.body);
    free(response.download);
    return result;
}

static bool channel_matches(json_t* target, json_t* chat)
{
    if (json_is_integer(target))
    {
        return json_equal(target, json_object_get(chat, "id"));
    }

    const char* requested = json_string_value(target) + 1;
    const char* primary = api_string(chat, "username");
    if (primary && !strcasecmp(primary, requested))
    {
        return true;
    }
    size_t i;
    json_t* name;
    json_array_foreach(json_object_get(chat, "active_usernames"), i, name)
    {
        if (json_is_string(name) && !strcasecmp(json_string_value(name), requested))
        {
            return true;
        }
    }
    return false;
}

static json_t* inspect_channel(struct api_request* r, const char* channel)
{
    json_t* target = channel_target(channel);
    if (!target)
    {
        return api_error(r, 400, "invalid_channel");
    }

    bool denied = false;
    json_t* chat = telegram_lookup("getChat", json_pack("{s:O}", "chat_id", target), &denied);
    bool matches = chat && channel_matches(target, chat);
    json_decref(target);
    if (!chat)
    {
        return denied ? api_error(r, 422, "channel_inaccessible") : api_error(r, 502, "telegram_unavailable");
    }

    json_int_t id = json_integer_value(json_object_get(chat, "id"));
    char number[32];
    snprintf(number, sizeof(number), "%" JSON_INTEGER_FORMAT, id);
    const char* type = api_string(chat, "type");
    const char* title = api_string(chat, "title");
    if (!type || strcmp(type, "channel") || !channel_valid(number) || !title || !*title || strlen(title) > 512)
    {
        json_decref(chat);
        return api_error(r, 422, "channel_required");
    }
    if (!matches)
    {
        json_decref(chat);
        return api_error(r, 409, "channel_changed");
    }

    json_int_t bot = strtoll(getenv("TELEGRAM_BOT_ID"), NULL, 10);
    json_t* member = telegram_lookup("getChatMember", json_pack("{s:I,s:I}", "chat_id", id, "user_id", bot), &denied);
    json_t* user = json_object_get(member, "user");
    const char* role = api_string(member, "status");
    bool allowed = role && !strcmp(role, "administrator") &&
                   json_integer_value(json_object_get(user, "id")) == bot &&
                   json_is_true(json_object_get(user, "is_bot")) &&
                   json_is_true(json_object_get(member, "can_post_messages"));
    bool unavailable = !member && !denied;
    json_decref(member);
    if (!allowed)
    {
        json_decref(chat);
        return unavailable ? api_error(r, 502, "telegram_unavailable") : api_error(r, 422, "channel_forbidden");
    }

    json_t* result = json_pack("{s:s,s:s,s:s?}", "channel_id", number, "title", title, "username", api_string(chat, "username"));
    json_decref(chat);
    return result;
}

static json_t* check_channel(struct api_request* r)
{
    if (json_object_size(r->body) != 1)
    {
        return api_error(r, 400, "invalid_channel");
    }
    return inspect_channel(r, api_string(r->body, "channel"));
}

bool preferences_init(PGconn* db)
{
    bool demo = api_demo();
    bool writes = configured("EXTERNAL_WRITES", "true");
    bool automatic = demo || (writes && configured("PUBLISH_MODE", "auto"));
    bool manual = automatic || (writes && configured("PUBLISH_MODE", "approval"));
    bool trading = demo || (writes && configured("TRADING_MODE", "confirm"));
    const char* channel = demo ? "-1001234567890" : getenv("CHANNEL_ID");
    const char* args[] = {
        demo || configured("ATLAS_NEWS_DIRECT", "true") ? "true" : "false",
        configured("ATLAS_NOTIFICATIONS", "true") ? "true" : "false",
        manual ? "true" : "false", automatic ? "true" : "false",
        channel_valid(channel) ? channel : NULL, trading ? "true" : "false"};
    return api_exec(db,
                    "INSERT INTO owner_preferences(news,notifications,publishing,automatic,"
                    "channel_id,trading) VALUES($1,$2,$3,$4,$5,$6) "
                    "ON CONFLICT DO NOTHING",
                    6, args);
}

bool preferences_publish(PGconn* db, bool automatic)
{
    const char* mode = automatic ? "true" : "false";
    json_t* result = api_query(db,
                               "SELECT to_jsonb(publishing AND (NOT $1::bool OR automatic)) "
                               "FROM owner_preferences WHERE singleton",
                               1, &mode);
    bool allowed = json_is_true(result);
    json_decref(result);
    return allowed;
}

static json_t* preferences(struct api_request* r)
{
    return api_query(r->db, "SELECT to_jsonb(p)-'singleton' FROM owner_preferences p WHERE singleton", 0, NULL);
}

static json_t* bind_channel(struct api_request* r)
{
    json_t* value = json_object_get(r->body, "channel_id");
    json_t* source = json_object_get(r->body, "channel");
    json_t* previous = json_object_get(r->body, "previous_channel_id");
    const char* id = json_string_value(value);
    size_t fields = 1u + (source != NULL) + (previous != NULL);
    if (json_object_size(r->body) != fields || (!json_is_null(value) && !channel_valid(id)) ||
        (source && (!previous || !id || !json_is_string(source))) ||
        (previous && !json_is_null(previous) && (!json_is_string(previous) || json_string_length(previous) > 17)))
    {
        return api_error(r, 400, "invalid_preferences");
    }

    // Older clients submit just a numeric ID. Snapshot the binding before network I/O.
    json_t* expected = previous ? json_incref(previous) : api_query(r->db, "SELECT to_jsonb(channel_id) FROM owner_preferences WHERE singleton", 0, NULL);
    if (!expected)
    {
        return NULL;
    }
    if (id)
    {
        json_t* checked = inspect_channel(r, source ? json_string_value(source) : id);
        if (!checked || r->status != 200)
        {
            json_decref(expected);
            return checked;
        }
        bool matches = json_equal(json_object_get(checked, "channel_id"), value);
        json_decref(checked);
        if (!matches)
        {
            json_decref(expected);
            return api_error(r, 409, "channel_changed");
        }
    }

    const char* args[] = {id, json_string_value(expected)};
    json_t* result = api_query(r->db,
                               "UPDATE owner_preferences p SET channel_id=$1 WHERE singleton AND "
                               "channel_id IS NOT DISTINCT FROM $2 RETURNING to_jsonb(p)-'singleton'",
                               2, args);
    json_decref(expected);
    return json_is_null(result) ? api_error(r, 409, "channel_changed") : result;
}

static bool valid_patch(json_t* data)
{
    if (!json_object_size(data))
    {
        return false;
    }

    const char* key;
    json_t* value;
    json_object_foreach(data, key, value)
    {
        if (!strcmp(key, "news") || !strcmp(key, "notifications") ||
            !strcmp(key, "trading") || !strcmp(key, "publishing"))
        {
            if (!json_is_boolean(value))
            {
                return false;
            }
        }
        else
        {
            return false;
        }
    }

    return true;
}

static json_t* update(struct api_request* r)
{
    if (json_object_get(r->body, "channel_id"))
    {
        return bind_channel(r);
    }
    if (!valid_patch(r->body))
    {
        return api_error(r, 400, "invalid_preferences");
    }

    char* encoded = json_dumps(r->body, JSON_COMPACT);
    if (!encoded)
    {
        return NULL;
    }

    // Merge only the supplied fields so two tabs can update different settings.
    // The GUI can opt out of legacy automatic publishing but never grant it.
    const char* args[] = {encoded};
    json_t* result = api_query(r->db,
                               "UPDATE owner_preferences p SET news=coalesce((v->>'news')::bool,news),"
                               "notifications=coalesce((v->>'notifications')::bool,notifications),"
                               "publishing=coalesce((v->>'publishing')::bool,publishing),"
                               "automatic=automatic AND NOT (v ? 'publishing'),"
                               "trading=coalesce((v->>'trading')::bool,trading) "
                               "FROM (SELECT $1::jsonb AS v) patch WHERE singleton RETURNING to_jsonb(p)-'singleton'",
                               1, args);
    free(encoded);
    return result;
}

const struct api_route preferences_routes[] = {
    {"GET", "/api/v1/settings", preferences},
    {"POST", "/api/v1/settings/channel/check", check_channel},
    {"POST", "/api/v1/settings/update", update},
    {NULL, NULL, NULL}};
