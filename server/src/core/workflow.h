#pragma once

#include <jansson.h>
#include <stdbool.h>

json_t* workflow_read(const char* path);
bool workflow_valid(json_t* spec, const char* tool);
json_t* workflow_bind(json_t* spec, json_t* input, json_t* steps);
bool schema_valid(json_t* schema);
bool schema_accepts(json_t* schema, json_t* value);
