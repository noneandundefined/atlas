#include "integrations/telegram.h"

#include <stdbool.h>
#include <string.h>

static int64_t positive(json_t* object, const char* key)
{
    json_t* item = json_object_get(object, key);
    json_int_t number = json_integer_value(item);
    return number > 0 ? number : 0;
}

static bool sent_by_owner(json_t* message, int64_t owner)
{
    json_t* sender = json_object_get(message, "from");
    return positive(sender, "id") == owner && !json_is_true(json_object_get(sender, "is_bot"));
}

static bool private_chat(json_t* message, int64_t owner)
{
    json_t* chat = json_object_get(message, "chat");
    const char* type = json_string_value(json_object_get(chat, "type"));
    return type && strcmp(type, "private") == 0 && positive(chat, "id") == owner;
}

static enum telegram_result callback_event(json_t* query, json_t* message, json_t* event)
{
    json_t* data = json_object_get(query, "data");
    json_t* id = json_object_get(query, "id");

    if (!json_string_length(id) || !json_string_length(data) || json_string_length(data) > 64 ||
        json_object_get(query, "inline_message_id") || !positive(message, "message_id"))
    {
        return TELEGRAM_IGNORE;
    }

    if (json_object_set_new(event, "kind", json_string("callback")) ||
        json_object_set(event, "callback_id", id) || json_object_set(event, "button", data))
    {
        return TELEGRAM_ERROR;
    }

    return TELEGRAM_ACCEPT;
}

static enum telegram_result message_event(json_t* message, json_t* event)
{
    // A forwarded post identifies its channel. Its body must never become owner input.
    json_t* origin = json_object_get(message, "forward_origin");
    const char* type = json_string_value(json_object_get(origin, "type"));
    if (type && !strcmp(type, "channel"))
    {
        json_t* chat = json_object_get(origin, "chat");
        const char* source = json_string_value(json_object_get(chat, "type"));
        json_t* id = json_object_get(chat, "id");
        if (!positive(message, "message_id") || !source || strcmp(source, "channel") ||
            json_integer_value(id) >= 0)
        {
            return TELEGRAM_INVALID;
        }

        if (json_object_set_new(event, "kind", json_string("channel_info")) ||
            json_object_set(event, "origin_channel_id", id))
        {
            return TELEGRAM_ERROR;
        }

        return TELEGRAM_ACCEPT;
    }

    // Hidden and chat origins carry no channel destination. Do not treat
    // forwarded captions, attachments or command text as owner input.
    if (origin && (!type || !strcmp(type, "hidden_user") || !strcmp(type, "chat")))
    {
        if (!positive(message, "message_id"))
        {
            return TELEGRAM_INVALID;
        }
        return json_object_set_new(event, "kind", json_string("channel_info")) ? TELEGRAM_ERROR : TELEGRAM_ACCEPT;
    }

    const char* kind = NULL;
    json_t* file = NULL;
    const char* types[] = {"photo", "voice", "document"};

    for (size_t i = 0; i < sizeof(types) / sizeof(types[0]); i++)
    {
        json_t* item = json_object_get(message, types[i]);

        if (item)
        {
            if (kind)
            {
                return TELEGRAM_INVALID;
            }

            kind = types[i];
            file = item;
        }
    }

    json_t* text = json_object_get(message, kind ? "caption" : "text");

    if (kind)
    {
        if (strcmp(kind, "photo") == 0)
        {
            size_t count = json_array_size(file);

            if (!count)
            {
                return TELEGRAM_INVALID;
            }

            file = json_array_get(file, count - 1);
        }

        json_t* id = json_object_get(file, "file_id");

        if (!json_string_length(id) || json_string_length(id) > 512)
        {
            return TELEGRAM_INVALID;
        }

        if (json_object_set(event, "file_id", id))
        {
            return TELEGRAM_ERROR;
        }

        const char* metadata[] = {"file_name", "mime_type", "file_size", "duration", "width", "height"};

        for (size_t i = 0; i < sizeof(metadata) / sizeof(metadata[0]); i++)
        {
            json_t* value = json_object_get(file, metadata[i]);

            if ((json_is_integer(value) || json_is_string(value)) &&
                json_object_set(event, metadata[i], value))
            {
                return TELEGRAM_ERROR;
            }
        }

        json_t* group = json_object_get(message, "media_group_id");

        if (group && (!strcmp(kind, "voice") || !json_string_length(group) || json_string_length(group) > 128))
        {
            return TELEGRAM_INVALID;
        }

        if (json_is_string(group) && json_object_set(event, "media_group_id", group))
        {
            return TELEGRAM_ERROR;
        }
    }
    else if (json_string_length(text))
    {
        kind = strcmp(json_string_value(text), "/cancel") == 0 ? "cancel" : "text";
    }
    else
    {
        return TELEGRAM_IGNORE;
    }

    if (!positive(message, "message_id") || (text && !json_is_string(text)))
    {
        return TELEGRAM_INVALID;
    }

    // Keep only the parent message number. Never import quoted text or files.
    int64_t parent = positive(json_object_get(message, "reply_to_message"), "message_id");
    if ((parent && json_object_set_new(event, "reply_to", json_integer(parent))) ||
        (text && json_object_set(event, "text", text)) ||
        json_object_set_new(event, "kind", json_string(kind)))
    {
        return TELEGRAM_ERROR;
    }

    return TELEGRAM_ACCEPT;
}

static enum telegram_result normalize(json_t* root, int64_t owner, json_t** event)
{
    json_t* update = json_object_get(root, "update_id");
    json_t* message = json_object_get(root, "message");
    json_t* query = json_object_get(root, "callback_query");
    json_t* stop = json_object_get(root, "stopped_message_generation");

    if (!json_is_integer(update) || json_integer_value(update) < 0 ||
        (int)(message != NULL) + (query != NULL) + (stop != NULL) > 1)
    {
        return TELEGRAM_INVALID;
    }

    if (query)
    {
        message = json_object_get(query, "message");
    }

    json_t* context = stop ? stop : message;

    if (!private_chat(context, owner) || (!stop && !sent_by_owner(query ? query : message, owner)))
    {
        return TELEGRAM_IGNORE;
    }

    int64_t topic = positive(context, "message_thread_id");

    if (json_object_get(context, "message_thread_id") && !topic)
    {
        return TELEGRAM_INVALID;
    }

    *event = json_pack("{s:O,s:I,s:I}", "update_id", update, "topic_id",
                       (json_int_t)topic, "message_id", (json_int_t)positive(message, "message_id"));

    if (!*event)
    {
        return TELEGRAM_ERROR;
    }

    if (stop)
    {
        if (!positive(stop, "draft_id"))
        {
            return TELEGRAM_INVALID;
        }

        if (json_object_set_new(*event, "kind", json_string("stop")) ||
            json_object_set(*event, "draft_id", json_object_get(stop, "draft_id")))
        {
            return TELEGRAM_ERROR;
        }

        return TELEGRAM_ACCEPT;
    }

    return query ? callback_event(query, message, *event) : message_event(message, *event);
}

enum telegram_result telegram_parse(const void* body, size_t size, int64_t owner, json_t** event)
{
    if (!body || !size || owner <= 0 || !event)
    {
        return TELEGRAM_INVALID;
    }

    json_error_t error;
    json_t* root = json_loadb(body, size, JSON_REJECT_DUPLICATES, &error);

    if (!root)
    {
        return json_error_code(&error) == json_error_out_of_memory ? TELEGRAM_ERROR : TELEGRAM_INVALID;
    }

    json_t* normalized = NULL;
    enum telegram_result result = normalize(root, owner, &normalized);
    json_decref(root);

    if (result == TELEGRAM_ACCEPT)
    {
        *event = normalized;
    }
    else
    {
        json_decref(normalized);
    }

    return result;
}
