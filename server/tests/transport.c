#include "providers/local.h"
#include "providers/protocol.h"

#include <assert.h>
#include <curl/curl.h>
#include <stdio.h>
#include <string.h>

static bool collect(void* context, const char* text)
{
    char* buffer = context;
    assert(strlen(buffer) + strlen(text) < 512);
    strcat(buffer, text);
    return true;
}

static void json_output(void)
{
    json_t* profile = json_pack("{s:s,s:s,s:s}", "protocol", "chat_completions",
                                "model", "deepseek-v4.1-flash-1214", "base_url", "https://tooken.club/v1");
    json_t* body = protocol_request(profile, "current", false, "Return JSON", NULL);
    assert(body && !json_object_get(body, "response_format"));
    assert(protocol_json_output(profile, body));
    assert(!strcmp(json_text(json_object_get(body, "response_format"), "type"), "json_object"));
    json_decref(body);

    assert(!json_object_set_new(profile, "model", json_string("another-model")));
    body = json_object();
    assert(protocol_json_output(profile, body) && !json_object_size(body));
    assert(!json_object_set_new(profile, "base_url", json_string("https://api.deepseek.com")));
    assert(protocol_json_output(profile, body) && json_object_get(body, "response_format"));
    json_decref(body);
    json_decref(profile);
}

static void native_tools(void)
{
    const char* formats[] = {"chat_completions", "responses", "anthropic", "gemini"};
    const char* systems[] = {"messages", "instructions", "system", "systemInstruction"};
    const char* samples[] = {
        "{\"choices\":[{\"message\":{\"tool_calls\":[{\"function\":{\"name\":\"echo\",\"arguments\":\"{}\"}}]}}]}",
        "{\"output\":[{\"type\":\"function_call\",\"name\":\"echo\",\"arguments\":\"{}\"}]}",
        "{\"content\":[{\"type\":\"tool_use\",\"name\":\"echo\",\"input\":{}}]}",
        "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"echo\",\"args\":{}}}]}}]}"};

    json_t* tools = json_pack("[{s:s,s:{s:s}}]", "name", "echo", "parameters", "type", "object");
    for (size_t i = 0; i < sizeof(formats) / sizeof(formats[0]); i++)
    {
        json_t* profile = json_pack("{s:s,s:s,s:b,s:i}", "protocol", formats[i], "model", "test", "tools", 1,
                                    "max_tokens", 2300);
        json_t* request = protocol_request(profile, "test", false, "system", tools);
        assert(json_object_get(request, systems[i]));
        assert(json_array_size(json_object_get(request, "tools")) == 1);
        json_t* settings = i == 3 ? json_object_get(request, "generationConfig") : request;
        const char* limits[] = {"max_tokens", "max_output_tokens", "max_tokens", "maxOutputTokens"};
        assert(json_integer_value(json_object_get(settings, limits[i])) == 2300);
        json_t* response = json_loads(samples[i], JSON_REJECT_DUPLICATES, NULL);
        json_t* call = protocol_tool(profile, response);
        assert(!strcmp(json_text(call, "name"), "echo"));
        assert(json_is_object(json_object_get(call, "arguments")));
        json_decref(call);
        json_decref(response);
        json_decref(request);

        assert(!json_object_set_new(profile, "tools", json_false()));
        assert(!protocol_request(profile, "test", false, NULL, tools));
        json_decref(profile);
    }

    json_decref(tools);
}

static void protocols(json_t* profile)
{
    json_object_del(profile, "method");
    const char* types[] = {"chat_completions", "responses", "anthropic", "gemini", "json"};
    assert(!json_object_set_new(profile, "prompt_field", json_string("question")));
    assert(!json_object_set_new(profile, "reply_field", json_string("alternate")));

    for (size_t i = 0; i < sizeof(types) / sizeof(types[0]); i++)
    {
        assert(!json_object_set_new(profile, "protocol", json_string(types[i])));
        assert(!json_object_set_new(profile, "model", json_string("demo-v1")));
        assert(!provider_probe(profile));
        json_t* features = json_object_get(profile, "capabilities");
        assert(json_is_true(json_object_get(features, "chat")));
        assert(json_is_true(json_object_get(features, "stream")));
        assert(json_is_false(json_object_get(features, "tools")));
        assert(json_is_null(json_object_get(features, "vision")));

        char buffer[512] = {0};
        struct http_request stream = {.chunk = collect, .context = buffer};
        assert(!provider_generate(profile, "Привет", &stream));
        assert(!strcmp(buffer, "Привет! Это ответ локального эмулятора Atlas."));

        if (strcmp(types[i], "json"))
        {
            buffer[0] = 0;
            json_t* memory = json_pack("{s:{s:s},s:[{s:s,s:s}],s:s}", "notes", "project", "test project",
                                       "history", "question", "previous", "answer", "reply", "digest", "summary");
            struct provider_turn turn = {.system = "ATLAS_TEST_HISTORY", .memory = memory, .buffered = true};
            assert(memory && !provider_turn(profile, "current", &stream, &turn));
            assert(!strcmp(buffer, "context ok"));
            json_decref(memory);
        }

        buffer[0] = 0;
        assert(!json_object_set_new(profile, "model", json_string("no-stream")));
        assert(!provider_probe(profile));
        assert(json_is_false(json_object_get(json_object_get(profile, "capabilities"), "stream")));
        assert(!provider_generate(profile, "Привет", &stream));
        assert(!strcmp(buffer, "Ответ целиком"));
    }

    char buffer[512] = {0};
    struct http_request stream = {.chunk = collect, .context = buffer};
    assert(!json_object_set_new(profile, "model", json_string("whole-response")));
    assert(!provider_probe(profile));
    assert(json_is_null(json_object_get(json_object_get(profile, "capabilities"), "stream")));
    assert(!provider_generate(profile, "Привет", &stream));
    assert(!strcmp(buffer, "Ответ целиком"));
    assert(!json_object_set_new(profile, "base_url", json_string("https://gateway.example.org/team/v1/")));
    assert(!json_object_set_new(profile, "protocol", json_string("chat_completions")));
    json_t* url = protocol_url(profile, false);
    assert(url && !strcmp(json_string_value(url), "https://gateway.example.org/team/v1/chat/completions"));
    json_decref(url);
    assert(!json_object_set_new(profile, "protocol", json_string("unsupported")));
    assert(!protocol_url(profile, false));
}

int main(void)
{
    assert(curl_global_init(CURL_GLOBAL_DEFAULT) == CURLE_OK);
    json_output();
    native_tools();
    assert(!provider_address("http://gateway.example.org"));
    assert(!provider_address("https://127.0.0.1"));
    assert(!provider_address("https://bad@host.example"));
    assert(!provider_address("https://host.example/?key=something"));
    assert(provider_address("https://gateway.example.org/v1"));

    json_t* catalog = local_catalog();
    json_t* selected = json_array_get(catalog, 0);
    assert(selected);
    assert(!json_object_set_new(selected, "secret_ref", json_string("fixture-default")));
    json_t* profile = json_copy(selected);
    // Test the unknown state separately from explicitly configured media.
    assert(!json_object_del(profile, "vision"));
    protocols(profile);
    json_decref(profile);

    assert(!json_object_set_new(selected, "model", json_string("demo-openai")));
    assert(!provider_probe(selected));
    json_t* media = json_object_get(selected, "capabilities");
    assert(json_is_true(json_object_get(media, "vision")));
    assert(json_is_true(json_object_get(media, "images")));
    assert(json_is_true(json_object_get(media, "audio")));

    const char* models[] = {"bad-key", "no-access", "unknown", "quota", "wrong-address", "offline", "malformed"};
    const char* errors[] = {"key", "access", "model", "quota", "address", "network", "format"};

    for (size_t i = 0; i < sizeof(models) / sizeof(models[0]); i++)
    {
        assert(!json_object_set_new(selected, "model", json_string(models[i])));
        const char* result = provider_probe(selected);
        assert(result && !strcmp(result, errors[i]));
    }

    assert(!json_object_set_new(selected, "secret_ref", json_string("missing")));
    assert(!strcmp(provider_probe(selected), "key"));
    json_decref(catalog);

    json_t* body = json_pack("{s:s,s:s}", "model", "quota", "prompt", "ping");
    struct http_request request = {
        .url = "http://emulator:8090/generate",
        .body = body,
        .authorization = "Authorization: Bearer atlas-local-fixture",
    };
    struct http_response response = http_post(&request);
    assert(response.status == 429 && response.retry_after == 1);
    json_decref(response.body);

    request.url = "http://emulator:8090/multipart";
    request.file = "a\0b";
    request.file_size = 3;
    response = http_post(&request);
    assert(response.status == 200 && json_is_true(json_object_get(response.body, "ok")));
    json_decref(response.body);
    json_decref(body);
    curl_global_cleanup();
    puts("transport: 5 model protocols, capabilities, UTF-8 streams, full response, prefix, errors, 429, multipart ok");
    return 0;
}
