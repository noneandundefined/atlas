#include "integrations/mcp_access.h"
#include "providers/local.h"
#include "providers/policy.h"
#include "storage/seal.h"

#include <openssl/crypto.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

bool mcp_address(const char* url)
{
    const char* transport = getenv("TELEGRAM_TRANSPORT");
    if (transport && !strcmp(transport, "direct"))
    {
        return provider_address(url);
    }

    // Offline tests and demos must never contact a public server.
    const char prefix[] = "http://emulator:8090/mcp";
    return transport && (!strcmp(transport, "local") || !strcmp(transport, "fixture")) && provider_base(url, true) &&
           !strncmp(url, prefix, sizeof(prefix) - 1) &&
           (!url[sizeof(prefix) - 1] || url[sizeof(prefix) - 1] == '/');
}

static bool bearer(const char* token, size_t length)
{
    return length && length <= SEAL_LIMIT &&
           strspn(token, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~+/=") == length;
}

static bool transform(const char* url, bool encrypt, unsigned char* sealed, unsigned char* plain, int length)
{
    char destination[256];
    int written = snprintf(destination, sizeof(destination), "mcp|%s", url);
    return written > 0 && (size_t)written < sizeof(destination) && mcp_address(url) &&
           seal_transform(destination, encrypt, sealed, plain, length, SEAL_LIMIT);
}

bool mcp_callback_enabled(void)
{
    const char* setting = getenv("ATLAS_MCP_CALLBACK");
    return setting && !strcmp(setting, "true");
}

bool mcp_capture_code(PGconn* db, const char* state, const char* code, const char* issuer)
{
    if (!db || !state || strlen(state) != 64 || !code || !*code || strlen(code) > 2048)
    {
        return false;
    }

    char scope[96];
    int n = snprintf(scope, sizeof(scope), "mcp-code|%s", state);
    int length = (int)strlen(code);
    unsigned char plain[2048];
    unsigned char sealed[SEAL_CAPACITY];
    memcpy(plain, code, (size_t)length);
    bool ok = n > 0 && (size_t)n < sizeof(scope) && seal_transform(scope, true, sealed, plain, length, 2048);
    OPENSSL_cleanse(plain, sizeof(plain));
    if (!ok)
    {
        return false;
    }

    const char* args[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID"), state, issuer, (const char*)sealed};
    int lengths[] = {0, 0, 0, 0, SEAL_HEADER + length};
    int formats[] = {0, 0, 0, 0, 1};
    const char* sql = "UPDATE mcp_logins l SET code=$5::bytea FROM topics t "
                      "WHERE l.bot_id=$1 AND l.owner_id=$2 AND l.state=$3 AND ($4::text IS NULL OR l.issuer=$4) "
                      "AND l.code IS NULL AND l.consumed_by IS NULL AND l.expires_at>clock_timestamp() "
                      "AND t.current_menu=l.menu AND (t.bot_id,t.owner_id,t.topic_id)=(l.bot_id,l.owner_id,l.topic_id) RETURNING 1";
    PGresult* result = PQexecParams(db, sql, 5, NULL, args, lengths, formats, 0);
    ok = result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1;
    PQclear(result);
    return ok;
}

bool mcp_stage_token(PGconn* db, const char* job_id, const char* url, const char* token)
{
    size_t length = strlen(token);
    if (!bearer(token, length))
    {
        return false;
    }

    unsigned char sealed[SEAL_CAPACITY];
    unsigned char plain[SEAL_LIMIT];
    memcpy(plain, token, length);
    bool ok = transform(url, true, sealed, plain, (int)length);
    OPENSSL_cleanse(plain, sizeof(plain));
    if (!ok)
    {
        return false;
    }

    const char* args[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID"), job_id, url, (const char*)sealed};
    int lengths[] = {0, 0, 0, 0, SEAL_HEADER + (int)length};
    int formats[] = {0, 0, 0, 0, 1};
    const char* sql = "UPDATE mcp_logins SET sealed=$5::bytea WHERE bot_id=$1 AND owner_id=$2 AND consumed_by=$3 "
                      "AND endpoint=$4 AND expires_at>clock_timestamp() AND sealed IS NULL RETURNING 1";
    PGresult* result = PQexecParams(db, sql, 5, NULL, args, lengths, formats, 0);
    ok = result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1;
    PQclear(result);
    return ok;
}

char* mcp_unseal(const char* url, unsigned char* sealed, int size)
{
    const char prefix[] = "Authorization: Bearer ";
    int length = size - SEAL_HEADER;
    char* header = calloc(1, sizeof(prefix) + SEAL_LIMIT + 16);
    if (!header)
    {
        return NULL;
    }

    char* secret = header + sizeof(prefix) - 1;
    if (!transform(url, false, sealed, (unsigned char*)secret, length) || !bearer(secret, (size_t)length))
    {
        OPENSSL_cleanse(header, sizeof(prefix) + SEAL_LIMIT + 16);
        free(header);
        return NULL;
    }
    memcpy(header, prefix, sizeof(prefix) - 1);
    return header;
}

bool mcp_receive_key(PGconn* db, const json_t* event, const json_t* context, const char* capacity)
{
    const char* url = json_text(context, "endpoint");
    const char* text = json_text(event, "text");
    const char* token = !strncmp(text, "Bearer ", 7) ? text + 7 : "";
    size_t length = strlen(token);
    unsigned char sealed[SEAL_CAPACITY];
    unsigned char plain[SEAL_LIMIT];
    bool valid = !strcmp(json_text(event, "kind"), "text") && bearer(token, length);
    if (valid)
    {
        memcpy(plain, token, length);
        valid = transform(url, true, sealed, plain, (int)length);
        OPENSSL_cleanse(plain, sizeof(plain));
    }

    const char* status = valid ? "pending" : "invalid";
    if (!strcmp(text, "/cancel"))
    {
        status = "cancelled";
    }

    json_t* receipt = json_pack("{s:O,s:O,s:O,s:O,s:s,s:s}", "update_id", json_object_get(event, "update_id"),
                                "topic_id", json_object_get(event, "topic_id"), "message_id", json_object_get(event, "message_id"),
                                "prompt_id", json_object_get(context, "id"), "kind", "text", "mcp_key", status);
    char* encoded = receipt ? json_dumps(receipt, JSON_COMPACT) : NULL;
    json_decref(receipt);
    if (!db || !encoded)
    {
        free(encoded);
        return false;
    }

    const char* args[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID"), encoded, capacity, url, (const char*)sealed};
    int lengths[] = {0, 0, 0, 0, 0, valid ? SEAL_HEADER + (int)length : 0};
    int formats[] = {0, 0, 0, 0, 0, 1};
    const char* sql = valid ? "SELECT accept_mcp_key($1,$2,$3,$4,$5,$6::bytea)" : "SELECT enqueue($1,$2,$3,$4)";
    PGresult* result = PQexecParams(db, sql, valid ? 6 : 4, NULL, args, lengths, formats, 0);
    bool ok = result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1;
    PQclear(result);
    free(encoded);
    return ok;
}
