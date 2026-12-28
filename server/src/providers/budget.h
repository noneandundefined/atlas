#pragma once

#include <jansson.h>
#include <stdbool.h>

struct model_budget
{
    json_int_t input_price;
    json_int_t output_price;
    json_int_t input_limit;
    json_int_t output_limit;
    json_int_t token_limit;
    json_int_t max_cost;
    json_int_t cost;
    bool input_only;
    bool estimated;
    bool rate_estimated;
    bool missing_rate;
    bool disabled;
};

bool budget_prepare(struct model_budget* budget, const json_t* profile, const json_t* body);
// After preparing the text request, reserve the input for its JPEGs before attaching them.
bool budget_reserve_vision(struct model_budget* budget, size_t count);
// Apply previous steps once, after text and image preparation and before sending.
bool budget_authorize(struct model_budget* budget, json_int_t spent_tokens, json_int_t spent_microusd);
bool budget_account(struct model_budget* budget, json_int_t input, json_int_t output);
const char* budget_media(const json_t* profile, const char* model, const char* rate, json_int_t spent, json_int_t* cost);
