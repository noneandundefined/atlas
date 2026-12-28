#include "providers/local.h"
#include "providers/protocol.h"
#include "providers/policy.h"
#include "providers/budget.h"
#include "providers/tooken.h"

#include <openssl/crypto.h>
#include <openssl/evp.h>

#include <curl/curl.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const struct
{
    const char* code;
    const char* text;
    const char* action;
} errors[] = {
    {"budget", "Запрос превышает лимит токенов или расходов. Сократи запрос или проверь лимиты.", "models"},
    {"tariff", "Не задан тариф для адреса и модели. Проверь ATLAS_MODEL_PRICES на сервере.", "models"},
    {"tool_step", "Остановил цепочку. Проверь доступ, аргументы и повторы инструментов в /modules.", "models"},
    {"disabled_budget", "Бюджет равен нулю. Выбери бесплатную модель или задай ATLAS_TURN_MICROUSD на сервере.", "models"},
    {"tools", "Модель не поддерживает вызов инструментов. Выбери другую модель в /providers.", "models"},
    {"images", "Генерация изображений недоступна. Проверь подключение модели для обложек.", "models"},
    {"vision", "Модель аналитики не принимает фото. Выбери модель со зрением для аналитики в /providers. Изображение не отправлял.", "models"},
    {"vision_input", "Не удалось подготовить изображения. Прикрепи от одного до трёх снимков и укажи вопрос.", "review"},
    {"vision_incomplete", "Модель не завершила разбор. Повторно изображения не отправлял. Попробуй задать более узкий вопрос.", "review"},
    {"vision_request", "Сервис отклонил запрос на анализ изображений. Проверь поддержку фото выбранной моделью. Повторно запрос не отправлял.", "models"},
    {"audio", "Распознавание у провайдера не подключено. Пришли голосовое без команды, и я распознаю его локально.", "models"},
    {"image_failed", "Не получил готовое изображение. Проверь доступ к генерации и баланс. Повторно запрос не отправлял.", "models"},
    {"image_busy", "Не получил изображение. Сервис генерации временно недоступен. Попробуй позже.", "review"},
    {"image_request", "Сервис отклонил запрос на изображение. Попробуй более короткое описание.", "review"},
    {"image_limit", "Изображение слишком большое для обработки. Запрос не повторял.", "review"},
    {"image_model", "Модель изображений недоступна на этом ключе. Проверь доступ в Tooken Club.", "models"},
    {"certificate", "Не удалось проверить сертификат. Проверь адрес и доверенный центр сертификации.", "address"},
    {"key", "Неверный или отозванный ключ. Выбери другой.", "keys"},
    {"access", "Недостаточно прав. Проверь доступ ключа.", "keys"},
    {"address", "Неверный адрес API. Исправь адрес.", "address"},
    {"model", "Модель не найдена. Проверь ID.", "manual"},
    {"quota", "Лимит провайдера исчерпан. Выбери другой ключ.", "keys"},
    {"format", "Не удалось получить полный ответ модели. Действия не выполнены. Попробуй ещё раз.", "review"},
    {"decision", "Ответ модели не прошёл проверку. Действие не выполнено. Можно ответить на исходное сообщение и уточнить, что изменить.", "review"},
    {"truncated", "Ответ модели оборвался. Ничего не отправлял. Попробуй попросить короткий вариант.", "review"},
    {"timeout", "Время ожидания ответа модели истекло. Действия не выполнены.", "review"},
    {"dns", "Не удалось найти адрес сервиса модели. Проверь DNS и адрес подключения.", "address"},
    {"connect", "Не удалось установить соединение с сервисом модели. Проверь доступность подключения.", "review"},
    {"upstream", "Сервис модели вернул серверную ошибку. Повтори запрос позже.", "review"},
    {"network", "Сервис недоступен. Повтори проверку позже.", "review"},
};

static size_t error_index(const char* code)
{
    for (size_t i = 0; i < sizeof(errors) / sizeof(errors[0]); i++)
    {
        if (!strcmp(code, errors[i].code))
        {
            return i;
        }
    }

    return sizeof(errors) / sizeof(errors[0]) - 1;
}

const char* provider_error(const char* code)
{
    if (code && !strcmp(code, "uncertain"))
    {
        return "Результат прошлого запроса неизвестен. Повторный вызов остановлен.";
    }

    if (code && !strcmp(code, "scope"))
    {
        return "Проект, разрешения или версия инструмента изменились. Отправь поручение заново.";
    }

    return errors[error_index(code)].text;
}

const char* provider_recovery(const char* code)
{
    return errors[error_index(code)].action;
}

const char* json_text(const json_t* object, const char* field)
{
    const char* value = json_string_value(json_object_get(object, field));
    return value ? value : "";
}

static json_t* read_vault(void)
{
    const char* path = getenv("ATLAS_KEY_FILE");

    if (!path)
    {
        return json_array();
    }

    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);

    if (fd < 0)
    {
        return json_array();
    }

    struct stat info;
    json_t* items = NULL;

    if (!fstat(fd, &info) && S_ISREG(info.st_mode) && !(info.st_mode & 0077) &&
        info.st_uid == geteuid() && info.st_size <= 1024 * 1024)
    {
        items = json_loadfd(fd, JSON_REJECT_DUPLICATES, NULL);
    }

    close(fd);
    return items;
}

static bool credential_file(const char* name, char secret[1026])
{
    const char* root = getenv("ATLAS_CREDENTIALS_DIR");
    if (!root || *root != '/' || !*name || strlen(name) > 64 ||
        strspn(name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") != strlen(name))
    {
        return false;
    }

    int dir = open(root, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (dir < 0)
    {
        return false;
    }

    int fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    close(dir);
    if (fd < 0)
    {
        return false;
    }

    struct stat info;
    bool ok = !fstat(fd, &info) && S_ISREG(info.st_mode) && info.st_uid == geteuid() &&
              !(info.st_mode & 0077) && info.st_size > 0 && info.st_size <= 1025 &&
              read(fd, secret, 1026) == info.st_size;
    close(fd);
    if (!ok)
    {
        return false;
    }

    size_t n = (size_t)info.st_size;
    if (secret[n - 1] == '\n')
    {
        n--;
    }

    secret[n] = 0;
    for (size_t i = 0; i < n; i++)
    {
        if (secret[i] < '!' || secret[i] > '~')
        {
            return false;
        }
    }

    return n && n <= 1024;
}

// The vault only supplies labels and references outside this adapter. A demo
// reference cannot be used by the direct transport, even after reconfiguration.
static json_t* credentials(const json_t* profile, char* secret)
{
    const char* base = json_text(profile, "base_url");
    const char* ref = json_text(profile, "secret_ref");
    bool direct = provider_direct();
    if (!provider_permitted(profile))
    {
        return NULL;
    }

    if (direct && !strcmp(json_text(profile, "auth"), "none"))
    {
        if (secret && strcmp(ref, "local-anonymous"))
        {
            return NULL;
        }

        return json_pack("[{s:s,s:s}]", "label", "Без ключа", "secret_ref", "local-anonymous");
    }

    json_t* result = json_array();
    json_t* catalog = local_catalog();
    json_t* vault = read_vault();
    bool valid = !secret;
    if (!result || !catalog || !json_is_array(vault))
    {
        goto fail;
    }

    size_t index;
    json_t* entry;
    json_array_foreach(catalog, index, entry)
    {
        if (!direct && !strcmp(json_text(entry, "base_url"), base))
        {
            json_t* item = json_pack("{s:s,s:s,s:s,s:b}", "base_url", base,
                                     "secret_ref", "fixture-default", "label", "Демонстрационный ключ",
                                     "demo", 1);
            if (!item || json_array_append_new(vault, item))
            {
                goto fail;
            }
            break;
        }
    }

    json_array_foreach(vault, index, entry)
    {
        const char* id = json_text(entry, "secret_ref");
        const char* label = json_text(entry, "label");
        const char* file = json_text(entry, "credential");
        bool demo = json_is_true(json_object_get(entry, "demo")) ||
                    !strcmp(json_text(entry, "secret"), "atlas-local-fixture");
        if (strcmp(json_text(entry, "base_url"), base) || !*id || !*label ||
            (direct ? !*file || demo : !demo))
        {
            continue;
        }

        if (secret && !strcmp(ref, id))
        {
            if (direct)
            {
                valid = credential_file(file, secret);
            }
            else
            {
                memcpy(secret, "atlas-local-fixture", sizeof("atlas-local-fixture"));
                valid = true;
            }
        }

        json_t* item = json_pack("{s:s,s:s}", "label", label, "secret_ref", id);
        if (!item || json_array_append_new(result, item))
        {
            goto fail;
        }
    }

    if (tooken_profile(profile) && (!secret || !valid))
    {
        bool resolved = tooken_credentials(profile, result, secret);
        valid = valid || resolved;
    }

    if (!valid)
    {
        goto fail;
    }

    json_decref(vault);
    json_decref(catalog);
    return result;

fail:
    json_decref(vault);
    json_decref(catalog);
    json_decref(result);
    return NULL;
}

json_t* provider_keys(const json_t* profile)
{
    return credentials(profile, NULL);
}

static struct http_response send_request(const json_t* profile, struct http_request* request, bool list)
{
    struct http_response response = {.status = 401};
    char secret[1026] = {0};
    char authorization[1120] = {0};
    json_t* keys = credentials(profile, secret);
    if (!keys)
    {
        goto cleanup;
    }

    bool direct = provider_direct();
    const char* auth = json_text(profile, "auth");
    const char* protocol = json_text(profile, "protocol");
    const char* header = json_text(profile, "header");
    if (!direct)
    {
        header = "";
        if (!list && !strcmp(protocol, "gemini"))
        {
            header = "x-goog-api-key";
        }
        else if (!list && !strcmp(protocol, "anthropic"))
        {
            header = "x-api-key";
        }

        auth = *header ? "header" : "bearer";
    }

    if (*secret)
    {
        const char* name = !strcmp(auth, "header") ? header : "Authorization";
        const char* prefix = !strcmp(auth, "header") ? "" : "Bearer ";
        int n = snprintf(authorization, sizeof(authorization), "%s: %s%s", name, prefix, secret);
        if (n <= 0 || (size_t)n >= sizeof(authorization))
        {
            goto cleanup;
        }

        request->authorization = authorization;
    }

    if (direct)
    {
        request->public_https = !json_is_true(json_object_get(profile, "local"));
        request->headers = json_object_get(profile, "headers");
        const char* ca = getenv("ATLAS_PROVIDER_CA");
        request->ca_file = ca && *ca ? ca : NULL;
    }

    if (!strcmp(protocol, "anthropic") && !json_object_get(request->headers, "anthropic-version"))
    {
        request->extra_header = "anthropic-version: 2023-06-01";
    }

    response = http_post(request);

cleanup:
    OPENSSL_cleanse(secret, sizeof(secret));
    OPENSSL_cleanse(authorization, sizeof(authorization));
    json_decref(keys);
    return response;
}

json_t* provider_models(const json_t* profile)
{
    bool direct = provider_direct();
    json_t* url = direct ? json_sprintf("%s/%s", json_text(profile, "base_url"), json_text(profile, "models_method")) : json_string("http://emulator:8090/models");
    if (!url || !provider_permitted(profile))
    {
        json_decref(url);
        return json_array();
    }

    json_t* entry = direct ? NULL : provider_entry(json_text(profile, "base_url"), json_text(profile, "protocol"));
    json_t* body = direct ? NULL : json_pack("{s:s}", "name", json_text(entry, "name"));
    json_decref(entry);
    struct http_request request = {.url = json_string_value(url), .body = body, .get = direct};
    struct http_response response = send_request(profile, &request, true);
    bool gemini = !strcmp(json_text(profile, "protocol"), "gemini");
    json_t* models = json_object_get(response.body, direct && !gemini ? "data" : "models");
    json_t* result = json_array();
    if (response.status == 200 && !json_object_get(response.body, "error"))
    {
        size_t index;
        json_t* item;
        json_array_foreach(models, index, item)
        {
            const char* id = direct ? json_text(item, gemini ? "name" : "id") : json_string_value(item);
            if (id && gemini && !strncmp(id, "models/", 7))
            {
                id += 7;
            }

            if (id && *id && strlen(id) <= 160 && !strpbrk(id, "\r\n\t?#@ ") &&
                json_array_append_new(result, json_string(id)))
            {
                json_decref(result);
                result = NULL;
                break;
            }
        }
    }

    json_decref(url);
    json_decref(response.body);
    json_decref(body);
    return result;
}

static bool tools_allowed(const json_t* profile)
{
    if (tooken_profile(profile))
    {
        const char* model = getenv("ATLAS_TELEGRAM_TOOL_MODEL");
        return model && *model && !strcmp(model, json_text(profile, "model"));
    }

    return !provider_direct() || json_is_true(json_object_get(profile, "tools"));
}

bool provider_tools_enabled(const json_t* profile)
{
    return tools_allowed(profile) && json_is_true(json_object_get(json_object_get(profile, "capabilities"), "tools"));
}

static json_t* capabilities(const json_t* profile, const json_t* response)
{
    // The local service declares its streaming mode in the neutral probe.
    // Only the adapter decides which features it can expose to the caller.
    json_t* streaming = provider_direct() ? json_object_get(profile, "stream") : json_object_get(response, "atlas_streaming");
    if (!json_is_boolean(streaming))
    {
        streaming = json_null();
    }

    bool tools = provider_direct() ? tools_allowed(profile) : json_is_true(json_object_get(response, "atlas_tools"));
    json_t* vision = json_object_get(profile, "vision");
    if (vision && strcmp(json_text(profile, "protocol"), "responses"))
    {
        vision = json_false();
    }

    return json_pack("{s:b,s:O,s:b,s:n,s:O,s:O,s:O}",
                     "chat", 1, "stream", streaming, "tools", tools,
                     "json_schema", "vision", vision ? vision : json_null(),
                     "images", *json_text(profile, "image_model") ? json_true() : json_null(),
                     "audio", *json_text(profile, "speech_model") ? json_true() : json_null());
}

const char* provider_transcribe(const json_t* profile, const void* wav, size_t wav_size,
                                const struct http_request* callbacks, json_t** text, struct provider_turn* usage)
{
    *text = NULL;
    const char* model = json_text(profile, "speech_model");
    if (!*model || !json_is_true(json_object_get(json_object_get(profile, "capabilities"), "audio")) ||
        !provider_permitted(profile) || !wav || wav_size < 44 || wav_size > (4 << 20))
    {
        return "audio";
    }

    json_int_t cost;
    const char* error = budget_media(profile, model, "speech_microusd", usage->spent_microusd, &cost);
    if (error)
    {
        return error;
    }

    const char* base = provider_direct() ? json_text(profile, "base_url") : "http://emulator:8090/v1";
    json_t* endpoint = json_sprintf("%s/audio/transcriptions", base);
    json_t* body = json_pack("{s:s}", "model", model);
    if (!body || !endpoint)
    {
        json_decref(endpoint);
        json_decref(body);
        return "format";
    }
    struct http_request request = {
        .url = json_string_value(endpoint),
        .body = body,
        .transcription_form = true,
        .model_request = true,
        .file = wav,
        .file_size = wav_size,
        .progress = callbacks->progress,
        .context = callbacks->context,
    };
    struct http_response response = send_request(profile, &request, false);
    json_decref(body);
    json_decref(endpoint);
    usage->cost_microusd = cost;
    usage->estimated = true;

    json_t* value = json_object_get(response.body, "text");
    if (!response.transport_error && !response.invalid && response.status == 200 &&
        !json_object_get(response.body, "error") && json_string_length(value) > 0 && json_string_length(value) <= 4000)
    {
        *text = json_incref(value);
    }
    json_decref(response.body);
    if (response.status == 401)
    {
        return "key";
    }
    if (response.transport_error == CURLE_OPERATION_TIMEDOUT)
    {
        return "timeout";
    }
    return *text ? NULL : "format";
}

static const char* image_error(const struct http_response* response, bool tooken)
{
    const char* code = json_text(json_object_get(response->body, "error"), "code");
    if (response->status == 401 || !strcmp(code, "invalid_api_key"))
    {
        return "key";
    }

    if (response->status == 402 || !strcmp(code, "insufficient_quota"))
    {
        return "quota";
    }

    if (response->transport_error == CURLE_OPERATION_TIMEDOUT || !strcmp(code, "upstream_timeout"))
    {
        return "timeout";
    }

    if (response->invalid || response->status == 413)
    {
        return "image_limit";
    }

    if (tooken && (response->status == 403 || response->status == 404 || !strcmp(code, "model_not_found")))
    {
        return "image_model";
    }

    if (tooken && (response->status >= 500 || response->status == 429 || !strcmp(code, "rate_limit_exceeded")))
    {
        return "image_busy";
    }

    if (tooken && (response->status == 400 || response->status == 422))
    {
        return "image_request";
    }

    return "image_failed";
}

const char* provider_image(const json_t* profile, const char* prompt, const char* source,
                           const struct http_request* callbacks, json_t** image, struct provider_turn* usage)
{
    *image = NULL;
    const char* model = json_text(profile, "image_model");
    if (!*model || !json_is_true(json_object_get(json_object_get(profile, "capabilities"), "images")))
    {
        return "images";
    }
    if (!provider_permitted(profile) || !prompt || !*prompt || strlen(prompt) > 4096)
    {
        return "address";
    }

    json_int_t cost;
    const char* error = budget_media(profile, model, "image_microusd", usage->spent_microusd, &cost);
    if (error)
    {
        return error;
    }

    const char* base = provider_direct() ? json_text(profile, "base_url") : "http://emulator:8090/v1";
    json_t* url = json_sprintf("%s/images/%s", base, source ? "edits" : "generations");
    bool tooken = tooken_profile(profile);
    json_t* body = tooken && !source ? json_pack("{s:s,s:s}", "model", model, "prompt", prompt)
                                     : json_pack("{s:s,s:s,s:s,s:s,s:i}", "model", model, "prompt", prompt,
                                                 "size", tooken ? "auto" : "1024x1024", "output_format", "png", "n", 1);
    if (source && !tooken)
    {
        json_t* images = json_pack("[{s:o}]", "image_url", json_sprintf("data:image/png;base64,%s", source));
        if (!images || json_object_set_new(body, "images", images))
        {
            json_decref(body);
            body = NULL;
        }
    }
    if (!body || !url)
    {
        json_decref(url);
        json_decref(body);
        return "format";
    }

    struct http_request request = {
        .url = json_string_value(url),
        .body = body,
        .progress = callbacks->progress,
        .context = callbacks->context,
        .json_limit = 6 << 20,
        .model_request = true,
        .image_request = true,
    };
    unsigned char* original = NULL;
    if (tooken && source)
    {
        size_t length = strlen(source);
        if (length >= 4 && length <= (6 << 20) && length % 4 == 0)
        {
            original = malloc(length);
        }
        int bytes = original ? EVP_DecodeBlock(original, (const unsigned char*)source, (int)length) : -1;
        if (bytes > 0)
        {
            bytes -= (source[length - 1] == '=') + (source[length - 2] == '=');
        }
        if (bytes < 8 || bytes > (4 << 20) || memcmp(original, "\x89PNG\r\n\x1a\n", 8))
        {
            free(original);
            json_decref(url);
            json_decref(body);
            return "image_failed";
        }
        request.file = original;
        request.file_size = (size_t)bytes;
    }

    struct http_response response = send_request(profile, &request, false);
    free(original);
    usage->cost_microusd = cost;
    usage->estimated = true;
    json_decref(url);
    json_decref(body);

    json_t* data = json_object_get(response.body, "data");
    json_t* png = json_object_get(json_array_get(data, 0), "b64_json");
    if (response.status == 200 && !response.transport_error && !response.cancelled &&
        !json_object_get(response.body, "error") && json_array_size(data) == 1 && json_is_string(png))
    {
        *image = json_incref(png);
    }
    error = *image ? NULL : image_error(&response, tooken);
    json_decref(response.body);
    return error;
}

static bool attach_vision(json_t* body, const json_t* images)
{
    const char* text = json_text(body, "input");
    if (!text[strspn(text, " \t\r\n")])
    {
        return false;
    }

    json_t* parts = json_pack("[{s:s,s:[{s:s,s:s}]}]", "role", "user", "content",
                              "type", "input_text", "text", text);
    json_t* content = json_object_get(json_array_get(parts, 0), "content");
    if (!content)
    {
        json_decref(parts);
        return false;
    }

    // Only the sandbox's JPEG payloads are added after text budgeting.
    // Their base64 and the 256 KiB text allowance together fit in 1 MiB.
    size_t remaining = 512 << 10;
    size_t i;
    json_t* image;
    json_array_foreach(images, i, image)
    {
        const char* data = json_string_value(image);
        size_t length = json_string_length(image);
        if (!data || length < 8 || length % 4 || length > (remaining + 2) / 3 * 4 || strncmp(data, "/9j/", 4))
        {
            goto fail;
        }

        size_t padding = (data[length - 1] == '=') + (data[length - 2] == '=');
        size_t bytes = length / 4 * 3 - padding;
        if (bytes > remaining ||
            strspn(data, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/") != length - padding)
        {
            goto fail;
        }

        remaining -= bytes;
        json_t* item = json_pack("{s:s,s:o}", "type", "input_image",
                                 "image_url", json_sprintf("data:image/jpeg;base64,%s", data));
        if (!item || json_array_append_new(content, item))
        {
            goto fail;
        }
    }

    return !json_object_set_new(body, "input", parts);

fail:
    json_decref(parts);
    return false;
}

static const char* generate(const json_t* profile, const char* text, const struct http_request* stream,
                            json_t** features, struct provider_turn* turn)
{
    if (!provider_permitted(profile))
    {
        return "address";
    }

    json_t* known = json_object_get(profile, "capabilities");
    bool tools = turn && json_array_size(turn->tools);
    if (tools && !provider_tools_enabled(profile))
    {
        return "tools";
    }

    // Tool arguments are decoded only from a complete, validated response.
    bool vision = turn && turn->vision;
    if (vision && (tools || turn->memory || turn->steps || !json_is_true(json_object_get(profile, "vision")) ||
                   !json_is_true(json_object_get(known, "vision")) ||
                   strcmp(json_text(profile, "protocol"), "responses")))
    {
        return "vision";
    }
    if (vision && (!json_array_size(turn->vision) || json_array_size(turn->vision) > 3))
    {
        return "vision_input";
    }

    bool streaming = stream && !vision && !tools && !(turn && (turn->buffered || turn->json_output)) &&
                     !json_is_false(json_object_get(known, "stream"));
    json_t* endpoint = protocol_url(profile, streaming);
    json_t* body = protocol_request(profile, text, streaming, turn ? turn->system : NULL, turn ? turn->tools : NULL);
    const char* url = json_string_value(endpoint);
    if (!provider_direct() && url)
    {
        const char* path = strchr(url + 8, '/');
        json_t* local = path ? json_sprintf("http://emulator:8090%s", path) : NULL;
        json_decref(endpoint);
        endpoint = local;
    }
    if (!body || !endpoint || (turn && turn->json_output && !protocol_json_output(profile, body)) ||
        (turn && (!protocol_history(profile, body, turn->memory) || !protocol_steps(profile, body, turn->steps))))
    {
        json_decref(body);
        json_decref(endpoint);
        return "format";
    }

    struct model_budget budget;
    if (!budget_prepare(&budget, profile, body) ||
        (vision && !budget_reserve_vision(&budget, json_array_size(turn->vision))))
    {
        json_decref(body);
        json_decref(endpoint);
        if (budget.missing_rate)
        {
            return "tariff";
        }
        return budget.disabled ? "disabled_budget" : "budget";
    }

    bool provider_default = !budget.output_limit;
    if (!budget_authorize(&budget, turn ? turn->spent_tokens : 0, turn ? turn->spent_microusd : 0))
    {
        json_decref(body);
        json_decref(endpoint);
        return "budget";
    }
    if (provider_default && !protocol_limit_output(profile, body, budget.output_limit))
    {
        json_decref(body);
        json_decref(endpoint);
        return "format";
    }

    if (vision && !attach_vision(body, turn->vision))
    {
        json_decref(body);
        json_decref(endpoint);
        return "vision_input";
    }

    struct http_request request = stream ? *stream : (struct http_request){0};
    request.model_request = stream != NULL;
    if (!streaming)
    {
        request.chunk = NULL;
    }

    request.url = json_string_value(endpoint);
    request.body = body;
    request.decode = protocol_delta;
    request.usage = protocol_usage;
    request.profile = profile;

    struct http_response response = send_request(profile, &request, false);
    json_decref(endpoint);
    protocol_usage(profile, response.body, &response.input_tokens, &response.output_tokens);
    if (provider_default && !response.output_tokens && response.body)
    {
        // Missing usage must not make a short reply consume all remaining funds.
        json_int_t bytes = (json_int_t)json_dumpb(response.body, NULL, 0, JSON_COMPACT);
        response.output_tokens = budget.output_limit && budget.output_limit < bytes ? budget.output_limit : bytes;
        budget.rate_estimated = true;
    }
    bool within_limit = budget_account(&budget, response.input_tokens, response.output_tokens);
    if (turn)
    {
        turn->input_tokens = response.input_tokens ? response.input_tokens : budget.input_limit;
        turn->output_tokens = response.output_tokens ? response.output_tokens : budget.output_limit;
        turn->cost_microusd = budget.cost;
        turn->estimated = budget.estimated;
    }

    const char* error = NULL;

    switch (response.status)
    {
    case 200:
        if (!within_limit)
        {
            error = "budget";
            break;
        }

        if (vision && json_object_get(response.body, "status") &&
            strcmp(json_text(response.body, "status"), "completed"))
        {
            error = "vision_incomplete";
            break;
        }

        if (turn && turn->json_output &&
            !strcmp(json_text(json_array_get(json_object_get(response.body, "choices"), 0), "finish_reason"), "length"))
        {
            error = "truncated";
            break;
        }
        if (!streaming || response.body)
        {
            if (tools)
            {
                turn->call = protocol_tool(profile, response.body);
                if (turn->call)
                {
                    break;
                }
            }

            const char* answer = protocol_text(profile, response.body);
            if (!answer || !*answer || (stream && !stream->chunk(stream->context, answer)))
            {
                error = "format";
            }
            else if (features)
            {
                *features = capabilities(profile, response.body);
                if (!*features)
                {
                    error = "format";
                }
            }
        }
        else if (!response.complete || response.invalid)
        {
            error = "format";
        }
        break;
    case 400:
        error = vision ? "vision_request" : "address";
        break;
    case 401:
        error = "key";
        break;
    case 403:
        error = "access";
        break;
    case 404:
        error = "model";
        break;
    case 429:
        error = "quota";
        break;
    default:
        if (vision && response.status == 422)
        {
            error = "vision_request";
        }
        else if (vision && response.status == 413)
        {
            error = "image_limit";
        }
        else if (vision && response.status == 402)
        {
            error = "quota";
        }
        else if (response.transport_error == CURLE_PEER_FAILED_VERIFICATION ||
                 response.transport_error == CURLE_SSL_CACERT_BADFILE)
        {
            error = "certificate";
        }
        else if (turn && response.transport_error == CURLE_OPERATION_TIMEDOUT)
        {
            error = "timeout";
        }
        else if (turn && turn->buffered && response.transport_error == CURLE_COULDNT_RESOLVE_HOST)
        {
            error = "dns";
        }
        else if (turn && turn->buffered && response.transport_error == CURLE_COULDNT_CONNECT)
        {
            error = "connect";
        }
        else if (turn && (turn->buffered || vision) && response.status >= 500)
        {
            error = "upstream";
        }
        else
        {
            error = response.invalid ? "format" : "network";
        }
        break;
    }

    json_decref(response.body);
    json_decref(body);
    return error;
}

json_t* provider_usage(const struct provider_turn* turn)
{
    return json_pack("{s:I,s:I,s:I,s:b}", "input", turn->input_tokens, "output", turn->output_tokens,
                     "microusd", turn->cost_microusd, "estimated", turn->estimated);
}

const char* provider_probe(json_t* profile)
{
    return provider_probe_metered(profile, NULL);
}

const char* provider_probe_metered(json_t* profile, struct provider_turn* turn)
{
    json_t* features = NULL;
    const char* error = generate(profile, provider_direct() ? "Reply with only pong" : "ping", NULL, &features, turn);
    if (error)
    {
        return error;
    }

    return json_object_set_new(profile, "capabilities", features) ? "format" : NULL;
}

const char* provider_generate(const json_t* profile, const char* text, const struct http_request* stream)
{
    return provider_turn(profile, text, stream, NULL);
}

const char* provider_turn(const json_t* profile, const char* text, const struct http_request* stream,
                          struct provider_turn* turn)
{
    if (!stream || !stream->chunk)
    {
        return "format";
    }

    return generate(profile, text, stream, NULL, turn);
}
