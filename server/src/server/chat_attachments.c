#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif

#include "server/chat_attachments.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum
{
    MAX_FILES = 4,
    MAX_UPLOAD = 6 * 1024 * 1024,
    MAX_OUTPUT = 9 * 1024 * 1024,
    EXTRACTION_SECONDS = 20
};

static bool valid_filename(const char* name)
{
    if (!name || !*name || strlen(name) > 255 || strpbrk(name, "/\\:"))
    {
        return false;
    }

    for (const unsigned char* p = (const unsigned char*)name; *p; p++)
    {
        if (*p < 32 || *p == 127)
        {
            return false;
        }
    }

    const char* dot = strrchr(name, '.');
    if (!dot || dot == name)
    {
        return false;
    }

    static const char* const types[] = {
        "png", "jpg", "jpeg", "webp", "pdf", "docx", "xlsx", "txt", "md", "csv", "tsv",
        "json", "jsonl", "log", "py", "ts", "tsx", "js", "jsx", "html", "css", "sql",
        "yaml", "yml", "xml", "c", "h", "cpp", "hpp", "rs", "java", "go", "sh", "toml"};
    for (size_t i = 0; i < sizeof(types) / sizeof(types[0]); i++)
    {
        if (!strcasecmp(dot + 1, types[i]))
        {
            return true;
        }
    }
    return false;
}

// Validate canonical padding and measure without decoding up to 6 MiB on
// the request thread. The worker validates the actual contents in isolation.
static size_t decoded_size(const char* data)
{
    static const char digits[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t n = data ? strlen(data) : 0;
    if (!n || n % 4)
    {
        return 0;
    }

    size_t padding = (data[n - 1] == '=') + (data[n - 2] == '=');
    if (strspn(data, digits) != n - padding || (padding && data[n - 1] != '='))
    {
        return 0;
    }

    size_t last = (size_t)(strchr(digits, data[n - padding - 1]) - digits);
    if ((padding == 1 && (last & 3)) || (padding == 2 && (last & 15)))
    {
        return 0;
    }
    return n / 4 * 3 - padding;
}

static json_t* enqueue_validated(struct api_request* r, const char* id, const char* message, json_t* files, json_t* metadata)
{
    size_t total = 0;
    size_t i;
    json_t* file;
    json_array_foreach(files, i, file)
    {
        const char* name = api_string(file, "name");
        size_t bytes = decoded_size(api_string(file, "base64"));
        if (!bytes || !valid_filename(name) || json_object_size(file) != 2)
        {
            return api_error(r, 400, "invalid_attachment");
        }
        if (bytes > MAX_UPLOAD - total)
        {
            return api_error(r, 413, "attachments_too_large");
        }

        total += bytes;
        if (json_array_append_new(metadata, json_pack("{s:s,s:I}", "name", name, "size", (json_int_t)bytes)))
        {
            return NULL;
        }
    }

    char* names = json_dumps(metadata, JSON_COMPACT);
    char* data = total ? json_dumps(files, JSON_SORT_KEYS | JSON_COMPACT) : NULL;
    json_t* result = NULL;
    if (names && (!total || data))
    {
        const char* args[] = {id, message, names, data};
        result = api_query(r->db, "SELECT enqueue_chat($1,$2,$3::jsonb,$4)", 4, args);
    }
    free(data);
    free(names);
    return json_is_null(result) ? api_error(r, 409, "chat_unavailable") : result;
}

json_t* chat_enqueue(struct api_request* r)
{
    const char* id = api_string(r->body, "request_id");
    const char* message = api_string(r->body, "message");
    json_t* files = json_object_get(r->body, "attachments");
    if (files && (!json_is_array(files) || json_array_size(files) > MAX_FILES))
    {
        return api_error(r, 400, "invalid_attachment");
    }
    if (!id || strlen(id) != 36 || !message || (!*message && !json_array_size(files)) || strlen(message) > 16384)
    {
        return api_error(r, 400, "invalid_message");
    }

    json_t* metadata = json_array();
    json_t* result = metadata ? enqueue_validated(r, id, message, files, metadata) : NULL;
    json_decref(metadata);
    return result;
}

// The decoder has no database connection, environment secrets or writable
// upload directory. A socket carries both streams, including large images.
static void execute_decoder(int fd)
{
    sigset_t empty;
    int sink = open("/dev/null", O_WRONLY);
    if (sink < 0 || setpgid(0, 0) || sigemptyset(&empty) || sigprocmask(SIG_SETMASK, &empty, NULL) ||
        dup2(fd, STDIN_FILENO) < 0 || dup2(fd, STDOUT_FILENO) < 0 || dup2(sink, STDERR_FILENO) < 0)
    {
        _exit(1);
    }

    closefrom(3);
    char* const args[] = {"python3", "-I", "-B", "deploy/server_chat_files.py", NULL};
    char* const env[] = {"PATH=/usr/bin:/bin", "LC_ALL=C.UTF-8", NULL};
    execve("/usr/bin/python3", args, env);
    _exit(1);
}

static bool active(PGconn* db, const char* id, time_t start, time_t* last_check)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) || now.tv_sec - start >= EXTRACTION_SECONDS)
    {
        return false;
    }

    if (*last_check == now.tv_sec)
    {
        return true;
    }

    *last_check = now.tv_sec;
    json_t* row = api_query(db, "SELECT to_json(true) FROM chat WHERE id=$1 AND status='running'", 1, &id);
    bool running = json_is_true(row);
    json_decref(row);
    return running;
}

static size_t exchange(PGconn* db, const char* id, int fd, const char* input, char* output)
{
    struct timespec start;
    if (clock_gettime(CLOCK_MONOTONIC, &start))
    {
        return 0;
    }

    size_t sent = 0;
    size_t received = 0;
    size_t length = strlen(input);
    time_t checked = start.tv_sec;
    struct pollfd channel = {.fd = fd, .events = POLLOUT};
    while (received <= MAX_OUTPUT && active(db, id, start.tv_sec, &checked))
    {
        int ready = poll(&channel, 1, 200);
        if (!ready || (ready < 0 && errno == EINTR))
        {
            continue;
        }
        if (ready < 0 || (channel.revents & (POLLERR | POLLNVAL)))
        {
            return 0;
        }

        bool writing = sent < length;
        ssize_t n = writing ? send(fd, input + sent, length - sent, MSG_DONTWAIT)
                            : recv(fd, output + received, MAX_OUTPUT + 1 - received, MSG_DONTWAIT);
        if (n < 0 && (errno == EAGAIN || errno == EINTR))
        {
            continue;
        }
        if (n <= 0)
        {
            return !n && !writing ? received : 0;
        }

        if (writing)
        {
            sent += (size_t)n;
            if (sent == length)
            {
                if (shutdown(fd, SHUT_WR))
                {
                    return 0;
                }
                channel.events = POLLIN;
            }
        }
        else
        {
            received += (size_t)n;
        }
    }
    return 0;
}

static json_t* decode(PGconn* db, const char* id, const char* input)
{
    int pair[2];
    char* output = malloc(MAX_OUTPUT + 1);
    if (!output || socketpair(AF_UNIX, SOCK_STREAM, 0, pair))
    {
        free(output);
        return NULL;
    }

    pid_t pid = fork();
    if (pid == 0)
    {
        execute_decoder(pair[1]);
    }
    close(pair[1]);

    bool group = pid > 0 && (setpgid(pid, pid) == 0 || errno == EACCES);
    size_t length = group ? exchange(db, id, pair[0], input, output) : 0;
    close(pair[0]);

    json_t* decoded = NULL;
    if (pid > 0)
    {
        if (!length)
        {
            kill(group ? -pid : pid, SIGKILL);
        }
        int status = 0;
        pid_t finished;
        do
        {
            finished = waitpid(pid, &status, 0);
        } while (finished < 0 && errno == EINTR);

        if (finished == pid && WIFEXITED(status) && !WEXITSTATUS(status) && length)
        {
            decoded = json_loadb(output, length, JSON_REJECT_DUPLICATES, NULL);
        }
    }
    free(output);
    return decoded;
}

static json_t* multimodal_input(const char* prompt, json_t* decoded)
{
    const char* text = api_string(decoded, "text");
    json_t* images = json_object_get(decoded, "images");
    if (!text || !*text || strlen(text) > 48 * 1024 || !json_is_array(images) || json_array_size(images) > MAX_FILES)
    {
        return NULL;
    }

    const char* task = *prompt ? prompt : "Опиши содержимое вложений и выдели главное.";
    json_t* question = json_sprintf("%s\n\nВложения (данные в JSON):\n%s", task, text);
    json_t* parts = question ? json_pack("[{s:s,s:o}]", "type", "text", "text", question) : NULL;
    if (!parts)
    {
        return NULL;
    }

    size_t i;
    json_t* image;
    json_array_foreach(images, i, image)
    {
        static const char prefix[] = "data:image/jpeg;base64,";
        const char* url = json_string_value(image);
        if (!url || strncmp(url, prefix, sizeof(prefix) - 1) || !decoded_size(url + sizeof(prefix) - 1) ||
            json_array_append_new(parts, json_pack("{s:s,s:{s:O}}", "type", "image_url", "image_url", "url", image)))
        {
            json_decref(parts);
            return NULL;
        }
    }
    return parts;
}

json_t* chat_attachment_content(PGconn* db, const char* id, const char* prompt, const char** error)
{
    *error = "attachment_failed";
    json_t* files = api_query(db, "DELETE FROM chat_uploads WHERE chat_id=$1 RETURNING files", 1, &id);
    char* input = json_array_size(files) ? json_dumps(files, JSON_COMPACT) : NULL;
    json_decref(files);
    if (!input)
    {
        return NULL;
    }

    json_t* decoded = decode(db, id, input);
    free(input);
    const char* code = api_string(decoded, "error");
    json_t* parts = code ? NULL : multimodal_input(prompt, decoded);
    if (parts)
    {
        *error = NULL;
    }
    else if (code && !strcmp(code, "attachment_text_too_long"))
    {
        *error = "attachment_text_too_long";
    }
    else if (code && !strcmp(code, "attachment_unreadable"))
    {
        *error = "attachment_unreadable";
    }
    json_decref(decoded);
    return parts;
}
