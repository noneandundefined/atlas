#include "integrations/bot_api.h"
#include "storage/db.h"
#include "integrations/http.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

PGconn* db_open(void)
{
    const char* names[] = {"connect_timeout", "options", "application_name", NULL};
    const char* values[] = {"2", "-c statement_timeout=2500 -c lock_timeout=1500 -c timezone=UTC",
                            "atlas", NULL};
    PGconn* db = PQconnectdbParams(names, values, 0);

    if (!db || PQstatus(db) != CONNECTION_OK)
    {
        PQfinish(db);
        return NULL;
    }

    return db;
}

static bool one_row(PGresult* result)
{
    return result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1;
}

bool db_ready(void)
{
    PGconn* db = db_open();

    if (!db)
    {
        return false;
    }

    PGresult* result = PQexec(db, "SELECT 1 FROM atlas_migrations WHERE version=33");
    bool ready = one_row(result);

    PQclear(result);
    PQfinish(db);
    return ready;
}

// All IDs are positive signed 64-bit values. The last byte is reserved for NUL.
static bool decimal(char buffer[21], int64_t value)
{
    int written = snprintf(buffer, 21, "%" PRId64, value);
    return written > 0 && written < 21;
}

static PGresult* query(PGconn* db, const struct atlas_config* config, const char* sql,
                       const struct atlas_job* job, const char** extra, int count)
{
    char bot[21], owner[21], id[21], generation[21];

    if (!decimal(bot, config->bot_id) || !decimal(owner, config->owner_id))
    {
        return NULL;
    }

    const char* params[8] = {bot, owner};
    int used = 2;

    if (job)
    {
        if (!decimal(id, job->id) || !decimal(generation, job->attempt))
        {
            return NULL;
        }

        params[used++] = id;
        params[used++] = generation;
    }

    if (count < 0 || count > 8 - used)
    {
        return NULL;
    }

    for (int i = 0; i < count; i++)
    {
        params[used++] = extra[i];
    }

    return PQexecParams(db, sql, used, NULL, params, NULL, NULL, 0);
}

bool db_heartbeat(PGconn* db, const struct atlas_config* config, const char* service)
{
    const char* args[] = {service};
    PGresult* result = query(db, config, "SELECT record_pulse($1,$2,$3)", NULL, args, 1);
    bool ok = one_row(result);
    PQclear(result);
    return ok;
}

void db_connection_sample(PGconn* db, const struct atlas_config* config, const char* service, enum db_sample sample)
{
    const char* outcome = sample == DB_SAMPLE_OK ? "ok" : "failed";
    if (sample == DB_SAMPLE_STALE)
    {
        outcome = "stale";
    }

    const char* args[] = {service, outcome};
    const char* sql = "INSERT INTO connection_health VALUES ($1,$2,$3,$4,clock_timestamp()) "
                      "ON CONFLICT (bot_id,owner_id,service) DO UPDATE "
                      "SET outcome=excluded.outcome,checked_at=excluded.checked_at "
                      "WHERE connection_health.checked_at<excluded.checked_at";
    PGresult* result = query(db, config, sql, NULL, args, 2);
    if (!result || PQresultStatus(result) != PGRES_COMMAND_OK)
    {
        fputs("{\"service\":\"monitor\",\"event\":\"sample_failed\"}\n", stderr);
    }

    PQclear(result);
}

bool db_finish_status(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    PGresult* result = query(db, config, "SELECT finish_status($1,$2,$3,$4)", job, NULL, 0);
    bool finished = one_row(result) && !strcmp(PQgetvalue(result, 0, 0), "t");
    PQclear(result);
    return finished;
}

bool db_enqueue(const struct atlas_config* config, const json_t* event)
{
    char* encoded = json_dumps(event, JSON_COMPACT);

    if (!encoded)
    {
        return false;
    }

    PGconn* db = db_open();

    if (!db)
    {
        free(encoded);
        return false;
    }

    // One statement is one implicit transaction, including all trigger writes.
    const char* args[] = {encoded, config->queue_limit};
    const char* sql = bot_api_remote() ? "SELECT telegram_enqueue($1,$2,$3,$4)" : "SELECT enqueue($1,$2,$3,$4)";
    PGresult* result = query(db, config, sql, NULL, args, 2);
    bool committed = one_row(result);

    PQclear(result);
    PQfinish(db);
    free(encoded);
    return committed;
}

int db_claim(PGconn* db, const struct atlas_config* config, bool fast, struct atlas_job* job)
{
    const char* args[] = {fast ? "true" : "false", config->lease_seconds, config->max_attempts};
    const char* sql = "SELECT c.job_id,c.generation,c.payload,COALESCE(p.action,c.button_action),"
                      "COALESCE(p.selection,c.selection),COALESCE(v.profile,'{}'),j.trace_id "
                      "FROM claim_job($1,$2,$3,$4,$5) c JOIN jobs j ON j.id=c.job_id "
                      "JOIN updates u USING(bot_id,update_id) LEFT JOIN profile_versions v "
                      "ON v.bot_id=u.bot_id AND v.owner_id=u.owner_id AND v.revision=u.profile_revision "
                      "LEFT JOIN prompts p "
                      "ON p.job_id=(c.payload->>'prompt_id')::bigint AND p.expires_at>now()";
    PGresult* result = query(db, config, sql, NULL, args, 3);

    if (!one_row(result))
    {
        bool empty = result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 0;
        PQclear(result);
        return empty ? 0 : -1;
    }

    const char* action = PQgetvalue(result, 0, 3);

    if (!atlas_positive_id(PQgetvalue(result, 0, 0), &job->id) ||
        !atlas_positive_id(PQgetvalue(result, 0, 1), &job->attempt) ||
        strlen(action) >= sizeof(job->action) || strlen(PQgetvalue(result, 0, 6)) != 36)
    {
        PQclear(result);
        return -1;
    }

    memcpy(job->action, action, strlen(action) + 1);
    memcpy(job->trace_id, PQgetvalue(result, 0, 6), sizeof(job->trace_id));
    job->event = json_loads(PQgetvalue(result, 0, 2), 0, NULL);
    job->selection = json_loads(PQgetvalue(result, 0, 4), 0, NULL);
    job->profile = json_loads(PQgetvalue(result, 0, 5), 0, NULL);
    PQclear(result);

    if (!job->event || !job->selection || !job->profile)
    {
        db_job_free(job);
        return -1;
    }

    return 1;
}

void db_job_free(struct atlas_job* job)
{
    json_decref(job->profile);
    json_decref(job->selection);
    json_decref(job->event);
}

bool db_renew(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    const char* sql = "UPDATE jobs j SET lease_until=now()+make_interval(secs=>$5::int) "
                      "FROM updates u WHERE j.bot_id=$1 AND u.owner_id=$2 AND j.id=$3 "
                      "AND j.attempt=$4 AND j.state='running' AND j.lease_until>now() "
                      "AND j.bot_id=u.bot_id AND j.update_id=u.update_id RETURNING 1";
    const char* args[] = {config->lease_seconds};
    PGresult* result = query(db, config, sql, job, args, 1);
    bool owned = one_row(result);

    PQclear(result);
    return owned;
}

bool db_finish(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* reply)
{
    char* encoded = json_dumps(reply, JSON_COMPACT);

    if (!encoded)
    {
        return false;
    }

    const char* args[] = {encoded, config->button_ttl};
    PGresult* result = query(db, config, "SELECT finish_dialog($1,$2,$3,$4,$5,$6)", job, args, 2);
    bool finished = one_row(result) && strcmp(PQgetvalue(result, 0, 0), "t") == 0;

    PQclear(result);
    free(encoded);
    return finished;
}

bool db_pause_for_key(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                      const char* notice)
{
    const char* args[] = {notice};
    PGresult* result = query(db, config, "SELECT pause_for_key($1,$2,$3,$4,$5)", job, args, 1);
    bool waiting = one_row(result) && !strcmp(PQgetvalue(result, 0, 0), "t");

    PQclear(result);
    return waiting;
}

int db_model_begin(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    const char* sql = "INSERT INTO model_usage(job_id,attempt) SELECT j.id,j.attempt FROM jobs j "
                      "JOIN updates u USING(bot_id,update_id) WHERE j.bot_id=$1 AND u.owner_id=$2 "
                      "AND j.id=$3 AND j.attempt=$4 AND j.state='running' AND j.lease_until>now() "
                      "ON CONFLICT DO NOTHING RETURNING job_id";
    PGresult* result = query(db, config, sql, job, NULL, 0);
    int rows = result && PQresultStatus(result) == PGRES_TUPLES_OK ? PQntuples(result) : -1;
    PQclear(result);
    return rows;
}

json_t* db_project_review_input(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    PGresult* result = query(db, config, "SELECT project_review_input($1,$2,$3,$4)", job, NULL, 0);
    json_t* input = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), 0, NULL) : NULL;
    PQclear(result);
    return input;
}

json_t* db_material_input(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    PGresult* result = query(db, config, "SELECT material_input($1,$2,$3,$4)", job, NULL, 0);
    json_t* input = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), 0, NULL) : NULL;
    PQclear(result);
    return input;
}

json_t* db_memory(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    PGresult* result = query(db, config, "SELECT COALESCE(read_memory($1,$2,$3,$4),'{}')", job, NULL, 0);
    json_t* memory = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), 0, NULL) : NULL;

    PQclear(result);
    return memory;
}

json_t* db_profiles(PGconn* db, const struct atlas_config* config)
{
    PGresult* result = query(db, config, "SELECT saved_providers($1,$2)", NULL, NULL, 0);
    json_t* profiles = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), 0, NULL) : NULL;

    PQclear(result);
    return profiles;
}

json_t* db_decisions(PGconn* db, const struct atlas_config* config)
{
    const char* sql = "SELECT coalesce(jsonb_object_agg(module,jsonb_build_object('version',version,"
                      "'enabled',enabled)), '{}') FROM module_decisions WHERE bot_id=$1 AND owner_id=$2";
    PGresult* result = query(db, config, sql, NULL, NULL, 0);
    json_t* decisions = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), 0, NULL) : NULL;
    PQclear(result);
    return decisions;
}

bool db_tool_begin(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                   const char* tool, const char* version, bool preview)
{
    const char* sql = "INSERT INTO tool_calls (job_id,tool,version,template_version,preview) "
                      "SELECT j.id,$5,$6,$6,$7 FROM jobs j JOIN updates u USING(bot_id,update_id) "
                      "JOIN topics t USING(bot_id,owner_id,topic_id) "
                      "WHERE j.bot_id=$1 AND u.owner_id=$2 AND j.id=$3 AND j.attempt=$4 "
                      "AND j.state='running' AND j.lease_until>now() "
                      "AND (u.event->>'kind'<>'automation' OR automation_input($1,$2,$3,$4) IS NOT NULL) "
                      "AND (u.event->>'kind'<>'callback' OR EXISTS (SELECT FROM buttons b "
                      "WHERE b.job_id=t.current_menu AND b.reserved_by=j.id AND b.expires_at>now())) "
                      "ON CONFLICT (job_id) DO NOTHING RETURNING 1";
    const char* args[] = {tool, version, preview ? "true" : "false"};
    PGresult* result = query(db, config, sql, job, args, 3);
    bool ok = one_row(result);
    PQclear(result);
    return ok;
}

json_t* db_input_context(const struct atlas_config* config, const json_t* event)
{
    char topic[21];
    PGconn* db = db_open();

    if (!db || !decimal(topic, json_integer_value(json_object_get(event, "topic_id"))))
    {
        PQfinish(db);
        return NULL;
    }

    const char* sql = "SELECT jsonb_build_object('active', NOT EXISTS(SELECT FROM buttons b "
                      "WHERE b.job_id=t.current_menu AND b.expires_at>now() "
                      "AND b.action IN ('select','keys','review','activate','custom','manual','address')) "
                      "AND EXISTS(SELECT FROM chat_profiles "
                      "WHERE bot_id=$1 AND owner_id=$2 AND profile<>'{}'::jsonb),'action',p.action,'id',p.job_id,'prefix',"
                      "CASE p.action WHEN 'rename_input' THEN 'имя ' WHEN 'name_input' THEN 'имя ' WHEN 'model_input' THEN 'модель ' "
                      "WHEN 'address_input' THEN 'адрес ' WHEN 'search_input' THEN 'найти ' "
                      "WHEN 'tool_argument' THEN 'текст ' END) "
                      "FROM (SELECT 1) x LEFT JOIN topics t ON t.bot_id=$1 AND t.owner_id=$2 "
                      "AND t.topic_id=$3 LEFT JOIN prompts p ON p.job_id=t.current_menu AND p.expires_at>now()";
    const char* args[] = {topic};
    PGresult* result = query(db, config, sql, NULL, args, 1);
    json_t* context = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), 0, NULL) : NULL;

    PQclear(result);
    PQfinish(db);
    return context;
}

bool db_defer(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    PGresult* result = query(db, config, "SELECT defer_callback($1,$2,$3,$4)", job, NULL, 0);
    bool ok = one_row(result);
    PQclear(result);
    return ok;
}

bool db_draft(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
              const char* method, json_t* payload)
{
    char* encoded = json_dumps(payload, JSON_COMPACT);

    if (!encoded)
    {
        return false;
    }

    const char* sql = "WITH owned AS (UPDATE jobs j SET draft_id=j.id FROM updates u "
                      "WHERE j.bot_id=$1 AND u.owner_id=$2 AND j.id=$3 AND j.attempt=$4 "
                      "AND j.bot_id=u.bot_id AND j.update_id=u.update_id AND j.state='running' "
                      "AND j.lease_until>now() RETURNING j.id) "
                      "INSERT INTO outbox(job_id,kind,payload,delivery_after) "
                      "SELECT id,$5,$6::jsonb,NULL FROM owned RETURNING id";
    const char* args[] = {method, encoded};
    PGresult* result = query(db, config, sql, job, args, 2);
    bool ok = one_row(result);

    PQclear(result);
    free(encoded);
    return ok;
}

bool db_deliver(PGconn* db, const struct atlas_config* config, bool fast)
{
    // Reserve non-idempotent sends as unknown before the network call. Only
    // an explicit rate limit permits another attempt after a remote send.
    bool remote = bot_api_remote();
    const char* sql = "WITH next AS (SELECT o.id FROM outbox o JOIN jobs j ON j.id=o.job_id "
                      "JOIN updates u USING (bot_id,update_id) WHERE j.bot_id=$1 AND u.owner_id=$2 "
                      "AND (o.kind=$3 OR ($3='local.sendMessage' AND o.kind IN ('local.sendPhoto','local.sendDocument')) "
                      "OR (o.kind='local.sendMessage' AND j.reason='status' AND u.event->>'text'='/status') "
                      "OR (o.kind='local.sendMessage' AND j.reason='walt_risk' AND u.event->>'kind'='walt_risk') "
                      "OR (o.kind='local.sendMessage' AND j.reason='walt_halt' AND u.event->>'text'='/walt halt')) "
                      "AND o.delivery_after<=now() AND o.delivery_attempts<5 "
                      "AND (u.event->>'initiative_event' IS DISTINCT FROM 'review' OR review_delivery_allowed(u)) "
                      "ORDER BY o.id LIMIT 1 FOR UPDATE OF o SKIP LOCKED), "
                      "reserved AS (UPDATE external_operations op SET state='unknown' FROM next, outbox x "
                      "WHERE $4::boolean AND x.id=next.id AND op.job_id=x.job_id AND op.operation=x.kind) "
                      "UPDATE outbox o SET delivery_after=CASE WHEN NOT $4 THEN now()+interval '20 seconds' END,"
                      "delivery_attempts=delivery_attempts+1 FROM next WHERE o.id=next.id "
                      "RETURNING o.id,o.job_id,o.payload,o.kind,"
                      "(SELECT filename FROM materials WHERE job_id=o.job_id AND expires_at>now()),"
                      "(SELECT content FROM materials WHERE job_id=o.job_id AND expires_at>now())";
    const char* args[] = {fast ? "local.answerCallbackQuery" : "local.sendMessage", remote ? "true" : "false"};
    PGresult* rows = query(db, config, sql, NULL, args, 2);

    if (!one_row(rows))
    {
        PQclear(rows);
        return false;
    }

    json_t* body = json_loads(PQgetvalue(rows, 0, 2), 0, NULL);
    const char* method = PQgetvalue(rows, 0, 3);
    if (!remote && json_object_set_new(body, "local_id", json_integer(strtoll(PQgetvalue(rows, 0, 1), NULL, 10))))
    {
        json_decref(body);
        body = NULL;
    }
    struct http_request request = {
        .url = !strcmp(method, "local.answerCallbackQuery") ? "http://emulator:8090/answerCallbackQuery" : "http://emulator:8090/sendMessage",
        .body = body,
    };
    struct http_response response = {0};
    unsigned char* upload = NULL;
    bool photo = !strcmp(method, "local.sendPhoto");
    bool attachment = photo || !strcmp(method, "local.sendDocument");
    if (attachment && !PQgetisnull(rows, 0, 5))
    {
        upload = PQunescapeBytea((const unsigned char*)PQgetvalue(rows, 0, 5), &request.file_size);
        request.url = photo ? "http://emulator:8090/sendPhoto" : "http://emulator:8090/sendDocument";
        request.file = upload;
        request.file_name = PQgetvalue(rows, 0, 4);
        request.file_field = photo ? "photo" : "document";
    }

    if (body && (!attachment || (upload && request.file_size)))
    {
        response = bot_api_call(method + strlen("local."), &request);
    }

    PQfreemem(upload);
    json_t* returned = json_object_get(response.body, "result");
    int64_t message_id = json_integer_value(json_object_get(returned, "message_id"));
    bool ack = !strcmp(method, "local.answerCallbackQuery");
    bool valid = remote ? (ack ? json_is_true(returned) : message_id > 0) : message_id == json_integer_value(json_object_get(body, "local_id"));
    bool success = valid && !response.transport_error && response.status == 200 && json_is_true(json_object_get(response.body, "ok"));
    db_connection_sample(db, config, "delivery", success ? DB_SAMPLE_OK : DB_SAMPLE_FAILED);

    json_int_t seconds = json_integer_value(json_object_get(json_object_get(response.body, "parameters"), "retry_after"));
    if (seconds <= 0 || seconds > 86400)
    {
        seconds = response.retry_after > 0 ? response.retry_after : 2;
    }
    bool refused = !response.transport_error && response.status >= 400 && response.status < 500 &&
                   json_is_false(json_object_get(response.body, "ok"));
    bool retry = !success && (!remote || (refused && response.status == 429));
    const char* state = success ? (remote ? "sent" : "simulated") : (refused ? "failed" : "unknown");
    char delay[21];
    char id[21];

    if (decimal(delay, seconds) && decimal(id, message_id))
    {
        const char* params[] = {PQgetvalue(rows, 0, 0), retry ? "true" : "false", delay, success ? id : NULL, state};
        const char* commit = "WITH sent AS (UPDATE outbox SET delivery_after=CASE WHEN $2::boolean AND delivery_attempts<5 "
                             "THEN now()+make_interval(secs=>$3::int) END "
                             "WHERE id=$1 RETURNING job_id,kind,delivery_attempts) "
                             "UPDATE external_operations op SET state=CASE WHEN NOT $2 THEN $5 "
                             "WHEN sent.delivery_attempts>=5 THEN 'failed' ELSE 'pending' END, "
                             "external_id=$4 FROM sent "
                             "WHERE op.job_id=sent.job_id AND op.operation=sent.kind";
        PGresult* done = PQexecParams(db, commit, 5, NULL, params, NULL, NULL, 0);
        success = success && done && PQresultStatus(done) == PGRES_COMMAND_OK;
        PQclear(done);
    }

    PQclear(rows);
    json_decref(response.body);
    json_decref(body);
    return success;
}

bool db_schedule_tick(PGconn* db, const struct atlas_config* config)
{
    const char* args[] = {config->queue_limit};
    PGresult* result = query(db, config, "SELECT schedule_tick($1,$2,now(),$3)", NULL, args, 1);
    bool ok = one_row(result);
    PQclear(result);
    return ok;
}

json_t* db_automation(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    PGresult* result = query(db, config, "SELECT automation_input($1,$2,$3,$4)", job, NULL, 0);
    json_t* definition = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), JSON_REJECT_DUPLICATES, NULL) : NULL;
    PQclear(result);
    return definition;
}

bool db_connection_allowed(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, const char* id)
{
    const char* sql = "SELECT 1 FROM jobs j JOIN updates u USING(bot_id,update_id) "
                      "LEFT JOIN mcp_connections c ON c.bot_id=j.bot_id AND c.owner_id=u.owner_id AND c.connection_id=$5 "
                      "WHERE j.bot_id=$1 AND u.owner_id=$2 AND j.id=$3 AND j.attempt=$4 AND j.state='running' "
                      "AND j.lease_until>now() AND COALESCE(c.enabled,true)";
    const char* args[] = {id};
    PGresult* result = query(db, config, sql, job, args, 1);
    bool allowed = one_row(result);
    PQclear(result);
    return allowed;
}

static json_t* job_step(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                        json_t* request, const char* sql)
{
    char* encoded = json_dumps(request, JSON_COMPACT);
    if (!encoded)
    {
        return NULL;
    }

    const char* args[] = {encoded};
    PGresult* result = query(db, config, sql, job, args, 1);
    json_t* reply = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), JSON_REJECT_DUPLICATES, NULL) : NULL;
    PQclear(result);
    free(encoded);
    return reply;
}

json_t* db_office(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request)
{
    return job_step(db, config, job, request, "SELECT office_step($1,$2,$3,$4,$5)");
}

json_t* db_publication(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request)
{
    if (bot_api_remote())
    {
        const char* sql = "SELECT telegram_publication($1,$2,$3,$4,$5,'draft')";
        if (bot_api_publishing())
        {
            sql = !strcmp(getenv("TELEGRAM_TRANSPORT"), "fixture") ? "SELECT telegram_publication($1,$2,$3,$4,$5,'fixture')" : "SELECT telegram_publication($1,$2,$3,$4,$5,'approval')";
        }
        return job_step(db, config, job, request, sql);
    }

    return job_step(db, config, job, request, "SELECT publication_step($1,$2,$3,$4,$5)");
}

json_t* db_learning(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    return job_step(db, config, job, job->selection, "SELECT learning_input($1,$2,$3,$4,$5)");
}

json_t* db_catalog(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    return job_step(db, config, job, job->selection, "SELECT catalog_request($1,$2,$3,$4,$5)");
}

json_t* db_signal(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    return job_step(db, config, job, job->selection, "SELECT signal_input($1,$2,$3,$4,$5)");
}
