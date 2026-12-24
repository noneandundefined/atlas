#include "apps/learning.h"
#include "apps/tools.h"
#include "integrations/bot_api.h"
#include "modules/materials/materials.h"

#include <string.h>

static const char* field(const json_t* object, const char* key)
{
    const char* value = json_string_value(json_object_get(object, key));
    return value ? value : "";
}

bool learning_handles(const struct atlas_job* job)
{
    if (!json_object_size(job->profile))
    {
        return false;
    }
    if (*job->action)
    {
        return !strncmp(job->action, "learn_", 6) || !strncmp(job->action, "sample_", 7);
    }

    const char* text = field(job->event, "text");
    if (strcmp(field(job->event, "kind"), "text"))
    {
        return false;
    }
    const char* commands[] = {"/learn", "/study", "/quiz", "/course", "/progress", NULL};
    size_t n = strcspn(text, " ");
    for (size_t i = 0; commands[i]; i++)
    {
        if (n == strlen(commands[i]) && !strncmp(text, commands[i], n))
        {
            return true;
        }
    }

    return !strcmp(text, "/signal demo") || !strcmp(text, "Что уже сделано?") || !strcmp(text, "Что уже сделано") ||
           (*text != '/' && strstr(text, "PDF") && strstr(text, "скриншот") && strstr(text, "карточ") && strstr(text, "комисси")) ||
           (*text != '/' && strstr(text, "карточ") && strstr(text, "комисси") && strstr(text, "продажа"));
}

static json_t* sample(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                      const volatile sig_atomic_t* stopping)
{
    bool second = json_is_true(json_object_get(job->selection, "second"));
    if (!strcmp(job->action, "sample_next"))
    {
        second = !second;
    }
    json_t* input = json_pack("{s:b}", "signal_demo", second);
    json_t* reply = input ? materials_render(db, config, job, stopping, input) : NULL;
    json_decref(input);
    if (!json_object_get(reply, "material"))
    {
        return reply;
    }

    if (!strcmp(job->action, "sample_explain"))
    {
        const char* detail = second ? "В примере лонга цель выше входа, стоп ниже."
                                    : "В примере шорта цель ниже входа, стоп выше.";
        json_t* caption = json_sprintf("%s\n\n%s Пунктир отмечает уровни. Каждая свеча показывает открытие, "
                                       "максимум, минимум и закрытие за час.",
                                       field(reply, "text"), detail);
        if (!caption || json_object_set_new(reply, "text", caption))
        {
            json_decref(reply);
            return NULL;
        }
    }

    json_t* buttons = json_pack("[{s:s,s:s,s:{s:b}},{s:s,s:s,s:{s:b}},{s:s,s:s,s:{s:b}}]",
                                "text", "💡 Объяснить", "action", "sample_explain", "selection", "second", second,
                                "text", "⚡ Следующий пример", "action", "sample_next", "selection", "second", second,
                                "text", "🔄 Обновить график", "action", "sample_refresh", "selection", "second", second);
    if (!buttons || json_object_set_new(reply, "buttons", buttons))
    {
        json_decref(reply);
        return NULL;
    }
    return reply;
}

static void lesson_progress(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, const char* text)
{
    json_t* body = json_pack("{s:I,s:I,s:s}", "chat_id", (json_int_t)config->owner_id,
                             "draft_id", (json_int_t)job->id, "text", text);
    json_t* topic = json_object_get(job->event, "topic_id");
    if (body && (!json_integer_value(topic) || !json_object_set(body, "message_thread_id", topic)) &&
        db_draft(db, config, job, "local.sendMessageDraft", body))
    {
        struct http_request request = {.url = "http://emulator:8090/sendMessageDraft", .body = body};
        struct http_response response = bot_api_call("sendMessageDraft", &request);
        json_decref(response.body);
    }
    json_decref(body);
}

json_t* learning_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                       const volatile sig_atomic_t* stopping)
{
    const char* text = field(job->event, "text");
    if (!strncmp(job->action, "sample_", 7) || !strcmp(text, "/signal demo"))
    {
        return sample(db, config, job, stopping);
    }
    if (!*job->action && !strncmp(text, "/learn", 6))
    {
        return json_pack("{s:b}", "learn_settings", 1);
    }

    json_t* request = db_learning(db, config, job);
    json_t* lesson = json_object_get(request, "lesson");
    if (!lesson)
    {
        return request;
    }

    json_t* status = NULL;
    json_t* result = NULL;
    json_t* reply = NULL;
    if (!json_object_get(lesson, "data"))
    {
        if (json_object_get(lesson, "sources"))
        {
            lesson_progress(db, config, job, "PDF и скриншот разобраны. Считаю комиссии.");
        }
        status = tools_command(db, config, job, "education", field(lesson, "command"), &result);
        if (!result || json_array_size(json_object_get(result, "sections")) < 2)
        {
            reply = json_incref(status);
            goto cleanup;
        }
        if (json_object_set(lesson, "data", result))
        {
            goto cleanup;
        }
        if (json_object_get(lesson, "sources"))
        {
            lesson_progress(db, config, job, "Расчёт готов. Собираю пять карточек и мини-тест.");
        }
    }

    reply = materials_render(db, config, job, stopping, request);
    if (reply && ((status && json_object_update_missing(reply, status)) ||
                  (json_object_get(reply, "material") && json_object_set(reply, "lesson", lesson))))
    {
        json_decref(reply);
        reply = NULL;
    }

cleanup:
    json_decref(result);
    json_decref(status);
    json_decref(request);
    return reply;
}
