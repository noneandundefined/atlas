#include "core/memory.h"

#include <string.h>

static const struct
{
    const char* command;
    const char* operation;
    const char* example;
} commands[] = {
    {"/project", "project", "Выбери проект, например /project Блог"},
    {"/prefer", "preference", "Укажи предпочтение, например /prefer Пиши кратко"},
    {"/goal", "goal", "Укажи цель, например /goal Подготовить цикл статей"},
    {"/policy", "policy", "Укажи редакционное правило, например /policy Приводи источники"}};

static size_t lookup(const char* text)
{
    size_t n = strcspn(text, " ");
    for (size_t i = 0; i < sizeof(commands) / sizeof(commands[0]); i++)
    {
        if (strlen(commands[i].command) == n && !strncmp(text, commands[i].command, n))
        {
            return i;
        }
    }

    return sizeof(commands) / sizeof(commands[0]);
}

bool memory_handles(const char* action, const char* text)
{
    return !strcmp(action, "memory_clear") || !strcmp(action, "memory_keep") ||
           (!*action && (!strcmp(text, "/memory") || !strcmp(text, "/forget") || !strcmp(text, "/recall_post") ||
                         lookup(text) < sizeof(commands) / sizeof(commands[0])));
}

static const char* note(json_t* object, const char* key)
{
    const char* text = json_string_value(json_object_get(object, key));
    return text && *text ? text : "—";
}

static json_t* notice(const char* text)
{
    return json_pack("{s:s,s:[]}", "text", text, "buttons");
}

static json_t* describe(json_t* memory)
{
    json_t* notes = json_object_get(memory, "notes");
    json_t* text = json_sprintf("Проект «%s» · эта тема и подключение\nОбращение — %s\n"
                                "Предпочтение — %s\nЦель — %s\nРедакционное правило — %s\n"
                                "Сводка ранних сообщений — %s\nПоследние сообщения",
                                note(memory, "project"), note(notes, "owner_name"), note(notes, "preference"),
                                note(notes, "goal"), note(notes, "policy"), note(memory, "digest"));
    size_t i;
    json_t* turn;
    json_array_foreach(json_object_get(memory, "preview"), i, turn)
    {
        if (!text)
        {
            return NULL;
        }

        json_t* more = json_sprintf("%s\n• %s → %s", json_string_value(text),
                                    note(turn, "question"), note(turn, "answer"));
        json_decref(text);
        text = more;
    }

    json_t* result = text ? json_sprintf("%s\n\nИзмени запись фразой «Запомни, пиши кратко» или «Моя цель — …». "
                                         "Для удаления напиши «Очисти память».",
                                         json_string_value(text))
                          : NULL;
    json_decref(text);
    return result ? json_pack("{s:o,s:[],s:{s:s}}", "text", result, "buttons", "memory", "operation", "view") : NULL;
}

json_t* memory_reply(const char* action, const char* text, json_t* selection, json_t* memory)
{
    if (!json_object_get(memory, "id"))
    {
        return notice("Контекст изменился. Открой /memory заново.");
    }

    if (!strcmp(action, "memory_keep"))
    {
        return notice("Память сохранена.");
    }

    if (!strcmp(text, "/recall_post"))
    {
        const char* draft = json_string_value(json_object_get(memory, "last_post"));
        return json_pack("{s:s,s:{s:s}}", "text", draft ? draft : "Черновик уже недоступен.",
                         "memory", "operation", "view");
    }

    if (!strcmp(action, "memory_clear"))
    {
        return json_pack("{s:s,s:[],s:{s:s,s:O,s:O}}", "text", "Память проекта для этой темы и подключения очищена.",
                         "buttons", "memory", "operation", "clear", "id", json_object_get(selection, "id"),
                         "generation", json_object_get(selection, "generation"));
    }

    if (!strcmp(text, "/forget"))
    {
        json_t* title = json_sprintf("Очистить память, временные файлы, идеи, отзывы и версии автоматизаций проекта «%s» в этой теме и подключении? "
                                     "Персональные расписания отключатся. Обычные напоминания и материалы из /save останутся. "
                                     "Отправленные заявки и позиции не закроются. Их журнал и контроль защиты сохранятся. "
                                     "Для новых входов потребуется повторное подключение.",
                                     note(memory, "project"));
        return title ? json_pack("{s:o,s:[{s:s,s:s,s:{s:O,s:O}},{s:s,s:s}]}",
                                 "text", title, "buttons", "text", "Очистить память", "action", "memory_clear",
                                 "selection", "id", json_object_get(memory, "id"),
                                 "generation", json_object_get(memory, "generation"),
                                 "text", "Сохранить", "action", "memory_keep")
                     : NULL;
    }

    size_t i = lookup(text);
    if (i == sizeof(commands) / sizeof(commands[0]))
    {
        return describe(memory);
    }

    const char* value = text + strlen(commands[i].command);
    while (*value == ' ')
    {
        value++;
    }

    bool project = !strcmp(commands[i].operation, "project");
    if (!*value || strlen(value) > (project ? 48u : 300u) || strpbrk(value, "\r\n\t"))
    {
        return notice(commands[i].example);
    }

    json_t* message = project ? json_sprintf("Текущий проект — %s.", value)
                              : json_string("Запись обновлена. Чтобы посмотреть её, спроси «Что ты помнишь?».");
    return message ? json_pack("{s:o,s:[],s:{s:s,s:s}}", "text", message, "buttons", "memory",
                               "operation", commands[i].operation, "value", value)
                   : NULL;
}
