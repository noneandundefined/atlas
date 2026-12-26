#include "providers/local.h"
#include "providers/policy.h"
#include "providers/tooken.h"
#include "providers/budget.h"
#include "modules/setup/setup.h"

#include <assert.h>
#include <stdlib.h>
#include <string.h>

static int image_calls;

// Linked in place of the network transport. Only the ephemeral fixture key exists here.
struct http_response http_post(const struct http_request* request)
{
    assert(request->image_request && request->public_https && request->authorization);
    assert(!strcmp(json_text(request->body, "model"), "gpt-image-2.5-sunburst"));
    image_calls++;
    if (request->file)
    {
        assert(!strcmp(request->url, "https://tooken.club/v1/images/edits"));
        assert(request->file_size == 8 && !memcmp(request->file, "\x89PNG\r\n\x1a\n", 8));
        assert(!strcmp(json_text(request->body, "prompt"), "edit"));
    }
    else
    {
        assert(!strcmp(request->url, "https://tooken.club/v1/images/generations"));
        assert(json_object_size(request->body) == 2);
        if (!strcmp(json_text(request->body, "prompt"), "busy"))
        {
            return (struct http_response){.status = 503};
        }
    }

    return (struct http_response){.status = 200, .body = json_pack("{s:[{s:s}]}", "data", "b64_json", "iVBORw0KGgo=")};
}

static void check_images(json_t* profile)
{
    assert(!setenv("ATLAS_TURN_MICROUSD", "10000", 1));
    assert(!json_object_set_new(profile, "capabilities", json_pack("{s:b}", "images", 1)));
    struct http_request request = {0};
    struct provider_turn usage = {.spent_microusd = 9999};
    json_t* first = NULL;
    json_t* edited = NULL;
    assert(!strcmp(provider_image(profile, "draw", NULL, &request, &first, &usage), "budget"));
    assert(!first && !image_calls);
    usage.spent_microusd = 63;
    assert(!provider_image(profile, "draw", NULL, &request, &first, &usage));
    assert(usage.estimated && usage.cost_microusd > 0 && image_calls == 1);
    assert(!provider_image(profile, "edit", json_string_value(first), &request, &edited, &usage));
    assert(edited && image_calls == 2);
    json_decref(first);
    json_decref(edited);

    assert(!strcmp(provider_image(profile, "busy", NULL, &request, &first, &usage), "image_busy"));
    assert(!first && image_calls == 3);
    assert(!json_object_set_new(profile, "id", json_string("fixture-id")));
    assert(!json_object_set_new(profile, "version", json_integer(5)));
    json_t* receipt = setup_tooken_receipt("saved", true, profile);
    json_t* buttons = json_object_get(receipt, "buttons");
    json_t* selection = json_object_get(json_array_get(buttons, 0), "selection");
    assert(!strcmp(json_text(selection, "id"), "fixture-id"));
    assert(json_integer_value(json_object_get(selection, "version")) == 5);
    json_decref(receipt);
}

int main(int argc, char** argv)
{
    (void)argv;
    json_t* profile = provider_entry("https://tooken.club/v1", "chat_completions");
    assert(tooken_profile(profile));
    assert(json_integer_value(json_object_get(profile, "max_tokens")) == 4096);
    assert(!strcmp(json_text(profile, "image_model"), "gpt-image-2.5-sunburst"));
    json_t* other = provider_entry("https://api.openai.com/v1", "responses");
    assert(other && !provider_configure(other) && !provider_permitted(other));
    json_decref(other);
    assert(!json_object_set_new(profile, "model", json_string("deepseek-v4.1-flash-1214")));
    struct model_budget budget;
    json_t* body = json_object();
    assert(budget_prepare(&budget, profile, body));
    assert(budget_account(&budget, 500, 500) && budget.estimated && budget.cost == 26);
    assert(!setenv("ATLAS_TURN_MICROUSD", "0", 1));
    assert(!budget_prepare(&budget, profile, body) && budget.disabled);
    json_decref(body);

    json_t* keys = provider_keys(profile);
    assert(json_array_size(keys) == 1);
    assert(!json_object_set(profile, "secret_ref", json_object_get(json_array_get(keys, 0), "secret_ref")));

    char secret[1026] = {0};
    if (argc == 1)
    {
        assert(tooken_credentials(profile, NULL, secret));
        assert(!strcmp(secret, "tc_live_local_fixture_not_a_key"));
        check_images(profile);
    }
    else
    {
        assert(!tooken_credentials(profile, NULL, secret));
        assert(!secret[0]);
    }

    assert(!json_object_set_new(profile, "base_url", json_string("https://api.openai.com/v1")));
    assert(!tooken_credentials(profile, NULL, secret));
    json_decref(keys);
    json_decref(profile);
    return 0;
}
