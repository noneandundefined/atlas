#include "integrations/bot_api.h"
#include "apps/tools.h"
#include "apps/mcp_setup.h"
#include "apps/learning.h"
#include "apps/studio.h"
#include "apps/automation.h"
#include "core/config.h"
#include "core/memory.h"
#include "integrations/dialog.h"
#include "integrations/research.h"
#include "modules/setup/setup.h"
#include "modules/materials/materials.h"
#include "modules/office/office.h"
#include "modules/editorial/editorial.h"
#include "modules/initiative/review.h"
#include "modules/market/market.h"
#include "storage/db.h"
#include "providers/local.h"

#include <curl/curl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static volatile sig_atomic_t stopping;

static void stop_requested(int signal_number)
{
    (void)signal_number;
    stopping = 1;
}

static bool command_in(const char* text, const char* const* commands)
{
    size_t length = strcspn(text, " ");
    for (size_t i = 0; commands[i]; i++)
    {
        if (length == strlen(commands[i]) && !strncmp(text, commands[i], length))
        {
            return true;
        }
    }

    return false;
}

static bool delete_secret(const struct atlas_config* config, const struct atlas_job* job)
{
    bool deleted = false;
    if (bot_api_remote())
    {
        json_t* body = json_pack("{s:I,s:O}", "chat_id", (json_int_t)config->owner_id,
                                 "message_id", json_object_get(job->event, "message_id"));
        if (body)
        {
            struct http_request request = {.url = "http://emulator:8090/deleteMessage", .body = body};
            struct http_response response = bot_api_call("deleteMessage", &request);
            deleted = !response.transport_error && response.status == 200 &&
                      json_is_true(json_object_get(response.body, "ok")) &&
                      json_is_true(json_object_get(response.body, "result"));
            json_decref(response.body);
            free(response.download);
            json_decref(body);
        }
    }

    return deleted;
}

static bool finish_tooken(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, const char* state)
{
    bool deleted = (!strcmp(state, "saved") || !strcmp(state, "unavailable")) && delete_secret(config, job);
    json_t* reply = setup_tooken_receipt(state, deleted, job->profile);
    bool ok = reply && db_finish(db, config, job, reply);
    json_decref(reply);
    return ok;
}

static json_t* walt_request(bool personal)
{
    const char* test = getenv("ATLAS_TEST_ASSISTANT");
    if (!personal && (!test || strcmp(test, "1")))
    {
        return json_pack("{s:b,s:b}", "walt_request", 1, "private_walt", 0);
    }

    return json_pack("{s:b,s:b,s:b}", "walt_request", 1, "private_walt", personal, "wallet_ui", 1);
}

static bool process_wallet_chart(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* chart)
{
    int64_t next_draft = 0;
    if (!strcmp(json_text(job->event, "assistant_action"), "walt_signal") &&
        !dialog_stage(db, config, job, &stopping, &next_draft, "Строю график и отмечаю уровни…"))
    {
        return false;
    }
    json_t* reply = materials_render(db, config, job, &stopping, chart);
    if (!reply)
    {
        reply = json_object();
    }

    bool ok = reply && !json_object_set_new(reply, "wallet_rendered", json_true()) &&
              db_finish(db, config, job, reply);
    json_decref(reply);
    return ok;
}

static bool process_wallet(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                           bool personal, const char* text)
{
    bool menu = (personal && text && (!strcmp(text, "/walt") || !strcmp(text, "/walt help") || !strcmp(text, "/walt mode"))) ||
                (!strcmp(job->action, "mcp_walt") && !strcmp(json_text(job->selection, "op"), "menu"));
    json_t* request = menu ? mcp_walt_menu(db, config, job) : walt_request(personal);
    bool submitted = request && db_finish(db, config, job, request);
    json_decref(request);
    return submitted;
}

static json_t* reminder_reply(const struct atlas_job* job)
{
    const char* message = json_string_value(json_object_get(job->event, "reminder"));
    const char* priority = json_string_value(json_object_get(job->event, "priority"));
    const char* label = "Напоминание";
    if (priority && !strcmp(priority, "risk"))
    {
        label = "Риск";
    }
    else if (priority && !strcmp(priority, "failure"))
    {
        label = "Сбой";
    }
    else if (priority && !strcmp(priority, "high"))
    {
        label = "Важное напоминание";
    }

    json_t* reply = message ? json_pack("{s:o}", "text", json_sprintf("%s\n%s", label, message))
                            : json_pack("{s:s}", "text", "Напоминание удалено.");
    if (json_is_integer(json_object_get(job->event, "space")) &&
        json_object_set_new(reply, "personal_notice", json_true()))
    {
        json_decref(reply);
        return NULL;
    }

    return reply;
}

static bool complete_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* reply)
{
    if (!reply)
    {
        return false;
    }

    bool completed;
    if (json_is_true(json_object_get(reply, "wait_for_key")))
    {
        completed = db_pause_for_key(db, config, job,
                                     "Ключ недоступен. Отмени задание через /cancel и выбери ключ в /providers.");
    }
    else
    {
        completed = db_finish(db, config, job, reply);
    }

    json_decref(reply);
    return completed;
}

static bool process_command(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, bool fast, const char* kind)
{
    const char* text = json_string_value(json_object_get(job->event, "text"));
    const char* schedules[] = {"/timezone", "/schedule", "/daily", "/remind", "/onmarket", "/run", "/unschedule",
                               "/alerts", "/quiet", "/urgent", "/priority", "/snooze", "/goalremind", "/digest", NULL};
    const char* insights[] = {"/insights", "/stats", "/feedback", "/experiment", "/plan", NULL};
    bool typed = !*job->action && !strcmp(kind, "text") && text;
    bool soundtrack = !strcmp(kind, "document") && text && !strcmp(text, "/studio audio");
    if (soundtrack || !strcmp(job->action, "studio") || (typed && (!strcmp(text, "/studio") || !strncmp(text, "/studio ", 8))))
    {
        return studio_command(db, config, job, fast);
    }

    if (typed && !strcmp(text, "/status"))
    {
        return db_finish_status(db, config, job);
    }

    const char* transport = getenv("TELEGRAM_TRANSPORT");
    bool personal = transport && !strcmp(transport, "direct");
    if ((typed && (!strcmp(text, "/walt") || !strncmp(text, "/walt ", 6))) ||
        !strcmp(kind, "walt_tick") || !strcmp(job->action, "walt_decide") ||
        (!strcmp(job->action, "mcp_walt") && json_object_size(job->profile)))
    {
        if (fast)
        {
            return db_defer(db, config, job);
        }

        return process_wallet(db, config, job, personal, typed ? text : NULL);
    }

    if (!strncmp(job->action, "mcp_", 4) || json_object_get(job->event, "mcp_key"))
    {
        if (fast)
        {
            return db_defer(db, config, job);
        }

        const char* key = json_string_value(json_object_get(job->event, "mcp_key"));
        bool deleted = key && strcmp(key, "cancelled") && delete_secret(config, job);
        json_t* reply = mcp_setup_reply(db, config, job, deleted);
        bool ok = reply && db_finish(db, config, job, reply);
        json_decref(reply);
        return ok;
    }

    const char* office_commands[] = {"/task", "/retry_board", "/sync", "/move", "/event", "/sheet", "/drive", "/figma", "/report", NULL};
    const char* office_settings[] = {"/service", "/board", "/reports", NULL};
    bool office = office_plan_request(job) || !strcmp(kind, "report") || !strncmp(job->action, "report_", 7) ||
                  (typed && json_object_size(job->profile) && command_in(text, office_commands));
    const char* editorial[] = {"/editor", "/rubric", NULL};
    const char* channel_commands[] = {"/channel", "/post", "/archive", "/feed", NULL};
    bool publication = !strcmp(kind, "edition") || !strcmp(kind, "release") || !strncmp(job->action, "post_", 5) ||
                       !strcmp(job->action, "channel_nav") ||
                       (typed && (!strcmp(text, "/channel help") ||
                                  (json_object_size(job->profile) && command_in(text, channel_commands))));
    bool initiative = !strcmp(kind, "digest") || !strncmp(job->action, "idea_", 5) ||
                      (typed && (command_in(text, insights) || !strcmp(text, "/digest")));
    const char* overview[] = {"/running", "/retime", NULL};
    bool running = !strcmp(job->action, "running_menu") ||
                   (typed && json_object_size(job->profile) &&
                    (command_in(text, overview) || !strcmp(text, "Что сейчас работает?") || !strcmp(text, "Что сейчас работает")));
    const char* controls[] = {"/actions", NULL};
    bool actions = !strcmp(job->action, "actions_switch") ||
                   (typed && json_object_size(job->profile) && command_in(text, controls));
    enum market_route route = market_route(job, setup_assistant_enabled());
    if (route == MARKET_WALLET_ONLY)
    {
        json_t* reply = json_pack("{s:s}", "text",
                                  "Назови инструмент, например «Дай сигнал по AVAX». "
                                  "Проверю рынок через Wallet.");
        bool ok = reply && db_finish(db, config, job, reply);
        json_decref(reply);
        return ok;
    }

    bool market = route == MARKET_SPOT;
    bool lesson = learning_handles(job);
    bool material = materials_handles(job);
    bool memory = !material && json_object_size(job->profile) && memory_handles(job->action, text ? text : "");
    bool deferred = publication || running || market || lesson || office || material ||
                    !strcmp(job->action, "shortcut") || !strcmp(job->action, "brief_refresh") ||
                    setup_needs_model(job->action) || tools_handles(job);
    if (fast && !memory && deferred)
    {
        return db_defer(db, config, job);
    }

    bool chat = !material && !market && !actions && !running && !lesson && !publication && !office &&
                !automation_handles(job) && dialog_should_generate(job);
    bool selection = !material && !*job->action && tools_handles(job) && text && !strncmp(text, "/ask ", 5);
    if (selection || !strcmp(job->action, "activate"))
    {
        int started = db_model_begin(db, config, job);
        if (started <= 0)
        {
            json_t* alert = json_pack("{s:s}", "text", "Результат прошлого запроса неизвестен. Повторный вызов остановлен.");
            bool ok = !started && alert && db_finish(db, config, job, alert);
            json_decref(alert);
            return ok;
        }
    }

    if (chat)
    {
        return dialog_generate(db, config, job, &stopping);
    }

    bool cancel = strcmp(kind, "stop") == 0 || strcmp(kind, "cancel") == 0;
    json_t* reply;
    if (cancel)
    {
        reply = json_object();
    }
    else if (actions)
    {
        reply = json_pack("{s:b}", "action_settings", 1);
    }
    else if (running)
    {
        reply = json_pack("{s:s}", "running_limit", config->queue_limit);
    }
    else if (initiative && !office)
    {
        reply = json_pack("{s:b}", "initiative", 1);
    }
    else if (!strcmp(kind, "reminder"))
    {
        reply = reminder_reply(job);
    }
    else if (typed && command_in(text, schedules))
    {
        reply = json_pack("{s:s,s:s}", "text", "Расписание", "schedule_limit", config->queue_limit);
    }
    else if (typed && json_object_size(job->profile) && command_in(text, office_settings))
    {
        reply = json_pack("{s:b}", "office_settings", 1);
    }
    else if (typed && json_object_size(job->profile) && command_in(text, editorial))
    {
        reply = json_pack("{s:b}", "editorial", 1);
    }
    else if (publication)
    {
        reply = editorial_reply(db, config, job, &stopping, materials_render);
    }
    else if (office)
    {
        reply = office_reply(db, config, job, &stopping, materials_render);
    }
    else if (market)
    {
        reply = market_reply(db, config, job, &stopping, materials_render);
    }
    else if (lesson)
    {
        reply = learning_reply(db, config, job, &stopping);
    }
    else if (material)
    {
        reply = materials_reply(db, config, job, &stopping);
    }
    else if (memory)
    {
        json_t* data = db_memory(db, config, job);
        reply = data ? memory_reply(job->action, text ? text : "", job->selection, data) : NULL;
        json_decref(data);
    }
    else if (!strncmp(job->action, "saved_", 6) || !strcmp(job->action, "rename_input"))
    {
        json_t* saved = db_profiles(db, config);
        reply = saved ? setup_saved(saved, job->action, job->selection, job->event) : NULL;
        json_decref(saved);
    }
    else if (tools_handles(job))
    {
        reply = tools_reply(db, config, job, &stopping);
    }
    else
    {
        reply = setup_reply(job->event, job->action, job->selection, job->profile);
        if (!strcmp(job->action, "activate") && reply)
        {
            db_connection_sample(db, config, "model", json_object_get(reply, "activate") ? DB_SAMPLE_OK : DB_SAMPLE_FAILED);
        }
    }

    return complete_reply(db, config, job, reply);
}

static bool process(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, bool fast)
{
    const char* kind = json_string_value(json_object_get(job->event, "kind"));

    if (!kind || !db_renew(db, config, job))
    {
        return false;
    }

    json_t* chart = json_object_get(job->event, "wallet_chart");
    if (json_is_object(chart))
    {
        return process_wallet_chart(db, config, job, chart);
    }

    if (!strcmp(kind, "market_news_scan"))
    {
        return research_monitor(db, config, job, &stopping);
    }

    if (!strcmp(kind, "assistant"))
    {
        json_t* next = NULL;
        bool ok = dialog_assistant(db, config, job, &stopping, &next);
        if (ok && next)
        {
            // The database has pinned this command and its original profile.
            // Reuse normal handlers and permission checks, never parse model prose.
            struct atlas_job routed = *job;
            routed.event = json_object_get(next, "event");
            routed.task_profiles = json_object_get(next, "task_profiles");
            const char* type = json_string_value(json_object_get(routed.event, "kind"));
            ok = type && !strcmp(type, "text") && db_renew(db, config, &routed) &&
                 process_command(db, config, &routed, fast, type);
        }
        json_decref(next);
        return ok;
    }

    if (!strcmp(kind, "channel_info"))
    {
        if (fast)
        {
            return db_defer(db, config, job);
        }

        json_t* reply = editorial_reply(db, config, job, &stopping, materials_render);
        bool ok = reply && db_finish(db, config, job, reply);
        json_decref(reply);
        return ok;
    }

    const char* receipt = json_string_value(json_object_get(job->event, "tooken_key"));
    if (receipt)
    {
        return finish_tooken(db, config, job, receipt);
    }

    const char* event = json_string_value(json_object_get(job->event, "initiative_event"));
    if (!strcmp(kind, "digest") && event && !strcmp(event, "review"))
    {
        if (fast)
        {
            return db_defer(db, config, job);
        }

        return initiative_review(db, config, job, &stopping);
    }

    return process_command(db, config, job, fast, kind);
}

int main(int argc, char** argv)
{
    bool fast = argc == 2 && strcmp(argv[1], "--fast") == 0;
    bool studio = argc == 2 && !strcmp(argv[1], "--studio");
    struct atlas_config config;

    if ((argc != 1 && !fast && !studio) || !atlas_config_load(&config) || config.disabled_reason || (!studio && !bot_api_ready()))
    {
        fputs("{\"service\":\"worker\",\"event\":\"invalid_configuration\"}\n", stderr);
        return EXIT_FAILURE;
    }

    struct sigaction action = {.sa_handler = stop_requested};

    if (sigemptyset(&action.sa_mask) || sigaction(SIGTERM, &action, NULL) ||
        sigaction(SIGINT, &action, NULL) || signal(SIGPIPE, SIG_IGN) == SIG_ERR)
    {
        return EXIT_FAILURE;
    }

    if (studio)
    {
        return studio_dispatch(&config, &stopping);
    }

    if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK)
    {
        return EXIT_FAILURE;
    }

    PGconn* db = NULL;
    bool offline = false;
    time_t next_cleanup = 0;
    time_t next_pulse = 0;

    while (!stopping)
    {
        if (!db)
        {
            db = db_open();
            next_pulse = 0;
        }

        struct timespec now;
        bool timed = db && !clock_gettime(CLOCK_MONOTONIC, &now);
        if (timed && now.tv_sec >= next_pulse)
        {
            if (!db_heartbeat(db, &config, fast ? "fast" : "worker"))
            {
                fputs("{\"service\":\"worker\",\"event\":\"heartbeat_failed\"}\n", stderr);
            }

            next_pulse = now.tv_sec + 1;
        }

        if (timed && fast && now.tv_sec >= next_cleanup)
        {
            PGresult* cleanup = PQexec(db, "SELECT cleanup_dialogs()");
            if (!cleanup || PQresultStatus(cleanup) != PGRES_TUPLES_OK)
            {
                fputs("{\"service\":\"worker\",\"event\":\"cleanup_failed\"}\n", stderr);
            }

            PQclear(cleanup);
            next_cleanup = now.tv_sec + 60;
        }

        bool delivered = db && db_deliver(db, &config, fast);
        struct atlas_job job = {0};
        int claimed = db ? db_claim(db, &config, fast, &job) : -1;

        if (claimed < 0)
        {
            if (!offline)
            {
                fputs("{\"service\":\"worker\",\"event\":\"storage_unavailable\"}\n", stderr);
            }

            offline = true;
            PQfinish(db);
            db = NULL;
        }
        else
        {
            offline = false;

            if (claimed)
            {
                if (!process(db, &config, &job, fast))
                {
                    fputs("{\"service\":\"worker\",\"event\":\"job_not_completed\"}\n", stderr);
                }

                db_job_free(&job);
                continue;
            }
        }

        if (delivered)
        {
            continue;
        }

        struct timespec delay = {.tv_sec = offline ? 1 : 0, .tv_nsec = fast ? 50000000 : 200000000};
        nanosleep(&delay, NULL);
    }

    PQfinish(db);
    tools_shutdown();
    curl_global_cleanup();
    return EXIT_SUCCESS;
}
