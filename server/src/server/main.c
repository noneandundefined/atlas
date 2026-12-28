#include "server/api.h"

#include <curl/curl.h>
#include <openssl/crypto.h>

#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>

static const struct api_route login_routes[] = {
    {"POST", "/api/v1/auth/mini", api_login},
    {"POST", "/api/v1/auth/challenge", api_login},
    {"POST", "/api/v1/auth/code/request", api_login},
    {"POST", "/api/v1/auth/code/verify", api_login},
    {"POST", "/api/v1/auth/oidc", api_login},
    {"POST", "/api/v1/auth/telegram", api_login},
    {0}};

static const struct api_route* const groups[] = {
    login_routes, owner_routes, preferences_routes, ai_routes, market_routes, content_routes, media_routes, integration_routes, NULL};

static atomic_uint active;

json_t* api_error(struct api_request* r, int status, const char* code)
{
    r->status = status;
    return json_pack("{s:s}", "error", code);
}

json_t* api_file(struct api_request* r, const char* path, const char* mime)
{
    if (!path || strncmp(path, "/studio/", 8) || strstr(path, "/../") || !mime)
    {
        return api_error(r, 404, "file_missing");
    }

    *r->response = cHTTPX_ResFile(200, mime, path);
    r->status = r->response->status;
    r->streaming = true;
    return json_null();
}

static PGconn* bound_connection(void)
{
    PGconn* db = api_connect();
    if (!db)
    {
        return NULL;
    }

    const char* args[] = {getenv("OWNER_TELEGRAM_ID"), getenv("TELEGRAM_BOT_ID"), api_demo() ? "true" : "false"};
    json_t* bound = api_query(db,
                              "SELECT to_json(EXISTS(SELECT FROM installation WHERE owner_id=$1 AND bot_id=$2 AND demo=$3))",
                              3, args);
    if (!json_is_true(bound))
    {
        PQfinish(db);
        db = NULL;
    }

    json_decref(bound);
    return db;
}

static void health(chttpx_request_t* req, chttpx_response_t* res)
{
    if (!strcmp(req->path, "/health/live"))
    {
        *res = cHTTPX_ResJson(200, "{\"status\":\"live\"}");
        return;
    }

    PGconn* db = bound_connection();
    *res = db ? cHTTPX_ResJson(200, "{\"status\":\"ready\"}")
              : cHTTPX_ResJson(503, "{\"status\":\"unavailable\"}");
    PQfinish(db);
}

static const char* authorization(const chttpx_request_t* req)
{
    const char* header = NULL;
    for (size_t i = 0; i < req->headers_count; i++)
    {
        if (!strcasecmp(req->headers[i].name, "Authorization"))
        {
            if (header)
            {
                return NULL;
            }
            header = req->headers[i].value;
        }
    }

    return header;
}

static json_t* parse_input(const chttpx_request_t* req)
{
    if (strcmp(req->method, "GET"))
    {
        size_t length = strcspn(req->content_type, "; ");
        if (req->query_count || length != 16 || strncasecmp(req->content_type, "application/json", 16))
        {
            return NULL;
        }

        return json_loadb((char*)req->body, req->body_size, JSON_REJECT_DUPLICATES, NULL);
    }

    json_t* params = json_object();
    for (size_t i = 0; i < req->query_count; i++)
    {
        const chttpx_query_t* item = req->query + i;
        if (!item->name || !item->value || json_object_get(params, item->name) ||
            json_object_set_new(params, item->name, json_string(item->value)))
        {
            json_decref(params);
            return NULL;
        }
    }

    return params;
}

static json_t* dispatch(struct api_request* r, chttpx_request_t* req)
{
    if (!r->db)
    {
        return api_error(r, 503, "storage_unavailable");
    }

    const struct api_route* route = NULL;
    for (size_t i = 0; groups[i] && !route; i++)
    {
        for (const struct api_route* action = groups[i]; action->path; action++)
        {
            if (!strcmp(action->path, req->path) && !strcmp(action->method, req->method))
            {
                route = action;
                break;
            }
        }
    }

    if (!route)
    {
        return api_error(r, 404, "unknown_action");
    }

    if (route->handle != api_login && !api_session(r, authorization(req)))
    {
        return api_error(r, 401, "session_required");
    }

    if (req->body_size > 256 * 1024 && strcmp(route->path, "/api/v1/chat/send"))
    {
        return api_error(r, 413, "request_too_large");
    }

    r->body = parse_input(req);
    if (!json_is_object(r->body))
    {
        return api_error(r, 400, "invalid_input");
    }

    json_t* result = route->handle(r);
    if (!result)
    {
        return api_error(r, 503, "dependency_failed");
    }

    bool stream_read = r->status == 200 && !strcmp(route->path, "/api/v1/chat/stream");
    if (!stream_read && (route->handle != api_login || (r->status == 200 && json_is_string(json_object_get(result, "token")))))
    {
        char status[12];
        snprintf(status, sizeof(status), "%d", r->status);
        api_exec(r->db, "INSERT INTO activity(actor,action,status) VALUES('owner',$1,$2)",
                 2, (const char*[]){route->path, status});
    }

    return result;
}

static void handle(chttpx_request_t* req, chttpx_response_t* res)
{
    if (atomic_fetch_add(&active, 1) >= 16)
    {
        atomic_fetch_sub(&active, 1);
        *res = cHTTPX_ResJson(429, "{\"error\":\"busy\"}");
        return;
    }

    struct api_request r = {.db = bound_connection(), .status = 200, .response = res, .path = req->path};
    json_t* result = dispatch(&r, req);
    if (!r.streaming)
    {
        char* body = json_dumps(result, JSON_COMPACT | JSON_ENCODE_ANY);
        *res = body ? cHTTPX_ResJson((uint16_t)r.status, "%s", body)
                    : cHTTPX_ResJson(500, "{\"error\":\"serialization\"}");
        free(body);
    }

    cHTTPX_HeaderAdd(res, "Cache-Control", "no-store");
    cHTTPX_HeaderAdd(res, "X-Content-Type-Options", "nosniff");
    json_decref(result);
    json_decref(r.body);
    PQfinish(r.db);
    atomic_fetch_sub(&active, 1);
}

static bool routes(chttpx_router_t* router)
{
    if (!cHTTPX_Get(router, "/health/live", health) || !cHTTPX_Get(router, "/health/ready", health))
    {
        return false;
    }

    for (size_t i = 0; groups[i]; i++)
    {
        for (const struct api_route* action = groups[i]; action->path; action++)
        {
            if (!strcmp(action->method, "GET") && cHTTPX_Get(router, action->path, handle))
            {
                continue;
            }

            if (strcmp(action->method, "POST") || !cHTTPX_Post(router, action->path, handle))
            {
                return false;
            }
        }
    }
    return true;
}

static bool serve(const sigset_t* signals)
{
    chttpx_app_t app;
    if (cHTTPX_AppInit(&app) != cHTTPX_OK)
    {
        return false;
    }

    chttpx_config_t config = cHTTPX_DefaultConfig();
    config.network_mode = cHTTPX_NETWORK_IPV4;
    config.port = 8080;
    // Six MiB of chat files expand to eight MiB in base64, plus the JSON envelope.
    config.max_body_size = 9 * 1024 * 1024;
    config.max_upload_size = config.max_body_size;
    config.read_timeout_sec = 10;
    config.write_timeout_sec = 30;
    config.log_level = cHTTPX_LOG_OFF;
    chttpx_serv_t* server = cHTTPX_AppServerBind(&app, "atlas", &config, "0.0.0.0");
    bool ok = false;
    if (server)
    {
        chttpx_router_t router = cHTTPX_RoutePathPrefix(server, "");
        int signo;
        ok = routes(&router) && cHTTPX_AppStart(&app) == cHTTPX_OK && !sigwait(signals, &signo);
    }

    cHTTPX_AppShutdown(&app);
    return ok;
}

static bool tick(const char* role)
{
    PGconn* db = bound_connection();
    if (!db)
    {
        return false;
    }

    json_t* acquired = api_query(db, "SELECT to_json(pg_try_advisory_lock(21347,hashtext($1)))", 1, &role);
    if (json_is_true(acquired))
    {
        api_exec(db,
                 "INSERT INTO workers(role) VALUES($1) ON CONFLICT(role) DO UPDATE SET checked_at=now()",
                 1, &role);

        if (!strcmp(role, "trade-executor"))
        {
            market_tick(db);
        }
        else if (!strcmp(role, "media"))
        {
            media_tick(db);
        }
        else if (!strcmp(role, "scheduler"))
        {
            content_tick(db);
        }
        else
        {
            ai_tick(db);
            owner_tick(db);
            integration_tick(db);
        }
    }

    json_decref(acquired);
    PQfinish(db);
    return true;
}

static bool run_role(const char* role, const sigset_t* signals)
{
    if (!strcmp(role, "init"))
    {
        PGconn* db = api_connect();
        const char* args[] = {getenv("OWNER_TELEGRAM_ID"), getenv("TELEGRAM_BOT_ID"), api_demo() ? "true" : "false"};
        bool ok = db && api_exec(db,
                                 "INSERT INTO installation(owner_id,bot_id,demo) VALUES($1,$2,$3) ON CONFLICT DO NOTHING", 3, args);
        PQfinish(db);
        PGconn* checked = ok ? bound_connection() : NULL;
        ok = checked && preferences_init(checked);
        PQfinish(checked);
        return ok;
    }

    if (!strcmp(role, "api"))
    {
        return serve(signals);
    }

    bool executor = !strcmp(role, "trade-executor");
    if (executor ? !market_start() : (strcmp(role, "worker") && strcmp(role, "media") && strcmp(role, "scheduler")))
    {
        return false;
    }

    do
    {
        tick(role);
    } while (sigtimedwait(signals, NULL, &(struct timespec){.tv_sec = 2}) < 0 && (errno == EAGAIN || errno == EINTR));

    if (executor)
    {
        market_stop();
    }

    return true;
}

int main(int argc, char** argv)
{
    sigset_t signals;
    if (argc != 2 || !api_configure(strcmp(argv[1], "trade-executor") != 0) ||
        sigemptyset(&signals) || sigaddset(&signals, SIGINT) || sigaddset(&signals, SIGTERM) ||
        pthread_sigmask(SIG_BLOCK, &signals, NULL) || signal(SIGPIPE, SIG_IGN) == SIG_ERR ||
        curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK)
    {
        fputs("atlas: invalid configuration\n", stderr);
        return EXIT_FAILURE;
    }

    bool ok = run_role(argv[1], &signals);
    curl_global_cleanup();
    return ok ? EXIT_SUCCESS : EXIT_FAILURE;
}
