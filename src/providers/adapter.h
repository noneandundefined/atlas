#pragma once

#include <agent/provider.h>
#include <jansson.h>

json_t* adapter_convert(const json_t* profile, uint32_t operation, const json_t* input);
