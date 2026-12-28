#include "core/config.h"
#include "providers/budget.h"
#include "providers/local.h"
#include "providers/policy.h"
#include "providers/protocol.h"
#include "providers/tooken.h"

#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum
{
    MAX_PROBE_COST = 1000,
    STUDIO_MAX_INPUT = 1200,
    STUDIO_MAX_OUTPUT = 160
};

static json_t* active_profile(void)
{
    const char* values[] = {getenv("TELEGRAM_BOT_ID"), getenv("OWNER_TELEGRAM_ID")};
    int64_t id;
    if (!atlas_positive_id(values[0], &id) || !atlas_positive_id(values[1], &id))
    {
        return NULL;
    }

    const char* names[] = {"connect_timeout", "options", NULL};
    const char* settings[] = {"2", "-c statement_timeout=2500", NULL};
    PGconn* db = PQconnectdbParams(names, settings, 0);
    if (!db || PQstatus(db) != CONNECTION_OK)
    {
        PQfinish(db);
        return NULL;
    }

    PGresult* result = PQexecParams(db, "SELECT profile FROM chat_profiles WHERE bot_id=$1 AND owner_id=$2",
                                    2, NULL, values, NULL, NULL, 0);
    PQfinish(db);

    json_t* profile = NULL;
    if (result && PQresultStatus(result) == PGRES_TUPLES_OK && PQntuples(result) == 1)
    {
        profile = json_loads(PQgetvalue(result, 0, 0), JSON_REJECT_DUPLICATES, NULL);
    }

    PQclear(result);
    return profile;
}

static bool limit_probe(const json_t* profile, const char* text, json_int_t ceiling, struct provider_turn* turn)
{
    if (!tooken_chat_profile(profile) || !provider_permitted(profile))
    {
        return false;
    }

    json_t* body = protocol_request(profile, text, false, NULL, NULL);
    struct model_budget budget;
    bool ok = body && budget_prepare(&budget, profile, body);
    json_decref(body);

    if (!ok || budget.input_limit > STUDIO_MAX_INPUT || budget.output_limit > STUDIO_MAX_OUTPUT ||
        !budget.input_price || !budget.output_price)
    {
        return false;
    }

    // Subtract the excess as a pre-existing reservation. The provider replays
    // the same preflight on its own request and applies the stricter user cap.
    if (budget.max_cost > ceiling)
    {
        turn->spent_microusd = budget.max_cost - ceiling;
    }

    if (budget.token_limit > budget.input_limit + STUDIO_MAX_OUTPUT)
    {
        turn->spent_tokens = budget.token_limit - budget.input_limit - STUDIO_MAX_OUTPUT;
    }

    return budget_authorize(&budget, turn->spent_tokens, turn->spent_microusd) &&
           budget.output_limit > 0 && budget.output_limit <= STUDIO_MAX_OUTPUT &&
           budget_account(&budget, budget.input_limit, budget.output_limit);
}

static bool receive_letter(void* context, const char* text)
{
    char* letter = context;
    const char* white = " \r\n\t";
    text += strspn(text, white);
    if (*text >= 'A' && *text <= 'E' && !text[1 + strspn(text + 1, white)])
    {
        *letter = *text;
    }

    return true;
}

static int probe(const json_t* profile, const char* text, json_int_t ceiling)
{
    struct provider_turn turn = {.buffered = true};
    if (!limit_probe(profile, text, ceiling, &turn))
    {
        return 2;
    }

    char letter[2] = {0};
    struct http_request request = {.chunk = receive_letter, .context = letter};
    const char* error = provider_turn(profile, text, &request, &turn);
    json_decref(turn.call);

    if (error || turn.cost_microusd > ceiling || turn.input_tokens > STUDIO_MAX_INPUT || turn.output_tokens > STUDIO_MAX_OUTPUT)
    {
        return 3;
    }

    json_t* receipt = provider_usage(&turn);
    bool ok = receipt && !json_object_set_new(receipt, "answer", json_string(letter)) &&
              !json_dumpf(receipt, stdout, JSON_COMPACT);
    json_decref(receipt);
    return ok ? 0 : 3;
}

int main(int argc, char** argv)
{
    int64_t ceiling;
    if (argc != 2 || strcmp(argv[1], "--one-synthetic-request") ||
        !atlas_positive_id(getenv("ATLAS_STUDIO_PROBE_MICROUSD"), &ceiling) || ceiling > MAX_PROBE_COST ||
        !tooken_enabled() || !provider_direct())
    {
        return 2;
    }

    // Empty ATLAS_TURN_TOKENS normally delegates the answer length to the
    // provider. This process always needs a hard total and output limit.
    const char* tokens = getenv("ATLAS_TURN_TOKENS");
    if ((!tokens || !*tokens) && setenv("ATLAS_TURN_TOKENS", "1360", 1))
    {
        return 2;
    }

    char prompt[STUDIO_MAX_INPUT + 1];
    size_t count = fread(prompt, 1, sizeof(prompt), stdin);
    if (!count || count > STUDIO_MAX_INPUT || ferror(stdin) || memchr(prompt, 0, count))
    {
        return 2;
    }

    prompt[count] = 0;
    json_t* profile = active_profile();
    if (!profile || curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK)
    {
        json_decref(profile);
        return 2;
    }

    int status = probe(profile, prompt, ceiling);
    curl_global_cleanup();
    json_decref(profile);
    return status;
}
