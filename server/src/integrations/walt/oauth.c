#include "integrations/walt/client.h"

#include <curl/curl.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/rand.h>

#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define REAL_ORIGIN "https://wallettg.net"
#define REAL_PATH "/bot-relay/public-api"
#define DEMO_ORIGIN "http://emulator:8090/walt"
#define CALLBACK "http://127.0.0.1:8765/callback"

// The HTTP callback only copies a single code. All token exchange and
// discovery run in the executor loop, never on a request thread.
static pthread_mutex_t guard = PTHREAD_MUTEX_INITIALIZER;

static struct
{
    char state[65];
    char verifier[65];
    char code[2049];
    time_t deadline;
    bool denied;
} pending;

// A browser may follow the same redirect twice. Keep only a short-lived
// receipt, independent of the authorization code, verifier and tokens.
static struct
{
    char state[65];
    char ticket[65];
    char message[1024];
    time_t expires;
} receipt;

static bool encode(char out[65], const unsigned char* input, int size);

static const char* field(json_t* data, const char* key)
{
    const char* value = json_string_value(json_object_get(data, key));
    return value ? value : "";
}

static void private_response(chttpx_response_t* response)
{
    if (cHTTPX_HeaderAdd(response, "Cache-Control", "no-store") != cHTTPX_OK ||
        cHTTPX_HeaderAdd(response, "Referrer-Policy", "no-referrer") != cHTTPX_OK ||
        cHTTPX_HeaderAdd(response, "Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'") != cHTTPX_OK)
    {
        cHTTPX_ResponseCleanup(response);
        *response = cHTTPX_ResError(500, "Callback unavailable");
    }
}

static chttpx_response_t notice(int status, const char* message)
{
    return cHTTPX_ResBinary(status, "text/plain; charset=utf-8", (const unsigned char*)message, strlen(message));
}

void walt_login_finish(const char* message)
{
    if (!message || !*message || strlen(message) >= sizeof(receipt.message))
    {
        message = "Не удалось подтвердить вход. Проверь подключение в разделе «Интеграции» в Telegram.";
    }
    pthread_mutex_lock(&guard);
    memcpy(receipt.message, message, strlen(message) + 1);
    pthread_mutex_unlock(&guard);
}

static void login_result(chttpx_request_t* request, chttpx_response_t* response)
{
    const char* ticket = cHTTPX_Query(request, "ticket");
    pthread_mutex_lock(&guard);
    if (!ticket || !*ticket || receipt.expires <= time(NULL) || strcmp(receipt.ticket, ticket))
    {
        *response = notice(400, "Срок показа результата истёк. Проверь подключение в «Интеграциях» в Telegram.");
    }
    else if (receipt.message[0])
    {
        *response = notice(200, receipt.message);
    }
    else
    {
        *response = cHTTPX_ResHtml(200, "<!doctype html><html lang=\"ru\"><meta charset=\"utf-8\">"
                                        "<meta http-equiv=\"refresh\" content=\"2\"><title>Wallet MCP</title>"
                                        "<p>Ответ Wallet получен. Проверяю доступ… Страница обновится сама.</p></html>");
    }
    pthread_mutex_unlock(&guard);
    private_response(response);
}

static void callback(chttpx_request_t* request, chttpx_response_t* response)
{
    const char* state = cHTTPX_Query(request, "state");
    const char* code = cHTTPX_Query(request, "code");
    const char* issuer = cHTTPX_Query(request, "iss");
    const char* error = cHTTPX_Query(request, "error");

    bool valid = state && *state && (!issuer || !strcmp(issuer, REAL_ORIGIN REAL_PATH)) &&
                 (error ? *error && !code : code && *code && strlen(code) < sizeof(pending.code));
    char location[96] = "/wallet-result?ticket=";
    pthread_mutex_lock(&guard);
    time_t now = time(NULL);
    if (valid && pending.deadline > now && !pending.code[0] && !pending.denied && !strcmp(pending.state, state))
    {
        pending.denied = error != NULL;
        if (!error)
        {
            memcpy(pending.code, code, strlen(code) + 1);
        }
        memcpy(receipt.state, pending.state, sizeof(receipt.state));
        receipt.expires = now + 180;
    }
    bool received = valid && receipt.expires > now && !strcmp(state, receipt.state);
    if (received)
    {
        memcpy(location + strlen(location), receipt.ticket, sizeof(receipt.ticket));
    }
    pthread_mutex_unlock(&guard);

    if (received)
    {
        *response = cHTTPX_ResMessage(303, "Wallet MCP");
        if (cHTTPX_HeaderAdd(response, "Location", location) != cHTTPX_OK)
        {
            cHTTPX_ResponseCleanup(response);
            *response = notice(500, "Проверь результат подключения в Telegram.");
        }
    }
    else
    {
        *response = notice(400, "Ссылка устарела или не подходит для этого входа. Открой последнюю ссылку из бота. "
                                "Если прошло больше трёх минут, напиши «Подключи Wallet».");
    }
    private_response(response);
}

bool walt_listen(chttpx_app_t* app)
{
    chttpx_config_t http = cHTTPX_DefaultConfig();
    http.port = 8765;
    http.network_mode = cHTTPX_NETWORK_IPV4;
    http.log_level = cHTTPX_LOG_OFF;
    http.max_body_size = 4096;
    http.max_upload_size = http.max_body_size;
    chttpx_serv_t* server = cHTTPX_AppServerBind(app, "oauth", &http, "0.0.0.0");
    if (!server)
    {
        return false;
    }

    chttpx_router_t router = cHTTPX_RoutePathPrefix(server, "");
    return cHTTPX_Get(&router, "/callback", callback) &&
           cHTTPX_Get(&router, "/wallet-result", login_result) && cHTTPX_AppStart(app) == cHTTPX_OK;
}

bool walt_login_ready(void)
{
    pthread_mutex_lock(&guard);
    bool ready = pending.code[0] || pending.denied || pending.deadline <= time(NULL);
    pthread_mutex_unlock(&guard);
    return ready;
}

json_t* walt_request(struct walt_client* c, struct http_request* request)
{
    if (!c->alive(c->context))
    {
        return NULL;
    }

    request->public_https = !c->fixture;
    request->progress = c->alive;
    request->context = c->context;
    struct http_response r = http_post(request);
    // A refresh may consume a single-use token even if the response is lost.
    // Only discovery GETs during initial recovery are safe to replay.
    if (request->get && c->monitor_only && c->tokens && !c->authorized &&
        !r.cancelled && !r.invalid && r.retry_after <= WALT_DISCOVERY_RETRY_SECONDS)
    {
        c->retry_discovery = r.transport_error == CURLE_COULDNT_RESOLVE_HOST ||
                             r.transport_error == CURLE_COULDNT_CONNECT ||
                             r.transport_error == CURLE_OPERATION_TIMEDOUT ||
                             (!r.transport_error && (r.status == 429 || r.status == 500 || r.status == 502 ||
                                                     r.status == 503 || r.status == 504));
    }

    if (r.transport_error || r.cancelled || r.status == 429 || r.status >= 500)
    {
        c->login_stage = "unavailable";
    }
    if (r.status == 404 && request->mcp && c->session[0])
    {
        c->lost_session = true;
    }
    if (r.status == 451 || r.status == 403)
    {
        c->restricted = true;
    }
    if (r.status == 401 || !strcmp(field(r.body, "error"), "invalid_grant"))
    {
        c->revoked = true;
    }
    if (r.status == 202 && !r.body && request->mcp)
    {
        return json_true();
    }
    if (r.transport_error || r.invalid || r.cancelled || (r.status != 200 && r.status != 201))
    {
        json_decref(r.body);
        return NULL;
    }
    return r.body;
}

static json_t* get(struct walt_client* c, const char* address)
{
    struct http_request r = {.get = true, .url = address};
    return walt_request(c, &r);
}

static bool contains(json_t* list, const char* expected)
{
    size_t i;
    json_t* item;
    json_array_foreach(list, i, item)
    {
        if (json_is_string(item) && !strcmp(json_string_value(item), expected))
        {
            return true;
        }
    }

    return false;
}

static bool endpoint(struct walt_client* c, const char* name)
{
    const char* url = field(c->discovery, name);
    const char* origin = c->fixture ? DEMO_ORIGIN : REAL_ORIGIN;
    size_t n = strlen(origin);
    return !strncmp(url, origin, n) && url[n] == '/' && strlen(url) < 512 && !strstr(url, "..") &&
           strspn(url + n, "/ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.") == strlen(url + n);
}

static bool discover(struct walt_client* c)
{
    c->endpoint = c->fixture ? DEMO_ORIGIN "/mcp" : REAL_ORIGIN REAL_PATH "/mcp";
    c->issuer = c->fixture ? DEMO_ORIGIN : REAL_ORIGIN REAL_PATH;
    json_t* resource = get(c, c->fixture ? DEMO_ORIGIN "/.well-known/oauth-protected-resource/mcp"
                                         : REAL_ORIGIN "/.well-known/oauth-protected-resource" REAL_PATH "/mcp");
    bool valid = !strcmp(field(resource, "resource"), c->endpoint) &&
                 contains(json_object_get(resource, "authorization_servers"), c->issuer);
    json_decref(resource);
    if (!valid)
    {
        return false;
    }

    c->discovery = get(c, c->fixture ? DEMO_ORIGIN "/.well-known/oauth-authorization-server"
                                     : REAL_ORIGIN "/.well-known/oauth-authorization-server" REAL_PATH);
    json_t* scopes = json_object_get(c->discovery, "scopes_supported");
    if (strcmp(field(c->discovery, "issuer"), c->issuer) ||
        !contains(json_object_get(c->discovery, "code_challenge_methods_supported"), "S256") ||
        (scopes && !contains(scopes, c->trading ? WALT_TRADE : WALT_READ)) ||
        !endpoint(c, "registration_endpoint") || !endpoint(c, "authorization_endpoint") ||
        !endpoint(c, "token_endpoint"))
    {
        return false;
    }

    // A resumed grant belongs to the original public client. Revalidate
    // metadata but never register another client for a refresh.
    if (c->client_id)
    {
        return true;
    }

    json_t* body = json_pack("{s:[s],s:s,s:s,s:[s,s],s:[s]}", "redirect_uris", CALLBACK,
                             "client_name", "Atlas", "token_endpoint_auth_method", "none",
                             "grant_types", "authorization_code", "refresh_token", "response_types", "code");
    struct http_request r = {.url = field(c->discovery, "registration_endpoint"), .body = body};
    json_t* response = body ? walt_request(c, &r) : NULL;
    json_decref(body);
    if (*field(response, "client_id") && !json_object_get(response, "client_secret") &&
        (!json_object_get(response, "token_endpoint_auth_method") ||
         !strcmp(field(response, "token_endpoint_auth_method"), "none")))
    {
        c->client_id = json_incref(json_object_get(response, "client_id"));
    }
    json_decref(response);
    return c->client_id != NULL;
}

bool walt_resume_access(struct walt_client* c)
{
    return c->client_id && c->tokens && discover(c) && walt_verify_access(c);
}

static json_t* form(json_t* fields)
{
    json_t* output = json_string("");
    const char* key;
    json_t* value;
    json_object_foreach(fields, key, value)
    {
        const char* s = json_string_value(value);
        char* escaped = s && *s && strlen(s) <= 8192 ? curl_easy_escape(NULL, s, 0) : NULL;
        json_t* next = escaped && output ? json_sprintf("%s%s%s=%s", json_string_value(output),
                                                        json_string_length(output) ? "&" : "", key, escaped)
                                         : NULL;
        curl_free(escaped);
        json_decref(output);
        output = next;
    }
    return output;
}

// Takes ownership of fields. Client authentication is 'none'. In particular,
// refresh uses exactly the three fields required by Walt.
static json_t* submit(struct walt_client* c, const char* name, json_t* fields)
{
    json_t* encoded = fields ? form(fields) : NULL;
    json_decref(fields);
    struct http_request r = {.url = field(c->discovery, name), .form = json_string_value(encoded)};
    json_t* response = encoded ? walt_request(c, &r) : NULL;
    json_decref(encoded);
    return response;
}

static bool matching_scope(const struct walt_client* c, const char* scope)
{
    if (!c->trading)
    {
        return !strcmp(scope, WALT_READ);
    }

    // Walt's trading grant already includes read access. Accept its explicit
    // spelling too, without accepting a missing, partial or unrelated grant.
    return !strcmp(scope, WALT_TRADE) || !strcmp(scope, WALT_READ " " WALT_TRADE) ||
           !strcmp(scope, WALT_TRADE " " WALT_READ);
}

static bool exchange(struct walt_client* c, json_t* fields)
{
    c->login_stage = "token";
    json_t* tokens = submit(c, "token_endpoint", fields);
    json_int_t ttl = json_integer_value(json_object_get(tokens, "expires_in"));
    const char* token = field(tokens, "access_token");
    if (tokens && c->tokens && !json_object_get(tokens, "refresh_token"))
    {
        if (json_object_set(tokens, "refresh_token", json_object_get(c->tokens, "refresh_token")))
        {
            json_decref(tokens);
            return false;
        }
    }

    if (tokens && !matching_scope(c, field(tokens, "scope")))
    {
        c->login_stage = "scope";
        c->revoked = true;
        json_decref(tokens);
        return false;
    }

    if (json_object_get(tokens, "error") || strcasecmp(field(tokens, "token_type"), "Bearer") ||
        !*token || strlen(token) > 8192 || !*field(tokens, "refresh_token") ||
        strspn(token, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~+/=") != strlen(token) ||
        ttl < 1 || ttl > 86400)
    {
        c->revoked = c->revoked || tokens != NULL;
        json_decref(tokens);
        return false;
    }

    json_decref(c->tokens);
    c->tokens = tokens;
    c->expiry = time(NULL) + ttl;
    c->authorized = true;
    return true;
}

bool walt_authorize(struct walt_client* c)
{
    if (c->authorized && c->expiry > time(NULL) + 10)
    {
        return true;
    }
    if (c->tokens)
    {
        bool ok = exchange(c, json_pack("{s:s,s:O,s:s}", "grant_type", "refresh_token", "client_id", c->client_id,
                                        "refresh_token", field(c->tokens, "refresh_token")));
        return ok && (!c->grant_changed || c->grant_changed(c->context, false));
    }

    pthread_mutex_lock(&guard);
    json_t* fields = NULL;
    if (pending.code[0] && pending.deadline > time(NULL) && !pending.denied)
    {
        fields = json_pack("{s:s,s:O,s:s,s:s,s:s,s:s}", "grant_type", "authorization_code",
                           "client_id", c->client_id, "redirect_uri", CALLBACK, "resource", c->endpoint,
                           "code", pending.code, "code_verifier", pending.verifier);
    }
    if (pending.denied || pending.deadline <= time(NULL))
    {
        c->login_stage = pending.denied ? "denied" : "expired";
        c->revoked = true;
    }
    if (fields || c->revoked)
    {
        OPENSSL_cleanse(&pending, sizeof(pending));
    }
    pthread_mutex_unlock(&guard);
    return fields && exchange(c, fields);
}

static bool encode(char out[65], const unsigned char* input, int size)
{
    int n = EVP_EncodeBlock((unsigned char*)out, input, size);
    if (n <= 0 || n > 64)
    {
        return false;
    }

    for (int i = 0; i < n; i++)
    {
        if (out[i] == '=')
        {
            out[i] = 0;
            break;
        }
        if (out[i] == '+')
        {
            out[i] = '-';
        }
        if (out[i] == '/')
        {
            out[i] = '_';
        }
    }
    return true;
}

static json_t* challenge(struct walt_client* c)
{
    unsigned char bytes[128];
    unsigned char hash[32];
    unsigned int length = 0;
    char check[65];
    OPENSSL_cleanse(&receipt, sizeof(receipt));
    if (RAND_bytes(bytes, sizeof(bytes)) != 1 || !encode(pending.verifier, bytes, 48) ||
        !encode(receipt.ticket, bytes + 96, 32) ||
        !encode(pending.state, bytes + 48, 48) ||
        EVP_Digest(pending.verifier, 64, hash, &length, EVP_sha256(), NULL) != 1 ||
        length != sizeof(hash) || !encode(check, hash, 32))
    {
        OPENSSL_cleanse(bytes, sizeof(bytes));
        return NULL;
    }

    OPENSSL_cleanse(bytes, sizeof(bytes));
    pending.deadline = time(NULL) + 180;
    return json_pack("{s:s,s:O,s:s,s:s,s:s,s:s,s:s,s:s}", "response_type", "code", "client_id", c->client_id,
                     "resource", c->endpoint, "redirect_uri", CALLBACK, "scope", c->trading ? WALT_TRADE : WALT_READ,
                     "state", pending.state, "code_challenge_method", "S256", "code_challenge", check);
}

json_t* walt_connect(struct walt_client* c, bool trading)
{
    c->trading = trading;
    if ((trading && !c->allow_trading) || !discover(c))
    {
        return json_pack("{s:s}", "error", "discovery");
    }

    pthread_mutex_lock(&guard);
    json_t* params = challenge(c);
    pthread_mutex_unlock(&guard);
    if (!params)
    {
        return json_pack("{s:s}", "error", "pkce");
    }

    if (!c->fixture || c->interactive)
    {
        json_t* query = form(params);
        json_decref(params);
        json_t* link = query ? json_sprintf("%s?%s", field(c->discovery, "authorization_endpoint"),
                                            json_string_value(query))
                             : NULL;
        json_decref(query);
        return json_pack("{s:o,s:b}", "link", link, "trade", trading);
    }

    // Only the isolated emulator can substitute an OAuth consent screen.
    struct http_request r = {.url = field(c->discovery, "authorization_endpoint"), .body = params};
    json_t* reply = walt_request(c, &r);
    json_decref(params);
    const char* code = field(reply, "code");
    pthread_mutex_lock(&guard);
    if (!strcmp(pending.state, field(reply, "state")) && *code && strlen(code) < sizeof(pending.code))
    {
        memcpy(pending.code, code, strlen(code) + 1);
    }
    pthread_mutex_unlock(&guard);
    json_decref(reply);
    return walt_authorize(c) ? NULL : json_pack("{s:s}", "error", "grant");
}

void walt_clear(struct walt_client* c, bool revoke)
{
    if ((revoke || c->revoked || c->restricted) && c->grant_changed)
    {
        c->grant_changed(c->context, true);
    }
    if (revoke && c->tokens && endpoint(c, "revocation_endpoint"))
    {
        const char* types[] = {"refresh_token", "access_token"};
        for (size_t i = 0; i < 2; i++)
        {
            json_decref(submit(c, "revocation_endpoint",
                               json_pack("{s:O,s:s,s:s}", "client_id", c->client_id, "token_type_hint",
                                         types[i], "token", field(c->tokens, types[i]))));
        }
    }

    pthread_mutex_lock(&guard);
    OPENSSL_cleanse(&pending, sizeof(pending));
    // A disconnected account must not leave a successful receipt visible.
    // Preserve a failed attempt long enough to show why the login failed.
    if (revoke || (c->authorized && !c->login_job))
    {
        OPENSSL_cleanse(&receipt, sizeof(receipt));
    }
    pthread_mutex_unlock(&guard);
    json_decref(c->tokens);
    json_decref(c->discovery);
    json_decref(c->client_id);
    json_decref(c->prepared);
    json_decref(c->catalog);
    *c = (struct walt_client){
        .fixture = c->fixture,
        .interactive = c->interactive,
        .allow_trading = c->allow_trading,
        .allow_auto = c->allow_auto,
        .alive = c->alive,
        .signal_stage = c->signal_stage,
        .grant_changed = c->grant_changed,
        .context = c->context,
    };
}
