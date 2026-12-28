#pragma once

#include <stdbool.h>

enum
{
    SEAL_HEADER = 28,
    SEAL_LIMIT = 4096,
    SEAL_CAPACITY = SEAL_HEADER + SEAL_LIMIT + 16
};

// Synchronous on the gateway or worker. All pointers are required and borrowed.
// length counts plaintext bytes (1..limit). The output has room for length + 16
// bytes plus SEAL_HEADER on encryption. The caller wipes plaintext after use.
bool seal_transform(const char* destination, bool encrypt, unsigned char* sealed,
                    unsigned char* plain, int length, int limit);

// Same buffer contract on the executor thread. directory is a borrowed
// descriptor for the executor's private key volume, never a request path.
bool seal_transform_at(int directory, const char* destination, bool encrypt, unsigned char* sealed,
                       unsigned char* plain, int length, int limit);
