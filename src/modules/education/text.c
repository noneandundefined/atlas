#include "lesson.h"

json_t* lesson_export(json_t* sections, bool compact)
{
    json_t* text = json_string("");
    size_t i;
    json_t* item;
    json_array_foreach(sections, i, item)
    {
        if (!text)
        {
            return NULL;
        }
        const char* heading = json_string_value(json_object_get(item, "title"));
        const char* content = json_string_value(json_object_get(item, "body"));
        const char* space = compact ? "\n" : "\n\n";
        json_t* next = json_sprintf("%s%s%s%s%s", json_string_value(text), i ? space : "",
                                    heading, compact ? " · " : "\n", content);
        json_decref(text);
        text = next;
    }
    return text;
}
