#include "integrations/telegram.h"
#include "integrations/telegram_audience.h"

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

// A sample never supplies an owner command. The storage layer strips it
// before enqueueing and checks the channel grant in the same transaction.
static bool channel_sample(json_t* message, json_t* source, json_t* event)
{
    int64_t number = positive(source, "message_id");
    if (!number || json_is_true(json_object_get(message, "has_protected_content")))
    {
        return true;
    }

    bool caption = !json_is_string(json_object_get(message, "text"));
    json_t* body = json_object_get(message, caption ? "caption" : "text");
    const char* text = json_string_value(body);
    if ((text && (*text == '/' || json_string_length(body) > 16384)) || json_object_get(message, "paid_media"))
    {
        return true;
    }

    json_t* photos = json_object_get(message, "photo");
    json_t* chosen = NULL;
    size_t i;
    json_t* item;
    json_array_foreach(photos, i, item)
    {
        size_t length = json_string_length(json_object_get(item, "file_id"));
        if (length && length <= 512 && positive(item, "width") && positive(item, "height"))
        {
            chosen = item;
            if (positive(item, "width") >= 320 || positive(item, "height") >= 320)
            {
                break;
            }
        }
    }

    if (!chosen && (!text || !*text))
    {
        return true;
    }

    json_t* sample = json_pack("{s:I,s:I,s:I,s:s,s:[]}", "number", (json_int_t)number,
                               "date", (json_int_t)positive(source, "date"),
                               "edited", (json_int_t)positive(source, "edit_date"),
                               "body", text ? text : "", "layout");
    if (!sample)
    {
        return false;
    }

    bool ok = !chosen || !json_object_set(sample, "photo", json_object_get(chosen, "file_id"));
    json_t* entities = json_object_get(message, caption ? "caption_entities" : "entities");
    json_array_foreach(entities, i, item)
    {
        const char* style = json_string_value(json_object_get(item, "type"));
        if (!ok || i >= 24)
        {
            break;
        }
        if (style && (!strcmp(style, "bold") || !strcmp(style, "italic") ||
                      !strcmp(style, "blockquote") || !strcmp(style, "underline")))
        {
            json_t* offset = json_object_get(item, "offset");
            if (json_is_integer(offset) && json_integer_value(offset) >= 0 && positive(item, "length"))
            {
                ok = !json_array_append_new(json_object_get(sample, "layout"),
                                            json_pack("{s:s,s:O,s:O}", "type", style, "offset", offset,
                                                      "length", json_object_get(item, "length")));
            }
        }
    }
    ok = ok && !json_object_set(event, "channel_sample", sample);
    json_decref(sample);
    return ok;
}

// Preserve the distinction between an owner instruction and quoted examples
// without keeping the quote itself or the inline bot's identity.
static bool quoted_input(json_t* message)
{
    if (json_object_get(message, "quote") || json_object_get(message, "via_bot"))
    {
        return true;
    }

    size_t i;
    json_t* entity;
    json_array_foreach(json_object_get(message, "entities"), i, entity)
    {
        const char* type = json_string_value(json_object_get(entity, "type"));
        if (type && (!strcmp(type, "blockquote") || !strcmp(type, "expandable_blockquote") ||
                     !strcmp(type, "code") || !strcmp(type, "pre")))
        {
            return true;
        }
    }
    return false;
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
            json_object_set(event, "origin_channel_id", id) || !channel_sample(message, origin, event))
        {
            return TELEGRAM_ERROR;
        }

        return TELEGRAM_ACCEPT;
    }

    // A visible sender still does not make forwarded content an owner
    // instruction. Fail closed for any future non-channel origin as well.
    if (origin)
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

    // A reply is a reference. A zero ID marks an unavailable or external
    // reference, so a failed lookup cannot fall back to the latest message.
    json_t* parent = json_object_get(message, "reply_to_message");
    if (parent || json_object_get(message, "external_reply"))
    {
        int64_t owner = positive(json_object_get(message, "from"), "id");
        int64_t parent_id = positive(parent, "message_id");
        json_t* sender = json_object_get(parent, "from");
        int64_t sender_id = positive(sender, "id");
        bool bot_sender = json_is_true(json_object_get(sender, "is_bot"));
        bool valid_sender = sender_id && (bot_sender ? sender_id != owner : sender_id == owner);

        if (json_object_get(message, "external_reply") ||
            (json_object_get(parent, "chat") && !private_chat(parent, owner)) ||
            (json_object_get(parent, "message_thread_id") && positive(parent, "message_thread_id") != positive(message, "message_thread_id")) ||
            (sender && !valid_sender))
        {
            parent_id = 0;
        }

        if (json_object_set_new(event, "reply_to", json_integer(parent_id)) ||
            (parent_id && sender_id && json_object_set_new(event, "reply_from", json_integer(sender_id))))
        {
            return TELEGRAM_ERROR;
        }
    }

    if ((text && quoted_input(message) && json_object_set_new(event, "quoted", json_true())) ||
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
    json_t* post = json_object_get(root, "channel_post");
    json_t* edit = json_object_get(root, "edited_channel_post");
    json_t* reactions = json_object_get(root, "message_reaction_count");
    json_t* poll = json_object_get(root, "poll");

    int kinds = (message != NULL) + (query != NULL) + (stop != NULL) + (post != NULL) +
                (edit != NULL) + (reactions != NULL) + (poll != NULL);
    if (!json_is_integer(update) || json_integer_value(update) < 0 || kinds > 1)
    {
        return TELEGRAM_INVALID;
    }

    if (reactions)
    {
        return telegram_reactions(reactions, update, event);
    }

    if (poll)
    {
        return telegram_poll_tally(poll, update, event);
    }

    // Never consider a callback, group message or channel observation an
    // owner request on the basis of its nested reply or sender.
    if (message && !private_chat(message, owner))
    {
        return telegram_discussion(message, update, event);
    }

    if (post || edit)
    {
        json_t* source = post ? post : edit;
        json_t* chat = json_object_get(source, "chat");
        const char* type = json_string_value(json_object_get(chat, "type"));
        json_t* id = json_object_get(chat, "id");
        if (!type || strcmp(type, "channel") || json_integer_value(id) >= 0 ||
            !positive(source, "message_id") || !positive(source, "date"))
        {
            return TELEGRAM_IGNORE;
        }

        *event = json_pack("{s:O,s:s,s:O}", "update_id", update, "kind", "channel_observation",
                           "origin_channel_id", id);
        if (!*event || !channel_sample(source, source, *event))
        {
            return TELEGRAM_ERROR;
        }

        return json_object_get(*event, "channel_sample") ? TELEGRAM_ACCEPT : TELEGRAM_IGNORE;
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
