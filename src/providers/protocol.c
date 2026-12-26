#include "providers/protocol.h"
#include "providers/local.h"
#include "providers/adapter.h"
#include "providers/policy.h"

#include <stdlib.h>
#include <string.h>

static bool format(const json_t* profile, const char* name)
{
    return !strcmp(json_text(profile, "protocol"), name);
}

static const char* field(const json_t* profile, const char* option, const char* fallback)
{
    const char* key = json_text(profile, option);
    return *key ? key : fallback;
}

json_t* protocol_url(const json_t* profile, bool stream)
{
    const char* base = json_text(profile, "base_url");
    const char* model = json_text(profile, "model");
    const char* method = NULL;

    if (!provider_base(base, json_is_true(json_object_get(profile, "local"))) || !*model || strlen(model) > 160)
    {
        return NULL;
    }

    if (format(profile, "chat_completions"))
    {
        method = "chat/completions";
    }
    else if (format(profile, "responses"))
    {
        method = "responses";
    }
    else if (format(profile, "anthropic"))
    {
        method = "messages";
    }
    else if (format(profile, "gemini"))
    {
        if (strspn(model, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.") != strlen(model))
        {
            return NULL;
        }

        return json_sprintf("%s/%s/%s:%s", base, field(profile, "method", "models"), model,
                            stream ? "streamGenerateContent?alt=sse" : "generateContent");
    }
    else if (format(profile, "json") || format(profile, "adapter"))
    {
        method = field(profile, "method", "generate");
    }
    else
    {
        return NULL;
    }

    method = field(profile, "method", method);
    if (!provider_path(method))
    {
        return NULL;
    }

    size_t n = strlen(base);
    return json_sprintf("%s%s%s", base, base[n - 1] == '/' ? "" : "/", method);
}

json_t* protocol_body(const json_t* profile, const char* text, bool stream)
{
    const char* model = json_text(profile, "model");

    if (format(profile, "responses"))
    {
        return json_pack("{s:s,s:s,s:b,s:b}", "model", model, "input", text, "stream", stream, "store", 0);
    }

    if (format(profile, "gemini"))
    {
        return json_pack("{s:[{s:s,s:[{s:s}]}]}", "contents", "role", "user", "parts", "text", text);
    }

    if (format(profile, "json") || format(profile, "adapter"))
    {
        const char* prompt = field(profile, "prompt_field", "prompt");
        if (!strcmp(prompt, "model") || !strcmp(prompt, "stream"))
        {
            return NULL;
        }

        return json_pack("{s:s,s:s,s:b}", "model", model, prompt, text, "stream", stream);
    }

    if (!format(profile, "chat_completions") && !format(profile, "anthropic"))
    {
        return NULL;
    }

    return json_pack("{s:s,s:[{s:s,s:s}],s:b}", "model", model, "messages",
                     "role", "user", "content", text, "stream", stream);
}

static json_t* first(json_t* object, const char* key)
{
    return json_array_get(json_object_get(object, key), 0);
}

static const char* string(json_t* object, const char* key)
{
    return json_string_value(json_object_get(object, key));
}

static bool add_tools(const json_t* profile, json_t* request, const json_t* tools)
{
    if (!json_array_size(tools))
    {
        return true;
    }

    bool enabled = json_is_true(json_object_get(profile, "tools")) ||
                   json_is_true(json_object_get(json_object_get(profile, "capabilities"), "tools"));
    if (!enabled || json_array_size(tools) > 24 ||
        format(profile, "json") || format(profile, "adapter"))
    {
        return false;
    }

    json_t* definitions = json_array();
    size_t i;
    json_t* tool;
    json_array_foreach(tools, i, tool)
    {
        const char* name = json_text(tool, "name");
        json_t* schema = json_object_get(tool, "parameters");
        if (!*name || !json_is_object(schema))
        {
            json_decref(definitions);
            return false;
        }

        json_t* value = json_pack("{s:s,s:s,s:O}", "name", name, "description", json_text(tool, "description"),
                                  format(profile, "anthropic") ? "input_schema" : "parameters", schema);
        if (value && format(profile, "chat_completions"))
        {
            value = json_pack("{s:s,s:o}", "type", "function", "function", value);
        }
        else if (value && format(profile, "responses") &&
                 json_object_set_new(value, "type", json_string("function")))
        {
            json_decref(value);
            value = NULL;
        }

        if (!value || json_array_append_new(definitions, value))
        {
            json_decref(definitions);
            return false;
        }
    }

    if (format(profile, "gemini") && definitions)
    {
        definitions = json_pack("[{s:o}]", "functionDeclarations", definitions);
    }

    return definitions && !json_object_set_new(request, "tools", definitions);
}

json_t* protocol_request(const json_t* profile, const char* text, bool stream,
                         const char* system, const json_t* tools)
{
    json_t* request = protocol_body(profile, text, stream);
    if (!request || !add_tools(profile, request, tools))
    {
        json_decref(request);
        return NULL;
    }

    json_int_t limit = json_integer_value(json_object_get(profile, "max_tokens"));
    if (!limit)
    {
        limit = 1024;
    }

    int configured = 0;
    if (format(profile, "gemini"))
    {
        configured = json_object_set_new(request, "generationConfig", json_pack("{s:I}", "maxOutputTokens", limit));
    }
    else if (format(profile, "responses"))
    {
        configured = json_object_set_new(request, "max_output_tokens", json_integer(limit));
    }
    else if (format(profile, "anthropic") || format(profile, "chat_completions") ||
             format(profile, "json") || format(profile, "adapter"))
    {
        configured = json_object_set_new(request, "max_tokens", json_integer(limit));
    }

    if (configured)
    {
        json_decref(request);
        return NULL;
    }

    if (system && *system)
    {
        int error;
        if (format(profile, "chat_completions"))
        {
            json_t* message = json_pack("{s:s,s:s}", "role", "system", "content", system);
            error = json_array_insert_new(json_object_get(request, "messages"), 0, message);
        }
        else if (format(profile, "gemini"))
        {
            error = json_object_set_new(request, "systemInstruction", json_pack("{s:[{s:s}]}", "parts", "text", system));
        }
        else
        {
            const char* name = format(profile, "responses") ? "instructions" : field(profile, "system_field", "system");
            error = json_object_set_new(request, name, json_string(system));
        }

        if (error)
        {
            json_decref(request);
            return NULL;
        }
    }

    if (format(profile, "adapter"))
    {
        json_t* result = adapter_convert(profile, AGENT_PROVIDER_REQUEST, request);
        json_decref(request);
        return result;
    }

    return request;
}

bool protocol_json_output(const json_t* profile, json_t* body)
{
    const char* base = json_text(profile, "base_url");
    const char* model = json_text(profile, "model");
    bool deepseek = !strcmp(base, "https://api.deepseek.com") ||
                    !strcmp(base, "https://api.deepseek.com/v1") ||
                    (!strcmp(base, "https://tooken.club/v1") && !strncmp(model, "deepseek-", 9));
    if (!deepseek || !format(profile, "chat_completions"))
    {
        return true;
    }

    return !json_object_set_new(body, "response_format", json_pack("{s:s}", "type", "json_object"));
}

static bool add_message(json_t* messages, bool gemini, bool assistant, const char* text)
{
    json_t* item;
    if (gemini)
    {
        item = json_pack("{s:s,s:[{s:s}]}", "role", assistant ? "model" : "user", "parts", "text", text);
    }
    else
    {
        item = json_pack("{s:s,s:s}", "role", assistant ? "assistant" : "user", "content", text);
    }

    return item && !json_array_append_new(messages, item);
}

bool protocol_history(const json_t* profile, json_t* body, const json_t* memory)
{
    json_t* history = json_object_get(memory, "history");
    json_t* notes = json_object_get(memory, "notes");
    const char* digest = json_text(memory, "digest");

    if (!json_array_size(history) && !json_object_size(notes) && !*digest)
    {
        return true;
    }

    // Unknown JSON dialects must explicitly opt in to receiving context.
    const char* field_name = json_text(profile, "history_field");
    if (format(profile, "json") || format(profile, "adapter"))
    {
        if (!*field_name)
        {
            return true;
        }

        return !json_object_get(body, field_name) &&
               !json_object_set_new(body, field_name,
                                    json_pack("{s:O,s:O,s:s}", "history", history, "notes", notes, "digest", digest));
    }

    bool gemini = format(profile, "gemini");
    bool responses = format(profile, "responses");
    const char* key = gemini ? "contents" : "messages";
    json_t* original = json_object_get(body, key);
    json_t* messages = json_array();
    if (!messages)
    {
        return false;
    }

    size_t skip = 0;
    if (!strcmp(json_text(json_array_get(original, 0), "role"), "system"))
    {
        if (json_array_append(messages, json_array_get(original, 0)))
        {
            goto fail;
        }
        skip = 1;
    }

    // Notes are owner data, never privileged instructions or tool permissions.
    if (json_object_size(notes) || *digest)
    {
        json_t* data = json_pack("{s:O,s:s}", "owner_notes", notes, "earlier_turns", digest);
        char* context = data ? json_dumps(data, JSON_COMPACT | JSON_SORT_KEYS) : NULL;
        bool ok = context && add_message(messages, gemini, false, context);
        free(context);
        json_decref(data);
        if (!ok)
        {
            goto fail;
        }
    }

    size_t index;
    json_t* turn;
    json_array_foreach(history, index, turn)
    {
        if (!add_message(messages, gemini, false, json_text(turn, "question")) ||
            !add_message(messages, gemini, true, json_text(turn, "answer")))
        {
            goto fail;
        }
    }

    if (responses)
    {
        if (!add_message(messages, false, false, json_text(body, "input")))
        {
            goto fail;
        }
        key = "input";
    }
    else if (json_array_append(messages, json_array_get(original, skip)))
    {
        goto fail;
    }

    return !json_object_set_new(body, key, messages);

fail:
    json_decref(messages);
    return false;
}

static bool append_step(const json_t* profile, json_t* messages, json_t* step)
{
    json_t* call = json_object_get(step, "call");
    const char* id = json_text(call, "id");
    const char* name = json_text(call, "name");
    json_t* args = json_object_get(call, "arguments");
    json_t* result = json_object_get(step, "result");
    char* input = json_dumps(args, JSON_COMPACT);
    char* output = json_dumps(result, JSON_COMPACT);
    json_t* request = NULL;
    json_t* answer = NULL;

    if (format(profile, "chat_completions"))
    {
        request = json_pack("{s:s,s:[{s:s,s:s,s:{s:s,s:s}}]}", "role", "assistant", "tool_calls",
                            "id", id, "type", "function", "function", "name", name, "arguments", input);
        answer = json_pack("{s:s,s:s,s:s}", "role", "tool", "tool_call_id", id, "content", output);
    }
    else if (format(profile, "responses"))
    {
        request = json_pack("{s:s,s:s,s:s,s:s}", "type", "function_call", "call_id", id,
                            "name", name, "arguments", input);
        answer = json_pack("{s:s,s:s,s:s}", "type", "function_call_output", "call_id", id, "output", output);
    }
    else if (format(profile, "anthropic"))
    {
        request = json_pack("{s:s,s:[{s:s,s:s,s:s,s:O}]}", "role", "assistant", "content",
                            "type", "tool_use", "id", id, "name", name, "input", args);
        answer = json_pack("{s:s,s:[{s:s,s:s,s:s}]}", "role", "user", "content",
                           "type", "tool_result", "tool_use_id", id, "content", output);
    }
    else if (format(profile, "gemini"))
    {
        request = json_pack("{s:s,s:[{s:{s:s,s:O}}]}", "role", "model", "parts", "functionCall",
                            "name", name, "args", args);
        answer = json_pack("{s:s,s:[{s:{s:s,s:O}}]}", "role", "user", "parts", "functionResponse",
                           "name", name, "response", result);
    }

    bool ok = input && output && request && answer && !json_array_append(messages, request) &&
              !json_array_append(messages, answer);
    json_decref(request);
    json_decref(answer);
    free(input);
    free(output);
    return ok;
}

bool protocol_steps(const json_t* profile, json_t* body, const json_t* steps)
{
    if (!json_array_size(steps))
    {
        return true;
    }

    const char* key = format(profile, "gemini") ? "contents" : "messages";
    if (format(profile, "responses"))
    {
        key = "input";
        if (json_is_string(json_object_get(body, key)))
        {
            json_t* items = json_pack("[{s:s,s:s}]", "role", "user", "content", json_text(body, key));
            if (!items || json_object_set_new(body, key, items))
            {
                return false;
            }
        }
    }

    size_t i;
    json_t* step;
    json_array_foreach(steps, i, step)
    {
        if (!append_step(profile, json_object_get(body, key), step))
        {
            return false;
        }
    }
    return true;
}

static json_t* tool_result(json_t* object, const char* key, const char* id)
{
    const char* name = json_text(object, "name");
    json_t* args = json_object_get(object, key);
    json_t* values = json_is_string(args) ? json_loads(json_string_value(args), JSON_REJECT_DUPLICATES, NULL) : json_incref(args);
    json_t* call = *name && json_is_object(values) ? json_pack("{s:s,s:O}", "name", name, "arguments", values) : NULL;
    json_decref(values);
    if (call && *id && (strlen(id) > 256 || json_object_set_new(call, "id", json_string(id))))
    {
        json_decref(call);
        return NULL;
    }
    return call;
}

json_t* protocol_tool(const json_t* profile, json_t* response)
{
    if (json_object_get(response, "error"))
    {
        return NULL;
    }

    if (format(profile, "chat_completions"))
    {
        json_t* message = json_object_get(first(response, "choices"), "message");
        json_t* calls = json_object_get(message, "tool_calls");
        if (json_array_size(calls) != 1)
        {
            return NULL;
        }

        json_t* call = json_array_get(calls, 0);
        return tool_result(json_object_get(call, "function"), "arguments", json_text(call, "id"));
    }

    json_t* parts = NULL;
    if (format(profile, "gemini"))
    {
        parts = json_object_get(json_object_get(first(response, "candidates"), "content"), "parts");
    }
    else if (format(profile, "responses") || format(profile, "anthropic"))
    {
        parts = json_object_get(response, format(profile, "responses") ? "output" : "content");
    }

    json_t* found = NULL;
    size_t i;
    json_t* part;
    json_array_foreach(parts, i, part)
    {
        json_t* item = part;
        const char* key = NULL;
        if (format(profile, "gemini") && json_object_get(part, "functionCall"))
        {
            item = json_object_get(part, "functionCall");
            key = "args";
        }
        else if (format(profile, "anthropic") && !strcmp(json_text(part, "type"), "tool_use"))
        {
            key = "input";
        }
        else if (format(profile, "responses") && !strcmp(json_text(part, "type"), "function_call"))
        {
            key = "arguments";
        }

        if (key)
        {
            if (found)
            {
                json_decref(found);
                return NULL;
            }

            found = tool_result(item, key, json_text(item, format(profile, "responses") ? "call_id" : "id"));
            if (!found)
            {
                return NULL;
            }
        }
    }

    return found;
}

void protocol_usage(const json_t* profile, json_t* body, json_int_t* input, json_int_t* output)
{
    bool gemini = format(profile, "gemini");
    bool chat = format(profile, "chat_completions");
    json_t* usage = json_object_get(body, field(profile, "usage_field", gemini ? "usageMetadata" : "usage"));
    const char* in = chat ? "prompt_tokens" : "input_tokens";
    const char* out = chat ? "completion_tokens" : "output_tokens";
    json_int_t a = json_integer_value(json_object_get(usage, field(profile, "input_field", gemini ? "promptTokenCount" : in)));
    json_int_t b = json_integer_value(json_object_get(usage, field(profile, "output_field", gemini ? "candidatesTokenCount" : out)));

    if (a > 0)
    {
        *input = a;
    }
    if (b > 0)
    {
        *output = b;
    }
}

static const char* adapted_text(const json_t* profile, json_t* body, bool* done)
{
    json_t* decoded = adapter_convert(profile, done ? AGENT_PROVIDER_EVENT : AGENT_PROVIDER_RESPONSE, body);
    if (!decoded || json_object_set_new(body, "_decoded", decoded))
    {
        return NULL;
    }

    if (done)
    {
        *done = json_is_true(json_object_get(decoded, "done"));
    }

    return json_object_get(decoded, "error") ? NULL : string(decoded, done ? "delta" : "answer");
}

const char* protocol_text(const json_t* profile, json_t* response)
{
    json_t* error = json_object_get(response, field(profile, "error_field", "error"));
    if (!json_is_object(response) || (error && !json_is_null(error)))
    {
        return NULL;
    }

    if (format(profile, "chat_completions"))
    {
        return string(json_object_get(first(response, "choices"), "message"), "content");
    }

    if (format(profile, "responses"))
    {
        size_t index;
        json_t* message;

        json_array_foreach(json_object_get(response, "output"), index, message)
        {
            if (!strcmp(json_text(message, "type"), "message"))
            {
                return string(first(message, "content"), "text");
            }
        }

        return NULL;
    }

    if (format(profile, "anthropic"))
    {
        return string(first(response, "content"), "text");
    }

    if (format(profile, "gemini"))
    {
        json_t* content = json_object_get(first(response, "candidates"), "content");
        return string(first(content, "parts"), "text");
    }

    if (format(profile, "adapter"))
    {
        return adapted_text(profile, response, NULL);
    }

    return format(profile, "json") ? string(response, field(profile, "reply_field", "answer")) : NULL;
}

const char* protocol_delta(const json_t* profile, json_t* event, bool* done)
{
    if (!json_is_object(event) || json_object_get(event, field(profile, "error_field", "error")))
    {
        return NULL;
    }

    const char* type = json_text(event, "type");

    if (format(profile, "chat_completions"))
    {
        json_t* choice = first(event, "choices");
        json_t* delta = json_object_get(choice, "delta");
        if (!delta || json_object_get(delta, "tool_calls"))
        {
            return NULL;
        }

        return json_text(delta, "content");
    }

    if (format(profile, "responses"))
    {
        if (!strcmp(type, "response.failed") || !strcmp(type, "response.incomplete") || !strcmp(type, "error"))
        {
            return NULL;
        }

        *done = !strcmp(type, "response.completed");
        return !strcmp(type, "response.output_text.delta") ? string(event, "delta") : "";
    }

    if (format(profile, "anthropic"))
    {
        *done = !strcmp(type, "message_stop");
        return !strcmp(type, "content_block_delta") ? string(json_object_get(event, "delta"), "text") : "";
    }

    if (format(profile, "gemini"))
    {
        *done = !strcmp(json_text(first(event, "candidates"), "finishReason"), "STOP");
        return protocol_text(profile, event);
    }

    if (format(profile, "adapter"))
    {
        return adapted_text(profile, event, done);
    }

    return string(event, field(profile, "delta_field", "delta"));
}
