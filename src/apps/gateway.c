#include "core/config.h"
#include "integrations/telegram.h"
#include "integrations/mcp_access.h"
#include "modules/setup/setup.h"
#include "providers/tooken.h"
#include "storage/db.h"

#include <curl/curl.h>
#include <libchttpx.h>
#include <openssl/crypto.h>

#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

// Immutable after startup. Request threads never own pointers into the environment.
static struct atlas_config config;
static atomic_uint active_writes;

static void log_event(const char* event)
{
    fprintf(stderr, "{\"service\":\"gateway\",\"event\":\"%s\",\"version\":\"%s\"}\n",
            event, ATLAS_VERSION);
}

static void live(chttpx_request_t* request, chttpx_response_t* response)
{
    (void)request;
    *response = cHTTPX_ResJson(200, "{\"status\":\"live\",\"version\":\"%s\"}", ATLAS_VERSION);
}

static void ready(chttpx_request_t* request, chttpx_response_t* response)
{
    (void)request;

    if (config.disabled_reason)
    {
        *response = cHTTPX_ResJson(503, "{\"status\":\"unavailable\",\"reason\":\"%s\"}",
                                   config.disabled_reason);
        return;
    }

    if (!db_ready())
    {
        *response = cHTTPX_ResJson(503, "{\"status\":\"unavailable\",\"reason\":\"storage\"}");
        return;
    }

    *response = cHTTPX_ResJson(200, "{\"status\":\"ready\"}");
}

static bool authenticated(const chttpx_request_t* request)
{
    const char* secret = NULL;

    for (size_t i = 0; i < request->headers_count; i++)
    {
        const chttpx_header_t* header = &request->headers[i];

        if (strcasecmp(header->name, "X-Telegram-Bot-Api-Secret-Token") == 0)
        {
            if (secret)
            {
                return false;
            }

            secret = header->value;
        }
    }

    size_t size = strlen(config.webhook_secret);
    return secret && strlen(secret) == size && CRYPTO_memcmp(secret, config.webhook_secret, size) == 0;
}

static int receive_update(const chttpx_request_t* request)
{
    if (config.disabled_reason)
    {
        return 503;
    }

    if (!authenticated(request))
    {
        return 403;
    }

    const char* type = request->content_type;
    size_t length = strcspn(type, "; ");

    if (length != strlen("application/json") || strncasecmp(type, "application/json", length))
    {
        return 415;
    }

    json_t* event = NULL;
    enum telegram_result result = telegram_parse(request->body, request->body_size,
                                                 config.owner_id, &event);

    if (result == TELEGRAM_IGNORE)
    {
        return 200;
    }

    if (result != TELEGRAM_ACCEPT)
    {
        return result == TELEGRAM_INVALID ? 400 : 503;
    }

    // Reserve HTTP workers for liveness and discarded traffic even during a DB outage.
    unsigned previous = atomic_fetch_add(&active_writes, 1);
    bool stored = previous < 16;

    if (stored && json_object_get(event, "text"))
    {
        json_t* context = db_input_context(&config, event);
        json_t* action = json_object_get(context, "action");
        const char* text = json_string_value(json_object_get(event, "text"));
        bool mcp = json_is_string(action) && !strcmp(json_string_value(action), "mcp_key");
        bool tooken = tooken_enabled() && json_is_string(action) && !strcmp(json_string_value(action), "tooken_input");
        if ((mcp || tooken) && text && (*text != '/' || !strcmp(text, "/cancel")) && !json_object_get(event, "file_id"))
        {
            PGconn* db = db_open();
            stored = mcp ? mcp_receive_key(db, event, context, config.queue_limit)
                         : tooken_receive(db, event, context, config.queue_limit);
            PQfinish(db);
            json_decref(context);
            atomic_fetch_sub(&active_writes, 1);
            json_decref(event);
            return stored ? 200 : 503;
        }

        stored = context && setup_filter_input(event, context);
        json_decref(context);
    }

    stored = stored && db_enqueue(&config, event);
    atomic_fetch_sub(&active_writes, 1);
    json_decref(event);
    return stored ? 200 : 503;
}

static void webhook(chttpx_request_t* request, chttpx_response_t* response)
{
    int status = receive_update(request);
    *response = cHTTPX_ResJson(status, "{\"ok\":%s}", status == 200 ? "true" : "false");
}

static void mcp_callback(chttpx_request_t* request, chttpx_response_t* response)
{
    PGconn* db = db_open();
    bool ok = !cHTTPX_Query(request, "error") &&
              mcp_capture_code(db, cHTTPX_Query(request, "state"), cHTTPX_Query(request, "code"), cHTTPX_Query(request, "iss"));
    PQfinish(db);
    *response = cHTTPX_ResJson(ok ? 200 : 400, "{\"accepted\":%s}", ok ? "true" : "false");
}

static bool start_server(chttpx_app_t* app)
{
    chttpx_config_t http = cHTTPX_DefaultConfig();
    http.port = config.port;
    http.network_mode = cHTTPX_NETWORK_IPV4;
    http.log_level = cHTTPX_LOG_OFF;
    http.max_body_size = 256 * 1024;
    http.max_upload_size = http.max_body_size;
    http.read_timeout_sec = 5;
    http.write_timeout_sec = 5;

    chttpx_serv_t* server = cHTTPX_AppServerBind(app, "gateway", &http, config.bind_address);

    if (!server)
    {
        return false;
    }

    chttpx_router_t router = cHTTPX_RoutePathPrefix(server, "");

    if (!cHTTPX_Get(&router, "/health/live", live) ||
        !cHTTPX_Get(&router, "/health/ready", ready) ||
        !cHTTPX_Post(&router, "/telegram/webhook", webhook))
    {
        return false;
    }

    if (mcp_callback_enabled() && !config.disabled_reason)
    {
        http.port = 8766;
        http.max_body_size = 4096;
        http.max_upload_size = http.max_body_size;
        chttpx_serv_t* callback = cHTTPX_AppServerBind(app, "mcp", &http, config.bind_address);
        if (!callback)
        {
            return false;
        }
        chttpx_router_t local = cHTTPX_RoutePathPrefix(callback, "");
        if (!cHTTPX_Get(&local, "/callback", mcp_callback))
        {
            return false;
        }
    }

    return cHTTPX_AppStart(app) == cHTTPX_OK;
}

int main(void)
{
    if (!atlas_config_load(&config))
    {
        log_event("invalid_configuration");
        return EXIT_FAILURE;
    }

    if (config.disabled_reason)
    {
        log_event(config.disabled_reason);
    }

    // Block termination before creating threads so the main thread alone handles shutdown.
    sigset_t signals;

    if (sigemptyset(&signals) || sigaddset(&signals, SIGINT) || sigaddset(&signals, SIGTERM) ||
        pthread_sigmask(SIG_BLOCK, &signals, NULL) || signal(SIGPIPE, SIG_IGN) == SIG_ERR ||
        curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK)
    {
        log_event("runtime_init_failed");
        return EXIT_FAILURE;
    }

    chttpx_app_t app;

    if (cHTTPX_AppInit(&app) != cHTTPX_OK)
    {
        log_event("app_init_failed");
        curl_global_cleanup();
        return EXIT_FAILURE;
    }

    int result = EXIT_FAILURE;

    if (start_server(&app))
    {
        log_event("started");
        int received;

        if (sigwait(&signals, &received) == 0)
        {
            result = EXIT_SUCCESS;
        }
    }
    else
    {
        log_event("startup_failed");
    }

    cHTTPX_AppShutdown(&app);
    curl_global_cleanup();
    log_event("stopped");
    return result;
}
