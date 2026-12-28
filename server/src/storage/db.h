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
    json_t* task_profiles;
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
// The event is borrowed. Only its topic ID enters this query. Release the result with json_decref.
json_t* db_input_context(const struct atlas_config* config, const json_t* event);
bool db_enqueue(const struct atlas_config* config, const json_t* event);

// Synchronous worker queries. Non-NULL inputs are borrowed. Release lists and
// records with json_decref, binary credentials with PQclear. A NULL revision
// denotes a new endpoint, which must not already exist.
json_t* db_mcp_list(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, int offset);
json_t* db_mcp_server(PGconn* db, const struct atlas_config* config, const char* url);
bool db_mcp_current(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                    const char* url, const char* revision, bool invoke);
PGresult* db_mcp_cipher(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                        const char* url, bool pending);

// Returns 1 with an owned job, 0 for an empty queue, -1 on failure.
int db_claim(PGconn* db, const struct atlas_config* config, bool fast, struct atlas_job* job);
void db_job_free(struct atlas_job* job);
// Borrowed input on the worker thread. Release result with json_decref. NULL on failure.
json_t* db_project_summary(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* input);

// Synchronous on the worker. Borrow phase and optional data for this call.
// Caller releases the returned JSON with json_decref. NULL on database failure.
json_t* db_dialog_transition(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                             const char* phase, json_t* data);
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
// Worker thread, borrowed arguments. Results are owned and may be NULL on failure.
json_t* db_assistant_context(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
json_t* db_channel_visual(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request);
json_t* db_market_news(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request);
json_t* db_assistant_decide(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request);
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
json_t* db_assignment(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* lesson);
json_t* db_generated_image(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);

// Worker thread, borrowed arguments. Caller releases the result with json_decref.
json_t* db_catalog(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);

// Worker only. Arguments are borrowed and required. Caller releases the
// scoped request or rejection via json_decref. NULL on database failure.
json_t* db_signal(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);

// Synchronous on the owning worker. Inputs are borrowed and required except
// progress (NULL before first frame). Returned JSON is owned, release with json_decref.
json_t* db_studio_take(PGconn* db, const struct atlas_config* config);
bool db_studio_audio_allowed(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
// Dispatcher only. Required arguments are borrowed. A successful result owns
// one binary PCM field (1..480000 samples), released by PQclear. NULL on failure.
PGresult* db_studio_audio(PGconn* db, const struct atlas_config* config, const char* artifact);
bool db_studio_pulse(PGconn* db, const struct atlas_config* config, const char* artifact, json_t* progress);
bool db_studio_done(PGconn* db, const struct atlas_config* config, const char* artifact, json_t* result);
json_t* db_studio_reserve(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* target);
bool db_studio_authorized(PGconn* db, const struct atlas_config* config, const struct atlas_job* job);
bool db_studio_receipt(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* result);
