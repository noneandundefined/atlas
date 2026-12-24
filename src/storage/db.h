#pragma once

#include "core/config.h"

#include <jansson.h>
#include <libpq-fe.h>

struct atlas_job
{
    int64_t id;
    int64_t attempt;
    json_t* event;
    json_t* selection;
    json_t* profile;
    char action[64];
    char trace_id[37];
};

// Each worker owns a single connection. Call PQfinish when done.
PGconn* db_open(void);
bool db_ready(void);

enum db_sample
{
    DB_SAMPLE_OK,
    DB_SAMPLE_FAILED,
    DB_SAMPLE_STALE
};

// Synchronous. All arguments are borrowed for this call on the worker's own connection.
bool db_heartbeat(PGconn* db, const struct atlas_config* config, const char* service);
void db_connection_sample(PGconn* db, const struct atlas_config* config, const char* service, enum db_sample sample);
bool db_finish_status(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
json_t* db_input_context(const struct atlas_config* config, const json_t* event);
bool db_enqueue(const struct atlas_config* config, const json_t* event);

// Returns 1 with an owned job, 0 for an empty queue, -1 on failure.
int db_claim(PGconn* db, const struct atlas_config* config, bool fast, struct atlas_job* job);
void db_job_free(struct atlas_job* job);
bool db_renew(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
bool db_finish(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* reply);
bool db_pause_for_key(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                      const char* notice);

bool db_defer(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
bool db_draft(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
              const char* method, json_t* payload);
bool db_deliver(PGconn* db, const struct atlas_config* config, bool fast);
json_t* db_decisions(PGconn* db, const struct atlas_config* config);
bool db_tool_begin(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                   const char* tool, const char* version, bool preview);
json_t* db_profiles(PGconn* db, const struct atlas_config* config);
json_t* db_memory(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
json_t* db_material_input(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
int db_model_begin(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);

// Synchronous worker call with required, borrowed arguments. Returns an owned
// snapshot (empty when revoked), or NULL on failure. Release with json_decref.
json_t* db_project_review_input(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);

bool db_schedule_tick(PGconn* db, const struct atlas_config* config);
json_t* db_automation(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
bool db_connection_allowed(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, const char* id);
// Synchronous, borrowed request, returns an owned JSON object or NULL.
json_t* db_office(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request);
// Same lifetime and ownership as db_office.
json_t* db_publication(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request);

// Returns a scoped lesson request or a diagnostic, owned by this worker.
json_t* db_learning(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);

// Worker thread, borrowed arguments. Caller releases the result with json_decref.
json_t* db_catalog(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);

// Worker only. Arguments are borrowed and required. Caller releases the
// scoped request or rejection via json_decref. NULL on database failure.
json_t* db_signal(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
