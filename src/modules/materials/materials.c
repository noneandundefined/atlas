#define _GNU_SOURCE
#include "modules/materials/materials.h"
#include "integrations/bot_api.h"
#include "integrations/http.h"
#include "providers/local.h"

#include <errno.h>
#include <fcntl.h>
#include <openssl/evp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum
{
    FILE_LIMIT = 4 << 20,
    BATCH_LIMIT = 8 << 20,
    PARSER_SECONDS = 22
};

struct batch
{
    PGconn* db;
    const struct atlas_config* config;
    const struct atlas_job* job;
    const volatile sig_atomic_t* stopping;
    int64_t deadline;
    int64_t next_check;
    size_t bytes;
};

static json_t* notice(const char* text)
{
    return json_pack("{s:s}", "text", text);
}

bool materials_handles(const struct atlas_job* job)
{
    if (*job->action || !json_object_size(job->profile))
    {
        return false;
    }

    if (json_object_get(job->event, "file_id"))
    {
        return true;
    }

    const char* text = json_text(job->event, "text");
    const char* commands[] = {"/pdf", "/docx", "/xlsx", "/chart", "/cover", "/illustration", "/edit", "/save"};
    for (size_t i = 0; i < sizeof(commands) / sizeof(*commands); i++)
    {
        size_t n = strlen(commands[i]);
        if (!strncmp(text, commands[i], n) && (!text[n] || (text[n] == ' ' && strcmp(commands[i], "/save"))))
        {
            return true;
        }
    }

    return false;
}

static bool running(void* data)
{
    struct batch* batch = data;
    struct timespec now;
    if (*batch->stopping || clock_gettime(CLOCK_MONOTONIC, &now))
    {
        return false;
    }

    int64_t ms = (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
    if (!batch->deadline)
    {
        batch->deadline = ms + PARSER_SECONDS * 1000;
    }

    if (ms >= batch->deadline)
    {
        return false;
    }

    if (ms >= batch->next_check)
    {
        batch->next_check = ms + 150;
        return db_renew(batch->db, batch->config, batch->job);
    }

    return true;
}

static bool file_path(struct batch* batch, json_t* part, char* destination, size_t capacity, size_t* expected)
{
    struct http_request request = {
        .url = "http://emulator:8090/getFile",
        .body = json_pack("{s:s}", "file_id", json_text(part, "file_id")),
        .progress = running,
        .context = batch,
    };
    if (!request.body)
    {
        return false;
    }

    struct http_response response = bot_api_call("getFile", &request);
    json_decref(request.body);
    json_t* result = json_object_get(response.body, "result");
    const char* path = json_text(result, "file_path");
    json_int_t size = json_integer_value(json_object_get(result, "file_size"));
    json_t* reported = json_object_get(part, "file_size");
    bool valid = !response.transport_error && response.status == 200 &&
                 json_is_true(json_object_get(response.body, "ok")) &&
                 *path && strlen(path) == json_string_length(json_object_get(result, "file_path")) &&
                 size > 0 && size <= FILE_LIMIT && batch->bytes + (size_t)size <= BATCH_LIMIT &&
                 (!reported || json_integer_value(reported) == size);
    if (valid)
    {
        int n = snprintf(destination, capacity, "%s", path);
        valid = n > 0 && (size_t)n < capacity;
        *expected = (size_t)size;
    }

    json_decref(response.body);
    return valid;
}

static json_t* download(struct batch* batch, json_t* part)
{
    char path[512];
    size_t size = 0;
    if (!running(batch) || !file_path(batch, part, path, sizeof(path), &size))
    {
        return NULL;
    }

    struct http_request request = {
        .get = true,
        .download_limit = size,
        .progress = running,
        .context = batch,
    };
    struct http_response response = bot_api_call(path, &request);
    json_t* file = NULL;
    if (!response.transport_error && !response.invalid && response.status == 200 &&
        response.download && response.download_size == size)
    {
        size_t length = 4 * ((size + 2) / 3);
        unsigned char* encoded = malloc(length + 1);
        if (encoded && EVP_EncodeBlock(encoded, response.download, (int)size) == (int)length)
        {
            file = json_pack("{s:s,s:s,s:s}", "kind", json_text(part, "kind"),
                             "caption", json_text(part, "text"), "data", (const char*)encoded);
            batch->bytes += size;
        }
        free(encoded);
    }

    json_decref(response.body);
    free(response.download);
    return file;
}

static FILE* temporary(void)
{
#ifdef __linux__
    int fd = memfd_create("atlas-material", MFD_CLOEXEC);
    if (fd < 0)
    {
        return NULL;
    }

    FILE* file = fdopen(fd, "w+b");
    if (!file)
    {
        close(fd);
    }
    return file;
#else
    return tmpfile();
#endif
}

static void launch(int input, int output, bool voice)
{
    int silent = open("/dev/null", O_WRONLY);
    struct rlimit stack = {512 << 10, 512 << 10};
    if (setpgid(0, 0) || setrlimit(RLIMIT_STACK, &stack) ||
        dup2(input, STDIN_FILENO) < 0 || dup2(output, STDOUT_FILENO) < 0 || dup2(silent, STDERR_FILENO) < 0)
    {
        _exit(126);
    }

    char* environment[] = {"PATH=/usr/bin:/bin", "LANG=C.UTF-8", "MALLOC_ARENA_MAX=1",
                           "OPENBLAS_NUM_THREADS=1", "OMP_NUM_THREADS=1", NULL};
    char* arguments[] = {"python3", "-I", "-B", "scripts/materials.py", voice ? "--voice" : NULL, NULL};
    execve("/usr/bin/python3", arguments, environment);
    _exit(127);
}

static json_t* parse(struct batch* batch, FILE* input, FILE* output, bool feeds)
{
    bool voice = !strcmp(json_text(batch->job->event, "kind"), "voice");
    pid_t pid = fork();
    if (pid == 0)
    {
        launch(fileno(input), fileno(output), voice);
    }
    if (pid < 0)
    {
        return NULL;
    }

    // Stop Poppler and OCR together with the parser when the lease is lost.
    setpgid(pid, pid);
    int status = 0;
    for (;;)
    {
        pid_t result = waitpid(pid, &status, WNOHANG);
        if (result == pid)
        {
            break;
        }
        if (result < 0 && errno != EINTR)
        {
            return NULL;
        }
        if (!running(batch))
        {
            kill(-pid, SIGKILL);
            while (waitpid(pid, NULL, 0) < 0 && errno == EINTR)
            {
            }
            return NULL;
        }

        struct timespec delay = {.tv_nsec = 50000000};
        nanosleep(&delay, NULL);
    }

    if (!WIFEXITED(status) || WEXITSTATUS(status) || fseek(output, 0, SEEK_END))
    {
        return NULL;
    }
    long length = ftell(output);
    if (length <= 0 || length > BATCH_LIMIT || fseek(output, 0, SEEK_SET))
    {
        return NULL;
    }

    json_t* reply = json_loadf(output, JSON_REJECT_DUPLICATES, NULL);
    if (!*json_text(reply, "text") || json_object_size(reply) > 2 ||
        (json_object_size(reply) == 2 && !json_is_object(json_object_get(reply, feeds ? "collection" : "material"))))
    {
        json_decref(reply);
        return NULL;
    }
    return reply;
}

static json_t* run_parser(struct batch* batch, json_t* request)
{
    FILE* input = temporary();
    FILE* output = temporary();
    json_t* reply = NULL;
    if (input && output && !json_dumpf(request, input, JSON_COMPACT) && !fseek(input, 0, SEEK_SET) && running(batch))
    {
        reply = parse(batch, input, output, json_object_get(request, "feeds") != NULL);
    }

    if (output)
    {
        fclose(output);
    }
    if (input)
    {
        fclose(input);
    }
    return reply;
}

json_t* materials_render(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                         const volatile sig_atomic_t* stopping, json_t* request)
{
    struct batch batch = {.db = db, .config = config, .job = job, .stopping = stopping};
    json_t* reply = run_parser(&batch, request);
    return reply ? reply : notice("Не удалось подготовить документ.");
}

static json_t* process_batch(struct batch* batch, json_t* source)
{
    json_t* parts = json_object_get(source, "parts");
    json_t* previous = json_object_get(source, "previous");
    const char* text = json_text(batch->job->event, "text");
    if (!json_is_array(parts) || (json_object_get(batch->job->event, "file_id") && !json_array_size(parts)))
    {
        return notice("Вложение недоступно. Пришли файл заново.");
    }

    if (!json_array_size(parts) && !strcmp(text, "/save"))
    {
        if (!json_is_object(previous))
        {
            return notice("В этом проекте нет доступного материала.");
        }
        return json_pack("{s:s,s:O}", "text", "Материал сохранён на 90 дней.", "save", json_object_get(previous, "id"));
    }
    if (json_array_size(parts) > 10)
    {
        return notice("Пришли до 10 вложений в одном альбоме.");
    }

    json_t* request = json_pack("{s:s,s:[]}", "text", text, "files");
    json_t* facts = json_object_get(previous, "facts");
    if (!request || (!json_array_size(parts) && facts && json_object_set(request, "facts", facts)))
    {
        json_decref(request);
        return NULL;
    }

    size_t i;
    json_t* part;
    json_array_foreach(parts, i, part)
    {
        json_t* file = download(batch, part);
        if (!file || json_array_append_new(json_object_get(request, "files"), file))
        {
            json_decref(request);
            return notice("Не удалось скачать вложение. Проверь файл и размер до 4 МиБ, до 8 МиБ на альбом.");
        }
    }

    json_t* reply = run_parser(batch, request);
    json_decref(request);
    return reply ? reply : notice("Не удалось обработать файл за отведённое время. Попробуй файл поменьше.");
}

json_t* materials_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                        const volatile sig_atomic_t* stopping)
{
    struct batch batch = {.db = db, .config = config, .job = job, .stopping = stopping};
    json_t* source = db_material_input(db, config, job);
    json_t* reply = source ? process_batch(&batch, source) : notice("Контекст изменился. Пришли материал заново.");
    json_decref(source);
    return reply;
}
