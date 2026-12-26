#include "integrations/mcp_oauth.h"
#include "integrations/mcp_access.h"
#include "providers/local.h"
#include "storage/seal.h"

#include <curl/curl.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define REDIRECT_URI "http://127.0.0.1:8766/callback"

static json_t* request(const struct mcp_login* login, const char* url, json_t* body, const char* form)
{
    if (!login->alive(login->context))
    {
        return NULL;
    }

    struct http_request http = {
        .url = url,
        .public_https = !strncmp(login->url, "https://", 8),
        .get = !body && !form,
        .body = body,
        .form = form,
        .progress = login->alive,
        .context = login->context,
    };
    struct http_response response = http_post(&http);
    if (response.status != 200 && response.status != 201)
    {
        json_decref(response.body);
        return NULL;
    }
    return response.body;
}

// Only the issuer may supply its authorization, registration and token URLs.
// Do not forward client credentials or codes to another origin.
static size_t origin(const char* url)
{
    const char* host = strstr(url, "://");
    const char* path = host ? strchr(host + 3, '/') : NULL;
    return path ? (size_t)(path - url) : strlen(url);
}

static bool same_origin(const char* issuer, const char* url)
{
    size_t length = origin(issuer);
    return length == origin(url) && !strncmp(issuer, url, length) &&
           (!strncmp(issuer, "https://", 8) ? provider_address(url) : mcp_address(url));
}

static json_t* metadata(const struct mcp_login* login, const char* base, const char* document)
{
    size_t n = origin(base);
    const char* path = base + n;
    json_t* result = NULL;
    for (int i = 0; i < 2; i++)
    {
        json_t* url = json_sprintf("%.*s/.well-known/%s%s", (int)n, base, document, i ? "" : path);
        if (!url)
        {
            break;
        }
        result = request(login, json_string_value(url), NULL, NULL);
        json_decref(url);
        if (result || !*path)
        {
            break;
        }
    }
    return result;
}

static bool contains(json_t* array, const char* expected)
{
    size_t i;
    json_t* item;
    json_array_foreach(array, i, item)
    {
        if (json_is_string(item) && !strcmp(json_string_value(item), expected))
        {
            return true;
        }
    }
    return false;
}

static json_t* discover(const struct mcp_login* login)
{
    json_t* resource = metadata(login, login->url, "oauth-protected-resource");
    const char* issuer = json_string_value(json_array_get(json_object_get(resource, "authorization_servers"), 0));
    bool ok = !strcmp(json_text(resource, "resource"), login->url) && issuer && mcp_address(issuer);
    json_t* server = ok ? metadata(login, issuer, "oauth-authorization-server") : NULL;
    ok = server && !strcmp(json_text(server, "issuer"), issuer) &&
         contains(json_object_get(server, "code_challenge_methods_supported"), "S256") &&
         same_origin(issuer, json_text(server, "authorization_endpoint")) &&
         same_origin(issuer, json_text(server, "registration_endpoint")) &&
         same_origin(issuer, json_text(server, "token_endpoint"));
    json_decref(resource);
    if (!ok)
    {
        json_decref(server);
        return NULL;
    }
    return server;
}

static bool nonce(char value[65])
{
    unsigned char bytes[32];
    if (RAND_bytes(bytes, sizeof(bytes)) != 1)
    {
        return false;
    }

    const char* alphabet = "0123456789abcdef";
    for (size_t i = 0; i < sizeof(bytes); i++)
    {
        value[2 * i] = alphabet[bytes[i] >> 4];
        value[2 * i + 1] = alphabet[bytes[i] & 15];
    }
    value[64] = 0;
    OPENSSL_cleanse(bytes, sizeof(bytes));
    return true;
}

static bool pkce(const char* state, unsigned char* sealed, char challenge[45])
{
    char verifier[65];
    unsigned char digest[32];
    unsigned int length = 0;
    char scope[96];
    int n = snprintf(scope, sizeof(scope), "mcp-pkce|%s", state);
    bool ok = n > 0 && (size_t)n < sizeof(scope) && nonce(verifier) &&
              seal_transform(scope, true, sealed, (unsigned char*)verifier, 64, 64) &&
              EVP_Digest(verifier, 64, digest, &length, EVP_sha256(), NULL) == 1 && length == sizeof(digest) &&
              EVP_EncodeBlock((unsigned char*)challenge, digest, 32) == 44;
    OPENSSL_cleanse(verifier, sizeof(verifier));
    if (!ok)
    {
        return false;
    }

    challenge[43] = 0;
    for (size_t i = 0; i < 43; i++)
    {
        if (challenge[i] == '+')
        {
            challenge[i] = '-';
        }
        else if (challenge[i] == '/')
        {
            challenge[i] = '_';
        }
    }
    return true;
}

static bool save_login(const struct mcp_login* login, json_t* server, const char* client,
                       const char* state, unsigned char* sealed)
{
    const char* args[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID"), login->job, login->url,
                          json_text(server, "issuer"), json_text(server, "token_endpoint"), client, state, (const char*)sealed};
    int lengths[] = {0, 0, 0, 0, 0, 0, 0, 0, SEAL_HEADER + 64};
    int formats[] = {0, 0, 0, 0, 0, 0, 0, 0, 1};
    const char* sql = "INSERT INTO mcp_logins(menu,bot_id,owner_id,topic_id,endpoint,issuer,token_url,client_id,state,verifier) "
                      "SELECT j.id,j.bot_id,u.owner_id,u.topic_id,$4,$5,$6,$7,$8,$9::bytea FROM jobs j JOIN updates u USING(bot_id,update_id) "
                      "JOIN topics t USING(bot_id,owner_id,topic_id) JOIN buttons b ON b.job_id=t.current_menu AND b.reserved_by=j.id "
                      "WHERE j.bot_id=$1 AND u.owner_id=$2 AND j.id=$3 AND j.state='running' AND j.lease_until>now() "
                      "AND b.action='mcp_oauth' AND b.selection->>'url'=$4 AND b.expires_at>now() "
                      "ON CONFLICT(bot_id,owner_id,topic_id) DO UPDATE SET menu=$3,endpoint=$4,issuer=$5,token_url=$6,"
                      "client_id=$7,state=$8,verifier=$9,code=NULL,sealed=NULL,consumed_by=NULL,expires_at=excluded.expires_at RETURNING 1";
    PGresult* result = PQexecParams(login->db, sql, 9, NULL, args, lengths, formats, 0);
    bool ok = result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1;
    PQclear(result);
    return ok;
}

json_t* mcp_login_start(const struct mcp_login* login)
{
    json_t* server = discover(login);
    if (!server || !login->alive(login->context))
    {
        json_decref(server);
        return NULL;
    }

    json_t* body = json_pack("{s:[s],s:s,s:s,s:[s],s:[s]}", "redirect_uris", REDIRECT_URI,
                             "client_name", "Atlas", "token_endpoint_auth_method", "none",
                             "grant_types", "authorization_code", "response_types", "code");
    json_t* client = body ? request(login, json_text(server, "registration_endpoint"), body, NULL) : NULL;
    json_decref(body);
    const char* id = json_text(client, "client_id");
    const char* method = json_text(client, "token_endpoint_auth_method");
    char state[65];
    char challenge[45];
    unsigned char sealed[SEAL_HEADER + 64 + 16];
    json_t* link = NULL;
    if (*id && strlen(id) <= 512 && !json_object_get(client, "client_secret") && (!*method || !strcmp(method, "none")) &&
        nonce(state) && pkce(state, sealed, challenge) && save_login(login, server, id, state, sealed))
    {
        char* escaped = curl_easy_escape(NULL, id, 0);
        char* resource = curl_easy_escape(NULL, login->url, 0);
        char* redirect = curl_easy_escape(NULL, REDIRECT_URI, 0);
        if (escaped && resource && redirect)
        {
            link = json_sprintf("%s?response_type=code&client_id=%s&resource=%s&redirect_uri=%s"
                                "&state=%s&code_challenge_method=S256&code_challenge=%s",
                                json_text(server, "authorization_endpoint"), escaped, resource, redirect, state, challenge);
        }
        curl_free(escaped);
        curl_free(resource);
        curl_free(redirect);
    }

    json_decref(client);
    json_decref(server);
    return link;
}

static bool redeem(const struct mcp_login* login, PGresult* row)
{
    const char* state = PQgetvalue(row, 0, 0);
    const char* issuer = PQgetvalue(row, 0, 1);
    const char* url = PQgetvalue(row, 0, 2);
    char verifier[81] = {0};
    char code[2065] = {0};
    char scope[96];
    int n = snprintf(scope, sizeof(scope), "mcp-pkce|%s", state);
    bool ok = n > 0 && (size_t)n < sizeof(scope) && same_origin(issuer, url) && PQgetlength(row, 0, 4) == SEAL_HEADER + 64 &&
              seal_transform(scope, false, (unsigned char*)PQgetvalue(row, 0, 4), (unsigned char*)verifier, 64, 64);
    n = snprintf(scope, sizeof(scope), "mcp-code|%s", state);
    ok = ok && n > 0 && (size_t)n < sizeof(scope) &&
         seal_transform(scope, false, (unsigned char*)PQgetvalue(row, 0, 5), (unsigned char*)code,
                        PQgetlength(row, 0, 5) - SEAL_HEADER, 2048);
    char* escaped = ok ? curl_easy_escape(NULL, code, 0) : NULL;
    char* client = curl_easy_escape(NULL, PQgetvalue(row, 0, 3), 0);
    char* resource = curl_easy_escape(NULL, login->url, 0);
    char* redirect = curl_easy_escape(NULL, REDIRECT_URI, 0);
    json_t* fields = NULL;
    if (escaped && client && resource && redirect)
    {
        fields = json_sprintf("grant_type=authorization_code&code=%s&client_id=%s&resource=%s&redirect_uri=%s&code_verifier=%s",
                              escaped, client, resource, redirect, verifier);
    }
    OPENSSL_cleanse(verifier, sizeof(verifier));
    OPENSSL_cleanse(code, sizeof(code));
    curl_free(escaped);
    curl_free(client);
    curl_free(resource);
    curl_free(redirect);

    json_t* tokens = fields ? request(login, url, NULL, json_string_value(fields)) : NULL;
    json_decref(fields);
    ok = !json_object_get(tokens, "error") && !strcasecmp(json_text(tokens, "token_type"), "Bearer") &&
         mcp_stage_token(login->db, login->job, login->url, json_text(tokens, "access_token"));
    json_decref(tokens);
    return ok;
}

enum mcp_login_result mcp_login_finish(const struct mcp_login* login)
{
    // Consume a code before networking. An interrupted token exchange requires
    // fresh consent. A premature click moves the pending login to the new menu.
    const char* args[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID"), login->job, login->url};
    const char* sql = "UPDATE mcp_logins l SET menu=CASE WHEN code IS NULL THEN $3 ELSE l.menu END,"
                      "consumed_by=CASE WHEN code IS NOT NULL THEN $3::bigint END "
                      "FROM topics t JOIN buttons b ON b.job_id=t.current_menu "
                      "WHERE l.menu=t.current_menu AND b.reserved_by=$3 AND b.action='mcp_complete' AND b.expires_at>now() "
                      "AND l.bot_id=$1 AND l.owner_id=$2 AND l.endpoint=$4 AND l.consumed_by IS NULL AND l.expires_at>now() "
                      "RETURNING l.state,l.issuer,l.token_url,l.client_id,l.verifier,l.code";
    PGresult* result = PQexecParams(login->db, sql, 4, NULL, args, NULL, NULL, 1);
    enum mcp_login_result status = MCP_LOGIN_FAILED;
    if (result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1)
    {
        if (PQgetisnull(result, 0, 5))
        {
            status = MCP_LOGIN_WAITING;
        }
        else if (redeem(login, result))
        {
            status = MCP_LOGIN_READY;
        }
    }

    PQclear(result);
    return status;
}
