#pragma once

#include <jansson.h>
#include <stddef.h>
#include <stdint.h>

enum telegram_result
{
    TELEGRAM_ACCEPT,
    TELEGRAM_IGNORE,
    TELEGRAM_INVALID,
    TELEGRAM_ERROR
};

// On ACCEPT, the calling thread owns *event and must release it with json_decref.
// The length-delimited request body may be freed as soon as the call returns.
enum telegram_result telegram_parse(const void* body, size_t size, int64_t owner, json_t** event);
