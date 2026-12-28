#pragma once

#include <jansson.h>
#include <stdbool.h>

// Plugin-private, synchronous. Arguments are borrowed. The caller releases
// returned arrays and strings with json_decref. NULL signals failure.
json_t* lesson_sections(const char* tool, const char* topic);
json_t* lesson_export(json_t* sections, bool compact);
