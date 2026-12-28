#include "integrations/bot_api.h"
#include "integrations/markdown.h"
#include "storage/db.h"
#include "storage/video.h"
#include "integrations/http.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

PGconn* db_open(void)
{
    const char* names[] = {"connect_timeout", "options", "application_name", NULL};
    const char* studio = getenv("ATLAS_STUDIO");
    const char* options = studio && !strcmp(studio, "true")
                              ? "-c statement_timeout=2500 -c lock_timeout=1500 -c timezone=UTC -c atlas.studio=on"
                              : "-c statement_timeout=2500 -c lock_timeout=1500 -c timezone=UTC";
    const char* values[] = {"2", options, "atlas", NULL};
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

    PGresult* result = PQexec(db, "SELECT 1 FROM atlas_migrations HAVING max(version)=105 AND count(*)=105 AND min(version)=1");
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

static json_t* read_json(PGresult* result)
{
    json_t* data = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), JSON_REJECT_DUPLICATES, NULL) : NULL;
    PQclear(result);
    return data;
}

json_t* db_mcp_list(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, int offset)
{
    char page[21];
    if (!decimal(page, offset))
    {
        return NULL;
    }

    const char* transport = getenv("TELEGRAM_TRANSPORT");
    const char* args[] = {page, transport && !strcmp(transport, "direct") ? "true" : "false"};
    const char* sql = "SELECT jsonb_build_object('walt',EXISTS(SELECT FROM walt_executors e "
                      "JOIN pg_stat_activity a ON a.pid=e.pid AND a.backend_start=e.started_at "
                      "JOIN jobs j ON j.bot_id=e.bot_id JOIN updates u ON u.bot_id=j.bot_id AND u.update_id=j.update_id "
                      "WHERE e.bot_id=$1 AND e.owner_id=$2 AND j.id=$3 AND j.attempt=$4 "
                      "AND (NOT $6::boolean OR (e.transport='direct' AND e.ceiling IN ('readonly','confirm','auto'))) "
                      "AND e.connected_space=u.memory_id AND e.checked_at>now()-interval '10 seconds'),"
                      "'items',COALESCE((SELECT jsonb_agg(s) FROM (SELECT endpoint AS url,revision::text AS rev,enabled "
                      "FROM mcp_endpoints WHERE bot_id=$1 AND owner_id=$2 ORDER BY endpoint LIMIT 7 OFFSET $5) s),'[]'))";
    return read_json(query(db, config, sql, job, args, 2));
}

json_t* db_mcp_server(PGconn* db, const struct atlas_config* config, const char* url)
{
    const char* args[] = {url};
    const char* sql = "SELECT COALESCE((SELECT jsonb_build_object('url',endpoint,'rev',revision::text,"
                      "'catalog',catalog,'enabled',enabled,'locked',sealed IS NOT NULL) "
                      "FROM mcp_endpoints WHERE bot_id=$1 AND owner_id=$2 AND endpoint=$3),'{}')";
    return read_json(query(db, config, sql, NULL, args, 1));
}

bool db_mcp_current(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                    const char* url, const char* revision, bool invoke)
{
    const char* args[] = {url, revision, invoke ? "true" : "false"};
    const char* sql = "SELECT 1 FROM jobs j JOIN updates u USING(bot_id,update_id) JOIN topics t USING(bot_id,owner_id,topic_id) "
                      "LEFT JOIN mcp_endpoints e ON e.bot_id=$1 AND e.owner_id=$2 AND e.endpoint=$5 "
                      "WHERE j.bot_id=$1 AND u.owner_id=$2 AND j.id=$3 AND j.attempt=$4 AND j.state='running' AND j.lease_until>now() "
                      "AND e.revision IS NOT DISTINCT FROM $6::bigint AND (NOT $7::boolean OR e.enabled) AND ("
                      "EXISTS (SELECT FROM buttons b WHERE b.job_id=t.current_menu AND b.reserved_by=j.id "
                      "AND b.used_at IS NULL AND b.expires_at>now() AND b.selection->>'url'=$5) OR "
                      "EXISTS (SELECT FROM prompts p WHERE p.job_id=t.current_menu AND p.job_id=(u.event->>'prompt_id')::bigint "
                      "AND p.expires_at>now() AND (p.selection->>'url'=$5 OR (p.action='mcp_url' AND u.event->>'text'=$5))))";
    PGresult* result = query(db, config, sql, job, args, 3);
    bool ok = one_row(result);
    PQclear(result);
    return ok;
}

PGresult* db_mcp_cipher(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                        const char* url, bool pending)
{
    char bot[21], owner[21], id[21];
    if (!decimal(bot, config->bot_id) || !decimal(owner, config->owner_id) || !decimal(id, job->id))
    {
        return NULL;
    }
    const char* args[] = {bot, owner, id, url};
    const char* saved = "SELECT sealed FROM mcp_endpoints WHERE bot_id=$1 AND owner_id=$2 AND revision=$3 AND endpoint=$4";
    const char* staged = "SELECT k.sealed FROM jobs j JOIN updates u USING(bot_id,update_id) "
                         "JOIN mcp_pending k ON k.prompt_id=(u.event->>'prompt_id')::bigint AND k.update_id=u.update_id "
                         "JOIN prompts p ON p.job_id=k.prompt_id WHERE j.bot_id=$1 AND u.owner_id=$2 AND j.id=$3 "
                         "AND p.selection->>'url'=$4 AND p.expires_at>now()";
    if (!strcmp(job->action, "mcp_complete"))
    {
        staged = "SELECT sealed FROM mcp_logins WHERE bot_id=$1 AND owner_id=$2 AND consumed_by=$3 "
                 "AND endpoint=$4 AND expires_at>clock_timestamp()";
    }
    if (!pending)
    {
        args[2] = json_string_value(json_object_get(job->selection, "rev"));
    }

    PGresult* result = PQexecParams(db, pending ? staged : saved, 4, NULL, args, NULL, NULL, 1);
    if (!one_row(result) || PQgetisnull(result, 0, 0))
    {
        PQclear(result);
        return NULL;
    }
    return result;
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
    const char* enabled = getenv("ENABLE_MARKET_DEMO");
    const char* mode = getenv("ATLAS_MARKET_TRANSPORT");
    const char* source = "отключён";
    bool direct = mode && !strcmp(mode, "direct");
    if (direct)
    {
        source = "Binance Spot · публичные данные";
    }
    else if ((!enabled || !strcmp(enabled, "true")) && (!mode || !strcmp(mode, "fixture")))
    {
        source = "демо · синтетические данные";
    }
    const char* transport = getenv("TELEGRAM_TRANSPORT");
    const char* test = getenv("ATLAS_TEST_ASSISTANT");
    bool personal = (transport && !strcmp(transport, "direct")) || (test && !strcmp(test, "1"));
    if (personal)
    {
        source = direct ? "Wallet MCP · Walt и Binance Spot · публичные данные" : "Wallet MCP · Walt";
    }
    const char* args[] = {source};
    const char* sql = personal ? "SELECT finish_private_status($1,$2,$3,$4,$5)"
                               : "SELECT finish_status($1,$2,$3,$4,$5)";
    PGresult* result = query(db, config, sql, job, args, 1);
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
    const char* transport = getenv("TELEGRAM_TRANSPORT");
    const char* sql = bot_api_remote() ? "SELECT telegram_enqueue($1,$2,$3,$4)" : "SELECT enqueue($1,$2,$3,$4)";
    if (transport && !strcmp(transport, "direct"))
    {
        sql = "SELECT private_telegram_enqueue($1,$2,$3,$4)";
    }

    if (json_object_get(event, "channel_sample"))
    {
        sql = transport && !strcmp(transport, "direct")
                  ? "SELECT channel_intake($1,$2,$3,$4,true)"
                  : "SELECT channel_intake($1,$2,$3,$4,false)";
    }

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
    const char* sql = "SELECT * FROM claim_with_context($1,$2,$3,$4,$5)";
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
    job->task_profiles = json_loads(PQgetvalue(result, 0, 7), 0, NULL);
    PQclear(result);

    if (!job->event || !job->selection || !job->profile || !job->task_profiles)
    {
        db_job_free(job);
        return -1;
    }

    return 1;
}

void db_job_free(struct atlas_job* job)
{
    json_decref(job->task_profiles);
    json_decref(job->profile);
    json_decref(job->selection);
    json_decref(job->event);
}

bool db_renew(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    // A worker waiting on a model does not return to its idle heartbeat loop.
    // Refresh only its own session, and only while it still owns the job.
    const char* sql = "WITH renewed AS (UPDATE jobs j SET lease_until=now()+make_interval(secs=>$5::int) "
                      "FROM updates u WHERE j.bot_id=$1 AND u.owner_id=$2 AND j.id=$3 "
                      "AND j.attempt=$4 AND j.state='running' AND j.lease_until>now() "
                      "AND j.bot_id=u.bot_id AND j.update_id=u.update_id RETURNING 1), "
                      "pulse AS (UPDATE worker_heartbeats SET checked_at=now() FROM renewed "
                      "WHERE bot_id=$1 AND owner_id=$2 AND pid=pg_backend_pid() "
                      "AND checked_at<now()-interval '2 seconds' "
                      "AND started_at=(SELECT backend_start FROM pg_stat_activity WHERE pid=pg_backend_pid())) "
                      "SELECT * FROM renewed";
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

json_t* db_dialog_transition(PGconn* db, const struct atlas_config* config, const struct atlas_job* job,
                             const char* phase, json_t* data)
{
    char* encoded = data ? json_dumps(data, JSON_COMPACT) : NULL;
    if (data && !encoded)
    {
        return NULL;
    }

    const char* args[] = {phase, encoded};
    PGresult* result = query(db, config, "SELECT dialog_transition($1,$2,$3,$4,$5,$6)", job, args, 2);
    json_t* state = one_row(result) ? json_loads(PQgetvalue(result, 0, 0), 0, NULL) : NULL;
    PQclear(result);
    free(encoded);
    return state;
}

int db_model_begin(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    const char* sql = "INSERT INTO model_usage(job_id,attempt) SELECT j.id,j.attempt FROM jobs j "
                      "JOIN updates u USING(bot_id,update_id) WHERE j.bot_id=$1 AND u.owner_id=$2 "
                      "AND j.id=$3 AND j.attempt=$4 AND j.state='running' AND j.lease_until>now() "
                      "ON CONFLICT DO NOTHING RETURNING job_id";
    if (json_object_get(job->event, "file_id"))
    {
        // Check the whole album again after local preparation and before
        // reserving the one allowed provider request.
        sql = "INSERT INTO model_usage(job_id,attempt) SELECT $3::bigint,$4::integer "
              "WHERE attachment_model_allowed($1,$2,$3,$4) "
              "ON CONFLICT DO NOTHING RETURNING job_id";
    }
    else if (json_object_get(job->event, "assistant_usage"))
    {
        sql = "UPDATE model_usage r SET assistant_followup=true,attempt=j.attempt "
              "FROM jobs j JOIN updates u USING(bot_id,update_id) WHERE j.bot_id=$1 AND u.owner_id=$2 "
              "AND j.id=$3 AND j.attempt=$4 AND j.state='running' AND j.lease_until>now() "
              "AND r.job_id=j.id AND NOT r.assistant_followup AND u.event ? 'assistant_usage' "
              "AND u.event->>'assistant_action' IN ('course','lesson','quiz','lesson_shorter','lesson_simpler','news',"
              "'photo_post','draw','redraw','author_column','editorial_pick') "
              "RETURNING r.job_id";
    }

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

json_t* db_generated_image(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    PGresult* result = query(db, config, "SELECT generated_image($1,$2,$3,$4)", job, NULL, 0);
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

    const char* sql = "SELECT jsonb_build_object('profile',c.profile<>'{}'::jsonb,"
                      "'active', NOT EXISTS(SELECT FROM buttons b "
                      "WHERE b.job_id=t.current_menu AND b.expires_at>now() "
                      "AND b.action IN ('select','keys','review','activate','custom','manual','address')) "
                      "AND COALESCE(c.profile<>'{}'::jsonb,false),'action',p.action,'id',p.job_id,"
                      "'endpoint',CASE WHEN p.action='mcp_key' THEN p.selection->>'url' END,'prefix',"
                      "CASE p.action WHEN 'rename_input' THEN 'имя ' WHEN 'name_input' THEN 'имя ' WHEN 'model_input' THEN 'модель ' "
                      "WHEN 'address_input' THEN 'адрес ' WHEN 'search_input' THEN 'найти ' "
                      "WHEN 'tool_argument' THEN 'текст ' WHEN 'dialog_argument' THEN 'ответ ' "
                      "WHEN 'learn_zone' THEN 'пояс ' END) "
                      "FROM (SELECT 1) x LEFT JOIN topics t ON t.bot_id=$1 AND t.owner_id=$2 "
                      "AND t.topic_id=$3 LEFT JOIN prompts p ON p.job_id=t.current_menu AND p.expires_at>now() "
                      "LEFT JOIN chat_profiles c ON c.bot_id=$1 AND c.owner_id=$2";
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

static bool finish_message_part(PGconn* db, const char* part, int end, bool last,
                                const char* state, const char* receipt, const char* delay, const json_t* ranges)
{
    char position[21];
    if (!decimal(position, end))
    {
        return false;
    }

    char* encoded = receipt && ranges ? json_dumps(ranges, JSON_COMPACT) : NULL;
    const char* params[] = {part, position, last ? "true" : "false", state, receipt, delay, encoded};
    PGresult* result = PQexecParams(db, "SELECT telegram_finish_part($1,$2,$3,$4,$5,$6,$7)",
                                    7, NULL, params, NULL, NULL, 0);
    free(encoded);
    bool ok = one_row(result) && !strcmp(PQgetvalue(result, 0, 0), "t");
    PQclear(result);
    return ok;
}

bool db_deliver(PGconn* db, const struct atlas_config* config, bool fast)
{
    // Reserve non-idempotent sends as unknown before the network call.
    // A missing receipt never authorizes another send after dispatch.
    bool remote = bot_api_remote();
    const char* sql = "WITH next AS (SELECT o.id,u.event->>'kind' IN ('walt_connected','walt_login_failed') AS login,"
                      "u.event->>'kind'='callback' AND EXISTS (SELECT FROM channel_deliveries d WHERE d.job_id=j.id "
                      "AND d.state='sent' AND d.confirmed_by IS NULL) AS publication,"
                      "o.kind='local.sendMessage' AND telegram_long_text(o.payload->>'text') AS multipart "
                      "FROM outbox o JOIN jobs j ON j.id=o.job_id "
                      "JOIN updates u USING (bot_id,update_id) WHERE j.bot_id=$1 AND u.owner_id=$2 "
                      "AND (o.kind=$3 OR ($3='local.sendMessage' AND o.kind IN ('local.sendPhoto','local.sendDocument','local.sendVideo')) "
                      "OR ($3='local.sendMessage' AND o.kind='local.sendMessageDraft' AND j.state='running' "
                      "AND j.lease_until>now() AND j.draft_id=j.id AND EXISTS (SELECT FROM walt_requests r "
                      "WHERE r.job_id=j.id AND r.attempt=j.attempt AND r.started AND r.proposal->>'op'='signal')) "
                      "OR (o.kind='local.sendMessage' AND j.reason='status' AND u.event->>'text'='/status') "
                      "OR (o.kind='local.sendMessage' AND j.reason='walt_risk' AND u.event->>'kind'='walt_risk') "
                      "OR (o.kind='local.sendMessage' AND u.event->>'kind' IN ('walt_connected','walt_login_failed')) "
                      "OR (o.kind='local.sendMessage' AND j.reason='walt_halt' AND u.event->>'text'='/walt halt')) "
                      "AND o.delivery_after<=now() AND o.delivery_attempts<5 "
                      "AND (NOT (o.payload ? 'studio') OR EXISTS (SELECT FROM external_operations video "
                      "WHERE video.job_id=o.job_id AND video.operation=o.kind AND video.state='pending')) "
                      "AND (u.event->>'initiative_event' IS DISTINCT FROM 'review' OR review_delivery_allowed(u)) "
                      "AND (u.event->>'kind' IS DISTINCT FROM 'market_news_scan' OR market_news_delivery_allowed(u)) "
                      "AND (COALESCE(u.event->>'kind','') NOT IN ('walt_connected','walt_login_failed') OR walt_connection_current(u)) "
                      "ORDER BY o.id LIMIT 1 FOR UPDATE OF o SKIP LOCKED), "
                      "reserved AS (UPDATE external_operations op SET state='unknown' FROM next, outbox x "
                      "WHERE ($4::boolean OR x.payload ? 'studio') AND x.id=next.id AND op.job_id=x.job_id AND op.operation=x.kind) "
                      "UPDATE outbox o SET delivery_after=CASE WHEN NOT $4 AND NOT (o.payload ? 'studio') AND o.kind<>'local.sendMessageDraft' "
                      "THEN now()+interval '20 seconds' END,"
                      "delivery_attempts=delivery_attempts+1 FROM next WHERE o.id=next.id "
                      "RETURNING o.id,o.job_id,o.payload,o.kind,"
                      "(SELECT filename FROM materials WHERE job_id=o.job_id AND expires_at>now()),"
                      "(SELECT content FROM materials WHERE job_id=o.job_id AND expires_at>now()),"
                      "o.kind='local.sendPhoto' AND EXISTS (SELECT FROM materials m JOIN post_versions p "
                      "ON p.space_id=m.space_id AND p.caption=m.caption WHERE m.job_id=o.job_id AND p.send_format IS NULL),"
                      "CASE WHEN $4::boolean AND o.kind='local.sendMessage' AND NOT next.multipart "
                      "THEN telegram_menu_target(o.id,o.job_id,o.delivery_attempts) END,next.login,"
                      "(SELECT a.message_id FROM telegram_menu_edits a WHERE a.outbox_id=o.id "
                      "AND a.attempt<o.delivery_attempts AND a.state='unknown' ORDER BY a.attempt LIMIT 1),"
                      "o.message_offset,CASE WHEN next.multipart THEN "
                      "telegram_reserve_part(o.id,o.message_offset,o.delivery_attempts) END,"
                      "next.publication,o.delivery_attempts";
    const char* args[] = {fast ? "local.answerCallbackQuery" : "local.sendMessage", remote ? "true" : "false"};
    PGresult* rows = query(db, config, sql, NULL, args, 2);

    if (!one_row(rows))
    {
        PQclear(rows);
        return false;
    }

    json_t* body = json_loads(PQgetvalue(rows, 0, 2), 0, NULL);
    const char* method = PQgetvalue(rows, 0, 3);
    if (!strcmp(method, "local.sendMessageDraft"))
    {
        // A transient update may be skipped. Never retry after its phase ends.
        if (body)
        {
            struct http_request draft = {.url = "http://emulator:8090/sendMessageDraft", .body = body};
            struct http_response status = bot_api_call("sendMessageDraft", &draft);
            json_decref(status.body);
            json_decref(body);
        }
        PQclear(rows);
        return true;
    }

    // Keep Telegram's preview crawler away from single-use consent links.
    const char* text = json_string_value(json_object_get(body, "text"));
    if (remote && !strcmp(method, "local.sendMessage") && text && strstr(text, "code_challenge=") &&
        json_object_set_new(body, "link_preview_options", json_pack("{s:b}", "is_disabled", 1)))
    {
        json_decref(body);
        body = NULL;
    }

    if (!json_integer_value(json_object_get(body, "message_thread_id")))
    {
        json_object_del(body, "message_thread_id");
    }

    const char* part = PQgetisnull(rows, 0, 11) ? NULL : PQgetvalue(rows, 0, 11);
    int end = 0;
    bool last = true;
    json_t* ranges = NULL;
    if (part && !telegram_message_part(body, (int)strtol(PQgetvalue(rows, 0, 10), NULL, 10), &end, &last, &ranges))
    {
        json_decref(body);
        body = NULL;
    }
    // The last message owns the buttons and the original local receipt.
    const char* local_id = last ? PQgetvalue(rows, 0, 1) : part;
    if (!remote && json_object_set_new(body, "local_id", json_integer(strtoll(local_id, NULL, 10))))
    {
        json_decref(body);
        body = NULL;
    }
    struct http_request request = {
        .url = !strcmp(method, "local.answerCallbackQuery") ? "http://emulator:8090/answerCallbackQuery" : "http://emulator:8090/sendMessage",
        .body = body,
        .literal_caption = part != NULL,
    };
    struct http_response response = {0};
    unsigned char* upload = NULL;
    bool photo = !strcmp(method, "local.sendPhoto");
    bool document = !strcmp(method, "local.sendDocument");
    bool video = !strcmp(method, "local.sendVideo") || (document && json_object_get(body, "studio"));
    bool attachment = photo || document;
    if (!video && attachment && !PQgetisnull(rows, 0, 5))
    {
        upload = PQunescapeBytea((const unsigned char*)PQgetvalue(rows, 0, 5), &request.file_size);
        request.url = photo ? "http://emulator:8090/sendPhoto" : "http://emulator:8090/sendDocument";
        request.file = upload;
        request.file_name = PQgetvalue(rows, 0, 4);
        request.file_field = photo ? "photo" : "document";
        request.literal_caption = !strcmp(PQgetvalue(rows, 0, 6), "t");
    }

    json_int_t target = strtoll(PQgetvalue(rows, 0, 7), NULL, 10);
    bool login = !strcmp(PQgetvalue(rows, 0, 8), "t");
    json_int_t previous = strtoll(PQgetvalue(rows, 0, 9), NULL, 10);
    bool publication = !strcmp(PQgetvalue(rows, 0, 12), "t");
    bool first_attempt = !strcmp(PQgetvalue(rows, 0, 13), "1");
    enum bot_api_edit edit = BOT_API_EDIT_REQUESTED;
    if (video)
    {
        request.url = document ? "http://emulator:8090/sendDocument" : "http://emulator:8090/sendVideo";
        response.invalid = true;
        if (json_integer_value(json_object_get(body, "chat_id")) == config->owner_id)
        {
            response = db_video_send(db, config->bot_id, PQgetvalue(rows, 0, 1),
                                     json_object_get(body, "studio"), &request, document);
        }
    }
    else if (body && target > 0 && (!previous || target == previous))
    {
        if (!publication || !json_object_set_new(body, "reply_markup", json_pack("{s:[]}", "inline_keyboard")))
        {
            response = bot_api_edit_text(&request, target, !previous, &edit);
        }
    }
    else if (!previous && body && (!attachment || (upload && request.file_size)))
    {
        response = bot_api_call(method + strlen("local."), &request);
    }

    PQfreemem(upload);
    json_t* returned = json_object_get(response.body, "result");
    int64_t message_id = json_integer_value(json_object_get(returned, "message_id"));
    bool ack = !strcmp(method, "local.answerCallbackQuery");
    bool valid = remote ? (ack ? json_is_true(returned) : message_id > 0) : message_id == json_integer_value(json_object_get(body, "local_id"));
    if (target > 0 && edit == BOT_API_EDIT_REQUESTED)
    {
        json_t* chat = json_object_get(returned, "chat");
        valid = message_id == target && (!chat || json_equal(json_object_get(chat, "id"), json_object_get(body, "chat_id")));
    }

    bool success = valid && !response.invalid && !response.transport_error &&
                   response.status == 200 && json_is_true(json_object_get(response.body, "ok"));
    if (edit == BOT_API_EDIT_UNCHANGED)
    {
        message_id = target;
        success = true;
    }
    db_connection_sample(db, config, "delivery", success ? DB_SAMPLE_OK : DB_SAMPLE_FAILED);

    json_int_t seconds = json_integer_value(json_object_get(json_object_get(response.body, "parameters"), "retry_after"));
    if (seconds <= 0 || seconds > 86400)
    {
        seconds = response.retry_after > 0 ? response.retry_after : 2;
    }
    bool refused = !response.transport_error && response.status >= 400 && response.status < 500 &&
                   json_is_false(json_object_get(response.body, "ok"));
    if (video)
    {
        refused = (response.invalid && !response.status && !response.transport_error) ||
                  (refused && !response.invalid && !json_object_get(response.body, "result") &&
                   json_integer_value(json_object_get(response.body, "error_code")) == response.status);
    }
    // A card can fail during the TLS handshake before Telegram sees a byte.
    // Never replay an edit, publication, partial message or ambiguous upload.
    bool unsent = remote && first_attempt && !target && !previous && !part && !publication &&
                  json_integer_value(json_object_get(body, "chat_id")) == config->owner_id &&
                  (photo || !strcmp(method, "local.sendMessage")) && bot_api_unsent(&response);
    bool retry = !success && ((!remote && !video) || unsent || (refused && response.status == 429 && !(publication && previous)));
    // Retry an uncertain receipt edit once, on exactly the original message.
    bool repeat_edit = (login || publication) && !previous && target > 0 && edit == BOT_API_EDIT_REQUESTED &&
                       !success && !refused && (response.transport_error || response.status >= 500);
    const char* state = success ? (remote ? "sent" : "simulated") : (refused ? "failed" : "unknown");
    if (remote && !success && !ack && !refused)
    {
        fprintf(stderr, "{\"service\":\"worker\",\"event\":\"private_delivery\",\"http_status\":%ld,"
                        "\"curl_code\":%d,\"edit\":%s,\"retry\":%s}\n",
                response.status, response.transport_error, target && edit != BOT_API_EDIT_FALLBACK ? "true" : "false",
                retry || repeat_edit ? "true" : "false");
    }

    char delay[21];
    char id[21];

    if (!decimal(delay, seconds) || !decimal(id, message_id))
    {
        success = false;
    }
    else if (part)
    {
        bool recorded = finish_message_part(db, part, end, last, state, success ? id : NULL, retry ? delay : NULL, ranges);
        success = success && recorded;
    }
    else
    {
        const char* edit_state = retry ? "retry" : state;
        if (edit == BOT_API_EDIT_FALLBACK)
        {
            edit_state = "fallback";
        }
        else if (edit == BOT_API_EDIT_UNCHANGED)
        {
            edit_state = "unchanged";
        }

        const char* params[] = {PQgetvalue(rows, 0, 0), retry ? "true" : "false", delay, success ? id : NULL,
                                state, edit_state, repeat_edit ? "true" : "false"};
        const char* commit = "WITH sent AS (UPDATE outbox SET delivery_after=CASE WHEN ($2::boolean OR $7::boolean) AND delivery_attempts<5 "
                             "THEN now()+make_interval(secs=>$3::int) END "
                             "WHERE id=$1 RETURNING job_id,kind,delivery_attempts), "
                             "edited AS (UPDATE telegram_menu_edits a SET state=$6 FROM sent "
                             "WHERE a.outbox_id=$1 AND a.attempt=sent.delivery_attempts) "
                             "UPDATE external_operations op SET state=CASE WHEN NOT $2 THEN $5 "
                             "WHEN sent.delivery_attempts>=5 THEN 'failed' ELSE 'pending' END, "
                             "external_id=$4 FROM sent "
                             "WHERE op.job_id=sent.job_id AND op.operation=sent.kind";
        PGresult* done = PQexecParams(db, commit, 7, NULL, params, NULL, NULL, 0);
        success = success && done && PQresultStatus(done) == PGRES_COMMAND_OK;
        PQclear(done);
    }

    json_decref(ranges);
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

json_t* db_market_news(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request)
{
    return job_step(db, config, job, request, "SELECT market_news_step($1,$2,$3,$4,$5)");
}

json_t* db_assistant_context(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    return read_json(query(db, config, "SELECT assistant_context($1,$2,$3,$4)", job, NULL, 0));
}

json_t* db_channel_visual(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request)
{
    return job_step(db, config, job, request, "SELECT channel_visual($1,$2,$3,$4,$5)");
}

json_t* db_assistant_decide(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request)
{
    if (json_object_set_new(request, "button_ttl", json_string(config->button_ttl)))
    {
        return NULL;
    }

    return job_step(db, config, job, request, "SELECT assistant_decide($1,$2,$3,$4,$5)");
}

json_t* db_publication(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* request)
{
    const char* test = getenv("ATLAS_TEST_ASSISTANT");
    if (!bot_api_remote() && test && !strcmp(test, "1"))
    {
        return job_step(db, config, job, request, "SELECT telegram_publication($1,$2,$3,$4,$5,'fixture')");
    }

    if (bot_api_remote())
    {
        const char* sql = "SELECT telegram_publication($1,$2,$3,$4,$5,'draft')";
        if (bot_api_publishing())
        {
            bool fixture = !strcmp(getenv("TELEGRAM_TRANSPORT"), "fixture");
            if (!strcmp(getenv("PUBLISH_MODE"), "auto"))
            {
                sql = fixture ? "SELECT telegram_publication($1,$2,$3,$4,$5,'fixture_auto')"
                              : "SELECT telegram_publication($1,$2,$3,$4,$5,'auto')";
            }
            else
            {
                sql = fixture ? "SELECT telegram_publication($1,$2,$3,$4,$5,'fixture')"
                              : "SELECT telegram_publication($1,$2,$3,$4,$5,'approval')";
            }
        }
        return job_step(db, config, job, request, sql);
    }

    return job_step(db, config, job, request, "SELECT publication_step($1,$2,$3,$4,$5)");
}

json_t* db_project_summary(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* input)
{
    return job_step(db, config, job, input, "SELECT project_summary($1,$2,$3,$4,$5)");
}

json_t* db_assignment(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* lesson)
{
    return job_step(db, config, job, lesson, "SELECT prepare_assignment($1,$2,$3,$4,$5)");
}

json_t* db_learning(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    return job_step(db, config, job, job->selection, "SELECT learning_request($1,$2,$3,$4,$5)");
}

json_t* db_catalog(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    return job_step(db, config, job, job->selection, "SELECT catalog_request($1,$2,$3,$4,$5)");
}

json_t* db_signal(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    return job_step(db, config, job, job->selection, "SELECT signal_input($1,$2,$3,$4,$5)");
}

bool db_studio_audio_allowed(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    PGresult* result = query(db, config, "SELECT 1 WHERE studio_audio_target($1,$2,$3,$4) IS NOT NULL", job, NULL, 0);
    bool ok = one_row(result);
    PQclear(result);
    return ok;
}

PGresult* db_studio_audio(PGconn* db, const struct atlas_config* config, const char* artifact)
{
    char bot[21], owner[21];
    if (!decimal(bot, config->bot_id) || !decimal(owner, config->owner_id))
    {
        return NULL;
    }

    const char* args[] = {bot, owner, artifact};
    const char* sql = "SELECT a.pcm FROM studio_renders r JOIN studio_versions v ON v.id=r.version_id "
                      "JOIN studio_current p ON p.id=v.project_id JOIN studio_tracks a ON a.project_id=p.id "
                      "AND a.digest=v.brief->>'owner_sha256' WHERE (p.bot_id,p.owner_id)=($1,$2) "
                      "AND r.artifact=$3 AND r.state='planning' AND r.lease_until>now() AND v.expires_at>now()";
    PGresult* result = PQexecParams(db, sql, 3, NULL, args, NULL, NULL, 1);
    if (!one_row(result) || !PQgetlength(result, 0, 0) || PQgetlength(result, 0, 0) > 960000)
    {
        PQclear(result);
        return NULL;
    }

    return result;
}

json_t* db_studio_take(PGconn* db, const struct atlas_config* config)
{
    const char* limit = getenv("ATLAS_STUDIO_TELEGRAM_BYTES");
    const char* args[] = {limit && *limit ? limit : "45000000"};
    return read_json(query(db, config, "SELECT studio_take($1,$2,$3)", NULL, args, 1));
}

static bool studio_update(PGconn* db, const struct atlas_config* config, const char* artifact, json_t* data, const char* sql)
{
    char* encoded = data ? json_dumps(data, JSON_COMPACT) : NULL;
    if (data && !encoded)
    {
        return false;
    }

    const char* args[] = {artifact, encoded};
    PGresult* result = query(db, config, sql, NULL, args, 2);
    bool ok = one_row(result) && !strcmp(PQgetvalue(result, 0, 0), "t");

    PQclear(result);
    free(encoded);
    return ok;
}

bool db_studio_pulse(PGconn* db, const struct atlas_config* config, const char* artifact, json_t* progress)
{
    return studio_update(db, config, artifact, progress, "SELECT studio_pulse($1,$2,$3,$4)");
}

bool db_studio_done(PGconn* db, const struct atlas_config* config, const char* artifact, json_t* result)
{
    return studio_update(db, config, artifact, result, "SELECT studio_done($1,$2,$3,$4)");
}

json_t* db_studio_reserve(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* target)
{
    return job_step(db, config, job, target, "SELECT studio_reserve($1,$2,$3,$4,$5)");
}

bool db_studio_authorized(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    PGresult* result = query(db, config, "SELECT 1 WHERE studio_authorized($1,$2,$3,$4)", job, NULL, 0);
    bool ok = one_row(result);
    PQclear(result);
    return ok;
}

bool db_studio_receipt(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, json_t* result)
{
    json_t* reply = job_step(db, config, job, result, "SELECT studio_receipt($1,$2,$3,$4,$5)");
    bool ok = reply && db_finish(db, config, job, reply);
    json_decref(reply);
    return ok;
}
