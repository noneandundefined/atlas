#include "integrations/telegram_audience.h"

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

static bool has_type(json_t* object, const char* expected)
{
    const char* actual = json_string_value(json_object_get(object, "type"));
    return actual && !strcmp(actual, expected);
}

static json_int_t chat_id(json_t* message, const char* type)
{
    json_t* chat = json_object_get(message, "chat");
    json_int_t id = json_integer_value(json_object_get(chat, "id"));
    return id < 0 && has_type(chat, type) ? id : 0;
}

// Jansson already validated the UTF-8. Match Russian and English word
// prefixes without changing the locale of any gateway thread.
static void fold_words(const unsigned char* text, char* out)
{
    *out++ = ' ';
    while (*text)
    {
        unsigned char ch = *text++;
        if (ch >= 'A' && ch <= 'Z')
        {
            ch += 'a' - 'A';
        }

        if (ch >= 'a' && ch <= 'z')
        {
            *out++ = (char)ch;
        }
        else if (ch == 0xd0 || ch == 0xd1)
        {
            unsigned int code = ((ch & 31u) << 6) | (*text++ & 63u);
            if (code >= 0x410 && code <= 0x42f)
            {
                code += 32;
            }
            if (code == 0x401 || code == 0x451)
            {
                code = 0x435;
            }
            *out++ = (char)(0xc0 | (code >> 6));
            *out++ = (char)(0x80 | (code & 63u));
        }
        else
        {
            *out++ = ' ';
        }
    }
    *out++ = ' ';
    *out = 0;
}

static const char* feedback_code(const char* words)
{
    if (strstr(words, " где источник") || strstr(words, " дайте ссылк") || strstr(words, " откуда цифр") ||
        strstr(words, " ошибка в ") || strstr(words, " проверьте расчет"))
    {
        return "source";
    }
    if (strstr(words, " на пример") || strstr(words, " больше пример") || strstr(words, " дайте пример") ||
        strstr(words, " покажите пример") || strstr(words, " с пример"))
    {
        return "example";
    }
    if (strstr(words, " непонятно ") || strstr(words, " слишком сложно ") || strstr(words, " попроще ") ||
        strstr(words, " простыми словами ") || strstr(words, " ничего не понял"))
    {
        return "plain";
    }
    if (strstr(words, " покороче ") || strstr(words, " слишком длинн") || strstr(words, " много воды ") ||
        strstr(words, " можно короче ") || strstr(words, " короче пожалуйста "))
    {
        return "short";
    }
    if (strstr(words, " сухо ") || strstr(words, " скучно ") || strstr(words, " поживее ") ||
        strstr(words, " меньше канцелярит"))
    {
        return "lively";
    }
    return NULL;
}

// Only fixed labels and flags can leave this function. Do not copy
// names, quotes, commands, URLs or any other reader text into a DB parameter.
static json_t* comment_labels(json_t* body)
{
    static const struct
    {
        const char* label;
        const char* stems[8];
    } topics[] = {
        {"Облигации", {" облигац", " офз", " купон", " бонд", " bond"}},
        {"Акции", {" акци", " stock"}},
        {"Дивиденды", {" дивиденд", " dividend"}},
        {"Налоги", {" налог", " ндфл", " вычет", " иис", " tax"}},
        {"Ставка", {" ставк", " фрс", " инфляц", " центробанк", " цб"}},
        {"Риски", {" риск", " стоп", " просадк", " убыт", " risk"}},
        {"Фонды", {" фонд ", " фонды", " фонда", " фондов ", " etf", " бпиф", " паев"}},
        {"Валюта", {" валют", " доллар", " юан", " рубл", " евро", " usd"}},
        {"Криптовалюты", {" крипт", " битко", " битка", " btc", " эфир", " eth", " bitcoin"}},
        {"Нефть", {" нефт", " brent", " wti", " oil"}},
        {"Комиссии", {" комисси", " тариф", " спред", " fee"}},
        {"Обучение", {" урок", " нович", " обуч", " викторин", " учеб", " тест ", " практик"}},
    };

    size_t size = json_string_length(body);
    char* words = malloc(size + 3);
    if (!words)
    {
        return NULL;
    }

    const char* text = json_string_value(body);
    fold_words((const unsigned char*)text, words);
    bool request = strstr(words, " расскаж") || strstr(words, " разбер") ||
                   strstr(words, " объясн") || strstr(words, " хочу") || strstr(words, " покаж") ||
                   strstr(words, " нужен") || strstr(words, " нужна") || strstr(words, " сделай");
    json_t* labels = json_pack("{s:b,s:b,s:[]}", "question", strchr(text, '?') != NULL, "request", request, "topics");
    const char* feedback = feedback_code(words);
    if (feedback && json_object_set_new(labels, "feedback", json_string(feedback)))
    {
        json_decref(labels);
        labels = NULL;
    }

    json_t* tags = json_object_get(labels, "topics");
    for (size_t i = 0; labels && i < sizeof(topics) / sizeof(topics[0]); i++)
    {
        for (size_t j = 0; topics[i].stems[j]; j++)
        {
            if (strstr(words, topics[i].stems[j]))
            {
                if (json_array_append_new(tags, json_string(topics[i].label)))
                {
                    json_decref(labels);
                    labels = NULL;
                }
                break;
            }
        }
    }
    free(words);
    return labels;
}

enum telegram_result telegram_discussion(json_t* message, json_t* update, json_t** event)
{
    json_int_t group = chat_id(message, "supergroup");
    json_int_t date = json_integer_value(json_object_get(message, "date"));
    json_int_t number = json_integer_value(json_object_get(message, "message_id"));
    if (!group || date <= 0 || number <= 0 || json_object_get(message, "external_reply") ||
        json_is_true(json_object_get(message, "has_protected_content")))
    {
        return TELEGRAM_IGNORE;
    }

    bool root = json_is_true(json_object_get(message, "is_automatic_forward"));
    json_t* parent = root ? message : json_object_get(message, "reply_to_message");
    json_t* origin = json_object_get(parent, "forward_origin");
    json_int_t channel = chat_id(origin, "channel");
    json_int_t post = json_integer_value(json_object_get(origin, "message_id"));
    if (!json_is_true(json_object_get(parent, "is_automatic_forward")) ||
        chat_id(parent, "supergroup") != group || !has_type(origin, "channel") ||
        !channel || channel == group || post <= 0 || json_is_true(json_object_get(parent, "has_protected_content")))
    {
        return TELEGRAM_IGNORE;
    }

    json_t* body = json_object_get(message, "text");
    const char* text = json_string_value(body);
    json_t* sender = json_object_get(message, "from");
    if (!root && (!text || !*text || text[strspn(text, " \t\r\n")] == '/' || json_string_length(body) > 16384 ||
                  !json_is_false(json_object_get(sender, "is_bot")) || json_integer_value(json_object_get(sender, "id")) <= 0 ||
                  json_object_get(message, "forward_origin") || json_object_get(message, "sender_chat") ||
                  json_object_get(message, "via_bot")))
    {
        return TELEGRAM_IGNORE;
    }

    json_t* labels = root ? json_object() : comment_labels(body);
    if (!labels)
    {
        return TELEGRAM_ERROR;
    }
    *event = json_pack("{s:O,s:s,s:I,s:I,s:I,s:I,s:o}", "update_id", update,
                       "kind", root ? "channel_thread" : "channel_comment", "origin_channel_id", channel,
                       "post", post, "group", group, "date", date, "channel_sample", labels);
    return *event ? TELEGRAM_ACCEPT : TELEGRAM_ERROR;
}

static bool count_valid(json_t* count)
{
    return json_is_integer(count) && json_integer_value(count) >= 0 && json_integer_value(count) <= INT32_MAX;
}

enum telegram_result telegram_reactions(json_t* sample, json_t* update, json_t** event)
{
    json_int_t channel = chat_id(sample, "channel");
    json_int_t post = json_integer_value(json_object_get(sample, "message_id"));
    json_int_t date = json_integer_value(json_object_get(sample, "date"));
    json_t* reactions = json_object_get(sample, "reactions");
    if (!channel || post <= 0 || date <= 0 || !json_is_array(reactions) || json_array_size(reactions) > 256)
    {
        return TELEGRAM_IGNORE;
    }

    json_int_t total = 0;
    size_t i;
    json_t* reaction;
    json_array_foreach(reactions, i, reaction)
    {
        json_t* count = json_object_get(reaction, "total_count");
        if (!count_valid(count))
        {
            return TELEGRAM_IGNORE;
        }
        total += json_integer_value(count);
        if (total > INT32_MAX)
        {
            return TELEGRAM_IGNORE;
        }
    }

    *event = json_pack("{s:O,s:s,s:I,s:I,s:I,s:{s:I}}", "update_id", update, "kind", "channel_reactions",
                       "origin_channel_id", channel, "post", post, "date", date, "channel_sample", "total", total);
    return *event ? TELEGRAM_ACCEPT : TELEGRAM_ERROR;
}

enum telegram_result telegram_poll_tally(json_t* poll, json_t* update, json_t** event)
{
    json_t* id = json_object_get(poll, "id");
    json_t* options = json_object_get(poll, "options");
    json_t* total = json_object_get(poll, "total_voter_count");
    json_t* closed = json_object_get(poll, "is_closed");
    if (!json_is_true(json_object_get(poll, "is_anonymous")) || !json_is_boolean(closed) ||
        !json_string_length(id) || json_string_length(id) > 128 || !count_valid(total) ||
        json_array_size(options) < 2 || json_array_size(options) > 12)
    {
        return TELEGRAM_IGNORE;
    }

    *event = json_pack("{s:O,s:s,s:{},s:{s:O,s:O,s:O,s:[]}}", "update_id", update, "kind", "channel_poll",
                       "channel_sample", "poll", "id", id, "total_voter_count", total, "is_closed", closed, "options");
    if (!*event)
    {
        return TELEGRAM_ERROR;
    }

    json_t* counts = json_object_get(json_object_get(*event, "poll"), "options");
    size_t i;
    json_t* option;
    json_array_foreach(options, i, option)
    {
        json_t* votes = json_object_get(option, "voter_count");
        if (!count_valid(votes) || json_integer_value(votes) > json_integer_value(total))
        {
            return TELEGRAM_IGNORE;
        }
        if (json_array_append_new(counts, json_pack("{s:O}", "voter_count", votes)))
        {
            return TELEGRAM_ERROR;
        }
    }
    return TELEGRAM_ACCEPT;
}
