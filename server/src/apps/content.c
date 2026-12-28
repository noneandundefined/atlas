#include "apps/content.h"
#include "integrations/dialog.h"
#include "providers/local.h"

#include <stdlib.h>
#include <string.h>
#include <time.h>

struct content_request
{
    PGconn* db;
    const struct atlas_config* config;
    const struct atlas_job* job;
    const volatile sig_atomic_t* stopping;
    char data[16385];
    size_t size;
    int64_t next_check;
    struct dialog_timer* timer;
    const char* stage;
};

static bool active(void* context)
{
    struct content_request* request = context;
    struct timespec now;
    if (*request->stopping || clock_gettime(CLOCK_MONOTONIC, &now))
    {
        return false;
    }

    int64_t ms = (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
    if (ms < request->next_check)
    {
        return true;
    }
    request->next_check = ms + 150;
    return db_renew(request->db, request->config, request->job) &&
           dialog_thinking(request->db, request->config, request->job, request->stopping, request->timer, request->stage);
}

static bool append(void* context, const char* chunk)
{
    struct content_request* request = context;
    size_t bytes = strlen(chunk);
    if (*request->stopping || bytes >= sizeof(request->data) - request->size)
    {
        return false;
    }

    memcpy(request->data + request->size, chunk, bytes + 1);
    request->size += bytes;
    return true;
}

json_t* content_generate(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                         const volatile sig_atomic_t* stopping, const char* task, const char* instruction,
                         json_t* input, json_t** usage, const char** error)
{
    *usage = NULL;
    *error = "Назначь подходящую модель для этой задачи через /providers.";
    json_t* profile = json_object_get(job->task_profiles, task);
    if (!input || !json_is_true(json_object_get(json_object_get(profile, "capabilities"), "chat")))
    {
        return NULL;
    }

    struct content_request request = {.db = db, .config = config, .job = job, .stopping = stopping};
    struct http_request http = {.context = &request, .progress = active, .chunk = append};
    json_t* first = json_object_get(job->event, "assistant_usage");
    json_int_t previous_input = json_integer_value(json_object_get(first, "input"));
    json_int_t previous_output = json_integer_value(json_object_get(first, "output"));
    struct provider_turn turn = {
        .system = instruction,
        .spent_tokens = previous_input + previous_output,
        .spent_microusd = json_integer_value(json_object_get(first, "microusd")),
    };
    char* prompt = json_dumps(input, JSON_COMPACT | JSON_SORT_KEYS);
    if (!prompt || !active(&request) || db_model_begin(db, config, job) != 1)
    {
        free(prompt);
        *error = "Запрос остановлен. Повторный вызов не выполнен.";
        return NULL;
    }

    request.stage = "Готовлю текст материала…";
    if (!strcmp(task, "posts"))
    {
        request.stage = "Пишу черновик поста…";
    }
    else if (!strcmp(task, "analytics"))
    {
        request.stage = "Ищу ответ во фрагментах документа…";
    }
    else if (!strcmp(task, "lessons"))
    {
        request.stage = "Готовлю объяснение для урока…";
    }
    request.timer = dialog_timer_open(job);
    request.next_check = 0;
    const char* code = provider_turn(profile, prompt, &http, &turn);
    dialog_timer_close(request.timer);
    request.timer = NULL;
    free(prompt);
    turn.input_tokens += previous_input;
    turn.output_tokens += previous_output;
    turn.cost_microusd += turn.spent_microusd;
    turn.estimated |= json_is_true(json_object_get(first, "estimated"));
    *usage = provider_usage(&turn);
    json_t* data = !code && active(&request) ? json_loadb(request.data, request.size, JSON_REJECT_DUPLICATES, NULL) : NULL;
    db_connection_sample(db, config, "model", json_is_object(data) ? DB_SAMPLE_OK : DB_SAMPLE_FAILED);
    if (!json_is_object(data))
    {
        json_decref(data);
        *error = provider_error(code ? code : "format");
        return NULL;
    }
    *error = NULL;
    return data;
}
