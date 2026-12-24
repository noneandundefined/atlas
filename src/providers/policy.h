#pragma once

#include <jansson.h>
#include <stdbool.h>

bool provider_direct(void);
bool provider_path(const char* path);
bool provider_base(const char* base, bool local);
bool provider_configure(json_t* profile);
bool provider_permitted(const json_t* profile);
json_t* provider_entry(const char* base, const char* protocol);
