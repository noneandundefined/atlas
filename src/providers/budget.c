#include "providers/budget.h"
#include "providers/local.h"
#include "providers/policy.h"

#include <stdlib.h>
#include <string.h>

static bool limit(const char* key, json_int_t fallback, json_int_t* result)
{
    const char* text = getenv(key);
    if (!text || !*text)
    {
        *result = fallback;
        return true;
    }

    if (strlen(text) > 10 || strspn(text, "0123456789") != strlen(text))
    {
        return false;
    }

    *result = strtoll(text, NULL, 10);
    return true;
}

static bool price(json_t* entry, const char* key, json_int_t* value)
{
    json_t* rate = json_object_get(entry, key);
    if (!json_is_integer(rate) || json_integer_value(rate) < 0 || json_integer_value(rate) > 1000000000)
    {
        return false;
    }

    *value = json_integer_value(rate);
    return true;
}

const char* budget_media(const json_t* profile, const char* model, const char* rate, json_int_t spent, json_int_t* cost)
{
    *cost = 0;
    if (!provider_direct() || json_is_true(json_object_get(profile, "local")))
    {
        return NULL;
    }

    json_int_t ceiling;
    if (!limit("ATLAS_TURN_MICROUSD", 0, &ceiling) || !ceiling)
    {
        return "disabled_budget";
    }

    const char* file = getenv("ATLAS_MODEL_PRICES");
    json_t* rates = file && *file ? json_load_file(file, JSON_REJECT_DUPLICATES, NULL) : NULL;
    const char* error = "tariff";
    size_t i;
    json_t* entry;
    json_array_foreach(rates, i, entry)
    {
        if (!strcmp(model, json_text(entry, "model")) &&
            !strcmp(json_text(profile, "base_url"), json_text(entry, "base_url")) &&
            price(entry, rate, cost) && *cost > 0)
        {
            error = spent >= 0 && *cost <= ceiling - spent ? NULL : "budget";
            break;
        }
    }
    json_decref(rates);
    return error;
}

static bool prices(struct model_budget* budget, const json_t* profile)
{
    if (!provider_direct() || json_is_true(json_object_get(profile, "local")))
    {
        return true;
    }

    const char* file = getenv("ATLAS_MODEL_PRICES");
    json_t* rates = file && *file ? json_load_file(file, JSON_REJECT_DUPLICATES, NULL) : NULL;
    bool matched = false;
    size_t i;
    json_t* entry;
    json_array_foreach(rates, i, entry)
    {
        if (!strcmp(json_text(profile, "model"), json_text(entry, "model")) &&
            !strcmp(json_text(profile, "base_url"), json_text(entry, "base_url")))
        {
            matched = price(entry, "input_microusd_per_1000", &budget->input_price) &&
                      price(entry, "output_microusd_per_1000", &budget->output_price);
            budget->rate_estimated = json_is_true(json_object_get(entry, "estimated"));
            break;
        }
    }

    json_decref(rates);
    return matched;
}

bool budget_account(struct model_budget* budget, json_int_t input, json_int_t output)
{
    budget->estimated = budget->rate_estimated || !input || !output;
    if (!input)
    {
        input = budget->input_limit;
    }

    if (!output)
    {
        output = budget->output_limit;
    }

    // Bound all factors before multiplication. Round up once to integer micro-USD.
    if (input < 0 || output < 0 || input > 1000000 || output > 1000000)
    {
        return false;
    }

    budget->cost = (input * budget->input_price + output * budget->output_price + 999) / 1000;
    return output <= budget->output_limit && input + output <= budget->token_limit &&
           budget->cost <= budget->max_cost;
}

bool budget_prepare(struct model_budget* budget, const json_t* profile, const json_t* body)
{
    *budget = (struct model_budget){0};
    size_t bytes = json_dumpb(body, NULL, 0, JSON_COMPACT);
    if (!bytes || bytes > 256 * 1024 ||
        !limit("ATLAS_TURN_TOKENS", 32768, &budget->token_limit) ||
        !limit("ATLAS_TURN_MICROUSD", 0, &budget->max_cost))
    {
        return false;
    }

    if (!prices(budget, profile))
    {
        budget->missing_rate = true;
        return false;
    }

    if (!budget->max_cost && (budget->input_price || budget->output_price))
    {
        budget->disabled = true;
        return false;
    }

    // Use request bytes plus framing as a conservative preflight estimate.
    budget->input_limit = (json_int_t)bytes + 128;
    budget->output_limit = json_integer_value(json_object_get(profile, "max_tokens"));
    if (!budget->output_limit)
    {
        budget->output_limit = 1024;
    }

    if (budget->output_limit < 1 || budget->output_limit > 1000000)
    {
        return false;
    }

    return budget_account(budget, 0, 0);
}
