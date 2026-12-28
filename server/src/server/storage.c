#include "server/api.h"
#include "storage/seal.h"

#include <hiredis/hiredis.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/rand.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void discard_notice(void* context, const char* message)
{
    (void)context;
    (void)message;
}

PGconn* api_connect(void)
{
    PGconn* db = PQconnectdb("dbname=atlas_server connect_timeout=3 options='-c timezone=UTC -c statement_timeout=8000 -c lock_timeout=3000 -c idle_in_transaction_session_timeout=10000'");
    if (!db || PQstatus(db) != CONNECTION_OK)
    {
        PQfinish(db);
        return NULL;
    }

    PQsetNoticeProcessor(db, discard_notice, NULL);
    return db;
}

static PGresult* run(PGconn* db, const char* sql, int n, const char* const* args)
{
    PGresult* rows = PQexecParams(db, sql, n, NULL, args, NULL, NULL, 0);
    if (!rows || (PQresultStatus(rows) != PGRES_TUPLES_OK && PQresultStatus(rows) != PGRES_COMMAND_OK))
    {
        const char* state = rows ? PQresultErrorField(rows, PG_DIAG_SQLSTATE) : NULL;
        fprintf(stderr, "atlas: database error %.5s\n", state ? state : "08000");
        PQclear(rows);
        return NULL;
    }

    return rows;
}

bool api_exec(PGconn* db, const char* sql, int n, const char* const* args)
{
    PGresult* rows = run(db, sql, n, args);
    bool ok = rows != NULL;
    PQclear(rows);
    return ok;
}

json_t* api_query(PGconn* db, const char* sql, int n, const char* const* args)
{
    PGresult* rows = run(db, sql, n, args);
    if (!rows)
    {
        return NULL;
    }

    json_t* value = json_null();
    if (PQntuples(rows) && PQnfields(rows) && !PQgetisnull(rows, 0, 0))
    {
        value = json_loadb(PQgetvalue(rows, 0, 0), (size_t)PQgetlength(rows, 0, 0), JSON_DECODE_ANY, NULL);
    }

    PQclear(rows);
    return value;
}

const char* api_string(json_t* object, const char* key)
{
    return json_string_value(json_object_get(object, key));
}

void api_hex32(const unsigned char bytes[32], char hex[65])
{
    static const char digits[] = "0123456789abcdef";
    for (size_t i = 0; i < 32; i++)
    {
        hex[2 * i] = digits[bytes[i] >> 4];
        hex[2 * i + 1] = digits[bytes[i] & 15];
    }

    hex[64] = '\0';
}

bool api_random(char hex[65])
{
    unsigned char bytes[32];
    if (RAND_bytes(bytes, sizeof(bytes)) != 1)
    {
        return false;
    }

    api_hex32(bytes, hex);
    OPENSSL_cleanse(bytes, sizeof(bytes));
    return true;
}

bool api_digest(const char* value, char hex[65])
{
    unsigned char digest[32];
    if (!EVP_Digest(value, strlen(value), digest, NULL, EVP_sha256(), NULL))
    {
        return false;
    }

    api_hex32(digest, hex);
    return true;
}

bool api_valid_token(const char* secret)
{
    if (!secret || !*secret || strlen(secret) > SEAL_LIMIT)
    {
        return false;
    }

    for (const unsigned char* p = (const unsigned char*)secret; *p; p++)
    {
        if (*p < 33 || *p > 126 || *p == '"' || *p == '\\')
        {
            return false;
        }
    }

    return true;
}

bool api_store_secret(PGconn* db, const char* name, const char* value)
{
    if (!value)
    {
        return api_exec(db, "DELETE FROM credentials WHERE name=$1", 1, &name);
    }

    unsigned char sealed[SEAL_CAPACITY];
    if (!api_valid_token(value) ||
        !seal_transform(name, true, sealed, (unsigned char*)value, (int)strlen(value), SEAL_LIMIT))
    {
        return false;
    }

    const char* args[] = {name, (const char*)sealed};
    int formats[] = {0, 1};
    int lengths[] = {0, SEAL_HEADER + (int)strlen(value)};
    PGresult* result = PQexecParams(db,
                                    "INSERT INTO credentials(name,sealed) VALUES ($1,$2::bytea) "
                                    "ON CONFLICT(name) DO UPDATE SET sealed=excluded.sealed,checked_at=now(),available=true",
                                    2, NULL, args, lengths, formats, 0);
    bool ok = result && PQresultStatus(result) == PGRES_COMMAND_OK;
    PQclear(result);
    return ok;
}

static char* read_secret(PGconn* db, const char* name, bool checking)
{
    const char* args[] = {name, checking ? "true" : "false"};
    PGresult* result = PQexecParams(db, "SELECT sealed FROM credentials WHERE name=$1 AND (available OR $2::bool)",
                                    2, NULL, args, NULL, NULL, 1);
    char* value = NULL;
    if (result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result))
    {
        int length = PQgetlength(result, 0, 0) - SEAL_HEADER;
        if (length > 0 && length <= SEAL_LIMIT)
        {
            value = calloc((size_t)length + 16, 1);
            if (!seal_transform(name, false, (unsigned char*)PQgetvalue(result, 0, 0),
                                (unsigned char*)value, length, SEAL_LIMIT))
            {
                free(value);
                value = NULL;
            }
        }
    }

    PQclear(result);
    return value;
}

char* api_secret(PGconn* db, const char* name)
{
    return read_secret(db, name, false);
}

char* api_probe_secret(PGconn* db, const char* name)
{
    return read_secret(db, name, true);
}

// A Redis connection never crosses threads. A cache outage cannot invalidate SQL data.
static redisContext* cache_open(void)
{
    const struct timeval timeout = {.tv_usec = 300000};
    redisContext* connection = redisConnectWithTimeout("cache", 6379, timeout);
    if (!connection || connection->err || redisSetTimeout(connection, timeout) != REDIS_OK)
    {
        redisFree(connection);
        return NULL;
    }

    return connection;
}

json_t* api_cache_get(const char* key)
{
    redisContext* connection = cache_open();
    if (!connection)
    {
        return NULL;
    }

    redisReply* reply = redisCommand(connection, "GET atlas:data:%s", key);
    json_t* result = NULL;
    if (reply && reply->type == REDIS_REPLY_STRING && reply->len <= 4194304)
    {
        result = json_loadb(reply->str, reply->len, JSON_DECODE_ANY, NULL);
    }

    freeReplyObject(reply);
    redisFree(connection);
    return result;
}

static bool cache_write(const char* key, const char* encoded, int ttl)
{
    redisContext* connection = cache_open();
    if (!connection)
    {
        return false;
    }

    redisReply* reply = encoded ? redisCommand(connection, "SET atlas:data:%s %s EX %d", key, encoded, ttl)
                                : redisCommand(connection, "SET atlas:lock:%s 1 NX EX %d", key, ttl);
    bool ok = reply && reply->type == REDIS_REPLY_STATUS && !strcmp(reply->str, "OK");
    freeReplyObject(reply);
    redisFree(connection);
    return ok;
}

bool api_cache_set(const char* key, json_t* value, int ttl)
{
    char* encoded = json_dumps(value, JSON_COMPACT | JSON_ENCODE_ANY);
    bool ok = encoded && strlen(encoded) <= 4194304 && cache_write(key, encoded, ttl);
    free(encoded);
    return ok;
}

bool api_cache_lock(const char* key, int ttl)
{
    return cache_write(key, NULL, ttl);
}
