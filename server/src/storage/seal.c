#include "storage/seal.h"

#include <openssl/evp.h>
#include <openssl/rand.h>

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

enum
{
    NONCE = 12,
    TAG = 16,
    HEADER = NONCE + TAG
};

_Static_assert((int)HEADER == (int)SEAL_HEADER, "sealed payload header size");

static bool load_master(int directory, const char* name, unsigned char key[32])
{
    int fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0)
    {
        return false;
    }

    struct stat info;
    bool ok = !fstat(fd, &info) && S_ISREG(info.st_mode) && info.st_uid == geteuid() &&
              !(info.st_mode & 0077) && info.st_size == 32 && read(fd, key, 32) == 32;
    close(fd);
    return ok;
}

// Layout v1: random nonce, authentication tag, ciphertext. Bind each value
// to this installation and the one destination allowed to receive it.
bool seal_transform_at(int directory, const char* destination, bool encrypt, unsigned char* sealed,
                       unsigned char* plain, int length, int limit)
{
    const char* bot = getenv("TELEGRAM_BOT_ID");
    const char* owner = getenv("OWNER_TELEGRAM_ID");
    if (!bot || !owner || !destination || !sealed || !plain || length < 1 || length > limit || limit > SEAL_LIMIT)
    {
        return false;
    }

    char scope[384];
    int size = snprintf(scope, sizeof(scope), "v1|%s|%s|%s", destination, bot, owner);
    unsigned char key[32];
    EVP_CIPHER_CTX* ctx = EVP_CIPHER_CTX_new();
    int count = 0;
    int tail = 0;
    unsigned char* output = encrypt ? sealed + HEADER : plain;
    const unsigned char* input = encrypt ? plain : sealed + HEADER;
    const char* name = directory == AT_FDCWD ? "/run/atlas-seal/master" : "master";
    bool ok = size > 0 && (size_t)size < sizeof(scope) && ctx && load_master(directory, name, key) &&
              (!encrypt || RAND_bytes(sealed, NONCE) == 1) &&
              EVP_CipherInit_ex(ctx, EVP_aes_256_gcm(), NULL, key, sealed, encrypt) == 1 &&
              EVP_CipherUpdate(ctx, NULL, &count, (const unsigned char*)scope, size) == 1 &&
              EVP_CipherUpdate(ctx, output, &count, input, length) == 1 && count == length &&
              (encrypt || EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_SET_TAG, TAG, sealed + NONCE) == 1) &&
              EVP_CipherFinal_ex(ctx, output + count, &tail) == 1 && tail == 0 &&
              (!encrypt || EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_AEAD_GET_TAG, TAG, sealed + NONCE) == 1);

    OPENSSL_cleanse(key, sizeof(key));
    EVP_CIPHER_CTX_free(ctx);
    if (!ok && !encrypt)
    {
        OPENSSL_cleanse(plain, (size_t)length);
    }

    return ok;
}

bool seal_transform(const char* destination, bool encrypt, unsigned char* sealed,
                    unsigned char* plain, int length, int limit)
{
    return seal_transform_at(AT_FDCWD, destination, encrypt, sealed, plain, length, limit);
}
