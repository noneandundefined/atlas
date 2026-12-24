#pragma once

#include "core/registry.h"

enum
{
    MODULE_LIMIT = 48,
    TOOL_LIMIT = 128
};

struct registered_module
{
    json_t* manifest;
    const char* id;
    const char* kind;
    char directory[512];
    int version[3];
    bool enabled;
    bool initialized;
    int visited;
    void* handle;
    const struct agent_module_v1* api;
};

struct registered_tool
{
    struct registered_module* module;
    json_t* input;
    json_t* output;
    json_t* workflow;
    const char* name;
    const char* command;
    const char* remote;
};

struct registry
{
    json_t* policy;
    size_t module_count;
    size_t tool_count;
    struct registered_module modules[MODULE_LIMIT];
    struct registered_tool tools[TOOL_LIMIT];
};

const char* registry_string(json_t* object, const char* key);
bool registry_has(json_t* array, const char* text);
bool registry_subset(json_t* required, json_t* granted);
struct registered_tool* registry_lookup(struct registry* registry, const char* name);
extern const struct agent_sdk_v1 registry_sdk;
