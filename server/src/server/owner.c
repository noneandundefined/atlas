#include "server/market.h"
#include "integrations/http.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static json_t* logout(struct api_request* r)
{
    char digest[65];
    if (!api_digest(r->session, digest))
    {
        return NULL;
    }

    return api_query(r->db, "UPDATE sessions SET revoked=true WHERE digest=$1 RETURNING '{\"ok\":true}'::json",
                     1, (const char*[]){digest});
}

static json_t* profile(struct api_request* r)
{
    return api_query(r->db,
                     "SELECT jsonb_build_object('id',owner_id::text,'nickname',coalesce(nickname,telegram_name,telegram_username),"
                     "'username',telegram_username,'avatar',coalesce(avatar,telegram_avatar),'description',description,"
                     "'mini',$1::boolean,'demo',demo) FROM installation",
                     1, (const char*[]){r->mini ? "true" : "false"});
}

static json_t* update_profile(struct api_request* r)
{
    const char* nickname = api_string(r->body, "nickname");
    const char* avatar = api_string(r->body, "avatar");
    const char* description = api_string(r->body, "description");
    if ((!nickname && !avatar && !description) || (nickname && strlen(nickname) > 160) ||
        (description && strlen(description) > 3000) ||
        (avatar && *avatar && (strncmp(avatar, "https://", 8) || !avatar[8] || strlen(avatar) > 2048 || strpbrk(avatar, " \t\r\n@"))))
    {
        return api_error(r, 400, "invalid_profile");
    }

    if (!api_exec(r->db,
                  "UPDATE installation SET nickname=nullif(coalesce($1,nickname),''),"
                  "avatar=nullif(coalesce($2,avatar),''),description=coalesce($3,description)",
                  3, (const char*[]){nickname, avatar, description}))
    {
        return NULL;
    }

    return profile(r);
}

static json_t* notes(struct api_request* r)
{
    const char* before = api_string(r->body, "before");
    if (before && (!*before || strlen(before) > 18 || before[strspn(before, "0123456789")]))
    {
        return api_error(r, 400, "bad_cursor");
    }

    return api_query(r->db,
                     "SELECT coalesce(jsonb_agg(row_to_json(n) ORDER BY n.id DESC),'[]') FROM "
                     "(SELECT * FROM notes WHERE ($1::bigint IS NULL OR id<$1) ORDER BY id DESC LIMIT 50) n",
                     1, &before);
}

static bool valid_note(json_t* data)
{
    const char* title = api_string(data, "title");
    const char* body = api_string(data, "body");
    return title && strlen(title) <= 512 && body && *body && strlen(body) <= 32768;
}

static json_t* note_create(struct api_request* r)
{
    const char* kind = api_string(r->body, "kind");
    const char* id = api_string(r->body, "request_id");
    if (!valid_note(r->body) || !kind || (strcmp(kind, "diary") && strcmp(kind, "note")) || !id || strlen(id) != 36)
    {
        return api_error(r, 400, "invalid_note");
    }

    const char* args[] = {id, kind, api_string(r->body, "title"), api_string(r->body, "body")};
    json_t* out = api_query(r->db,
                            "INSERT INTO notes(request_id,kind,title,body) "
                            "SELECT $1::uuid,$2,$3,$4 WHERE pg_input_is_valid($1::text,'uuid') "
                            "ON CONFLICT(request_id) DO UPDATE SET request_id=excluded.request_id "
                            "WHERE notes.title=excluded.title AND notes.body=excluded.body AND notes.kind=excluded.kind "
                            "RETURNING to_jsonb(notes)",
                            4, args);
    return json_is_null(out) ? api_error(r, 409, "request_conflict") : out;
}

static json_t* note_change(struct api_request* r)
{
    bool remove = !strcmp(r->path, "/api/v1/notes/delete");
    if ((!remove && !valid_note(r->body)) ||
        json_integer_value(json_object_get(r->body, "id")) <= 0 ||
        json_integer_value(json_object_get(r->body, "version")) <= 0)
    {
        return api_error(r, 400, "invalid_note");
    }

    char* encoded = json_dumps(r->body, JSON_COMPACT);
    if (!encoded)
    {
        return NULL;
    }

    const char* sql = remove
                          ? "DELETE FROM notes WHERE id=($1::jsonb->>'id')::bigint AND version=($1::jsonb->>'version')::bigint "
                            "RETURNING jsonb_build_object('deleted',id)"
                          : "UPDATE notes SET version=version+1,title=$1::jsonb->>'title',body=$1::jsonb->>'body',updated_at=now() "
                            "WHERE id=($1::jsonb->>'id')::bigint AND version=($1::jsonb->>'version')::bigint RETURNING to_jsonb(notes)";
    json_t* out = api_query(r->db, sql, 1, (const char*[]){encoded});
    free(encoded);
    return json_is_null(out) ? api_error(r, 409, "note_changed") : out;
}

bool api_notify(PGconn* db, const char* kind, const char* summary, const char* target)
{
    return api_exec(db,
                    "WITH added AS (INSERT INTO notifications(kind,summary,target) VALUES($1,left($2,512),$3) "
                    "ON CONFLICT DO NOTHING RETURNING kind) "
                    "INSERT INTO activity(actor,action,status) SELECT 'atlas',kind,200 FROM added",
                    3, (const char*[]){kind, summary, target});
}

static json_t* notifications(struct api_request* r)
{
    const char* summary = api_string(r->body, "summary");
    if (summary && strcmp(summary, "1"))
    {
        return api_error(r, 400, "invalid_input");
    }

    // The bell and the latest page must reflect the same database snapshot.
    const char* include_count = summary ? "true" : "false";
    return api_query(r->db,
                     "SELECT CASE WHEN $1::bool THEN jsonb_build_object('items',items,'unread_count',"
                     "(SELECT count(*) FROM notifications WHERE read_at IS NULL)) ELSE items END FROM "
                     "(SELECT coalesce(jsonb_agg(to_jsonb(n) ORDER BY id DESC),'[]') AS items FROM "
                     "(SELECT id,kind,summary,target,created_at,read_at,delivery FROM notifications ORDER BY id DESC LIMIT 150) n) page",
                     1, &include_count);
}

static json_t* mark_read(struct api_request* r)
{
    bool all = !strcmp(r->path, "/api/v1/notifications/read-all");
    json_int_t id = json_integer_value(json_object_get(r->body, all ? "through_id" : "id"));
    if (id <= 0 || (all && json_object_size(r->body) != 1))
    {
        return api_error(r, 400, "invalid_id");
    }

    char number[32];
    int size = snprintf(number, sizeof(number), "%" JSON_INTEGER_FORMAT, id);
    if (size <= 0 || (size_t)size >= sizeof(number))
    {
        return NULL;
    }

    // A retry only touches unread events through the original page head.
    const char* sql = all
                          ? "WITH head AS (SELECT id FROM notifications WHERE id=$1),"
                            "marked AS (UPDATE notifications SET read_at=now() "
                            "WHERE read_at IS NULL AND id<=(SELECT id FROM head) RETURNING 1) "
                            "SELECT jsonb_build_object('updated',(SELECT count(*) FROM marked)) FROM head"
                          : "UPDATE notifications SET read_at=coalesce(read_at,now()) WHERE id=$1 "
                            "RETURNING jsonb_build_object('id',id,'read_at',read_at)";
    json_t* out = api_query(r->db, sql, 1, (const char*[]){number});
    return json_is_null(out) ? api_error(r, 404, "notification_missing") : out;
}

static json_t* activity(struct api_request* r)
{
    return api_query(r->db,
                     "SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY day DESC),'[]') FROM "
                     "(SELECT at::date AS day,actor,count(*) actions,count(*) FILTER(WHERE status>=400) errors "
                     "FROM activity WHERE at>=current_date-89 GROUP BY 1,2) a",
                     0, NULL);
}

static json_t* system_status(struct api_request* r)
{
    return api_query(r->db,
                     "SELECT jsonb_build_object('workers',coalesce(jsonb_object_agg(role,checked_at),'{}'),"
                     "'demo',(SELECT demo FROM installation),'utc',now()) FROM workers",
                     0, NULL);
}

static const char* deliver(json_t* entry, char receipt[32])
{
    const char* username = getenv("TELEGRAM_BOT_NAME");
    if (!json_is_true(json_object_get(entry, "notify")) || !username || !*username || strlen(username) > 32 ||
        username[strspn(username, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_")])
    {
        return "internal";
    }

    char url[384];
    char link[180];
    int n = snprintf(link, sizeof(link), "https://t.me/%s?startapp=%s", username, api_string(entry, "target"));
    int m = snprintf(url, sizeof(url), "%s/bot%s/sendMessage",
                     api_demo() ? "http://fixture:8100" : "https://api.telegram.org",
                     api_demo() ? "fixture" : api_bot_token());
    if (n <= 0 || (size_t)n >= sizeof(link) || m <= 0 || (size_t)m >= sizeof(url))
    {
        return "failed";
    }

    json_t* payload = json_pack("{s:s,s:s,s:{s:[[{s:s,s:s}]]}}",
                                "chat_id", getenv("OWNER_TELEGRAM_ID"), "text", api_string(entry, "summary"),
                                "reply_markup", "inline_keyboard", "text", "Открыть в Atlas", "url", link);
    if (!payload)
    {
        return "failed";
    }

    struct http_response response = http_post(&(struct http_request){.url = url, .body = payload, .public_https = !api_demo()});
    json_decref(payload);
    json_t* result = json_object_get(response.body, "result");
    json_int_t id = json_integer_value(json_object_get(result, "message_id"));
    const char* status = "unknown";
    if (response.status == 200 && json_is_true(json_object_get(response.body, "ok")) && id > 0)
    {
        snprintf(receipt, 32, "%" JSON_INTEGER_FORMAT, id);
        status = api_demo() ? "demo" : "sent";
    }
    else if (json_is_false(json_object_get(response.body, "ok")))
    {
        status = "failed";
    }

    json_decref(response.body);
    free(response.download);
    return status;
}

void owner_tick(PGconn* db)
{
    api_exec(db, "DELETE FROM sessions WHERE expires_at<now()", 0, NULL);
    api_exec(db, "DELETE FROM telegram_login_codes WHERE created_at<=now()-interval '15 minutes'", 0, NULL);
    api_exec(db, "DELETE FROM activity WHERE at<now()-interval '180 days'", 0, NULL);
    api_exec(db, "UPDATE notifications SET delivery='unknown' WHERE delivery='sending' AND attempted_at<now()-interval '5 minutes'", 0, NULL);
    json_t* entry = api_query(db,
                              "UPDATE notifications SET delivery='sending',attempted_at=now() WHERE id=("
                              "SELECT id FROM notifications WHERE delivery='pending' ORDER BY id LIMIT 1 FOR UPDATE SKIP LOCKED) "
                              "RETURNING jsonb_build_object('id',id::text,'summary',summary,'target',target,"
                              "'notify',(SELECT notifications FROM owner_preferences) AND "
                              "(kind<>'signal' OR EXISTS(SELECT FROM market_signals s WHERE "
                              "'signal_'||s.id=notifications.target AND " MARKET_SIGNAL_ACTIVE ")))",
                              0, NULL);
    if (json_is_object(entry))
    {
        char receipt[32] = {0};
        const char* status = deliver(entry, receipt);
        api_exec(db, "UPDATE notifications SET delivery=$2,receipt=$3 WHERE id=$1 AND delivery='sending'",
                 3, (const char*[]){api_string(entry, "id"), status, *receipt ? receipt : NULL});
    }
    json_decref(entry);
}

const struct api_route owner_routes[] = {
    {"POST", "/api/v1/auth/logout", logout},
    {"GET", "/api/v1/profile", profile},
    {"POST", "/api/v1/profile/update", update_profile},
    {"GET", "/api/v1/notes", notes},
    {"POST", "/api/v1/notes/create", note_create},
    {"POST", "/api/v1/notes/update", note_change},
    {"POST", "/api/v1/notes/delete", note_change},
    {"GET", "/api/v1/notifications", notifications},
    {"POST", "/api/v1/notifications/read", mark_read},
    {"POST", "/api/v1/notifications/read-all", mark_read},
    {"GET", "/api/v1/activity", activity},
    {"GET", "/api/v1/status", system_status},
    {0}};
