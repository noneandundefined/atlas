#pragma once

#include <jansson.h>
#include <libpq-fe.h>
#include <stdbool.h>

// Worker only. Inputs are required, borrowed until return. The login URL is
// caller-owned (json_decref). No provider tokens are returned to the caller.
struct mcp_login
{
    PGconn* db;
    const char* url;
    const char* job;
    bool (*alive)(void* context);
    void* context;
};

enum mcp_login_result
{
    MCP_LOGIN_FAILED,
    MCP_LOGIN_WAITING,
    MCP_LOGIN_READY
};

json_t* mcp_login_start(const struct mcp_login* login);
enum mcp_login_result mcp_login_finish(const struct mcp_login* login);
