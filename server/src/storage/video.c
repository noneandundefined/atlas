#include "storage/video.h"

#include "core/config.h"
#include "integrations/bot_api.h"

#include <fcntl.h>
#include <openssl/evp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

enum
{
    BLOCK_BYTES = 64 * 1024,
    SHA_BYTES = 32,
    MAX_BYTES = 50000000
};

struct video_source
{
    FILE* stream;
    size_t size;
    size_t offset;
    unsigned char block[BLOCK_BYTES];
    unsigned char hashes[(MAX_BYTES + BLOCK_BYTES - 1) / BLOCK_BYTES][SHA_BYTES];
};

static bool canonical_uuid(const char* id)
{
    if (!id || strlen(id) != 36)
    {
        return false;
    }

    for (size_t i = 0; i < 36; i++)
    {
        bool dash = i == 8 || i == 13 || i == 18 || i == 23;
        if (dash ? id[i] != '-' : !strchr("0123456789abcdef", id[i]))
        {
            return false;
        }
    }
    return true;
}

static FILE* open_video(const char* id, size_t size)
{
    const int flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC;
    int root = open("/studio", flags);
    if (root < 0)
    {
        return NULL;
    }

    int folder = openat(root, id, flags);
    close(root);
    if (folder < 0)
    {
        return NULL;
    }

    int fd = openat(folder, "video.mp4", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    close(folder);
    if (fd < 0)
    {
        return NULL;
    }

    struct stat attr;
    FILE* file = NULL;
    if (fstat(fd, &attr) == 0 && S_ISREG(attr.st_mode) && attr.st_nlink == 1 && attr.st_size == (off_t)size)
    {
        file = fdopen(fd, "rb");
    }
    if (!file)
    {
        close(fd);
    }
    return file;
}

static size_t block_size(const struct video_source* source, size_t offset)
{
    size_t remaining = source->size - offset;
    return remaining < BLOCK_BYTES ? remaining : BLOCK_BYTES;
}

static bool verify_video(struct video_source* source, const char* hash)
{
    EVP_MD_CTX* digest = EVP_MD_CTX_new();
    bool ok = digest && EVP_DigestInit_ex(digest, EVP_sha256(), NULL) == 1;
    for (size_t offset = 0; ok && offset < source->size; offset += BLOCK_BYTES)
    {
        size_t count = block_size(source, offset);
        ok = fread(source->block, 1, count, source->stream) == count &&
             (offset || !memcmp(source->block + 4, "ftyp", 4)) &&
             EVP_DigestUpdate(digest, source->block, count) == 1 &&
             EVP_Digest(source->block, count, source->hashes[offset / BLOCK_BYTES], NULL, EVP_sha256(), NULL) == 1;
    }

    unsigned char bytes[SHA_BYTES];
    ok = ok && EVP_DigestFinal_ex(digest, bytes, NULL) == 1 && fseek(source->stream, 0, SEEK_SET) == 0;
    EVP_MD_CTX_free(digest);
    const char* digits = "0123456789abcdef";
    for (size_t i = 0; ok && i < SHA_BYTES; i++)
    {
        ok = hash[i * 2] == digits[bytes[i] >> 4] && hash[i * 2 + 1] == digits[bytes[i] & 15];
    }
    return ok;
}

// Keep the descriptor open across both passes. A replacement cannot change
// this inode, and in-place changes are detected before sending each block.
static size_t read_video(void* context, char* output, size_t capacity)
{
    struct video_source* source = context;
    size_t start = source->offset % BLOCK_BYTES;
    size_t count = block_size(source, source->offset - start);
    if (source->offset == source->size)
    {
        return 0;
    }
    if (!start)
    {
        unsigned char digest[SHA_BYTES];
        if (fread(source->block, 1, count, source->stream) != count ||
            EVP_Digest(source->block, count, digest, NULL, EVP_sha256(), NULL) != 1 ||
            memcmp(digest, source->hashes[source->offset / BLOCK_BYTES], SHA_BYTES))
        {
            return SIZE_MAX;
        }
    }

    size_t used = count - start < capacity ? count - start : capacity;
    memcpy(output, source->block + start, used);
    source->offset += used;
    return used;
}

static bool file_id_valid(const char* id)
{
    const char* alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
    return id && *id && strlen(id) <= 1024 && strspn(id, alphabet) == strlen(id);
}

static bool file_id_expired(struct http_response response)
{
    const char* message = json_string_value(json_object_get(response.body, "description"));
    return !response.cancelled && !response.transport_error && !response.invalid && response.status == 400 &&
           json_is_false(json_object_get(response.body, "ok")) &&
           json_integer_value(json_object_get(response.body, "error_code")) == 400 &&
           !json_object_get(response.body, "result") && message &&
           (strstr(message, "wrong file identifier") || strstr(message, "FILE_REFERENCE_EXPIRED") ||
            strstr(message, "wrong remote file identifier"));
}

struct upload_watch
{
    const struct http_request* original;
    time_t checked;
};

// libcurl can invoke progress thousands of times during a single upload.
// Throttle only the ongoing transfer. Each new POST has its own preflight.
static bool uploading(void* context)
{
    struct upload_watch* watch = context;
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now))
    {
        return false;
    }

    if (watch->checked != now.tv_sec)
    {
        if (!watch->original->progress(watch->original->context))
        {
            return false;
        }
        watch->checked = now.tv_sec;
    }
    return true;
}

static bool authorized(PGconn* db, const char* job_id, const struct http_request* request)
{
    if (!job_id)
    {
        return request->progress && request->progress(request->context);
    }

    char* payload = json_dumps(request->body, JSON_COMPACT);
    if (!payload)
    {
        return false;
    }
    const char* params[] = {job_id, payload};
    PGresult* result = PQexecParams(db, "SELECT studio_video_allowed($1,$2)", 2, NULL, params, NULL, NULL, 0);
    free(payload);
    bool allow = result && PQresultStatus(result) == PGRES_TUPLES_OK &&
                 PQntuples(result) == 1 && !strcmp(PQgetvalue(result, 0, 0), "t");
    PQclear(result);
    return allow;
}

static json_t* telegram_body(json_t* input, json_t* studio, bool document)
{
    json_t* body = json_pack("{s:O,s:O}", "chat_id", json_object_get(input, "chat_id"),
                             "caption", json_object_get(input, "caption"));
    const char* optional[] = {"message_thread_id", "reply_markup", "local_id"};
    for (size_t i = 0; body && i < sizeof(optional) / sizeof(*optional); i++)
    {
        json_t* field = json_object_get(input, optional[i]);
        if (field && json_object_set(body, optional[i], field))
        {
            json_decref(body);
            return NULL;
        }
    }
    if (body && !document &&
        (json_object_set(body, "duration", json_object_get(studio, "duration")) ||
         json_object_set(body, "width", json_object_get(studio, "width")) ||
         json_object_set(body, "height", json_object_get(studio, "height")) ||
         json_object_set(body, "supports_streaming", json_true())))
    {
        json_decref(body);
        return NULL;
    }
    return body;
}

static struct http_response deliver(PGconn* db, const char* job_id, const struct http_request* request,
                                    struct http_request* call, const char* method, const char* cached)
{
    if (file_id_valid(cached))
    {
        struct http_request reuse = *call;
        reuse.file_read = NULL;
        reuse.file_size = 0;
        reuse.file_source = NULL;
        reuse.telegram_form = false;
        if (json_object_set_new(reuse.body, reuse.file_field, json_string(cached)) ||
            !authorized(db, job_id, request))
        {
            return (struct http_response){.invalid = true};
        }
        struct http_response response = bot_api_call(method, &reuse);
        if (!file_id_expired(response))
        {
            return response;
        }

        json_decref(response.body);
        json_object_del(call->body, call->file_field);
    }

    if (!authorized(db, job_id, request))
    {
        return (struct http_response){.invalid = true};
    }
    return bot_api_call(method, call);
}

static struct http_response send_verified(PGconn* db, json_int_t bot_id, const char* job_id, json_t* studio,
                                          const struct http_request* request, struct video_source* source, bool document)
{
    struct http_request call = *request;
    struct upload_watch watch = {.original = request};
    if (!job_id && request->progress)
    {
        call.progress = uploading;
        call.context = &watch;
    }

    call.file_source = source;
    call.file_size = source->size;
    call.file_read = read_video;
    call.file_name = "atlas.mp4";
    call.file_type = "video/mp4";
    call.file_field = document ? "document" : "video";
    call.telegram_form = true;
    call.literal_caption = true;
    call.body = telegram_body(request->body, studio, document);

    char bot[24], version[24];
    int n = snprintf(bot, sizeof(bot), "%lld", (long long)bot_id);
    int v = snprintf(version, sizeof(version), "%lld", (long long)json_integer_value(json_object_get(studio, "version")));
    if (!call.body || n <= 0 || (size_t)n >= sizeof(bot) || v <= 0 || (size_t)v >= sizeof(version))
    {
        json_decref(call.body);
        return (struct http_response){.invalid = true};
    }

    const char* params[] = {
        bot,
        bot_api_remote() ? getenv("TELEGRAM_TRANSPORT") : "emulator",
        json_string_value(json_object_get(studio, "artifact")),
        version,
        json_string_value(json_object_get(studio, "sha256")),
        call.file_field,
        NULL,
        job_id,
    };
    const char* select = "SELECT file_id FROM studio_telegram_files WHERE bot_id=$1 AND transport=$2 AND artifact=$3 "
                         "AND version=$4 AND sha256=$5 AND kind=$6 AND updated_at>now()-interval '30 days'";
    PGresult* result = PQexecParams(db, select, 6, NULL, params, NULL, NULL, 0);
    if (!result || PQresultStatus(result) != PGRES_TUPLES_OK)
    {
        PQclear(result);
        json_decref(call.body);
        return (struct http_response){.invalid = true};
    }

    const char* cached = PQntuples(result) == 1 ? PQgetvalue(result, 0, 0) : NULL;
    struct http_response response = deliver(db, job_id, request, &call, document ? "sendDocument" : "sendVideo", cached);
    PQclear(result);

    json_t* sent = json_object_get(response.body, "result");
    json_t* media = json_object_get(sent, call.file_field);
    json_t* chat = json_object_get(sent, "chat");
    const char* id = json_string_value(json_object_get(media, "file_id"));
    if (!response.transport_error && response.status == 200 && json_is_true(json_object_get(response.body, "ok")))
    {
        if (!file_id_valid(id) || json_integer_value(json_object_get(sent, "message_id")) <= 0 ||
            !json_equal(json_object_get(chat, "id"), json_object_get(call.body, "chat_id")))
        {
            response.invalid = true;
        }
        else
        {
            // A cache write failure must never authorize repeating a successful send.
            params[6] = id;
            const char* insert = "INSERT INTO studio_telegram_files(bot_id,transport,artifact,version,sha256,kind,file_id,preview_job) "
                                 "VALUES($1,$2,$3,$4,$5,$6,$7,$8) ON CONFLICT(bot_id,transport,artifact,version,sha256,kind) "
                                 "DO UPDATE SET file_id=excluded.file_id,updated_at=now(),"
                                 "preview_job=COALESCE(excluded.preview_job,studio_telegram_files.preview_job)";
            PGresult* saved = PQexecParams(db, insert, 8, NULL, params, NULL, NULL, 0);
            if (!saved || PQresultStatus(saved) != PGRES_COMMAND_OK)
            {
                fprintf(stderr, "{\"service\":\"worker\",\"event\":\"studio_file_cache_failed\"}\n");
            }
            PQclear(saved);
        }
    }
    json_decref(call.body);
    return response;
}

struct http_response db_video_send(PGconn* db, json_int_t bot_id, const char* job_id,
                                   json_t* studio, const struct http_request* request, bool document)
{
    const char* artifact = json_string_value(json_object_get(studio, "artifact"));
    const char* hash = json_string_value(json_object_get(studio, "sha256"));
    json_int_t bytes = json_integer_value(json_object_get(studio, "bytes"));
    json_int_t version = json_integer_value(json_object_get(studio, "version"));
    json_int_t width = json_integer_value(json_object_get(studio, "width"));
    json_int_t height = json_integer_value(json_object_get(studio, "height"));
    json_int_t duration = json_integer_value(json_object_get(studio, "duration"));
    const char* configured = getenv("ATLAS_STUDIO_TELEGRAM_BYTES");
    int64_t limit = 45000000;
    struct http_response response = {.invalid = true};
    if (!db || !request || !request->body || bot_id <= 0 || !canonical_uuid(artifact) || !hash || strlen(hash) != 64 ||
        (configured && (!atlas_positive_id(configured, &limit) || limit > MAX_BYTES)) ||
        bytes < 32 || bytes > limit || version <= 0 || version > INT32_MAX ||
        width <= 0 || width > 4096 || height <= 0 || height > 4096 || duration <= 0 || duration > 3600)
    {
        return response;
    }

    struct video_source* source = calloc(1, sizeof(*source));
    if (!source)
    {
        return response;
    }

    source->size = (size_t)bytes;
    source->stream = open_video(artifact, source->size);
    if (source->stream)
    {
        if (verify_video(source, hash))
        {
            response = send_verified(db, bot_id, job_id, studio, request, source, document);
        }
        fclose(source->stream);
    }
    free(source);
    return response;
}
