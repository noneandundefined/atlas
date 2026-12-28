#include <agent/module.h>

#include <assert.h>
#include <jansson.h>
#include <stdio.h>
#include <string.h>

static int32_t stop(void* context)
{
    return context ? AGENT_OK : AGENT_CANCELLED;
}

static int32_t capture(void* context, const char* data, size_t size, uint64_t cost)
{
    assert(!cost && data && size);
    json_t** result = context;
    *result = json_loadb(data, size, JSON_REJECT_DUPLICATES, NULL);
    return *result ? AGENT_OK : AGENT_PROTOCOL;
}

static json_t* run(const struct agent_module_v1* module, const char* tool, const char* input, size_t sections)
{
    json_t* output = NULL;
    struct agent_call_v1 call = {
        .abi_version = AGENT_ABI_V1,
        .struct_size = sizeof(call),
        .tool = tool,
        .input_json = input,
        .input_size = strlen(input),
        .context = &output,
        .trace_id = "fixture",
        .initiator = "owner",
        .scope = "test",
    };
    assert(module->run(&call) == AGENT_OK);
    assert(json_array_size(json_object_get(output, "sections")) == sections);
    const char* text = json_string_value(json_object_get(output, "text"));
    assert(text && strstr(text, "179,80 ₽"));
    call.context = NULL;
    assert(module->run(&call) == AGENT_CANCELLED);
    return output;
}

int main(void)
{
    const struct agent_module_v1* module = agent_module_get_v1();
    const struct agent_sdk_v1 sdk = {.abi_version = AGENT_ABI_V1, .struct_size = sizeof(sdk), .result = capture, .cancelled = stop};
    assert(module && module->init(&sdk) == AGENT_OK);
    const char* sample = "{\"text\":\"комиссии | 10000 | 10200 | 0,1\"}";
    json_t* normal = run(module, "education.generate_lesson", sample, 5);
    json_t* compact = run(module, "education.generate_lesson", "{\"text\":\"кратко комиссии\"}", 5);
    json_t* first = json_array_get(json_object_get(normal, "sections"), 0);
    json_t* fields = json_object_get(first, "figures");
    assert(!strcmp(json_string_value(json_object_get(fields, "net")), "179,80"));
    assert(!strcmp(json_string_value(json_object_get(fields, "fees")), "20,20"));
    assert(json_equal(json_object_get(normal, "sections"), json_object_get(compact, "sections")));
    assert(!json_equal(json_object_get(normal, "text"), json_object_get(compact, "text")));
    json_decref(normal);
    json_decref(compact);
    json_decref(run(module, "education.generate_quiz", sample, 3));
    json_decref(run(module, "education.generate_course", sample, 3));
    module->shutdown();
    puts("education SDK: immutable sections, style, calculation and cancellation ok");
    return 0;
}
