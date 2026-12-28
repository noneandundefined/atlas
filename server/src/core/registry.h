#pragma once

#include <agent/module.h>
#include <jansson.h>
#include <stdbool.h>

struct registry;

struct registry_call
{
    uint64_t job_id;
    uint64_t deadline_ms;
    uint64_t budget_microusd;
    uint64_t planned_utc;
    const char* trace_id;
    const char* scope;
    const char* initiator;
    const char* role;
    json_t* permissions;
    bool (*connection_allowed)(void* context, const char* connection);
    bool (*cancelled)(void* context);
    void (*progress)(void* context, const char* text, size_t size);
    void* context;
    bool dry_run;
    // Optional. Returns owned JSON for the named tool or NULL. Arguments
    // are borrowed for the synchronous executor callback.
    json_t* (*snapshot)(void* context, const char* tool, json_t* permissions, json_t* input);
};

// All registry operations run on the owning worker. On failure reload leaves
// the previous generation active. Deployment policy is trusted, never model input.
bool registry_load(struct registry** active, const char* root, json_t* policy, char* error, size_t capacity);
void registry_free(struct registry* active);
bool registry_enable(struct registry* active, const char* module, bool enabled);
const char* registry_version(struct registry* active, const char* module);
json_t* registry_menu(struct registry* active, const struct registry_call* call);
// Owned, filtered menu with input schemas. Only deployment-approved tools.
json_t* registry_model_menu(struct registry* active, const struct registry_call* call);
// Same ownership as registry_model_menu. Only explicitly schedulable tools.
json_t* registry_automation_menu(struct registry* active, const struct registry_call* call);
// Same ownership as registry_model_menu. Personal tools are never implicitly scheduled.
json_t* registry_personal_menu(struct registry* active, const struct registry_call* call);
// Borrow registry, call, and connection ID on the worker. Caller decrefs results.
json_t* registry_connections(struct registry* active, const struct registry_call* call);
json_t* registry_discover(struct registry* active, const struct registry_call* call, const char* id);
json_t* registry_due(struct registry* active, const struct registry_call* call);
int32_t registry_run(struct registry* active, const struct registry_call* call, const char* tool,
                     json_t* input, json_t** result, uint64_t* cost);
const char* registry_error(int32_t status);
uint64_t registry_clock_ms(void);
