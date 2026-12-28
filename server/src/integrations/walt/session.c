#include "integrations/walt/session.h"
#include "storage/seal.h"

#include <openssl/crypto.h>
#include <openssl/rand.h>

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

// The volume is private to the executor. Never create a new key on read:
// a missing volume must not alter an existing grant.
static bool ensure_key(int directory)
{
    int file = openat(directory, "master", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (file < 0)
    {
        return errno == EEXIST;
    }

    unsigned char key[32];
    bool ok = RAND_bytes(key, sizeof(key)) == 1 && write(file, key, sizeof(key)) == (ssize_t)sizeof(key) &&
              !fsync(file) && !fsync(directory);
    OPENSSL_cleanse(key, sizeof(key));
    return !close(file) && ok;
}

static bool transform(struct walt_client* client, json_int_t space, json_int_t login,
                      bool encrypt, unsigned char* sealed, unsigned char* plain, size_t length)
{
    const char* path = getenv("ATLAS_WALT_VAULT");
    if (!client->interactive || !path || path[0] != '/' || space <= 0 || login <= 0 ||
        !length || length > SEAL_LIMIT)
    {
        return false;
    }

    int directory = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (directory < 0)
    {
        return false;
    }

    struct stat info;
    char destination[160];
    int n = snprintf(destination, sizeof(destination), "walt/oauth/%s/%lld/%lld/%s",
                     client->fixture ? "fixture" : "direct", (long long)space, (long long)login,
                     client->trading ? WALT_TRADE : WALT_READ);
    bool ok = n > 0 && (size_t)n < sizeof(destination) && !fstat(directory, &info) &&
              info.st_uid == geteuid() && !(info.st_mode & 0077) &&
              (!encrypt || ensure_key(directory)) &&
              seal_transform_at(directory, destination, encrypt, sealed, plain, (int)length, SEAL_LIMIT);
    close(directory);
    return ok;
}

json_t* walt_seal_grant(struct walt_client* client, json_int_t space, json_int_t login)
{
    json_t* data = json_pack("[O,O]", client->client_id, json_object_get(client->tokens, "refresh_token"));
    if (!data)
    {
        return NULL;
    }

    unsigned char plain[SEAL_LIMIT];
    unsigned char sealed[SEAL_CAPACITY];
    size_t length = json_dumpb(data, (char*)plain, sizeof(plain), JSON_COMPACT);
    json_decref(data);
    bool ok = transform(client, space, login, true, sealed, plain, length);
    OPENSSL_cleanse(plain, sizeof(plain));
    char hex[2 * SEAL_CAPACITY + 1];
    if (!ok || !OPENSSL_buf2hexstr_ex(hex, sizeof(hex), NULL, sealed, length + SEAL_HEADER, 0))
    {
        return NULL;
    }
    return json_string(hex);
}

bool walt_open_grant(struct walt_client* client, const json_t* record)
{
    json_int_t space = json_integer_value(json_object_get(record, "space"));
    json_int_t login = json_integer_value(json_object_get(record, "login"));
    const char* hex = json_string_value(json_object_get(record, "sealed"));
    bool trading = json_is_true(json_object_get(record, "trade"));
    unsigned char plain[SEAL_LIMIT + 16];
    unsigned char sealed[SEAL_CAPACITY];
    size_t size = 0;
    if (client->authorized || client->tokens || client->client_id || !hex ||
        (trading && !client->allow_trading) || !json_is_boolean(json_object_get(record, "trade")) ||
        !OPENSSL_hexstr2buf_ex(sealed, sizeof(sealed), &size, hex, 0) || size <= SEAL_HEADER)
    {
        return false;
    }

    client->trading = trading;
    size_t length = size - SEAL_HEADER;
    bool ok = transform(client, space, login, false, sealed, plain, length);
    json_t* data = ok ? json_loadb((char*)plain, length, JSON_REJECT_DUPLICATES, NULL) : NULL;
    OPENSSL_cleanse(plain, sizeof(plain));
    const char* id;
    const char* refresh;
    if (!json_unpack(data, "[s,s!]", &id, &refresh) && *id && *refresh)
    {
        client->client_id = json_incref(json_array_get(data, 0));
        client->tokens = json_pack("{s:O}", "refresh_token", json_array_get(data, 1));
    }
    json_decref(data);
    return client->tokens != NULL;
}
