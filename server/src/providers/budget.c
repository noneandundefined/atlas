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
    json_int_t tokens = budget->input_only ? input : input + output;
    return (!budget->output_limit || output <= budget->output_limit) &&
           tokens <= budget->token_limit && budget->cost <= budget->max_cost;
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
    budget->output_limit = provider_output_limit(profile);
    if (budget->output_limit < 0 || budget->output_limit > 1000000)
    {
        return false;
    }

    if (!budget->output_limit)
    {
        const char* tokens = getenv("ATLAS_TURN_TOKENS");
        budget->input_only = !tokens || !*tokens;
        // Reserve space for an optional owner/budget-derived limit added below.
        budget->input_limit += 32;
    }

    return budget_account(budget, 0, 0);
}

bool budget_reserve_vision(struct model_budget* budget, size_t count)
{
    if (!count || count > 3)
    {
        return false;
    }

    // Local estimate for a 1536px thumbnail: 48 x 48 patches of 32px,
    // tripled and rounded up to 8K. Use the provider's usage when available.
    budget->input_limit += (json_int_t)count * 8192;
    return budget_account(budget, 0, 0);
}

bool budget_authorize(struct model_budget* budget, json_int_t spent_tokens, json_int_t spent_microusd)
{
    if (spent_tokens < 0 || spent_microusd < 0 || spent_microusd > budget->max_cost)
    {
        return false;
    }

    budget->max_cost -= spent_microusd;
    if (!budget->input_only)
    {
        budget->token_limit -= spent_tokens;
    }
    if (!budget_account(budget, 0, 0))
    {
        return false;
    }

    if (budget->output_limit)
    {
        return true;
    }

    // Keep integer precision until after subtracting the input and earlier calls.
    json_int_t available = budget->max_cost * 1000 - budget->input_limit * budget->input_price;
    json_int_t affordable = budget->output_price ? available / budget->output_price : 1000000;
    json_int_t remaining = budget->token_limit - budget->input_limit;
    if (affordable < 1 || (!budget->input_only && remaining < 1))
    {
        return false;
    }

    // Honor an explicit turn cap. For the default, avoid manufacturing a huge
    // output parameter outside the range supported by the provider catalog.
    if (!budget->input_only && remaining <= affordable && remaining <= 1000000)
    {
        budget->output_limit = remaining;
    }
    else if (affordable <= PROVIDER_MAX_CONFIGURED_OUTPUT)
    {
        budget->output_limit = affordable;
    }
    return true;
}
