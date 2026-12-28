#include "apps/mcp_setup.h"
#include "core/registry.h"
#include "core/workflow.h"
#include "integrations/access.h"
#include "integrations/mcp.h"
#include "integrations/mcp_access.h"
#include "integrations/mcp_oauth.h"
#include "modules/setup/setup.h"
#include "providers/local.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct exchange
{
    PGconn* db;
    const struct atlas_config* config;
    const struct atlas_job* job;
    const char* url;
    const char* revision;
    bool invoke;
    uint64_t deadline;
    uint64_t next_check;
};

static bool current(void* data, const char* id)
{
    struct exchange* x = data;
    return !strcmp(id, x->url) && db_mcp_current(x->db, x->config, x->job, x->url, x->revision, x->invoke);
}

static bool alive(void* data)
{
    struct exchange* x = data;
    uint64_t now = registry_clock_ms();
    if (now >= x->deadline)
    {
        return false;
    }
    if (now < x->next_check)
    {
        return true;
    }

    x->next_check = now + 250;
    return db_renew(x->db, x->config, x->job);
}

static json_t* page(json_t* text)
{
    return text ? json_pack("{s:o,s:[]}", "text", text, "buttons") : NULL;
}

static bool add(json_t* reply, const char* label, const char* action, json_t* selection)
{
    json_t* button = json_pack("{s:s,s:s,s:o}", "text", label, "action", action,
                               "selection", selection ? json_incref(selection) : json_object());
    return button && !json_array_append_new(json_object_get(reply, "buttons"), button);
}

static json_t* finish(json_t* reply, bool ok)
{
    if (!ok)
    {
        json_decref(reply);
        return NULL;
    }
    return reply;
}

static json_t* back(json_t* reply)
{
    return finish(reply, add(reply, "К подключениям", "mcp_home", NULL));
}

static bool walt(json_t* reply, const char* label, const char* op)
{
    json_t* choice = json_pack("{s:s}", "op", op);
    bool ok = choice && add(reply, label, "mcp_walt", choice);
    json_decref(choice);
    return ok;
}

static bool walt_buttons(json_t* reply, bool connected)
{
    if (!connected)
    {
        return walt(reply, "🔌 Подключить Wallet", "connect");
    }

    return walt(reply, "👛 Проверить счёт", "account") &&
           walt(reply, "📋 Активные заявки", "orders") &&
           walt(reply, "📈 Позиции", "positions") &&
           walt(reply, "⏏️ Отключить Wallet", "disconnect");
}

json_t* mcp_walt_menu(PGconn* db, const struct atlas_config* config, const struct atlas_job* job)
{
    if (!json_object_size(job->profile))
    {
        return page(json_string("Сначала выбери модель для проекта. Затем открой «Интеграции»."));
    }

    json_t* data = db_mcp_list(db, config, job, 0);
    if (!data)
    {
        return NULL;
    }

    bool connected = json_is_true(json_object_get(data, "walt"));
    json_decref(data);
    const char* message = connected ? "Wallet подключён к этому проекту. Сильные сигналы приходят в фоне. Сигнал по активу можно запросить вручную."
                                    : "Для аналитики без торговли отправь /walt readonly. Кнопка «Подключить Wallet» "
                                      "запросит perps.trade, если торговый доступ разрешён. "
                                      "Открой ссылку на компьютере с Docker и выбери агентский субсчёт в Walt.";
    json_t* reply = page(json_sprintf("👛 Wallet MCP\n\n%s\n\nДля заявок задай /walt limits. Каждую заявку ты подтверждаешь отдельно. "
                                      "При торговле с плечом можно потерять всю маржу.",
                                      message));
    return finish(reply, reply && walt_buttons(reply, connected) && add(reply, "Назад", "mcp_home", NULL));
}

static bool more(json_t* reply, const char* action, json_t* selection, int offset)
{
    json_t* next = selection ? json_copy(selection) : json_object();
    bool ok = next && !json_object_set_new(next, "offset", json_integer(offset)) &&
              add(reply, "Дальше", action, next);
    json_decref(next);
    return ok;
}

json_t* mcp_setup_menu(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, const char* legacy)
{
    int offset = (int)json_integer_value(json_object_get(job->selection, "offset"));
    json_t* data = db_mcp_list(db, config, job, offset);
    bool connected = json_is_true(json_object_get(data, "walt"));
    json_t* items = json_object_get(data, "items");
    const char* description = connected ? "подключён. Напиши «Дай сигнал»."
                                        : "подключи агентский субсчёт Walt для котировок и торговли. "
                                          "Каждую заявку ты подтверждаешь отдельно.";
    json_t* reply = page(json_sprintf("🔌 Интеграции\n\nWallet MCP · %s\n\n"
                                      "Для другого сервера нужен адрес HTTPS.%s%s%s",
                                      description,
                                      legacy ? "\n\n" : "", legacy ? legacy : "",
                                      legacy ? "\n/mcp list имя · /mcp off имя · /mcp on имя" : ""));
    bool ok = data && reply && walt_buttons(reply, connected) &&
              add(reply, "Добавить MCP-сервер", "mcp_add", NULL);
    size_t i;
    json_t* item;
    json_array_foreach(items, i, item)
    {
        if (i == 6)
        {
            ok = ok && more(reply, "mcp_home", NULL, offset + 6);
            break;
        }
        const char* url = json_text(item, "url");
        const char* host = strstr(url, "://");
        host = host ? host + 3 : url;
        json_t* label = json_sprintf("%s %.50s%s", json_is_true(json_object_get(item, "enabled")) ? "✓" : "○",
                                     host, strlen(host) > 50 ? "…" : "");
        ok = ok && label && add(reply, json_string_value(label), "mcp_show", item);
        json_decref(label);
    }
    ok = ok && (!offset || add(reply, "К началу", "mcp_home", NULL));
    if (setup_assistant_enabled())
    {
        json_t* channel = json_pack("{s:s}", "op", "status");
        ok = ok && channel && add(reply, "📣 Канал", "channel_nav", channel) &&
             add(reply, "Назад", "setup_home", NULL);
        json_decref(channel);
    }
    json_decref(data);
    return finish(reply, ok);
}

static json_t* ask(const char* action, json_t* selection, json_t* message)
{
    json_t* reply = page(message);
    bool ok = reply && !json_object_set_new(reply, "prompt", json_string(action)) &&
              !json_object_set_new(reply, "selection", selection ? json_incref(selection) : json_object()) &&
              add(reply, "Отмена", "mcp_home", NULL);
    return finish(reply, ok);
}

static json_t* address(bool again)
{
    return ask("mcp_url", NULL, json_sprintf("%sПришли одним сообщением публичный HTTPS-адрес MCP "
                                             "(Streamable HTTP), например https://example.org/mcp.\n"
                                             "Без ключа, параметров и логина. Проверю сервер и сохраню подключение при успехе.",
                                             again ? "Адрес отклонён. " : ""));
}

static json_t* key_prompt(json_t* choice)
{
    return ask("mcp_key", choice, json_sprintf("Получатель — %s\nПришли отдельным сообщением Bearer и через пробел токен "
                                               "только для чтения. Он пройдёт через Telegram. Попробую удалить сообщение "
                                               "и сохраню ключ в зашифрованном виде после проверки. Для отмены нажми кнопку.",
                                               json_text(choice, "url")));
}

static json_t* change(json_t* reply, json_t* choice, const char* op, json_t* catalog)
{
    json_t* data = json_copy(choice);
    bool ok = data && !json_object_set_new(data, "op", json_string(op)) &&
              (!catalog || !json_object_set(data, "catalog", catalog)) &&
              !json_object_set(reply, "mcp_endpoint", data);
    json_decref(data);
    return finish(reply, ok);
}

static int compare_names(const void* left, const void* right)
{
    return strcmp(*(const char* const*)left, *(const char* const*)right);
}

static bool authorization(json_t* reply, json_t* choice)
{
    return (!mcp_callback_enabled() || add(reply, "Войти через OAuth", "mcp_oauth", choice)) &&
           add(reply, "Указать Bearer-токен", "mcp_auth", choice);
}

static json_t* details(json_t* choice, json_t* catalog, bool enabled, const char* title, int offset)
{
    json_t* reply = page(json_sprintf("%s\n%s\nИнструментов — %zu. Запуск вручную, только чтение.",
                                      title, json_text(choice, "url"), json_object_size(catalog)));
    bool ok = reply != NULL;
    // PostgreSQL reorders JSONB keys. Keep the same page boundaries after saving.
    const char* names[256];
    int count = 0;
    const char* name;
    json_t* entry;
    json_object_foreach(catalog, name, entry)
    {
        if (count == 256)
        {
            return finish(reply, false);
        }
        names[count++] = name;
    }

    qsort(names, (size_t)count, sizeof(names[0]), compare_names);
    for (int i = offset; enabled && i >= 0 && i < count; i++)
    {
        if (i == offset + 8)
        {
            ok = ok && more(reply, "mcp_show", choice, offset + 8);
            break;
        }
        json_t* tool = json_copy(choice);
        ok = ok && tool && !json_object_set_new(tool, "tool", json_string(names[i])) && add(reply, names[i], "mcp_tool", tool);
        json_decref(tool);
    }

    ok = ok && add(reply, enabled ? "Обновить инструменты" : "Включить", "mcp_refresh", choice) &&
         authorization(reply, choice) &&
         (!enabled || add(reply, "Отключить", "mcp_off", choice)) &&
         add(reply, "Удалить", "mcp_remove", choice);
    return back(finish(reply, ok));
}

static bool safe_result(json_t* value, const char* header, size_t limit)
{
    char* encoded = json_dumps(value, JSON_COMPACT | JSON_ENCODE_ANY);
    bool ok = encoded && strlen(encoded) <= limit &&
              (!header || !strstr(encoded, header + strlen("Authorization: Bearer ")));
    free(encoded);
    return ok;
}

// Keep only contract fields. Descriptions, icons, prompts and other
// server-supplied content must not become commands or model instructions.
static json_t* contract(json_t* tools, const char* header)
{
    json_t* catalog = json_object();
    const char* name;
    json_t* tool;
    json_object_foreach(tools, name, tool)
    {
        if (strspn(name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-") != strlen(name))
        {
            continue;
        }
        json_t* hints = json_object_get(tool, "annotations");
        bool read = json_is_true(json_object_get(hints, "readOnlyHint")) && !json_is_true(json_object_get(hints, "destructiveHint"));
        json_t* entry = json_pack("{s:O,s:b}", "input", json_object_get(tool, "inputSchema"), "read", read);
        json_t* output = json_object_get(tool, "outputSchema");
        bool ok = entry && (!output || !json_object_set(entry, "output", output)) && !json_object_set(catalog, name, entry);
        json_decref(entry);
        if (!ok)
        {
            json_decref(catalog);
            return NULL;
        }
    }

    return finish(catalog, tools && safe_result(catalog, header, 512 * 1024));
}

// Accept the SDK's schema subset with the optional descriptive fields often
// emitted by MCP servers. Never loosen the SDK's validation for other modules.
static bool normalize(json_t* schema, unsigned depth)
{
    if (!json_is_object(schema) || depth > 12)
    {
        return false;
    }

    json_object_del(schema, "title");
    json_object_del(schema, "description");
    json_object_del(schema, "$schema");
    json_object_del(schema, "default");
    if (strcmp(json_text(schema, "type"), "object"))
    {
        return true;
    }

    if ((!json_object_get(schema, "properties") && json_object_set_new(schema, "properties", json_object())) ||
        (!json_object_get(schema, "required") && json_object_set_new(schema, "required", json_array())) ||
        (!json_object_get(schema, "additionalProperties") && json_object_set_new(schema, "additionalProperties", json_false())))
    {
        return false;
    }

    const char* name;
    json_t* item;
    json_object_foreach(json_object_get(schema, "properties"), name, item)
    {
        if (!normalize(item, depth + 1))
        {
            return false;
        }
    }
    return true;
}

static bool accepts(json_t* schema, json_t* value)
{
    json_t* copy = json_deep_copy(schema);
    bool ok = normalize(copy, 0) && schema_valid(copy) && (!value || schema_accepts(copy, value));
    json_decref(copy);
    return ok;
}

static json_t* tool_form(json_t* selection, json_t* entry, const char* input)
{
    const char* name = json_text(selection, "tool");
    json_t* schema = json_object_get(entry, "input");
    json_t* output = json_object_get(entry, "output");
    if (!json_is_true(json_object_get(entry, "read")))
    {
        return back(page(json_string("Нет отметки readOnlyHint или возможна запись. Вызов заблокирован.")));
    }
    if (!accepts(schema, NULL) || (output && !accepts(output, NULL)))
    {
        return back(page(json_string("Atlas пока не может проверить схему этого инструмента. Запуск недоступен.")));
    }

    json_t* args = input ? json_loads(input, JSON_REJECT_DUPLICATES, NULL) : NULL;
    if (!input && !json_object_size(json_object_get(schema, "properties")))
    {
        args = json_object();
    }

    if (!args || !accepts(schema, args))
    {
        json_decref(args);
        char* fields = json_dumps(schema, JSON_COMPACT);
        json_t* prompt = fields && strlen(fields) < 2800
                             ? json_sprintf("%s%s · %s\nОтправь аргументы одним JSON-объектом без секретов.\n%s",
                                            input ? "Аргументы не подходят. " : "", json_text(selection, "url"), name, fields)
                             : NULL;
        free(fields);
        return prompt ? ask("mcp_args", selection, prompt) : back(page(json_string("Слишком большая схема для ввода в Telegram.")));
    }

    json_t* choice = json_copy(selection);
    char* encoded = json_dumps(args, JSON_COMPACT);
    const char* message = "Вызвать %s на %s?\n%s\nСервер заявил режим чтения. Подтверждай только для доверенного сервера.";
    json_t* reply = encoded ? page(json_sprintf(message, name, json_text(selection, "url"), encoded)) : NULL;
    free(encoded);
    bool ok = reply && choice && !json_object_set(choice, "args", args) && add(reply, "Выполнить один раз", "mcp_call", choice);
    json_decref(choice);
    json_decref(args);
    return back(finish(reply, ok));
}

static json_t* invoke(struct mcp_connection* connection, json_t* entry, json_t* selection)
{
    const char* name = json_text(selection, "tool");
    json_t* input = json_object_get(entry, "input");
    json_t* output = json_object_get(entry, "output");
    json_t* args = json_object_get(selection, "args");
    if (!args || !json_is_true(json_object_get(entry, "read")) || !accepts(input, args))
    {
        return back(page(json_string("Вызов отклонён. Проверь инструмент и параметры.")));
    }

    json_t* value = mcp_invoke(connection, name, input, output, args);
    if (!value || (output && !accepts(output, value)) || !safe_result(value, connection->authorization, 3500))
    {
        json_decref(value);
        return back(page(json_string("Нет проверенного ответа. Проверь подключение, схему и размер результата.")));
    }

    char* encoded = json_dumps(value, JSON_COMPACT | JSON_ENCODE_ANY);
    json_t* reply = encoded ? page(json_sprintf("Ответ MCP · %s\n%s", name, json_is_string(value) ? json_string_value(value) : encoded)) : NULL;
    free(encoded);
    json_decref(value);
    return back(reply);
}

static json_t* probe(struct mcp_connection* connection, json_t* choice, const struct atlas_job* job, bool deleted)
{
    bool pending = json_object_get(job->event, "mcp_key") != NULL;
    json_t* tools = mcp_discover(connection);
    json_t* catalog = contract(tools, connection->authorization);
    json_decref(tools);

    if (!catalog)
    {
        bool denied = connection->status == 401 || connection->status == 403;
        const char* error = denied ? "Сервер отклонил доступ. Выбери способ входа."
                                   : "Не удалось получить список инструментов. Проверь адрес Streamable HTTP и доступ.";
        json_t* reply = page(json_sprintf("%s\n%s%s", error, connection->endpoint,
                                          pending && !deleted ? "\nУдали сообщение с токеном вручную." : ""));
        bool ok = authorization(reply, choice) && add(reply, "Другой адрес", "mcp_add", NULL);
        reply = back(finish(reply, ok));
        return pending ? change(reply, choice, "discard", NULL) : reply;
    }

    json_t* next = json_pack("{s:s,s:o}", "url", connection->endpoint, "rev", json_sprintf("%lld", (long long)job->id));
    const char* title = pending && !deleted ? "Сервер подключён. Удали сообщение с токеном вручную." : "Сервер подключён.";
    json_t* reply = next ? details(next, catalog, true, title, 0) : NULL;
    json_decref(next);
    reply = change(reply, choice, "save", catalog);
    json_decref(catalog);
    if (!strcmp(job->action, "mcp_complete"))
    {
        return finish(reply, !json_object_set_new(json_object_get(reply, "mcp_endpoint"), "auth", json_string("oauth")));
    }
    return reply;
}

static json_t* exchange(struct exchange* x, json_t* choice, json_t* server, bool deleted)
{
    bool pending = !strcmp(x->job->action, "mcp_key") || !strcmp(x->job->action, "mcp_complete");
    bool locked = json_is_true(json_object_get(server, "locked"));
    char* header = NULL;
    if (pending || locked)
    {
        PGresult* result = db_mcp_cipher(x->db, x->config, x->job, x->url, pending);
        if (result)
        {
            header = mcp_unseal(x->url, (unsigned char*)PQgetvalue(result, 0, 0), PQgetlength(result, 0, 0));
        }
        PQclear(result);
        if (!header)
        {
            json_t* reply = back(page(json_string("Токен недоступен. Удали сообщение с ключом, затем повтори подключение.")));
            return pending ? change(reply, choice, "discard", NULL) : reply;
        }
    }

    struct mcp_connection connection = {
        .id = x->url,
        .endpoint = x->url,
        .alive = alive,
        .authorized = current,
        .context = x,
        .managed = true,
        .read_only = true,
        .authorization = header,
    };
    json_t* selected = x->job->selection;
    json_t* entry = json_object_get(json_object_get(server, "catalog"), json_text(selected, "tool"));
    json_t* reply = x->invoke ? invoke(&connection, entry, selected) : probe(&connection, choice, x->job, deleted);
    access_release(header);
    return reply;
}

static bool login_alive(void* data)
{
    struct exchange* x = data;
    if (registry_clock_ms() >= x->next_check && !current(x, x->url))
    {
        return false;
    }
    return alive(x);
}

static json_t* login(struct exchange* x, json_t* choice, json_t* server)
{
    char job[21];
    int length = snprintf(job, sizeof(job), "%lld", (long long)x->job->id);
    if (length <= 0 || (size_t)length >= sizeof(job) || !mcp_callback_enabled() || !current(x, x->url))
    {
        return back(page(json_string("Вход недоступен. Открой /mcp заново.")));
    }
    struct mcp_login oauth = {.db = x->db, .url = x->url, .job = job, .alive = login_alive, .context = x};
    json_t* reply;
    if (!strcmp(x->job->action, "mcp_oauth"))
    {
        json_t* link = mcp_login_start(&oauth);
        if (!link)
        {
            reply = page(json_string("Не удалось начать OAuth. Нужна автоматическая регистрация публичного клиента с PKCE."));
            return back(finish(reply, add(reply, "Указать Bearer-токен", "mcp_auth", choice)));
        }
        reply = page(json_sprintf("Вход для %s\nОткрой ссылку на компьютере с Docker. Проверь адрес и права в браузере. "
                                  "Разреши только чтение. В течение трёх минут вернись сюда и нажми «Завершить вход».\n%s",
                                  x->url, json_string_value(link)));
        json_decref(link);
    }
    else
    {
        enum mcp_login_result status = mcp_login_finish(&oauth);
        if (status == MCP_LOGIN_READY)
        {
            return exchange(x, choice, server, true);
        }
        if (status == MCP_LOGIN_FAILED)
        {
            reply = page(json_string("Вход не завершён или истёк. Начни авторизацию заново."));
            return back(finish(reply, authorization(reply, choice)));
        }
        reply = page(json_string("Ожидаю подтверждения в браузере. Используй ссылку из предыдущего сообщения."));
    }

    return back(finish(reply, add(reply, "Завершить вход", "mcp_complete", choice)));
}

static json_t* manage(struct exchange* x, json_t* choice, json_t* server, bool deleted)
{
    json_t* selection = x->job->selection;
    const char* action = x->job->action;
    bool enabled = json_is_true(json_object_get(server, "enabled"));
    json_t* catalog = json_object_get(server, "catalog");

    if (!strcmp(action, "mcp_oauth") || !strcmp(action, "mcp_complete"))
    {
        return login(x, choice, server);
    }
    if (!strcmp(x->url, "https://wallettg.net/bot-relay/public-api/mcp"))
    {
        return mcp_walt_menu(x->db, x->config, x->job);
    }
    if (!strcmp(action, "mcp_auth"))
    {
        return key_prompt(choice);
    }
    if (!strcmp(action, "mcp_url") && !catalog)
    {
        return exchange(x, choice, server, deleted);
    }
    if (!strcmp(action, "mcp_key"))
    {
        if (!strcmp(json_text(x->job->event, "mcp_key"), "cancelled"))
        {
            return back(page(json_string("Ввод ключа отменён.")));
        }
        if (strcmp(json_text(x->job->event, "mcp_key"), "pending"))
        {
            return back(page(json_string("Токен не сохранён. Удали сообщение и повтори ввод в формате Bearer с пробелом перед токеном.")));
        }
        return exchange(x, choice, server, deleted);
    }
    if (!catalog)
    {
        return back(page(json_string("Этот сервер уже удалён.")));
    }
    if (!strcmp(action, "mcp_refresh") || (enabled && x->invoke))
    {
        return exchange(x, choice, server, deleted);
    }
    if (!strcmp(action, "mcp_off"))
    {
        return change(back(page(json_string("Подключение отключено. Ключ сохранён."))), choice, "disable", NULL);
    }
    if (!strcmp(action, "mcp_remove"))
    {
        json_t* reply = page(json_sprintf("Удалить подключение и сохранённый ключ для %s?", x->url));
        return back(finish(reply, add(reply, "Да, удалить", "mcp_delete", choice)));
    }
    if (!strcmp(action, "mcp_delete"))
    {
        return change(back(page(json_string("Подключение и локальный ключ удалены."))), choice, "remove", NULL);
    }
    if (enabled && (!strcmp(action, "mcp_tool") || !strcmp(action, "mcp_args")))
    {
        json_t* entry = json_object_get(catalog, json_text(selection, "tool"));
        return tool_form(selection, entry, !strcmp(action, "mcp_args") ? json_text(x->job->event, "text") : NULL);
    }

    return details(choice, catalog, enabled, enabled ? "Сервер подключён." : "Сервер отключён.",
                   (int)json_integer_value(json_object_get(selection, "offset")));
}

json_t* mcp_setup_reply(PGconn* db, const struct atlas_config* config, const struct atlas_job* job, bool deleted)
{
    const char* action = job->action;
    if (!strcmp(action, "mcp_home"))
    {
        return mcp_setup_menu(db, config, job, NULL);
    }
    if (!strcmp(action, "mcp_walt"))
    {
        return back(page(json_string("Для Wallet MCP выбери модель проекта в Tooken Club и снова открой «Интеграции».")));
    }
    if (!strcmp(action, "mcp_add"))
    {
        return address(false);
    }

    bool entering = !strcmp(action, "mcp_url");
    const char* url = entering ? json_text(job->event, "text") : json_text(job->selection, "url");
    if (!mcp_address(url))
    {
        return entering ? address(true) : back(page(json_string("Подключение недоступно. Открой /mcp заново.")));
    }

    json_t* server = db_mcp_server(db, config, url);
    if (!server)
    {
        return NULL;
    }
    if (!entering && strcmp(json_text(job->selection, "rev"), json_text(server, "rev")))
    {
        json_decref(server);
        return back(page(json_string("Подключение уже изменилось. Открой /mcp заново.")));
    }

    json_t* revision = json_object_get(server, "rev");
    struct exchange x = {
        .db = db,
        .config = config,
        .job = job,
        .url = url,
        .revision = json_string_value(revision),
        .invoke = !strcmp(action, "mcp_call"),
        .deadline = registry_clock_ms() + 20000,
    };
    json_t* choice = json_pack("{s:s}", "url", url);
    bool ok = choice && (!revision || !json_object_set(choice, "rev", revision));
    json_t* reply = ok ? manage(&x, choice, server, deleted) : NULL;
    json_decref(choice);
    json_decref(server);
    return reply;
}
