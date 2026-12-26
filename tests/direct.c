#include "providers/local.h"
#include "providers/budget.h"
#include "providers/policy.h"

#include <assert.h>
#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool collect(void* context, const char* text)
{
    assert(!strcmp(text, "ready"));
    *(bool*)context = true;
    return true;
}

static void verify_tools(json_t* profile, struct http_request* request)
{
    json_t* tools = json_pack("[{s:s,s:{s:s}}]", "name", "echo", "parameters", "type", "object");
    struct provider_turn turn = {.system = "test", .tools = tools};
    assert(!provider_turn(profile, "test", request, &turn));
    assert(!strcmp(json_text(turn.call, "name"), "echo"));
    assert(!strcmp(json_text(json_object_get(turn.call, "arguments"), "text"), "demo"));
    assert(turn.input_tokens == 15 && turn.output_tokens == 6);
    json_decref(turn.call);
    json_decref(tools);
}

static void verify_budget(void)
{
    struct model_budget budget;
    json_t* profile = json_pack("{s:s,s:s,s:i}", "base_url", "https://fixture.invalid/v1",
                                "model", "metered", "max_tokens", 100);
    json_t* body = json_object();
    assert(!budget_prepare(&budget, profile, body));
    assert(budget.disabled);
    assert(!setenv("ATLAS_TURN_MICROUSD", "33", 1));
    assert(budget_prepare(&budget, profile, body));
    assert(budget.estimated && budget.cost == 33);
    assert(budget_account(&budget, 1, 1) && budget.cost == 1 && !budget.estimated);
    assert(!budget_account(&budget, 130, 101));
    assert(!budget_account(&budget, 131, 100));
    assert(!budget_account(&budget, 1000001, 1));
    assert(!setenv("ATLAS_TURN_TOKENS", "229", 1));
    assert(!budget_prepare(&budget, profile, body));
    assert(!unsetenv("ATLAS_TURN_TOKENS"));
    assert(!json_object_set_new(profile, "model", json_string("unknown")));
    assert(!budget_prepare(&budget, profile, body));
    assert(budget.missing_rate);
    assert(!unsetenv("ATLAS_TURN_MICROUSD"));
    json_decref(profile);
    json_decref(body);
}

int main(int argc, char** argv)
{
    (void)argv;
    assert(curl_global_init(CURL_GLOBAL_DEFAULT) == CURLE_OK);
    json_t* catalog = local_catalog();

    if (argc > 1)
    {
        assert(!catalog);
        curl_global_cleanup();
        return 0;
    }

    verify_budget();
    assert(json_array_size(catalog) == 4);
    struct http_request connection = {
        .url = json_text(json_array_get(catalog, 0), "base_url"),
        .get = true,
        .ca_file = getenv("ATLAS_PROVIDER_CA"),
    };
    struct http_response handshake = http_post(&connection);
    assert(!handshake.transport_error && handshake.status == 403);
    json_decref(handshake.body);

    connection.public_https = true;
    handshake = http_post(&connection);
    assert(handshake.transport_error && !handshake.status && !handshake.body);
    for (size_t i = 0; i < 4; i++)
    {
        json_t* item = json_array_get(catalog, i);
        json_t* keys = provider_keys(item);
        assert(json_array_size(keys) == 1);
        assert(!json_object_set(item, "secret_ref", json_object_get(json_array_get(keys, 0), "secret_ref")));
        assert(!json_object_set_new(item, "model", json_string("vendor/chat-7")));
        json_decref(keys);

        const char* error = provider_probe(item);
        if (error)
        {
            fprintf(stderr, "direct: fixture %zu failed with %s\n", i, error);
        }
        assert(!error);
        bool received = false;
        struct http_request request = {.chunk = collect, .context = &received};
        struct provider_turn turn = {0};
        assert(!provider_turn(item, "one", &request, &turn));
        assert(received);

        if (i == 0)
        {
            json_t* models = provider_models(item);
            assert(json_array_size(models) == 1);
            assert(!strcmp(json_string_value(json_array_get(models, 0)), "vendor/chat-7"));
            json_decref(models);
            verify_tools(item, &request);

            assert(!json_object_set_new(item, "model", json_string("redirect")));
            assert(provider_probe(item));
            char* previous = strdup(getenv("ATLAS_PROVIDER_CA"));
            assert(previous && !unsetenv("ATLAS_PROVIDER_CA"));
            assert(!json_object_set_new(item, "model", json_string("test")));
            assert(!strcmp(provider_probe(item), "certificate"));
            assert(!setenv("ATLAS_PROVIDER_CA", previous, 1));
            free(previous);
        }
        else if (i == 1)
        {
            assert(turn.input_tokens == 12 && turn.output_tokens == 1);
            assert(!json_object_set_new(item, "model", json_string("bad")));
            assert(!strcmp(provider_probe(item), "format"));
        }
        else if (i == 2)
        {
            json_t* first = NULL;
            json_t* second = NULL;
            assert(!provider_image(item, "draw", NULL, &request, &first, &turn));
            assert(!strcmp(json_string_value(first), "cG5n"));
            assert(!provider_image(item, "edit", json_string_value(first), &request, &second, &turn));
            assert(!strcmp(json_string_value(second), "ZWRpdA=="));
            json_decref(second);
            json_decref(first);

            const char audio[46] = "RIFF";
            json_t* answer = NULL;
            assert(!provider_transcribe(item, audio, sizeof(audio), &request, &answer, &turn));
            assert(!strcmp(json_string_value(answer), "ready"));
            json_decref(answer);
        }

        assert(!json_object_set_new(item, "method", json_string("modified")));
        assert(!provider_permitted(item));
        assert(!json_object_set_new(item, "base_url", json_string("https://other.example.org")));
        assert(!provider_permitted(item));
    }

    json_decref(catalog);
    curl_global_cleanup();
    return 0;
}
