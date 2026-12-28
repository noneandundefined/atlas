#pragma once

#include <jansson.h>
#include <stdbool.h>
#include <string.h>

// These hints describe local implementations. An MCP server, a workflow
// result or a mutable manifest cannot inject instructions into the model.
struct tool_guidance
{
    const char* tool;
    const char* purpose;
    const char* argument;
};

static const struct tool_guidance tool_guides[] = {
    {"project.summary",
     "Счётчики текущего проекта по одному разделу за вызов. Для «Сколько задач в работе и файлов сохранено?» "
     "запроси tasks и materials отдельно. Результат содержит только количества, без названий и содержимого.",
     "editorial — черновики, одобренные и отправленные посты. materials — доступные и сохранённые материалы. "
     "education — активные уроки. tasks — задачи в плане, в работе и готовые. "
     "schedules — включённые расписания и число приостановленных среди них. reports — доступные отчёты."},
    {"education.generate_lesson",
     "Учебный расчёт. Объясняет комиссии за покупку и продажу или понятия TP/SL. "
     "Для «Сколько останется после комиссии?» нужны обе суммы в рублях и единая ставка за каждую операцию. "
     "Налоги не учитываются. Доступа к счёту и котировкам нет.",
     "Для примера передай «комиссии» или «TP/SL». Для расчёта по данным владельца используй формат "
     "«комиссии | 10000 | 10200 | 0,1» (покупка, продажа, процент), до двух десятичных знаков. "
     "Если данных для его расчёта не хватает, уточни их. Не подставляй числа из примера."},
    {"echo.repeat",
     "Возвращает текст дословно. Используй по просьбе «Повтори без изменений». "
     "Ничего не проверяет, не сохраняет и не отправляет.",
     "Только фрагмент, который попросили повторить. Сохрани его без правок."},
    {"lesson.preview",
     "Проверка демонстрационного сценария. Возвращает исходный текст без изменений. Уроков не создаёт.",
     "Текст, который владелец дал для проверки сценария."},
};

// This only narrows the registry's model menu. Check again on every call.
static bool dialog_preview_allowed(json_t* entry, const json_t* previews)
{
    const char* kind;
    const char* permission;
    if (json_unpack(entry, "{s:s,s:[s!]}", "kind", &kind, "permissions", &permission) ||
        (strcmp(kind, "native") && strcmp(kind, "workflow")) ||
        (strcmp(permission, "text.read") && strcmp(permission, "project.read")))
    {
        return false;
    }

    size_t i;
    json_t* name;
    json_array_foreach(previews, i, name)
    {
        if (json_is_string(name) && json_equal(name, json_object_get(entry, "tool")))
        {
            return true;
        }
    }
    return false;
}

static const struct tool_guidance* tool_guide(const char* tool, const char* version, json_t* schema)
{
    const char* type;
    if (strcmp(version, "1.0.0") ||
        json_unpack(schema, "{s:{s:{s:s}!}}", "properties", "text", "type", &type) || strcmp(type, "string"))
    {
        return NULL;
    }

    for (size_t i = 0; i < sizeof(tool_guides) / sizeof(tool_guides[0]); i++)
    {
        if (!strcmp(tool, tool_guides[i].tool))
        {
            return &tool_guides[i];
        }
    }
    return NULL;
}

// Only the provider receives annotations. Registry schemas and immutable
// button selections stay identical for validation and confirmation.
static json_t* model_definition(json_t* entry)
{
    const char* tool;
    const char* command;
    const char* version;
    json_t* schema;
    if (json_unpack(entry, "{s:s,s:s,s:s,s:o}", "tool", &tool, "command", &command,
                    "version", &version, "parameters", &schema) ||
        !json_is_object(schema))
    {
        return NULL;
    }

    const struct tool_guidance* guide = tool_guide(tool, version, schema);
    const char* purpose = guide ? guide->purpose : "Назначение не описано. Выбирай только по явной просьбе вызвать этот инструмент.";
    json_t* description = json_sprintf("%s v%s. %s", tool, version, purpose);
    json_t* parameters = json_deep_copy(schema);
    json_t* field = json_object_get(json_object_get(parameters, "properties"), "text");
    json_t* result = NULL;
    if (description && parameters && (!guide || !json_object_set_new(field, "description", json_string(guide->argument))))
    {
        result = json_pack("{s:s,s:O,s:O}", "name", command, "description", description, "parameters", parameters);
    }

    json_decref(parameters);
    json_decref(description);
    return result;
}
