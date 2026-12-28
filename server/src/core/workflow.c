#include "core/workflow.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <yaml.h>

static json_t* yaml_value(yaml_document_t* doc, yaml_node_t* node, unsigned depth, unsigned* remaining)
{
    if (!node || depth > 16 || !*remaining)
    {
        return NULL;
    }

    (*remaining)--;

    if (node->type == YAML_SCALAR_NODE)
    {
        const char* text = (const char*)node->data.scalar.value;

        if (node->data.scalar.length > 4096 || strlen(text) != node->data.scalar.length)
        {
            return NULL;
        }

        if (node->data.scalar.style == YAML_PLAIN_SCALAR_STYLE)
        {
            json_t* value = json_loads(text, JSON_DECODE_ANY, NULL);

            if (json_is_integer(value) || json_is_boolean(value) || json_is_null(value))
            {
                return value;
            }

            json_decref(value);
        }

        return json_string(text);
    }

    if (node->type == YAML_SEQUENCE_NODE)
    {
        json_t* result = json_array();

        for (yaml_node_item_t* item = node->data.sequence.items.start; item < node->data.sequence.items.top; item++)
        {
            json_t* value = yaml_value(doc, yaml_document_get_node(doc, *item), depth + 1, remaining);

            if (!value || json_array_append_new(result, value))
            {
                json_decref(result);
                return NULL;
            }
        }

        return result;
    }

    if (node->type != YAML_MAPPING_NODE)
    {
        return NULL;
    }

    json_t* result = json_object();

    for (yaml_node_pair_t* pair = node->data.mapping.pairs.start; pair < node->data.mapping.pairs.top; pair++)
    {
        yaml_node_t* key = yaml_document_get_node(doc, pair->key);
        const char* name = key && key->type == YAML_SCALAR_NODE ? (const char*)key->data.scalar.value : NULL;

        if (!name || !*name || strlen(name) != key->data.scalar.length || json_object_get(result, name))
        {
            json_decref(result);
            return NULL;
        }

        json_t* value = yaml_value(doc, yaml_document_get_node(doc, pair->value), depth + 1, remaining);

        if (!value || json_object_set_new(result, name, value))
        {
            json_decref(result);
            return NULL;
        }
    }

    return result;
}

json_t* workflow_read(const char* path)
{
    const char* extension = strrchr(path, '.');

    if (extension && !strcmp(extension, ".json"))
    {
        return json_load_file(path, JSON_REJECT_DUPLICATES, NULL);
    }

    yaml_parser_t parser;
    yaml_document_t document;
    FILE* file = fopen(path, "rb");

    if (!file)
    {
        return NULL;
    }

    if (!yaml_parser_initialize(&parser))
    {
        fclose(file);
        return NULL;
    }

    json_t* result = NULL;
    yaml_parser_set_input_file(&parser, file);

    if (yaml_parser_load(&parser, &document))
    {
        unsigned remaining = 2048;
        result = yaml_value(&document, yaml_document_get_root_node(&document), 0, &remaining);
        yaml_document_delete(&document);

        if (result)
        {
            bool loaded = yaml_parser_load(&parser, &document);

            if (!loaded || yaml_document_get_root_node(&document))
            {
                json_decref(result);
                result = NULL;
            }

            if (loaded)
            {
                yaml_document_delete(&document);
            }
        }
    }

    yaml_parser_delete(&parser);
    fclose(file);
    return result;
}

static bool check_binding(json_t* spec, json_t* previous, unsigned depth)
{
    if (depth > 12)
    {
        return false;
    }

    const char* text = json_string_value(spec);

    if (text && *text == '$')
    {
        if (!strncmp(text, "$input.", 7))
        {
            return text[7] != '\0';
        }

        if (strncmp(text, "$steps.", 7))
        {
            return false;
        }

        const char* part = text + 7;
        size_t length = strcspn(part, ".");
        return part[length] && part[length + 1] && json_object_getn(previous, part, length);
    }

    const char* name;
    json_t* value;
    size_t index;

    json_object_foreach(spec, name, value)
    {
        if (!check_binding(value, previous, depth + 1))
        {
            return false;
        }
    }

    json_array_foreach(spec, index, value)
    {
        if (!check_binding(value, previous, depth + 1))
        {
            return false;
        }
    }

    return true;
}

bool workflow_valid(json_t* spec, const char* tool)
{
    json_t* steps = json_object_get(spec, "steps");
    json_t* output = json_object_get(spec, "output");
    const char* id = json_string_value(json_object_get(spec, "id"));

    if (!id || strcmp(id, tool) || json_integer_value(json_object_get(spec, "version")) != 1 ||
        !json_array_size(steps) || json_array_size(steps) > 24 || !json_is_object(output))
    {
        return false;
    }

    json_t* previous = json_object();
    size_t index;
    json_t* step;
    bool ok = true;

    json_array_foreach(steps, index, step)
    {
        const char* name = json_string_value(json_object_get(step, "id"));
        json_t* condition = json_object_get(step, "when");

        if (!name || !*name || strchr(name, '.') || json_object_get(previous, name) ||
            !json_string_length(json_object_get(step, "tool")) ||
            !json_is_object(json_object_get(step, "args")) ||
            (condition && !json_is_boolean(condition) && !json_is_string(condition)) ||
            !check_binding(step, previous, 0) || json_object_set_new(previous, name, json_true()))
        {
            ok = false;
            break;
        }
    }

    ok = ok && check_binding(output, previous, 0);
    json_decref(previous);
    return ok;
}

json_t* workflow_bind(json_t* spec, json_t* input, json_t* steps)
{
    const char* path = json_string_value(spec);

    if (path && *path == '$')
    {
        json_t* value = !strncmp(path, "$input.", 7) ? input : steps;
        path += 7;

        while (value && *path)
        {
            size_t length = strcspn(path, ".");
            value = json_object_getn(value, path, length);
            path += length;

            if (*path)
            {
                path++;
            }
        }

        return json_incref(value);
    }

    if (!json_is_object(spec) && !json_is_array(spec))
    {
        return json_incref(spec);
    }

    json_t* result = json_copy(spec);
    const char* key;
    json_t* value;
    size_t index;

    json_object_foreach(spec, key, value)
    {
        json_t* item = workflow_bind(value, input, steps);

        if (!item || json_object_set_new(result, key, item))
        {
            json_decref(result);
            return NULL;
        }
    }

    json_array_foreach(spec, index, value)
    {
        json_t* item = workflow_bind(value, input, steps);

        if (!item || json_array_set_new(result, index, item))
        {
            json_decref(result);
            return NULL;
        }
    }

    return result;
}

static bool schema_check(json_t* schema, unsigned depth)
{
    const char* type = json_string_value(json_object_get(schema, "type"));

    if (depth > 12 || !type)
    {
        return false;
    }

    if (strcmp(type, "object"))
    {
        json_t* choices = json_object_get(schema, "enum");
        if (choices && !strcmp(type, "string") && json_object_size(schema) == 2)
        {
            size_t index;
            json_t* item;
            json_array_foreach(choices, index, item)
            {
                if (!json_is_string(item) || !json_string_length(item))
                {
                    return false;
                }
            }
            return json_array_size(choices) > 0;
        }

        return json_object_size(schema) == 1 && (!strcmp(type, "string") ||
                                                 !strcmp(type, "integer") || !strcmp(type, "boolean") || !strcmp(type, "array"));
    }

    json_t* fields = json_object_get(schema, "properties");
    json_t* required = json_object_get(schema, "required");

    if (!json_is_object(fields) || !json_is_array(required) ||
        !json_is_false(json_object_get(schema, "additionalProperties")) || json_object_size(schema) != 4)
    {
        return false;
    }

    const char* key;
    json_t* value;
    size_t index;

    json_array_foreach(required, index, value)
    {
        if (!json_is_string(value) || !json_object_get(fields, json_string_value(value)))
        {
            return false;
        }
    }

    json_object_foreach(fields, key, value)
    {
        if (!*key || !schema_check(value, depth + 1))
        {
            return false;
        }
    }

    return true;
}

bool schema_valid(json_t* schema)
{
    return json_object_get(schema, "properties") && schema_check(schema, 0);
}

bool schema_accepts(json_t* schema, json_t* value)
{
    const char* type = json_string_value(json_object_get(schema, "type"));

    if (!type || !value)
    {
        return false;
    }

    if (strcmp(type, "object"))
    {
        json_t* choices = json_object_get(schema, "enum");
        if (choices)
        {
            size_t index;
            json_t* item;
            json_array_foreach(choices, index, item)
            {
                if (json_equal(item, value))
                {
                    return true;
                }
            }
            return false;
        }

        return (!strcmp(type, "string") && json_is_string(value)) ||
               (!strcmp(type, "integer") && json_is_integer(value)) ||
               (!strcmp(type, "boolean") && json_is_boolean(value)) ||
               (!strcmp(type, "array") && json_is_array(value));
    }

    if (!json_is_object(value))
    {
        return false;
    }

    size_t index;
    json_t* item;
    const char* key;

    json_array_foreach(json_object_get(schema, "required"), index, item)
    {
        if (!json_object_get(value, json_string_value(item)))
        {
            return false;
        }
    }

    json_object_foreach(value, key, item)
    {
        if (!schema_accepts(json_object_get(json_object_get(schema, "properties"), key), item))
        {
            return false;
        }
    }

    return true;
}
