#pragma once

#include <jansson.h>
#include <stdbool.h>

// Range of explicit output settings accepted in a provider catalog.
enum
{
    PROVIDER_MAX_CONFIGURED_OUTPUT = 65536
};

bool provider_direct(void);
bool provider_path(const char* path);
bool provider_base(const char* base, bool local);
bool provider_configure(json_t* profile);
bool provider_permitted(const json_t* profile);
// Zero delegates answer length to the provider, subject to the owner's budget.
json_int_t provider_output_limit(const json_t* profile);
json_t* provider_entry(const char* base, const char* protocol);
