#include "server/api.h"
#include "integrations/http.h"

#include <openssl/crypto.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct connector
{
    const char* name;
    const char* url;
    const char* extra;
};

static const struct connector services[] = {
    {"github", "https://api.github.com/user", "User-Agent: Atlas-Server"},
    {"trello", "https://api.trello.com/1/members/me?fields=id", NULL},
    {"notion", "https://api.notion.com/v1/users/me", "Notion-Version: 2022-06-28"},
    {"figma", "https://api.figma.com/v1/me", NULL},
    {"drive", "https://www.googleapis.com/drive/v3/about?fields=user", NULL},
    {"calendar", "https://www.googleapis.com/calendar/v3/users/me/calendarList?maxResults=1", NULL},
    {"sheets", "https://www.googleapis.com/drive/v3/files?pageSize=1&fields=files(id)&q=mimeType%3D%27application%2Fvnd.google-apps.spreadsheet%27", NULL},
    {"youtube", "https://www.googleapis.com/youtube/v3/channels?part=id,statistics&mine=true", NULL},
    {"threads", "https://graph.threads.com/v1.0/me?fields=id,username", NULL},
    {NULL, NULL, NULL}};

static const struct connector* find_service(const char* name)
{
    for (const struct connector* service = services; name && service->name; service++)
    {
        if (!strcmp(name, service->name))
        {
            return service;
        }
    }

    return NULL;
}

static json_t* probe(const struct connector* service, const char* token, bool insights)
{
    char url[128];
    char auth[4200];
    const char* address = service->url;
    int n = snprintf(auth, sizeof(auth), "Authorization: Bearer %s", token);
    if (api_demo())
    {
        int length = snprintf(url, sizeof(url), "http://fixture:8100/%s%s", service->name, insights ? "/insights" : "");
        if (length <= 0 || (size_t)length >= sizeof(url))
        {
            return NULL;
        }
        address = url;
    }
    else if (!strcmp(service->name, "trello"))
    {
        const char* split = strchr(token, ':');
        if (!split || split == token || !split[1])
        {
            return NULL;
        }

        n = snprintf(auth, sizeof(auth), "Authorization: OAuth oauth_consumer_key=\"%.*s\", oauth_token=\"%s\"",
                     (int)(split - token), token, split + 1);
    }
    else if (insights)
    {
        address = "https://graph.threads.com/v1.0/me/threads_insights?metric=followers_count,views,likes,replies,reposts,quotes";
    }

    if (n <= 0 || (size_t)n >= sizeof(auth))
    {
        return NULL;
    }

    struct http_response response = http_post(&(struct http_request){
        .get = true, .url = address, .authorization = auth, .extra_header = service->extra, .public_https = !api_demo()});
    OPENSSL_cleanse(auth, sizeof(auth));
    free(response.download);
    json_t* data = response.body;
    if (response.status != 200 || !json_is_object(data) || json_object_get(data, "error") ||
        (!strcmp(service->name, "youtube") && !json_array_size(json_object_get(data, "items"))))
    {
        json_decref(data);
        return NULL;
    }

    return data;
}

static json_t* connections(struct api_request* r)
{
    json_t* result = api_query(r->db,
                               "SELECT coalesce(jsonb_object_agg(name,jsonb_build_object('available',available,'checked_at',checked_at)),"
                               "'{}') FROM credentials WHERE name<>'tooken'",
                               0, NULL);
    for (const struct connector* service = services; result && service->name; service++)
    {
        if (!json_object_get(result, service->name) && json_object_set_new(result, service->name, json_null()))
        {
            json_decref(result);
            return NULL;
        }
    }

    return result;
}

static json_t* configure(struct api_request* r)
{
    const char* name = api_string(r->body, "service");
    const struct connector* service = find_service(name);
    bool connect = !strcmp(r->path, "/api/v1/integrations/connect");
    if (!service || json_object_size(r->body) != (connect ? 2u : 1u))
    {
        return api_error(r, 400, "unknown_integration");
    }

    if (!strcmp(r->path, "/api/v1/integrations/disconnect"))
    {
        return api_store_secret(r->db, name, NULL) ? connections(r) : NULL;
    }

    char* saved = connect ? NULL : api_probe_secret(r->db, name);
    const char* token = connect ? api_string(r->body, "token") : saved;
    if (!api_valid_token(token))
    {
        free(saved);
        return api_error(r, 400, "credential_required");
    }

    json_t* data = probe(service, token, false);
    bool ok = connect ? (data && api_store_secret(r->db, name, token))
                      : api_exec(r->db, "UPDATE credentials SET available=$2,checked_at=now() WHERE name=$1",
                                 2, (const char*[]){name, data ? "true" : "false"});
    if (saved)
    {
        OPENSSL_cleanse(saved, strlen(saved));
        free(saved);
    }

    if (!data)
    {
        return api_error(r, 502, "access_check_failed");
    }

    json_decref(data);
    return ok ? connections(r) : NULL;
}

static void save_metrics(PGconn* db, const char* platform, const char* subscribers, const char* views, const char* interactions)
{
    if (!subscribers && !views && !interactions)
    {
        return;
    }

    api_exec(db,
             "INSERT INTO audience(platform,subscribers,views,engagement) VALUES($1,$2,$3,$4) "
             "ON CONFLICT(platform,day) DO UPDATE SET subscribers=excluded.subscribers,views=excluded.views,"
             "engagement=excluded.engagement,measured_at=now()",
             4,
             (const char*[]){platform, subscribers, views, interactions});
}

static void telegram_metrics(PGconn* db)
{
    if (api_demo())
    {
        return;
    }

    json_t* channel = api_query(db, "SELECT to_jsonb(channel_id) FROM owner_preferences", 0, NULL);
    if (!json_is_string(channel))
    {
        json_decref(channel);
        return;
    }

    char url[384];
    int n = snprintf(url, sizeof(url), "https://api.telegram.org/bot%s/getChatMemberCount", api_bot_token());
    json_t* payload = json_pack("{s:o}", "chat_id", channel);
    if (n > 0 && (size_t)n < sizeof(url) && payload)
    {
        struct http_response response = http_post(&(struct http_request){.url = url, .body = payload, .public_https = true});
        json_t* count = json_object_get(response.body, "result");
        if (response.status == 200 && json_is_true(json_object_get(response.body, "ok")) && json_is_integer(count))
        {
            char members[32];
            snprintf(members, sizeof(members), "%" JSON_INTEGER_FORMAT, json_integer_value(count));
            save_metrics(db, "telegram", members, NULL, NULL);
        }

        json_decref(response.body);
        free(response.download);
    }
    json_decref(payload);
}

static void threads_metrics(PGconn* db, json_t* data)
{
    char followers[32] = {0};
    char views[32] = {0};
    char reactions[32] = {0};
    int covered = 0;
    json_int_t sum = 0;
    json_t* metric;
    size_t i;
    json_array_foreach(json_object_get(data, "data"), i, metric)
    {
        const char* key = api_string(metric, "name");
        json_t* total = json_object_get(json_object_get(metric, "total_value"), "value");
        if (!key || !json_is_integer(total) || json_integer_value(total) < 0 || json_integer_value(total) > 1000000000000000LL)
        {
            continue;
        }

        if (!strcmp(key, "followers_count"))
        {
            snprintf(followers, sizeof(followers), "%" JSON_INTEGER_FORMAT, json_integer_value(total));
        }
        else if (!strcmp(key, "views"))
        {
            snprintf(views, sizeof(views), "%" JSON_INTEGER_FORMAT, json_integer_value(total));
        }
        else if (!strcmp(key, "likes") || !strcmp(key, "replies") || !strcmp(key, "reposts") || !strcmp(key, "quotes"))
        {
            sum += json_integer_value(total);
            covered++;
        }
    }

    snprintf(reactions, sizeof(reactions), "%" JSON_INTEGER_FORMAT, sum);
    save_metrics(db, "threads", *followers ? followers : NULL, *views ? views : NULL, covered == 4 ? reactions : NULL);
}

static void collect(PGconn* db, const char* name)
{
    char* token = api_secret(db, name);
    if (!token)
    {
        return;
    }

    bool threads = !strcmp(name, "threads");
    json_t* data = probe(find_service(name), token, threads);
    OPENSSL_cleanse(token, strlen(token));
    free(token);
    if (threads)
    {
        threads_metrics(db, data);
    }
    else
    {
        json_t* item = json_array_get(json_object_get(data, "items"), 0);
        json_t* stats = json_object_get(item, "statistics");
        bool hidden = json_is_true(json_object_get(stats, "hiddenSubscriberCount"));
        save_metrics(db, name, hidden ? NULL : api_string(stats, "subscriberCount"), api_string(stats, "viewCount"), NULL);
    }
    json_decref(data);
}

void integration_tick(PGconn* db)
{
    if (api_cache_lock("audience", 3600))
    {
        telegram_metrics(db);
        collect(db, "threads");
        collect(db, "youtube");
    }
}

static json_t* audience(struct api_request* r)
{
    if (!strcmp(r->path, "/api/v1/statistics/refresh"))
    {
        if (!api_cache_lock("audience_manual", 30))
        {
            return api_error(r, 429, "refresh_limited");
        }

        telegram_metrics(r->db);
        collect(r->db, "threads");
        collect(r->db, "youtube");
    }

    return api_query(r->db,
                     "SELECT jsonb_build_object('demo',(SELECT demo FROM installation),"
                     "'history',coalesce((SELECT jsonb_agg(to_jsonb(a) ORDER BY day DESC,platform) FROM audience a WHERE day>=current_date-89),'[]'),"
                     "'latest',coalesce((SELECT jsonb_object_agg(platform,to_jsonb(a)) FROM "
                     "(SELECT DISTINCT ON(platform) * FROM audience ORDER BY platform,day DESC) a),'{}'),"
                     "'subscriber_sum',(SELECT sum(subscribers) FROM audience WHERE day=current_date))",
                     0, NULL);
}

const struct api_route integration_routes[] = {
    {"GET", "/api/v1/integrations", connections},
    {"POST", "/api/v1/integrations/connect", configure},
    {"POST", "/api/v1/integrations/check", configure},
    {"POST", "/api/v1/integrations/disconnect", configure},
    {"GET", "/api/v1/statistics", audience},
    {"POST", "/api/v1/statistics/refresh", audience},
    {0}};
