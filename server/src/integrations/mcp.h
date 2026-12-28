#pragma once

#include <jansson.h>
#include <stdbool.h>

struct mcp_connection
{
    const char* endpoint;
    bool (*alive)(void* context);
    bool (*authorized)(void* context, const char* connection);
    void* context;
    const char* id;
    bool read_only;
    // Managed connections belong to the owner. Never mix their credentials
    // with an operator-provisioned connection in the external OAuth vault.
    bool managed;
    const char* authorization;
    char session[257];
    char version[11];
    long status;
};

// Worker only. All arguments are borrowed for a synchronous call. The caller
// releases returned objects with json_decref. NULL indicates an incomplete exchange.
json_t* mcp_discover(struct mcp_connection* connection);
bool mcp_matches(json_t* catalog, const char* name, json_t* input, json_t* output);
json_t* mcp_invoke(struct mcp_connection* connection, const char* tool,
                   json_t* input_schema, json_t* output_schema, json_t* args);
