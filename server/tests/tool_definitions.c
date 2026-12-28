#include "apps/tool_definitions.h"

#include <assert.h>
#include <stdio.h>

static json_t* load_json(const char* path)
{
    json_t* value = json_load_file(path, JSON_REJECT_DUPLICATES, NULL);
    assert(value);
    return value;
}

static json_t* menu_item(const char* manifest_path, const char* schema_path)
{
    json_t* manifest = load_json(manifest_path);
    json_t* schema = load_json(schema_path);
    json_t* command = json_array_get(json_object_get(manifest, "commands"), 0);
    json_t* entry = json_pack("{s:O,s:O,s:O,s:O,s:O,s:O}",
                              "tool", json_object_get(command, "tool"),
                              "command", json_object_get(command, "name"),
                              "kind", json_object_get(manifest, "kind"),
                              "version", json_object_get(manifest, "version"),
                              "permissions", json_object_get(manifest, "permissions"),
                              "parameters", schema);
    json_decref(schema);
    json_decref(manifest);
    assert(entry);
    return entry;
}

static void check_help(json_t* entry, const char* purpose, const char* argument)
{
    json_t* original = json_deep_copy(entry);
    json_t* first = model_definition(entry);
    json_t* second = model_definition(entry);
    assert(first && json_equal(first, second));
    assert(json_equal(entry, original));
    assert(json_object_size(first) == 3);
    assert(json_equal(json_object_get(first, "name"), json_object_get(entry, "command")));
    assert(strstr(json_string_value(json_object_get(first, "description")), purpose));

    json_t* schema = json_object_get(first, "parameters");
    json_t* field = json_object_get(json_object_get(schema, "properties"), "text");
    const char* help = json_string_value(json_object_get(field, "description"));
    assert(help && strstr(help, argument));
    size_t i;
    json_t* option;
    json_array_foreach(json_object_get(field, "enum"), i, option)
    {
        assert(strstr(help, json_string_value(option)));
    }

    assert(!json_object_del(field, "description"));
    assert(json_equal(schema, json_object_get(entry, "parameters")));
    assert(json_equal(entry, original));
    assert(!json_equal(second, first));
    json_decref(second);
    json_decref(first);
    json_decref(original);
}

static void check_restrictions(json_t* entry, json_t* previews)
{
    assert(dialog_preview_allowed(entry, previews));
    assert(!dialog_preview_allowed(entry, NULL));
    json_t* grants = json_object_get(entry, "permissions");
    assert(!json_array_append_new(grants, json_string("text.read")));
    assert(!dialog_preview_allowed(entry, previews));
    assert(!json_array_remove(grants, 1));
    assert(!json_object_set_new(entry, "kind", json_string("mcp")));
    assert(!dialog_preview_allowed(entry, previews));
    assert(!json_object_set_new(entry, "kind", json_string("native")));
    assert(!json_array_set_new(grants, 0, json_string("project.write")));
    assert(!dialog_preview_allowed(entry, previews));
}

static void check_unknown(json_t* entry)
{
    assert(!json_object_set_new(entry, "version", json_string("2.0.0")));
    assert(!json_object_set_new(entry, "description", json_string("untrusted description")));
    json_t* tool = model_definition(entry);
    assert(tool);
    const char* description = json_string_value(json_object_get(tool, "description"));
    assert(strstr(description, "2.0.0") && !strstr(description, "текущего проекта"));
    assert(!strstr(description, "untrusted description"));
    assert(json_equal(json_object_get(tool, "parameters"), json_object_get(entry, "parameters")));
    json_decref(tool);
}

int main(void)
{
    json_t* policy = load_json("examples/policy.json");
    json_t* previews = json_object_get(policy, "preview_tools");
    json_t* summary = menu_item("src/modules/project/manifest.json", "src/modules/project/section.json");
    json_t* study = menu_item("src/modules/education/manifest.json", "src/modules/education/input.json");
    json_t* echo = menu_item("examples/echo/manifest.json", "examples/echo/text.json");
    json_t* lesson = menu_item("examples/lesson/manifest.json", "examples/echo/text.json");

    check_help(summary, "текущего проекта", "черновики");
    check_help(study, "TP/SL", "комиссии | 10000 | 10200 | 0,1");
    check_help(echo, "дословно", "без правок");
    check_help(lesson, "Уроков не создаёт", "проверки сценария");
    assert(dialog_preview_allowed(study, previews));
    assert(dialog_preview_allowed(echo, previews));
    assert(!dialog_preview_allowed(lesson, previews));
    check_restrictions(summary, previews);
    check_unknown(summary);

    json_decref(lesson);
    json_decref(echo);
    json_decref(study);
    json_decref(summary);
    json_decref(policy);
    puts("tool definitions: real enums, example inputs, stable schemas, preview restrictions and version changes ok");
    return 0;
}
