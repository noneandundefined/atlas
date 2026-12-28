#include "providers/local.h"
#include "providers/policy.h"
#include "providers/tooken.h"
#include "providers/budget.h"
#include "modules/setup/setup.h"

#include <assert.h>
#include <stdlib.h>
#include <string.h>

static int image_calls;
static int vision_calls;
static int chat_calls;

static struct http_response chat_reply(const struct http_request* request)
{
    assert(request->public_https && request->authorization && !request->image_request);
    json_t* messages = json_object_get(request->body, "messages");
    const char* prompt = json_text(json_array_get(messages, json_array_size(messages) - 1), "content");
    json_t* cap = json_object_get(request->body, "max_tokens");
    chat_calls++;
    if (!strcmp(prompt, "token limit") || !strcmp(prompt, "cost limit"))
    {
        assert(json_integer_value(cap) > 0 && json_integer_value(cap) < 2000);
        json_t* reply = json_pack("{s:[{s:{s:s}}]}", "choices", "message", "content", "short");
        return (struct http_response){.status = 200, .body = reply};
    }

    assert(!cap && !json_object_get(request->body, "max_output_tokens"));
    char text[16001];
    memset(text, 'x', sizeof(text) - 1);
    text[sizeof(text) - 1] = 0;
    json_t* reply = json_pack("{s:[{s:{s:s}}]}", "choices", "message", "content", text);
    if (strcmp(prompt, "estimate"))
    {
        int output = !strcmp(prompt, "over budget") ? 500000 : 40000;
        json_t* usage = json_pack("{s:i,s:i}", "prompt_tokens", 100, "completion_tokens", output);
        assert(!json_object_set_new(reply, "usage", usage));
    }
    return (struct http_response){.status = 200, .body = reply};
}

// Linked in place of the network transport. Only the ephemeral fixture key exists here.
struct http_response http_post(const struct http_request* request)
{
    if (!strcmp(request->url, "https://tooken.club/v1/chat/completions"))
    {
        return chat_reply(request);
    }

    if (!strcmp(request->url, "https://tooken.club/v1/responses"))
    {
        assert(request->public_https && request->authorization && !request->image_request);
        assert(!strcmp(json_text(request->body, "model"), "gpt-6.1-terra"));
        assert(json_is_false(json_object_get(request->body, "store")));
        json_t* first = json_array_get(json_object_get(request->body, "input"), 0);
        json_t* content = json_object_get(first, "content");
        assert(!strcmp(json_text(json_array_get(content, 0), "text"), "chart question"));
        assert(!strcmp(json_text(json_array_get(content, 1), "image_url"), "data:image/jpeg;base64,/9j/2Q=="));
        assert(!json_object_get(request->body, "tools"));
        assert(!json_object_get(request->body, "max_output_tokens"));
        vision_calls++;
        json_t* answer = json_pack("{s:[{s:s,s:[{s:s}]}]}", "output", "type", "message", "content", "text", "chart answer");
        assert(!json_object_set_new(answer, "usage", json_pack("{s:i,s:i}", "input_tokens", 8192, "output_tokens", 27500)));
        return (struct http_response){.status = 200, .body = answer};
    }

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

static bool receive_answer(void* context, const char* text)
{
    (void)context;
    return !strcmp(text, "chart answer");
}

static bool record_size(void* context, const char* text)
{
    *(size_t*)context = strlen(text);
    return true;
}

static void check_answers(json_t* profile)
{
    assert(!unsetenv("ATLAS_TURN_TOKENS"));
    assert(!setenv("ATLAS_TURN_MICROUSD", "10000", 1));
    size_t size = 0;
    struct http_request request = {.chunk = record_size, .context = &size};
    struct provider_turn turn = {.buffered = true, .json_output = true};
    assert(!provider_turn(profile, "new", &request, &turn));
    assert(size == 16000 && turn.output_tokens == 40000 && turn.cost_microusd == 1043);

    // Load the historical snapshot without mutating its pinned settings.
    json_t* previous = json_copy(profile);
    assert(!json_object_set_new(previous, "max_tokens", json_integer(4096)));
    assert(provider_permitted(previous));
    size = 0;
    assert(!provider_turn(previous, "old", &request, &turn));
    assert(size == 16000 && turn.output_tokens == 40000);
    assert(json_integer_value(json_object_get(previous, "max_tokens")) == 4096);
    assert(!json_object_set_new(previous, "method", json_string("unauthorized")));
    assert(!provider_permitted(previous));
    json_decref(previous);

    assert(!provider_turn(profile, "estimate", &request, &turn));
    assert(turn.estimated && turn.output_tokens >= 16000 && turn.output_tokens < 17000);
    size = 0;
    assert(!strcmp(provider_turn(profile, "over budget", &request, &turn), "budget"));
    assert(turn.cost_microusd > 10000 && !size);

    assert(!setenv("ATLAS_TURN_TOKENS", "5000", 1));
    turn.spent_tokens = 3000;
    assert(!provider_turn(profile, "token limit", &request, &turn));
    assert(size == 5 && turn.input_tokens + turn.output_tokens <= 2000);
    turn.spent_tokens = 5000;
    assert(!strcmp(provider_turn(profile, "exhausted", &request, &turn), "budget"));
    assert(!unsetenv("ATLAS_TURN_TOKENS"));

    turn.spent_tokens = 50000;
    turn.spent_microusd = 9950;
    assert(!provider_turn(profile, "cost limit", &request, &turn));
    assert(turn.estimated && turn.cost_microusd <= 50);
    turn.spent_microusd = 10000;
    assert(!strcmp(provider_turn(profile, "exhausted", &request, &turn), "budget"));
    turn.spent_microusd = 0;
    char input[32769];
    memset(input, 'x', sizeof(input) - 1);
    input[sizeof(input) - 1] = 0;
    assert(!strcmp(provider_turn(profile, input, &request, &turn), "budget"));
    assert(chat_calls == 6);
}

static void check_vision(json_t* profile)
{
    assert(!setenv("ATLAS_TURN_MICROUSD", "10000", 1));
    json_t* photo = tooken_vision_profile(profile);
    assert(photo && provider_permitted(photo) && tooken_profile(photo));
    assert(!strcmp(json_text(profile, "model"), "deepseek-v4.1-flash-1214"));
    assert(!strcmp(json_text(profile, "protocol"), "chat_completions"));
    struct http_request request = {.chunk = receive_answer};
    struct provider_turn turn = {.system = "Image fixture", .vision = json_pack("[s]", "/9j/2Q==")};
    assert(!provider_turn(photo, "chart question", &request, &turn));
    assert(vision_calls == 1 && turn.estimated && turn.output_tokens == 27500 && turn.cost_microusd > 0);
    assert(!json_object_set_new(photo, "model", json_string("arbitrary")));
    assert(!provider_permitted(photo) && !tooken_profile(photo));
    assert(!json_object_set_new(photo, "model", json_string("gpt-6.1-terra")));
    assert(!json_object_set_new(photo, "method", json_string("other")));
    assert(!provider_permitted(photo) && !tooken_profile(photo));
    json_decref(turn.vision);
    json_decref(photo);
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
    assert(!json_object_get(profile, "max_tokens"));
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
        check_answers(profile);
        check_vision(profile);
        check_images(profile);
    }
    else
    {
        assert(!tooken_credentials(profile, NULL, secret));
        assert(!secret[0]);
    }

    assert(!json_object_set_new(profile, "base_url", json_string("https://api.openai.com/v1")));
    assert(!tooken_vision_profile(profile));
    assert(!tooken_credentials(profile, NULL, secret));
    json_decref(keys);
    json_decref(profile);
    return 0;
}
