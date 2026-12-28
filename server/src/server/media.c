#include "server/api.h"
#include "server/studio_video.h"

#include <openssl/evp.h>

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const char identifier_chars[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";

static bool identifier(const char* key, size_t low, size_t high)
{
    size_t n = key ? strspn(key, identifier_chars) : 0;
    return n >= low && n <= high && !key[n];
}

static bool valid_id(const char* id)
{
    size_t n = id ? strspn(id, "0123456789") : 0;
    return n && n <= 18 && *id != '0' && !id[n];
}

static json_t* studio_list(struct api_request* r)
{
    return api_query(r->db,
                     "SELECT jsonb_build_object('daily',daily,'youtube',youtube,'auto_release',auto_release,"
                     "'items',coalesce((SELECT jsonb_agg(v) FROM ("
                     "SELECT id,state,created_at,progress,ready_at,issue,destination,auto_release,spec->>'video_model' AS video_model,"
                     "result->>'title' AS title,result#>'{manifest,duration}' AS duration,receipt "
                     "FROM media_jobs WHERE kind='studio' ORDER BY id DESC LIMIT 50) v),'[]')) FROM media_settings",
                     0, NULL);
}

static json_t* studio_settings(struct api_request* r)
{
    const char* channel = api_string(r->body, "youtube");
    json_t* daily = json_object_get(r->body, "daily");
    json_t* automatic = json_object_get(r->body, "auto_release");
    if (!json_is_integer(daily) || json_integer_value(daily) < 0 || json_integer_value(daily) > 12 ||
        !json_is_boolean(automatic) || !channel || (json_is_true(automatic) && !*channel) ||
        (*channel && (!identifier(channel, 24, 24) || strncmp(channel, "UC", 2))))
    {
        return api_error(r, 400, "invalid_studio_settings");
    }

    if (json_is_true(automatic) && !preferences_publish(r->db, true))
    {
        return api_error(r, 409, "manual_review_required");
    }

    char* encoded = json_dumps(r->body, JSON_COMPACT);
    const char* args[] = {encoded};
    json_t* result = encoded ? api_query(r->db,
                                         "UPDATE media_settings SET daily=($1::jsonb->>'daily')::int,"
                                         "revision=revision+((youtube,auto_release) IS DISTINCT FROM "
                                         "($1::jsonb->>'youtube',($1::jsonb->>'auto_release')::boolean))::int,"
                                         "youtube=$1::jsonb->>'youtube',auto_release=($1::jsonb->>'auto_release')::boolean "
                                         "RETURNING jsonb_build_object('daily',daily,'auto_release',auto_release,'youtube',youtube)",
                                         1, args)
                             : NULL;
    free(encoded);
    return result;
}

static bool valid_story(json_t* spec)
{
    const char* kind = api_string(spec, "kind");
    const char* idea = api_string(spec, "idea");
    const char* audio = api_string(spec, "audio");
    json_t* seconds = json_object_get(spec, "seconds");
    json_t* inputs = json_object_get(spec, "inputs");
    if (!kind || (audio && strcmp(audio, "silent") && strcmp(audio, "speech") && strcmp(audio, "music")) ||
        (!audio && json_object_get(spec, "audio")) ||
        (seconds && (!json_is_integer(seconds) || json_integer_value(seconds) < 8 || json_integer_value(seconds) > 30)))
    {
        return false;
    }

    if (!strcmp(kind, "news"))
    {
        return json_object_size(spec) == (size_t)(3 + !!audio + !!seconds) && json_is_integer(json_object_get(spec, "news_id")) &&
               json_integer_value(json_object_get(spec, "news_id")) > 0;
    }

    if (json_object_size(spec) != (size_t)(2 + !!seconds + !!audio + !!inputs + !!idea))
    {
        return false;
    }

    if (!strcmp(kind, "idea"))
    {
        return !inputs && idea && *idea && strlen(idea) <= 1800 && !strpbrk(idea, "\n\r@{}<>\\") &&
               !strstr(idea, "sk-") && !strstr(idea, "Bearer ");
    }

    if (idea || (inputs && !json_is_object(inputs)))
    {
        return false;
    }

    const char* topics[] = {"atlas", "investments", "shares", "bonds", "coins", "scales", "hands", "rewind",
                            "audit", "receipt", "chart", "towers", "pipe"};
    for (size_t i = 0; i < sizeof(topics) / sizeof(*topics); i++)
    {
        if (!strcmp(topics[i], kind))
        {
            return !inputs || i >= 4;
        }
    }

    return false;
}

static bool valid_brief(json_t* spec)
{
    const char* style = api_string(spec, "style");
    const char* prompt = api_string(spec, "prompt");
    const char* kind = api_string(spec, "kind");
    if (!kind || (json_object_get(spec, "style") && (!style || (strcmp(style, "story") && strcmp(style, "animation") && strcmp(style, "report") && strcmp(style, "auto")))) ||
        (json_object_get(spec, "prompt") && (strcmp(kind, "news") || !prompt || !*prompt || strlen(prompt) > 3600 ||
                                             strstr(prompt, "sk-") || strstr(prompt, "Bearer "))) ||
        (json_object_get(spec, "video_model") && !api_string(spec, "video_model")))
    {
        return false;
    }

    json_t* brief = json_copy(spec);
    if (!brief)
    {
        return false;
    }
    json_object_del(brief, "video_model");
    json_object_del(brief, "style");
    json_object_del(brief, "prompt");
    bool valid = valid_story(brief);
    json_decref(brief);
    return valid;
}

static json_t* studio_create(struct api_request* r)
{
    const char* key = api_string(r->body, "key");
    if (!identifier(key, 8, 80) || !valid_brief(r->body))
    {
        return api_error(r, 400, "invalid_story");
    }

    const char* requested = api_string(r->body, "video_model");
    json_t* current = api_query(r->db, "SELECT to_json(model) FROM assignments WHERE task='video'", 0, NULL);
    if (!current)
    {
        return NULL;
    }
    const char* model = json_string_value(current);
    json_t* seconds = json_object_get(r->body, "seconds");
    bool missing = !model && (!api_demo() || requested || json_object_get(r->body, "style"));
    bool stale = model && requested && strcmp(requested, model);
    bool invalid = model && !studio_shot_seconds(model, json_integer_value(seconds));
    json_decref(current);
    if (missing || stale)
    {
        return api_error(r, 409, missing ? "video_model_required" : "video_model_changed");
    }
    if (invalid)
    {
        return api_error(r, 400, "invalid_story");
    }

    char* body = json_dumps(r->body, JSON_COMPACT);
    const char* args[] = {key, body, api_demo() ? "true" : "false"};
    json_t* id = body && strlen(body) <= 8192 ? api_query(r->db, "SELECT studio_submit($1,$2::jsonb-'key',$3::bool)", 3, args) : json_null();
    free(body);
    if (!id)
    {
        return NULL;
    }
    if (json_is_null(id))
    {
        return api_error(r, 409, "queue_full_or_conflict");
    }

    r->status = 202;
    return json_pack("{s:o}", "id", id);
}

static json_t* item(struct api_request* r, const char* sql)
{
    const char* id = api_string(r->body, "id");
    if (!valid_id(id))
    {
        return api_error(r, 400, "invalid_id");
    }

    json_t* value = api_query(r->db, sql, 1, &id);
    return json_is_null(value) ? api_error(r, 404, "not_found") : value;
}

static json_t* studio_item(struct api_request* r)
{
    return item(r, "SELECT to_jsonb(m)-'artifact'-'request_key'-'lease_until' "
                   "FROM media_jobs m WHERE kind='studio' AND id=$1");
}

static json_t* studio_action(struct api_request* r, bool approve)
{
    json_t* id = json_object_get(r->body, "id");
    const char* sha = api_string(r->body, "sha256");
    if (!json_is_integer(id) || json_integer_value(id) <= 0 ||
        (approve && (!sha || strlen(sha) != 64 || strspn(sha, "abcdef0123456789") != 64)))
    {
        return api_error(r, 400, "invalid_review");
    }

    char number[32];
    int written = snprintf(number, sizeof(number), "%" JSON_INTEGER_FORMAT, json_integer_value(id));
    if (written <= 0 || (size_t)written >= sizeof(number))
    {
        return NULL;
    }

    const char* sql = approve ? "UPDATE media_jobs SET state='approved' WHERE id=$1 AND kind='studio' "
                                "AND state='review' AND result#>>'{manifest,sha256}'=$2 "
                                "AND (destination='' OR EXISTS (SELECT FROM owner_preferences WHERE publishing FOR SHARE)) "
                                "RETURNING jsonb_build_object('id',id,'state',state)"
                              : "UPDATE media_jobs SET state='cancelled' WHERE id=$1 AND kind='studio' "
                                "AND state IN ('queued','rendering','review','approved','export_only','blocked') "
                                "RETURNING jsonb_build_object('id',id,'state',state)";
    const char* args[] = {number, sha};
    json_t* result = api_query(r->db, sql, approve ? 2 : 1, args);
    return json_is_null(result) ? api_error(r, 409, "review_expired") : result;
}

static json_t* studio_approve(struct api_request* r)
{
    return studio_action(r, true);
}

static json_t* studio_cancel(struct api_request* r)
{
    return studio_action(r, false);
}

static json_t* course_list(struct api_request* r)
{
    const char* before = api_string(r->body, "before");
    if (before && !valid_id(before))
    {
        return api_error(r, 400, "invalid_id");
    }

    return api_query(r->db,
                     "SELECT jsonb_build_object('enabled',courses_enabled,'latest',"
                     "(SELECT jsonb_build_object('state',state,'issue',issue,'created_at',created_at) "
                     " FROM media_jobs WHERE kind='course' AND NOT (spec ? 'reprint') ORDER BY id DESC LIMIT 1),"
                     "'items',coalesce((SELECT jsonb_agg(c) FROM ("
                     "SELECT id,day,title,metadata->'course' AS course,metadata->'chapter' AS chapter "
                     "FROM courses WHERE $1::bigint IS NULL OR id<$1 ORDER BY id DESC LIMIT 50) c),'[]')) "
                     "FROM media_settings",
                     1, &before);
}

static json_t* course_item(struct api_request* r)
{
    return item(r, "SELECT (to_jsonb(c)-'artifact'-'job') || jsonb_build_object("
                   "'expandable',course_expandable(c),"
                   "'reprint',j.state,'expanded',CASE WHEN j.state='ready' THEN j.result->'expanded' END,"
                   "'previous_id',(SELECT max(id) FROM courses WHERE id<c.id),"
                   "'next_id',(SELECT min(id) FROM courses WHERE id>c.id)) "
                   "FROM courses c LEFT JOIN media_jobs j ON j.kind='course' "
                   "AND j.request_key='edition:2:'||c.artifact::text WHERE c.id=$1");
}

static json_t* course_reprint(struct api_request* r)
{
    json_t* id = json_object_get(r->body, "id");
    if (json_object_size(r->body) != 1 || !json_is_integer(id) || json_integer_value(id) <= 0)
    {
        return api_error(r, 400, "invalid_id");
    }

    char number[32];
    int n = snprintf(number, sizeof(number), "%" JSON_INTEGER_FORMAT, json_integer_value(id));
    if (n <= 0 || (size_t)n >= sizeof(number))
    {
        return NULL;
    }

    // Archive files and existing post attachments always refer to the original UUID.
    const char* value = number;
    json_t* result = api_query(r->db, "SELECT course_reprint($1)", 1, &value);
    return json_is_null(result) ? api_error(r, 409, "edition_unavailable") : result;
}

static json_t* course_settings(struct api_request* r)
{
    json_t* enabled = json_object_get(r->body, "enabled");
    if (!json_is_boolean(enabled))
    {
        return api_error(r, 400, "invalid_course_settings");
    }

    const char* value = json_is_true(enabled) ? "true" : "false";
    const char* zone = getenv("ATLAS_TIMEZONE");
    return api_query(r->db,
                     "WITH paused AS (UPDATE media_jobs SET state='cancelled' WHERE kind='course' "
                     "AND NOT (spec ? 'reprint') AND state IN ('queued','rendering') AND NOT $1::boolean),"
                     "resumed AS (UPDATE media_jobs SET state='queued',attempt=0 WHERE kind='course' AND "
                     "state IN ('cancelled','failed') AND $1::boolean AND "
                     "request_key='course:'||(now() AT TIME ZONE $2)::date::text) "
                     "UPDATE media_settings SET courses_enabled=$1::boolean "
                     "RETURNING jsonb_build_object('enabled',courses_enabled)",
                     2, (const char*[]){value, zone ? zone : "UTC"});
}

struct media_format
{
    const char* name;
    const char* filename;
    const char* mime;
};

static const struct media_format formats[] = {
    {"pdf", "lesson.pdf", "application/pdf"},
    {"docx", "lesson.docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document"},
    {"png", "chart.png", "image/png"},
    {"mp4", "video.mp4", "video/mp4"},
    {"jpg", "cover.jpg", "image/jpeg"},
    {"txt", "caption.txt", "text/plain; charset=utf-8"},
    {"srt", "speech.srt", "text/plain; charset=utf-8"},
    {"vtt", "speech.vtt", "text/vtt; charset=utf-8"},
    {0}};

static bool intact(const char* path, const char* sha)
{
    if (!sha || strlen(sha) != 64)
    {
        return false;
    }

    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0)
    {
        return false;
    }

    struct stat attr;
    EVP_MD_CTX* md = EVP_MD_CTX_new();
    bool ok = md && !fstat(fd, &attr) && S_ISREG(attr.st_mode) && attr.st_size > 0 && attr.st_size <= 45000000 &&
              EVP_DigestInit_ex(md, EVP_sha256(), NULL) == 1;
    unsigned char buffer[32768];
    while (ok)
    {
        ssize_t size = read(fd, buffer, sizeof(buffer));
        if (size <= 0)
        {
            ok = size == 0;
            break;
        }
        ok = EVP_DigestUpdate(md, buffer, (size_t)size) == 1;
    }
    close(fd);

    unsigned char digest[EVP_MAX_MD_SIZE];
    unsigned int length = 0;
    ok = ok && EVP_DigestFinal_ex(md, digest, &length) == 1 && length == 32;
    EVP_MD_CTX_free(md);

    const char digits[] = "0123456789abcdef";
    for (size_t i = 0; ok && i < length; i++)
    {
        ok = sha[2 * i] == digits[digest[i] >> 4] && sha[2 * i + 1] == digits[digest[i] & 15];
    }
    return ok;
}

static json_t* download(struct api_request* r, bool course)
{
    const char* id = api_string(r->body, "id");
    const char* format = api_string(r->body, "format");
    const char* edition = api_string(r->body, "edition");
    if (edition && (!course || strcmp(edition, "2")))
    {
        return api_error(r, 400, "invalid_edition");
    }
    if (!valid_id(id) || !format)
    {
        return api_error(r, 400, "invalid_download");
    }

    const struct media_format* f = formats;
    while (f->name && strcmp(f->name, format))
    {
        f++;
    }
    if (!f->name)
    {
        return api_error(r, 400, "invalid_format");
    }

    const char* sql = course ? "SELECT jsonb_build_object('folder',artifact,'sha',metadata->'files'->>$2::text) "
                               "FROM courses WHERE id=$1"
                             : "SELECT jsonb_build_object('folder',artifact,'sha',result->'files'->>$2::text) "
                               "FROM media_jobs WHERE kind='studio' AND id=$1 AND ready_at IS NOT NULL AND state<>'cancelled'";
    if (edition)
    {
        sql = "SELECT jsonb_build_object('folder',j.artifact,'sha',j.result->'files'->>$2::text) "
              "FROM courses c JOIN media_jobs j ON j.request_key='edition:2:'||c.artifact::text "
              "WHERE c.id=$1 AND j.kind='course' AND j.state='ready'";
    }
    json_t* row = api_query(r->db, sql, 2, (const char*[]){id, format});
    const char* folder = api_string(row, "folder");
    const char* sha = api_string(row, "sha");
    if (!folder || !sha || strlen(folder) != 36 || strspn(folder, "0123456789abcdef-") != 36)
    {
        json_decref(row);
        return api_error(r, 404, "missing_file");
    }

    char path[80];
    int length = snprintf(path, sizeof(path), "/studio/%s/%s", folder, f->filename);
    bool ok = length > 0 && (size_t)length < sizeof(path) && intact(path, sha);
    json_decref(row);
    return ok ? api_file(r, path, f->mime) : api_error(r, 409, "media_changed");
}

static json_t* studio_file(struct api_request* r)
{
    return download(r, false);
}

static json_t* course_file(struct api_request* r)
{
    return download(r, true);
}

const struct api_route media_routes[] = {
    {"GET", "/api/v1/studio", studio_list},
    {"GET", "/api/v1/studio/item", studio_item},
    {"GET", "/api/v1/studio/file", studio_file},
    {"POST", "/api/v1/studio/settings", studio_settings},
    {"POST", "/api/v1/studio/create", studio_create},
    {"POST", "/api/v1/studio/approve", studio_approve},
    {"POST", "/api/v1/studio/cancel", studio_cancel},
    {"GET", "/api/v1/courses", course_list},
    {"GET", "/api/v1/courses/item", course_item},
    {"GET", "/api/v1/courses/file", course_file},
    {"POST", "/api/v1/courses/reprint", course_reprint},
    {"POST", "/api/v1/courses/settings", course_settings},
    {0}};
