#include "integrations/mcp.h"
#include "integrations/http.h"

#include "integrations/access.h"

#include <string.h>

static bool fixture(const char* endpoint)
{
    const char prefix[] = "http://emulator:8090/mcp";
    if (!endpoint || strncmp(endpoint, prefix, sizeof(prefix) - 1))
    {
        return false;
    }

    const char* suffix = endpoint + sizeof(prefix) - 1;
    return !*suffix || (*suffix == '/' && suffix[1] &&
                        strspn(suffix + 1, "abcdefghijklmnopqrstuvwxyz0123456789_-") == strlen(suffix + 1));
}

static json_t* rpc(struct mcp_connection* connection, int id, const char* method, json_t* params)
{
    if (!params || !connection || !connection->endpoint || !connection->alive ||
        !connection->alive(connection->context) || !connection->authorized ||
        !connection->authorized(connection->context, connection->id))
    {
        json_decref(params);
        return NULL;
    }

    json_t* request = json_pack("{s:s,s:s,s:o}", "jsonrpc", "2.0", "method", method, "params", params);

    if (!request || (id && json_object_set_new(request, "id", json_integer(id))))
    {
        json_decref(request);
        return NULL;
    }

    bool direct = !fixture(connection->endpoint);
    bool vault = direct && !connection->managed;
    char* header = vault && connection->read_only ? access_header("mcp", connection->id, connection->endpoint) : NULL;
    json_t* session = *connection->session ? json_sprintf("Mcp-Session-Id: %s", connection->session) : NULL;
    if ((vault && !header) || (connection->managed && !connection->read_only) || (*connection->session && !session))
    {
        access_release(header);
        json_decref(session);
        json_decref(request);
        return NULL;
    }

    struct http_request http = {
        .authorization = connection->managed ? connection->authorization : header,
        .extra_header = json_string_value(session),
        .session_id = id == 1 ? connection->session : NULL,
        .mcp_version = connection->version,
        .public_https = direct,
        .url = connection->endpoint,
        .body = request,
        .mcp = true,
        .progress = connection->alive,
        .context = connection->context,
    };
    struct http_response response = http_post(&http);
    connection->status = response.status;
    json_decref(session);
    access_release(header);
    json_t* result = NULL;
    json_t* root = response.body;
    const char* protocol = json_string_value(json_object_get(root, "jsonrpc"));

    if (!id && response.status == 202)
    {
        result = json_true();
    }
    else if (id && response.status == 200 && protocol && !strcmp(protocol, "2.0") &&
             json_integer_value(json_object_get(root, "id")) == id && !json_object_get(root, "error"))
    {
        result = json_incref(json_object_get(root, "result"));
    }

    json_decref(root);
    json_decref(request);
    return result;
}

static bool add_page(json_t* catalog, json_t* page)
{
    json_t* tools = json_object_get(page, "tools");
    if (!json_is_array(tools) || json_array_size(tools) + json_object_size(catalog) > 256)
    {
        return false;
    }

    size_t i;
    json_t* entry;
    json_array_foreach(tools, i, entry)
    {
        const char* name = json_string_value(json_object_get(entry, "name"));
        if (!name || !*name || strlen(name) > 128 || json_object_get(catalog, name) ||
            !json_is_object(json_object_get(entry, "inputSchema")) ||
            json_object_set(catalog, name, entry))
        {
            return false;
        }
    }

    return true;
}

json_t* mcp_discover(struct mcp_connection* connection)
{
    if (!connection)
    {
        return NULL;
    }
    connection->session[0] = 0;
    connection->version[0] = 0;
    json_t* init = json_pack("{s:s,s:{},s:{s:s,s:s}}", "protocolVersion", "2025-11-25",
                             "capabilities", "clientInfo", "name", "atlas", "version", ATLAS_VERSION);
    json_t* server = rpc(connection, 1, "initialize", init);
    const char* version = json_string_value(json_object_get(server, "protocolVersion"));
    bool supported = version && (!strcmp(version, "2025-11-25") || !strcmp(version, "2025-06-18") || !strcmp(version, "2025-03-26")) &&
                     json_is_object(json_object_get(json_object_get(server, "capabilities"), "tools"));
    if (supported)
    {
        memcpy(connection->version, version, sizeof(connection->version));
    }
    json_decref(server);
    if (!supported || !rpc(connection, 0, "notifications/initialized", json_object()))
    {
        return NULL;
    }

    json_t* catalog = json_object();
    json_t* cursors = json_object();
    json_t* params = json_object();
    for (int id = 2; id < 10 && catalog && cursors && params; id++)
    {
        json_t* page = rpc(connection, id, "tools/list", params);
        params = NULL;
        if (!add_page(catalog, page))
        {
            json_decref(page);
            break;
        }

        json_t* cursor = json_object_get(page, "nextCursor");
        if (!cursor)
        {
            json_decref(page);
            json_decref(cursors);
            return catalog;
        }

        const char* value = json_string_value(cursor);
        if (value && *value && strlen(value) <= 1024 && !json_object_get(cursors, value) &&
            !json_object_set_new(cursors, value, json_true()))
        {
            params = json_pack("{s:O}", "cursor", cursor);
        }
        json_decref(page);
    }

    json_decref(params);
    json_decref(cursors);
    json_decref(catalog);
    return NULL;
}

bool mcp_matches(json_t* catalog, const char* name, json_t* input, json_t* output)
{
    json_t* entry = json_object_get(catalog, name);
    json_t* schema = json_object_get(entry, "outputSchema");
    return entry && json_equal(json_object_get(entry, "inputSchema"), input) &&
           ((!schema && !output) || json_equal(schema, output));
}

json_t* mcp_invoke(struct mcp_connection* connection, const char* tool,
                   json_t* input_schema, json_t* output_schema, json_t* args)
{
    json_t* catalog = mcp_discover(connection);
    bool found = mcp_matches(catalog, tool, input_schema, output_schema);
    if (found && connection->managed)
    {
        json_t* hints = json_object_get(json_object_get(catalog, tool), "annotations");
        found = json_is_true(json_object_get(hints, "readOnlyHint")) && !json_is_true(json_object_get(hints, "destructiveHint"));
    }
    json_decref(catalog);
    if (!found)
    {
        return NULL;
    }

    json_t* params = json_pack("{s:s,s:O}", "name", tool, "arguments", args);
    json_t* result = rpc(connection, 10, "tools/call", params);
    json_t* output = NULL;
    json_t* failure = json_object_get(result, "isError");
    if (!failure || json_is_false(failure))
    {
        output = json_incref(json_object_get(result, "structuredContent"));
        if (!output && connection->managed && !output_schema)
        {
            json_t* content = json_object_get(result, "content");
            size_t i;
            json_t* item;
            json_array_foreach(content, i, item)
            {
                json_t* type = json_object_get(item, "type");
                json_t* text = json_object_get(item, "text");
                if (json_is_string(type) && !strcmp(json_string_value(type), "text") && json_is_string(text))
                {
                    output = json_incref(text);
                    break;
                }
            }
        }
    }

    json_decref(result);
    return output;
}
