#include "modules/setup/setup.h"
#include "providers/local.h"
#include "providers/policy.h"
#include "providers/tooken.h"
#include "integrations/mcp_access.h"

#include <stdlib.h>
#include <string.h>

static bool ascii_word(char c)
{
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_';
}

static bool secret_like(const char* text)
{
    static const char* patterns[] = {"AIza", "Bearer ", "api_key", "api-key", "ghp_", "token=",
                                     "-----BEGIN", "atlas-local-fixture", "tc_live_", "tc_test_"};

    for (size_t i = 0; i < sizeof(patterns) / sizeof(patterns[0]); i++)
    {
        if (strstr(text, patterns[i]))
        {
            return true;
        }
    }

    // Match credential tokens, not UTF-8 byte lengths or the tail of "risk-reward".
    for (const char* start = text; (start = strstr(start, "sk-")); start += 3)
    {
        if ((start == text || !ascii_word(start[-1])) && ascii_word(start[3]))
        {
            return true;
        }
    }

    size_t length = strspn(text, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_+=-");
    return length >= 32 && !text[length];
}

bool setup_assistant_enabled(void)
{
    const char* transport = getenv("TELEGRAM_TRANSPORT");
    const char* test = getenv("ATLAS_TEST_ASSISTANT");
    return (transport && !strcmp(transport, "direct")) || (test && !strcmp(test, "1"));
}

bool setup_filter_input(json_t* event, const json_t* context)
{
    const char* text = json_text(event, "text");
    const char* prompt = json_text(context, "action");

    // Optional numeric follow-ups are matched to the current project in enqueue.
    // A different request must still be able to start a new conversation.
    if (!strcmp(prompt, "wallet_outlook"))
    {
        prompt = "";
    }

    if (!*text || !strcmp(text, "/start") || !strcmp(text, "/help") ||
        !strcmp(text, "/providers") || !strcmp(text, "/cancel") ||
        !strcmp(text, "/status") || !strcmp(text, "/mcp") || !strcmp(text, "/walt account") ||
        !strcmp(text, "/channel help"))
    {
        return true;
    }

    bool active = json_is_true(json_object_get(context, "active"));
    bool suspect = secret_like(text);
    bool skip = suspect || (!active && !*prompt);
    bool brief = !strcmp(text, "/brief") || !strncmp(text, "/brief ", 7);

    // An active, scoped question owns the next answer before intent selection.
    if (setup_assistant_enabled() && !*prompt && (*text != '/' || brief) && !strcmp(json_text(event, "kind"), "text") &&
        !json_object_get(event, "file_id") && !suspect && json_is_true(json_object_get(context, "profile")))
    {
        // Pin the allowed destination before the worker can be restarted with another database.
        const char* source = getenv("ATLAS_TELEGRAM_NOTION_SOURCE");
        if (source && *source && json_object_set_new(event, "notion_source", json_string(source)))
        {
            return false;
        }

        return !json_object_set_new(event, "kind", json_string("assistant"));
    }

    if (*prompt && !json_object_get(event, "file_id"))
    {
        bool address = !strcmp(prompt, "mcp_url");
        if (address || !strcmp(prompt, "mcp_args"))
        {
            bool valid = !skip && (address ? mcp_address(text) : (*text == '{' && strlen(text) <= 2048));
            return (valid || !json_object_del(event, "text")) &&
                   !json_object_set(event, "prompt_id", json_object_get(context, "id"));
        }

        const char* prefix = json_text(context, "prefix");
        size_t length = strlen(prefix);

        // The owner can answer a follow-up directly. Keep the explicit
        // prefix for older clients and the strict syntax for setup secrets.
        if (!skip && active && text[0] != '/' &&
            (!strcmp(prompt, "learn_topic") ||
             ((!strcmp(prompt, "dialog_argument") || !strcmp(prompt, "learn_zone")) &&
              strncmp(text, prefix, length) && strlen(text) <= 240)))
        {
            return !json_object_set(event, "prompt_id", json_object_get(context, "id"));
        }

        if (!skip && length && !strncmp(text, prefix, length) && text[length] &&
            (strcmp(prompt, "address_input") || !strpbrk(text + length, "?#@")) &&
            !secret_like(text + length) && strlen(text + length) <= 240)
        {
            json_t* input = json_string(text + length);
            return input && !json_object_set_new(event, "text", input) &&
                   !json_object_set(event, "prompt_id", json_object_get(context, "id"));
        }

        skip = true;
    }

    if (!skip)
    {
        return true;
    }

    return !json_object_del(event, "text") &&
           !json_object_set_new(event, "input_skipped", json_boolean(suspect || *prompt));
}

bool setup_needs_model(const char* action)
{
    return !strcmp(action, "models") || !strcmp(action, "search_input") || !strcmp(action, "activate") ||
           !strcmp(action, "dialog_argument");
}

static bool add(json_t* reply, const char* label, const char* action, json_t* selection)
{
    json_t* button = json_pack("{s:s,s:s}", "text", label, "action", action);

    if (!button || (selection && json_object_set(button, "selection", selection)))
    {
        json_decref(button);
        return false;
    }

    return !json_array_append_new(json_object_get(reply, "buttons"), button);
}

static json_t* page(json_t* text)
{
    if (!text)
    {
        return NULL;
    }

    return json_pack("{s:o,s:[]}", "text", text, "buttons");
}

static json_t* finish(json_t* reply, bool valid)
{
    if (!valid)
    {
        json_decref(reply);
        return NULL;
    }

    return reply;
}

static json_t* navigation(json_t* reply, json_t* selection, const char* back)
{
    return finish(reply, add(reply, "Назад", back, selection) && add(reply, "Отмена", "cancel", NULL));
}

static json_t* home(json_t* message, bool active)
{
    json_t* reply = page(message);
    const char* models = tooken_enabled() && provider_direct() ? "🤖 Tooken Club" : "🤖 Провайдеры";
    if (active && setup_assistant_enabled() && json_object_set_new(reply, "shortcuts", json_true()))
    {
        json_decref(reply);
        return NULL;
    }

    const char* studio = getenv("ATLAS_STUDIO");
    return finish(reply, reply && add(reply, models, "providers", NULL) &&
                             (!active || add(reply, "🔌 Интеграции", "mcp_home", NULL)) &&
                             (!active || !studio || strcmp(studio, "true") || add(reply, "🎬 Atlas Studio", "studio", NULL)));
}

static const char* status(const json_t* features, const char* name)
{
    json_t* value = json_object_get(features, name);

    if (json_is_boolean(value))
    {
        return json_is_true(value) ? "да" : "нет";
    }

    return "не проверено";
}

static json_t* provider_title(const json_t* profile, bool skipped)
{
    if (skipped)
    {
        return json_string("Если это был ключ, отзови его и создай новый. Выбери провайдера ИИ.");
    }

    if (!json_object_size(profile))
    {
        return json_string("Выбери провайдера ИИ. На следующих шагах я покажу доступные ключи "
                           "по названию и помогу выбрать модель.");
    }

    json_t* features = json_object_get(profile, "capabilities");
    const char* advice = json_is_true(json_object_get(features, "tools"))
                             ? ""
                             : "\nДля вызова инструментов из модели выбери подключение с этой функцией.";

    return json_sprintf("%s · %s · %s\nЧат — %s, поток — %s, вызов инструментов — %s."
                        "\nСхема JSON — %s, зрение — %s, изображения — %s, аудио — %s.%s"
                        "\n\nВыбери провайдера ИИ для смены подключения.",
                        provider_direct() ? "Подключение" : "Деморежим", json_text(profile, "name"), json_text(profile, "model"),
                        status(features, "chat"), status(features, "stream"), status(features, "tools"),
                        status(features, "json_schema"), status(features, "vision"),
                        status(features, "images"), status(features, "audio"), advice);
}

static json_t* tooken_selection(const json_t* active)
{
    json_t* entry = provider_entry("https://tooken.club/v1", "chat_completions");
    if (!tooken_profile(entry))
    {
        json_decref(entry);
        return NULL;
    }

    // Keep the project and its memory when the owner rotates a key or changes models.
    if (tooken_profile(active) &&
        (json_object_set(entry, "id", json_object_get(active, "id")) ||
         json_object_set(entry, "version", json_object_get(active, "version"))))
    {
        json_decref(entry);
        return NULL;
    }

    return entry;
}

static json_t* providers(const json_t* profile, bool skipped, bool managing)
{
    if (provider_direct() && tooken_enabled())
    {
        json_t* entry = tooken_selection(profile);
        bool active = tooken_profile(profile);
        if (!entry)
        {
            return page(json_string("Не удалось загрузить настройки Tooken Club."));
        }
        json_t* title = active ? json_sprintf("🤖 Tooken Club\n\nТекст · %s\nИзображения · GPT Image 2.5 Sunburst\n\n"
                                              "Можно попросить пост с фото, курс или отчёт прямо в чате.",
                                              json_text(profile, "model"))
                               : json_string("🤖 Tooken Club\nПодключи ключ и выбери модель для чата. "
                                             "Для изображений будет использоваться тот же ключ.");
        json_t* reply = page(title);
        bool ok = reply &&
                  add(reply, active ? "🧠 Выбрать модель" : "Tooken Club", "select", entry) &&
                  (!active || add(reply, "🔑 Заменить ключ", "tooken_add", entry)) &&
                  (!managing || !active || add(reply, "⬅️ Назад", "setup_home", NULL)) &&
                  add(reply, "Отмена", "cancel", NULL);
        json_decref(entry);
        return finish(reply, ok);
    }

    json_t* catalog = local_catalog();

    if (!catalog)
    {
        json_t* unavailable = page(json_string("Проверь каталог и протокол на сервере. "
                                               "Для нового формата подключи адаптер запросов и ответов через SDK."));
        return finish(unavailable, add(unavailable, "Мои подключения", "saved_list", NULL));
    }

    json_t* reply = page(provider_title(profile, skipped));
    size_t index;
    json_t* item;

    json_array_foreach(catalog, index, item)
    {
        if (!add(reply, json_text(item, "name"), "select", item))
        {
            json_decref(catalog);
            return finish(reply, false);
        }
    }

    json_decref(catalog);
    return finish(reply, (!managing || add(reply, "Мои подключения", "saved_list", NULL)) &&
                             add(reply, "Другой провайдер", "custom", NULL) &&
                             (!managing || !json_object_size(profile) || add(reply, "Назад", "setup_home", NULL)) &&
                             add(reply, "Отмена", "cancel", NULL));
}

static json_t* prompt(json_t* selection, const char* message, const char* input, const char* back)
{
    json_t* reply = page(json_string(message));

    if (!reply || json_object_set_new(reply, "prompt", json_string(input)) ||
        json_object_set(reply, "selection", selection))
    {
        return finish(reply, false);
    }

    return navigation(reply, selection, back);
}

static json_t* protocols(json_t* selection)
{
    json_t* reply = page(json_string("Выбери протокол своего шлюза. Если формат отсутствует, "
                                     "нужен адаптер авторизации, запроса и разбора ответа сервиса."));
    const char* formats[] = {"chat_completions", "responses", "gemini", "anthropic", "json"};

    for (size_t i = 0; i < sizeof(formats) / sizeof(formats[0]); i++)
    {
        json_t* item = json_pack("{s:s,s:s}", "name", json_text(selection, "name"),
                                 "protocol", formats[i]);
        bool ok = item && add(reply, formats[i], "address", item);
        json_decref(item);

        if (!ok)
        {
            return finish(reply, false);
        }
    }

    return navigation(reply, selection, "custom");
}

static json_t* keys(json_t* selection)
{
    const char* base = json_text(selection, "base_url");
    json_t* items = provider_keys(selection);
    const char* hint = json_array_size(items) ? "Выбери по названию." : "Ключей нет. Добавь ключ на сервере через scripts/key.py и обнови список.";
    if (!json_array_size(items) && tooken_profile(selection))
    {
        hint = "Ключей нет. Нажми «Ввести ключ Tooken Club».";
    }
    json_t* reply = page(json_sprintf("Ключи для %s\n%s", base, hint));
    size_t i;
    json_t* key;

    json_array_foreach(items, i, key)
    {
        json_t* candidate = json_copy(selection);
        bool ok = candidate && !json_object_set(candidate, "secret_ref", json_object_get(key, "secret_ref")) &&
                  add(reply, json_text(key, "label"), "models", candidate);
        json_decref(candidate);

        if (!ok)
        {
            json_decref(items);
            return finish(reply, false);
        }
    }

    bool available = json_array_size(items) != 0;
    json_decref(items);
    if ((tooken_profile(selection) && !add(reply, "Ввести ключ Tooken Club", "tooken_add", selection)) ||
        !add(reply, available ? "Обновить список" : "Проверить снова", "keys", selection))
    {
        return finish(reply, false);
    }

    return navigation(reply, selection, "select");
}

static json_t* models(json_t* selection, const char* filter);

static json_t* saved_tooken_models(json_t* selection)
{
    json_t* items = provider_keys(selection);
    json_t* reply = NULL;
    size_t i;
    json_t* item;
    json_array_foreach(items, i, item)
    {
        if (json_is_true(json_object_get(item, "stored")) &&
            !json_object_set(selection, "secret_ref", json_object_get(item, "secret_ref")))
        {
            reply = models(selection, "");
            break;
        }
    }

    json_decref(items);
    return reply;
}

json_t* setup_tooken_receipt(const char* state, bool deleted, const json_t* profile)
{
    json_t* selection = tooken_selection(profile);
    if (!selection)
    {
        return page(json_string("Открой /providers и проверь настройки Tooken Club."));
    }

    const char* notice = "Нужен только ключ tc_live_… без пробелов. Ключ не сохранён.";
    if (!strcmp(state, "saved"))
    {
        notice = "Ключ Tooken Club сохранён в зашифрованном виде. Выбери модель.";
    }
    else if (!strcmp(state, "cancelled"))
    {
        notice = "Ввод отменён. Ключ не изменён.";
    }
    else if (!strcmp(state, "unavailable"))
    {
        notice = "Не удалось зашифровать ключ. Проверь том seal. Ключ не сохранён.";
    }

    const char* warning = deleted || !strcmp(state, "cancelled") ? "" : "\nЕсли сообщение содержало ключ, удали его вручную.";
    json_t* reply = !strcmp(state, "saved") ? saved_tooken_models(selection) : NULL;
    if (!reply)
    {
        reply = keys(selection);
    }
    json_decref(selection);
    return finish(reply, reply && !json_object_set_new(reply, "text", json_sprintf("%s%s", notice, warning)));
}

static json_t* models(json_t* selection, const char* filter)
{
    // Keep the key local until the owner explicitly requests a connection test.
    bool tooken = tooken_profile(selection);
    json_t* list = tooken ? tooken_models() : provider_models(selection);
    json_t* reply = page(json_string(json_array_size(list) ? "Выбери модель или введи её ID." : "Список моделей недоступен. Введи ID вручную."));
    size_t index;
    json_t* entry;
    size_t matches = 0;

    json_array_foreach(list, index, entry)
    {
        const char* name = json_string_value(entry);

        if (!name || !*name || strlen(name) > 160 || !strstr(name, filter) || matches >= 20)
        {
            continue;
        }

        const char* label = tooken && !strcmp(name, "deepseek-v4.1-flash-1214") ? "DeepSeek V4.1 Flash 1214" : name;
        json_t* candidate = json_copy(selection);
        bool ok = candidate && !json_object_set(candidate, "model", entry) &&
                  add(reply, label, "review", candidate);
        json_decref(candidate);

        if (!ok)
        {
            json_decref(list);
            return finish(reply, false);
        }

        matches++;
    }

    json_decref(list);

    if ((tooken && !add(reply, "Заменить ключ", "tooken_add", selection)) ||
        !add(reply, "Ввести ID вручную", "manual", selection) ||
        !add(reply, "Поиск", "search", selection))
    {
        return finish(reply, false);
    }

    return navigation(reply, selection, "keys");
}

static json_t* activate(json_t* selection)
{
    struct provider_turn turn = {0};
    const char* error = provider_probe_metered(selection, &turn);

    if (error)
    {
        json_t* reply = page(json_string(provider_error(error)));

        if (!add(reply, "Исправить", provider_recovery(error), selection) ||
            json_object_set_new(reply, "usage", provider_usage(&turn)) ||
            json_object_set_new(reply, "model_error", json_true()))
        {
            return finish(reply, false);
        }

        return navigation(reply, selection, "review");
    }

    const char* message = provider_direct() ? "✅ Подключение проверено. Напиши своими словами, чем помочь."
                                            : "🧪 Подключён локальный эмулятор. Напиши своими словами, чем помочь.";
    if (tooken_profile(selection))
    {
        message = "✅ Tooken Club подключён. Напиши, например, «Придумай первый пост для канала с фото и ссылками».";
    }
    else if (json_object_get(selection, "id"))
    {
        message = "✅ Профиль обновлён. Для настройки задач открой «Провайдеры» → «Мои подключения».";
    }

    json_t* reply = home(json_string(message), true);
    return finish(reply, reply && !json_object_set(reply, "activate", selection) &&
                             !json_object_set_new(reply, "usage", provider_usage(&turn)));
}

static json_t* wizard(const char* action, json_t* selection, const char* text)
{
    if (provider_direct() && tooken_enabled() && (!tooken_profile(selection) || !strcmp(action, "address") || !strcmp(action, "address_input") || !strcmp(action, "protocols") || !strcmp(action, "custom") || !strcmp(action, "name_input")))
    {
        return providers(NULL, false, false);
    }

    if (!strcmp(action, "custom"))
    {
        json_t* empty = json_object();
        json_t* reply = empty ? prompt(empty, "Введи название, например «имя Мой шлюз».",
                                       "name_input", "providers")
                              : NULL;
        json_decref(empty);
        return reply;
    }

    if (!strcmp(action, "name_input"))
    {
        if (strlen(text) > 80 || strpbrk(text, "\n\r"))
        {
            return prompt(selection, "Сократи название и введи «имя Мой шлюз».", "name_input", "providers");
        }

        return json_object_set_new(selection, "name", json_string(text)) ? NULL : protocols(selection);
    }

    if (!strcmp(action, "protocols"))
    {
        return protocols(selection);
    }

    if (!strcmp(action, "address") || !strcmp(action, "address_input"))
    {
        json_object_del(selection, "secret_ref");
        json_object_del(selection, "model");
        const char* back = json_object_get(selection, "base_url") ? "select" : "protocols";

        if (!*text || !provider_base(text, provider_direct()))
        {
            return prompt(selection, "Нужен адрес HTTPS без ключа. Пример «адрес https://api.example.org/v1».",
                          "address_input", back);
        }

        size_t n = strlen(text);
        while (n && text[n - 1] == '/')
        {
            n--;
        }

        json_t* previous = json_copy(selection);
        if (!previous || json_object_set_new(selection, "base_url", json_stringn(text, n)))
        {
            json_decref(previous);
            return NULL;
        }

        if (!provider_configure(selection))
        {
            json_t* reply = prompt(previous, "Адрес и протокол должны быть разрешены в серверном каталоге. Введи другой адрес.",
                                   "address_input", back);
            json_decref(previous);
            return reply;
        }

        json_decref(previous);
        action = "select";
    }

    const char* base = json_text(selection, "base_url");
    const char* protocol = json_text(selection, "protocol");

    if (tooken_profile(selection) && (!strcmp(action, "select") || !strcmp(action, "tooken_add")))
    {
        if (!strcmp(action, "select"))
        {
            json_t* saved = saved_tooken_models(selection);
            if (saved)
            {
                return saved;
            }
        }

        json_t* reply = prompt(selection,
                               "Tooken Club · https://tooken.club/v1\n"
                               "Отправь ключ tc_live_… отдельным сообщением. Он пройдёт через Telegram. "
                               "Я попробую удалить сообщение и сохраню ключ зашифрованным в БД. "
                               "Новый ключ заменит предыдущий ключ из чата для всех его подключений.\n"
                               "Можно выбрать сохранённый ключ или отменить ввод.",
                               "tooken_input", "providers");
        return finish(reply, reply && add(reply, "Выбрать ключ", "keys", selection));
    }

    if (!strcmp(action, "select"))
    {
        const char* description = "%s\n%s\nПротокол %s. Запрос отправится на этот адрес.";
        if (!provider_direct())
        {
            description = "Деморежим · %s\n%s\nПротокол %s. Внешние запросы отключены.";
        }

        json_t* reply = page(json_sprintf(description, json_text(selection, "name"), base, protocol));
        if (!add(reply, "Выбрать ключ", "keys", selection) ||
            !add(reply, "Изменить адрес", "address", selection))
        {
            return finish(reply, false);
        }

        return navigation(reply, selection, "providers");
    }

    if (!strcmp(action, "keys"))
    {
        return keys(selection);
    }

    if (!strcmp(action, "models") || !strcmp(action, "search_input"))
    {
        return models(selection, text);
    }

    if (!strcmp(action, "manual"))
    {
        return prompt(selection, "Отправь «модель ID», например «модель gateway/chat-1».", "model_input", "models");
    }

    if (!strcmp(action, "search"))
    {
        return prompt(selection, "Введи часть ID, например «найти fast».", "search_input", "models");
    }

    if (!strcmp(action, "model_input"))
    {
        if (strlen(text) > 160 || strpbrk(text, " \n\r\t?#@"))
        {
            return prompt(selection, "Проверь ID и отправь «модель ID».", "model_input", "models");
        }

        if (json_object_set_new(selection, "model", json_string(text)))
        {
            return NULL;
        }

        action = "review";
    }

    if (!strcmp(action, "review"))
    {
        json_t* reply = page(json_sprintf("%s\n%s · %s\nПроверка без истории. "
                                          "У реального провайдера проверка может быть платной.",
                                          base, protocol, json_text(selection, "model")));
        if (!add(reply, "Проверить и подключить", "activate", selection))
        {
            return finish(reply, false);
        }

        return navigation(reply, selection, "models");
    }

    return !strcmp(action, "activate") ? activate(selection) : providers(NULL, false, false);
}

static const struct
{
    const char* key;
    const char* label;
} tasks[] = {
    {"chat", "Чат"}, {"posts", "Посты"}, {"analytics", "Аналитика"}, {"lessons", "Уроки"}, {"images", "Обложки"}, {"speech", "Речь"}};

static json_t* saved_list(json_t* saved)
{
    json_t* reply = page(json_string(json_array_size(saved) ? "Сохранённые подключения" : "Сохранённых подключений нет."));
    size_t i;
    json_t* entry;
    json_array_foreach(saved, i, entry)
    {
        json_t* profile = json_object_get(entry, "settings");
        json_t* label = json_sprintf("%zu. %s · %s", i + 1, json_text(profile, "name"), json_text(profile, "model"));
        json_t* id = json_pack("{s:O,s:O}", "id", json_object_get(entry, "id"),
                               "version", json_object_get(entry, "version"));
        bool ok = label && id && add(reply, json_string_value(label), "saved_info", id);
        json_decref(id);
        json_decref(label);
        if (!ok)
        {
            return finish(reply, false);
        }
    }

    return navigation(reply, NULL, "providers");
}

static json_t* assignments(json_t* selection)
{
    json_t* reply = page(json_string("Для какой задачи использовать эту модель по умолчанию? "
                                     "Назначение не включает отсутствующие функции."));
    for (size_t i = 0; i < sizeof(tasks) / sizeof(tasks[0]); i++)
    {
        json_t* choice = json_copy(selection);
        bool ok = choice && !json_object_set_new(choice, "task", json_string(tasks[i].key)) &&
                  add(reply, tasks[i].label, "saved_route", choice);
        json_decref(choice);
        if (!ok)
        {
            return finish(reply, false);
        }
    }

    return navigation(reply, selection, "saved_info");
}

static json_t* details(json_t* entry, json_t* selection, bool deleting)
{
    json_t* settings = json_object_get(entry, "settings");
    bool enabled = json_is_true(json_object_get(entry, "enabled"));
    json_t* jobs = json_object_get(entry, "jobs");
    char* pending = json_dumps(jobs, JSON_COMPACT);
    char* routes = json_dumps(json_object_get(entry, "tasks"), JSON_COMPACT);
    json_t* text = NULL;

    if (pending && routes)
    {
        text = json_sprintf("%s · %s\n%s · %s\n%s\nНазначения %s\nЗависимые задания %s%s",
                            json_text(settings, "name"), json_text(settings, "model"),
                            json_text(settings, "protocol"), json_text(settings, "base_url"),
                            enabled ? "Включено" : "Отключено", routes, pending,
                            json_array_size(jobs) > 10 ? " (первые 11)" : "");
    }

    free(routes);
    free(pending);
    json_t* reply = page(text);
    if (deleting)
    {
        if (json_array_size(jobs))
        {
            json_t* warning = json_sprintf("%s\nЗаверши или отмени эти задания перед удалением.", json_text(reply, "text"));
            if (!warning || json_object_set_new(reply, "text", warning))
            {
                return finish(reply, false);
            }
        }
        else if (!add(reply, "Удалить и снять назначения", "saved_confirm", selection))
        {
            return finish(reply, false);
        }

        return navigation(reply, selection, "saved_info");
    }

    json_t* profile = json_copy(settings);
    bool ok = profile && !json_object_update(profile, selection) &&
              add(reply, "Переименовать", "saved_rename", selection) &&
              add(reply, enabled ? "Проверить" : "Проверить и включить", "review", profile) &&
              add(reply, "Другой ключ", "keys", profile) && add(reply, "Обновить модели", "models", profile);
    json_decref(profile);

    if (enabled)
    {
        ok = ok && add(reply, "Назначить по умолчанию", "saved_tasks", selection) &&
             add(reply, "Отключить", "saved_disable", selection);
    }

    if (!ok || !add(reply, "Удалить", "saved_delete", selection))
    {
        return finish(reply, false);
    }

    return navigation(reply, NULL, "saved_list");
}

static json_t* change_reply(json_t* selection, const char* operation, const char* message)
{
    json_t* reply = page(json_string(message));
    return finish(reply, reply && !json_object_set_new(selection, "operation", json_string(operation)) &&
                             !json_object_set(reply, "manage", selection) &&
                             add(reply, "Мои подключения", "saved_list", NULL));
}

json_t* setup_saved(json_t* saved, const char* action, json_t* selection, json_t* event)
{
    if (provider_direct() && tooken_enabled())
    {
        return providers(NULL, false, false);
    }
    if (!strcmp(action, "saved_list"))
    {
        return saved_list(saved);
    }

    size_t index;
    json_t* entry;
    json_array_foreach(saved, index, entry)
    {
        if (strcmp(json_text(entry, "id"), json_text(selection, "id")) ||
            !json_equal(json_object_get(entry, "version"), json_object_get(selection, "version")))
        {
            continue;
        }

        if (!strcmp(action, "saved_tasks"))
        {
            return assignments(selection);
        }

        if (!strcmp(action, "saved_route"))
        {
            return change_reply(selection, "route", "Модель назначена. Остальные назначения сохранены.");
        }

        if (!strcmp(action, "saved_disable"))
        {
            return change_reply(selection, "disable", "Подключение отключено. Его назначения сняты.");
        }

        if (!strcmp(action, "saved_confirm"))
        {
            return change_reply(selection, "delete", "Подключение удалено. Серверный ключ сохранён.");
        }

        if (!strcmp(action, "saved_rename") || !strcmp(action, "rename_input"))
        {
            const char* name = json_text(event, "text");
            if (!strcmp(action, "rename_input") && *name && strlen(name) <= 80 && !strpbrk(name, "\r\n"))
            {
                if (json_object_set_new(selection, "name", json_string(name)))
                {
                    return NULL;
                }

                return change_reply(selection, "rename", "Имя обновлено.");
            }

            return prompt(selection, "Отправь новое название, например «имя Редакция».", "rename_input", "saved_info");
        }

        return details(entry, selection, !strcmp(action, "saved_delete"));
    }

    return page(json_string("Профиль изменился. Открой /providers заново."));
}

json_t* setup_reply(json_t* event, const char* action, json_t* selection, json_t* profile)
{
    const char* text = json_text(event, "text");
    bool active = json_object_size(profile) != 0;
    bool skipped = json_is_true(json_object_get(event, "input_skipped"));

    if (!strcmp(action, "cancel"))
    {
        return home(json_string("Настройка отменена. Действующий профиль не изменился."), active);
    }

    if (!strcmp(action, "providers") || !strcmp(text, "/providers") || (!active && !*action))
    {
        return providers(profile, skipped, !strcmp(text, "/providers") || !strcmp(action, "providers"));
    }

    if (skipped)
    {
        return home(json_string("Ввод пропущен. Если это был ключ, отзови его и создай новый."), active);
    }

    if (*action && strcmp(action, "chat") && strcmp(action, "setup_home"))
    {
        if (!strncmp(action, "guide_", 6))
        {
            return home(json_string("Эта кнопка устарела. Напиши своими словами, что нужно сделать."), active);
        }

        return wizard(action, selection, text);
    }

    if (!strcmp(text, "/help"))
    {
        const char* help = "Напиши своими словами, что хочешь получить. Можно сразу указать тему и аудиторию.\n\n"
                           "«Сделай курс о комиссиях»\n"
                           "«Придумай пост для канала»\n"
                           "«Дай отчёт за неделю»\n"
                           "«Как подключить канал?»\n\n"
                           "Чтобы обсудить проект, спроси «Что уже сделано?». "
                           "Чтобы я сам предлагал задачи, напиши «Анализируй проект». "
                           "Отключить инициативу можно фразой «Не пиши первым».";
        return home(json_string(help), active);
    }

    const char* greeting = provider_direct() ? "👋 Я Atlas, твой личный помощник."
                                             : "👋 Я Atlas. Сейчас работает локальный эмулятор.";
    json_t* welcome = json_sprintf("%s\n\nНапиши своими словами, что нужно сделать. Например, "
                                   "«Дай отчёт за неделю» или «Придумай пост для канала».",
                                   greeting);
    return home(welcome, active);
}
