#include "apps/studio.h"
#include "apps/studio_writer.h"
#include "integrations/bot_api.h"
#include "integrations/channel.h"
#include "modules/materials/materials.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

struct delivery
{
    PGconn* db;
    const struct atlas_config* config;
    const struct atlas_job* job;
    time_t renewed;
};

static bool current(void* context)
{
    struct delivery* d = context;
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now))
    {
        return false;
    }

    if (now.tv_sec != d->renewed)
    {
        if (!db_renew(d->db, d->config, d->job))
        {
            return false;
        }
        d->renewed = now.tv_sec;
    }

    // Permission may have changed since the preceding Telegram request.
    return db_studio_authorized(d->db, d->config, d->job);
}

static bool finish_text(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, const char* text)
{
    json_t* answer = json_pack("{s:s}", "text", text);
    bool ok = answer && db_finish(db, config, job, answer);
    json_decref(answer);
    return ok;
}

static bool publish(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    const char* mode = getenv("TELEGRAM_TRANSPORT");
    bool live = mode && !strcmp(mode, "direct");

    if (!channel_managed() || (bot_api_remote() && !bot_api_publishing()))
    {
        return finish_text(db, config, job, "В профиле доступны только черновики.");
    }

    struct delivery delivery = {.db = db, .config = config, .job = job};
    struct channel_client client = {.bot = config->bot_id, .video_db = db};
    json_t* target = channel_target(&client, db, config, job);
    bool allowed = target && client.id && client.binding > 0;
    json_decref(target);

    if (!allowed || !db_renew(db, config, job))
    {
        return finish_text(db, config, job, "Нет подтверждённых прав канала. Проверь привязку и режим редакции.");
    }

    json_t* request = json_pack("{s:I,s:I,s:b}", "channel", client.id, "binding", client.binding, "live", live);
    json_t* post = request ? db_studio_reserve(db, config, job, request) : NULL;
    json_decref(request);
    if (!post)
    {
        return false;
    }

    if (!json_object_get(post, "studio"))
    {
        json_decref(post);
        return finish_text(db, config, job, "Отправка остановлена. Проверь версию, разрешения и квитанцию в /studio.");
    }

    client.context = &delivery;
    client.running = current;
    struct channel_receipt receipt = {.failure_code = "not_sent"};
    if (current(&delivery))
    {
        receipt = channel_delivery(&client, post, false);
    }
    json_decref(post);

    json_t* result = json_pack("{s:I,s:I,s:s}", "message", receipt.message_id, "status",
                               (json_int_t)receipt.http_status, "failure", receipt.failure_code ? receipt.failure_code : "unknown");
    bool ok = result && db_studio_receipt(db, config, job, result);
    json_decref(result);
    return ok;
}

bool studio_command(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, bool fast)
{
    const char* enabled = getenv("ATLAS_STUDIO");
    if (!enabled || strcmp(enabled, "true"))
    {
        return finish_text(db, config, job, "Модуль Atlas Studio не запущен в этом профиле.");
    }

    const char* kind = json_string_value(json_object_get(job->event, "kind"));
    if (kind && !strcmp(kind, "document"))
    {
        if (fast)
        {
            return db_defer(db, config, job);
        }

        if (!db_studio_audio_allowed(db, config, job))
        {
            return finish_text(db, config, job, "Ответь на полное видео в этой теме одним файлом с подписью /studio audio.");
        }

        json_t* audio = materials_studio_audio(db, config, job);
        bool ok = audio && db_finish(db, config, job, audio);
        json_decref(audio);
        return ok;
    }

    const char* op = json_string_value(json_object_get(job->selection, "op"));
    const char* text = json_string_value(json_object_get(job->event, "text"));
    bool scheduled = json_integer_value(json_object_get(job->event, "update_id")) < 0 &&
                     json_is_string(json_object_get(job->event, "studio_release")) &&
                     text && !strcmp(text, "/studio deliver");
    if (scheduled || (!strcmp(job->action, "studio") && op && !strcmp(op, "approve")))
    {
        if (fast)
        {
            return db_defer(db, config, job);
        }
        return publish(db, config, job);
    }

    const char* mode = getenv("TELEGRAM_TRANSPORT");
    json_t* reply = json_pack("{s:b,s:b}", "studio_action", 1, "studio_live", mode && !strcmp(mode, "direct"));
    if (reply && !fast && kind && !strcmp(kind, "text") && text && !strncmp(text, "/studio ", 8))
    {
        json_t* script = studio_write_script(db, config, job);
        if (script && json_object_set_new(reply, "studio_script", script) != 0)
        {
            json_decref(reply);
            return false;
        }
    }

    bool ok = reply && db_finish(db, config, job, reply);
    json_decref(reply);
    return ok;
}

static bool send_bytes(int fd, const char* bytes, size_t left)
{
    while (left)
    {
        ssize_t n = write(fd, bytes, left);
        if (n < 0 && errno == EINTR)
        {
            continue;
        }
        if (n <= 0)
        {
            return false;
        }
        bytes += n;
        left -= (size_t)n;
    }

    return true;
}

static pid_t start_renderer(const char* ticket, PGresult* pcm)
{
    int input[2];
    if (strlen(ticket) >= 32768 || pipe(input))
    {
        return -1;
    }

    pid_t pid = fork();
    if (pid == 0)
    {
        close(input[1]);
        if (setpgid(0, 0) || dup2(input[0], STDIN_FILENO) < 0)
        {
            _exit(1);
        }
        close(input[0]);

        // No libpq socket, bot credentials or owner environment in the renderer.
        for (int fd = 3; fd < 1024; fd++)
        {
            close(fd);
        }
        char* const args[] = {"python3", "-I", "-B", "scripts/studio/runner.py", NULL};
        char* const env[] = {"PATH=/usr/bin", "LANG=C.UTF-8", "HOME=/nonexistent", "OPENBLAS_NUM_THREADS=1", NULL};
        execve("/usr/bin/python3", args, env);
        _exit(1);
    }

    close(input[0]);
    if (pid > 0)
    {
        // Establish the group before a concurrent shutdown can cancel the job.
        if (setpgid(pid, pid) != 0 && errno != EACCES)
        {
            close(input[1]);
            kill(pid, SIGKILL);
            while (waitpid(pid, NULL, 0) < 0 && errno == EINTR)
            {
            }
            return -1;
        }

        // The private bytes never enter the manifest, environment or command line.
        bool ok = send_bytes(input[1], ticket, strlen(ticket)) && send_bytes(input[1], "\n", 1);
        if (ok && pcm)
        {
            ok = send_bytes(input[1], PQgetvalue(pcm, 0, 0), (size_t)PQgetlength(pcm, 0, 0));
        }
        if (!ok)
        {
            kill(-pid, SIGKILL);
        }
    }

    close(input[1]);
    return pid;
}

static json_t* report(const char* artifact, const char* file)
{
    char path[80];
    int n = snprintf(path, sizeof(path), "/studio/%s", artifact);
    if (n != 44 || strspn(artifact, "-0123456789abcdef") != 36)
    {
        return NULL;
    }

    int dir = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dir < 0)
    {
        return NULL;
    }

    int fd = openat(dir, file, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
    close(dir);
    if (fd < 0)
    {
        return NULL;
    }

    struct stat attr;
    json_t* result = NULL;
    if (!fstat(fd, &attr) && S_ISREG(attr.st_mode) && attr.st_size <= 256 * 1024)
    {
        result = json_loadfd(fd, JSON_REJECT_DUPLICATES, NULL);
    }

    close(fd);
    return result;
}

static void monitor(PGconn* db, const struct atlas_config* config, json_t* task, const volatile sig_atomic_t* stopping)
{
    const char* artifact = json_string_value(json_object_get(task, "artifact"));
    char* encoded = json_dumps(task, JSON_COMPACT);
    struct timespec start;
    if (!artifact || !encoded || clock_gettime(CLOCK_MONOTONIC, &start))
    {
        free(encoded);
        return;
    }

    bool custom = json_object_get(json_object_get(task, "brief"), "owner_sha256") != NULL;
    PGresult* pcm = custom ? db_studio_audio(db, config, artifact) : NULL;
    pid_t pid = start_renderer(encoded, pcm);
    PQclear(pcm);
    free(encoded);
    if (pid < 0)
    {
        return;
    }

    int status = 0;
    for (;;)
    {
        pid_t finished = waitpid(pid, &status, WNOHANG);
        if (finished == pid)
        {
            break;
        }
        if (finished < 0 && errno != EINTR)
        {
            return;
        }

        struct timespec now;
        json_t* progress = report(artifact, "progress.json");
        bool active = !*stopping && !clock_gettime(CLOCK_MONOTONIC, &now) && now.tv_sec - start.tv_sec < 900 &&
                      db_studio_pulse(db, config, artifact, progress);
        json_decref(progress);
        if (!active)
        {
            if (kill(-pid, SIGKILL) && errno == ESRCH)
            {
                kill(pid, SIGKILL);
            }
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
            {
            }
            return;
        }
        nanosleep(&(struct timespec){.tv_nsec = 500000000}, NULL);
    }

    int code = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
    json_t* result = code ? NULL : report(artifact, "result.json");
    if (!result)
    {
        result = json_pack("{s:i}", "error", code ? code : 1);
    }
    if (!result || !db_studio_done(db, config, artifact, result))
    {
        fputs("studio: result rejected or lease lost\n", stderr);
    }

    json_decref(result);
}

int studio_dispatch(const struct atlas_config* config, const volatile sig_atomic_t* stopping)
{
    if (!geteuid() || access("/studio", W_OK))
    {
        fputs("studio: requires non-root and a writable /studio volume\n", stderr);
        return EXIT_FAILURE;
    }

    if (signal(SIGPIPE, SIG_IGN) == SIG_ERR)
    {
        return EXIT_FAILURE;
    }

    PGconn* db = NULL;
    while (!*stopping)
    {
        if (!db)
        {
            db = db_open();
        }

        json_t* task = db ? db_studio_take(db, config) : NULL;
        if (task && json_object_get(task, "artifact"))
        {
            monitor(db, config, task, stopping);
        }
        else
        {
            if (!task)
            {
                PQfinish(db);
                db = NULL;
            }
            nanosleep(&(struct timespec){.tv_nsec = 500000000}, NULL);
        }
        json_decref(task);
    }

    PQfinish(db);
    return EXIT_SUCCESS;
}
