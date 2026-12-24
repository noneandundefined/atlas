#include "integrations/bot_api.h"
#include "integrations/dialog.h"
#include "modules/setup/setup.h"
#include "providers/local.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

struct generation
{
    PGconn* db;
    const struct atlas_config* config;
    const struct atlas_job* job;
    const volatile sig_atomic_t* stopping;
    int64_t next_check;
    int64_t next_draft;
    bool stopped;
    bool plain;
    char text[4097];
    size_t size;
};

bool dialog_should_generate(const struct atlas_job* job)
{
    const char* text = json_text(job->event, "text");
    return !*job->action && json_object_size(job->profile) && *text && *text != '/' &&
           !json_object_get(job->event, "prompt_id") && !strcmp(json_text(job->event, "kind"), "text") &&
           strcmp(text, "Дай сигнал");
}

static int64_t millis(void)
{
    struct timespec now;

    if (clock_gettime(CLOCK_MONOTONIC, &now))
    {
        return -1;
    }

    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static bool check(void* data)
{
    struct generation* run = data;
    int64_t now = millis();

    if (now < 0 || *run->stopping)
    {
        run->stopped = true;
    }
    else if (!run->stopped && now >= run->next_check)
    {
        run->stopped = !db_renew(run->db, run->config, run->job);
        run->next_check = now + 150;
    }

    return !run->stopped;
}

static json_t* draft_body(struct generation* run, const char* stage)
{
    json_t* body = json_pack("{s:I,s:I,s:b}", "chat_id", (json_int_t)run->config->owner_id,
                             "draft_id", (json_int_t)run->job->id, "can_stop", 1);
    json_t* topic = json_object_get(run->job->event, "topic_id");

    if (!body || (json_integer_value(topic) && json_object_set(body, "message_thread_id", topic)))
    {
        json_decref(body);
        return NULL;
    }

    if (bot_api_remote())
    {
        json_object_del(body, "can_stop");
    }

    json_t* field = NULL;

    if (run->plain)
    {
        field = json_string(*run->text ? run->text : stage);
    }
    else
    {
        // Only fixed stage labels are markup. Render model output as escaped text.
        char escaped[sizeof(run->text) * 5];
        size_t used = 0;

        for (size_t i = 0; i < run->size; i++)
        {
            char ch = run->text[i];
            const char* entity = NULL;

            if (ch == '<')
            {
                entity = "&lt;";
            }
            else if (ch == '>')
            {
                entity = "&gt;";
            }
            else if (ch == '&')
            {
                entity = "&amp;";
            }

            if (entity)
            {
                memcpy(escaped + used, entity, strlen(entity));
                used += strlen(entity);
            }
            else
            {
                escaped[used++] = ch;
            }
        }

        escaped[used] = '\0';
        json_t* html = json_sprintf("<tg-thinking>%s</tg-thinking>\n%s", stage, escaped);
        field = html ? json_pack("{s:o}", "html", html) : NULL;
    }

    if (!field || json_object_set_new(body, run->plain ? "text" : "rich_message", field))
    {
        json_decref(body);
        return NULL;
    }

    return body;
}

static bool progress(struct generation* run, const char* stage)
{
    if (!check(run) || millis() < run->next_draft)
    {
        return !run->stopped;
    }

    json_t* body = draft_body(run, stage);
    const char* method = run->plain ? "local.sendMessageDraft" : "local.sendRichMessageDraft";

    if (!body || !db_draft(run->db, run->config, run->job, method, body))
    {
        json_decref(body);
        run->stopped = true;
        return false;
    }

    struct http_request request = {
        .url = run->plain ? "http://emulator:8090/sendMessageDraft" : "http://emulator:8090/sendRichMessageDraft",
        .body = body,
        .progress = check,
        .context = run,
    };
    struct http_response response = bot_api_call("sendMessageDraft", &request);
    json_decref(body);
    json_decref(response.body);

    if (!run->plain && (response.status == 400 || response.status == 404))
    {
        run->plain = true;
        return progress(run, stage);
    }

    int64_t wait = response.retry_after > 0 ? (int64_t)response.retry_after * 1000 : 250;
    run->next_draft = millis() + wait;
    return !run->stopped;
}

static bool append_chunk(void* data, const char* text)
{
    struct generation* run = data;
    size_t length = strlen(text);

    if (length >= sizeof(run->text) - run->size)
    {
        return false;
    }

    memcpy(run->text + run->size, text, length + 1);
    run->size += length;
    return progress(run, "Получаю ответ");
}

bool dialog_generate(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                     const volatile sig_atomic_t* stopping)
{
    struct generation run = {.plain = bot_api_remote(), .db = db, .config = config, .job = job, .stopping = stopping};
    json_t* memory = db_memory(db, config, job);
    if (!memory)
    {
        return false;
    }

    if (json_object_get(job->profile, "id") && !json_object_size(memory))
    {
        json_decref(memory);
        json_t* reply = json_pack("{s:s}", "text", "Память изменилась. Отправь запрос заново.");
        bool ok = reply && db_finish(db, config, job, reply);
        json_decref(reply);
        return ok;
    }

    if (!progress(&run, "Отправляю запрос"))
    {
        json_decref(memory);
        return false;
    }

    struct http_request stream = {.progress = check, .chunk = append_chunk, .context = &run};
    struct provider_turn turn = {.memory = memory};
    const char* error = provider_turn(job->profile, json_text(job->event, "text"), &stream, &turn);
    json_decref(memory);

    if (run.stopped || *stopping || !db_renew(db, config, job))
    {
        return false;
    }

    if (error && !strcmp(error, "key"))
    {
        return db_pause_for_key(db, config, job,
                                "Ключ недоступен. Задание приостановлено. "
                                "Отмени его через /cancel, выбери ключ в /providers и отправь сообщение заново. "
                                "Автоматического повтора не будет.");
    }

    if (!run.size && !error)
    {
        error = "format";
    }

    db_connection_sample(db, config, "model", error ? DB_SAMPLE_FAILED : DB_SAMPLE_OK);
    bool remember = !error && json_object_get(job->profile, "id");
    json_t* reply = json_pack("{s:s,s:b,s:o}", "text", error ? setup_error(error) : run.text,
                              "record_turn", remember, "usage", provider_usage(&turn));

    if (!reply)
    {
        return false;
    }

    bool completed = db_finish(db, config, job, reply);
    json_decref(reply);
    return completed;
}
