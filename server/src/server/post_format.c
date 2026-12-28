#include "server/post_format.h"

#include <ctype.h>
#include <stdlib.h>
#include <string.h>

enum
{
    MAX_RANGES = 80,
    MAX_POST_BYTES = 12000 * 4,
    MAX_MODEL_BYTES = 2 * MAX_POST_BYTES
};

enum style
{
    BOLD,
    ITALIC,
    UNDERLINE,
    QUOTE,
    STYLE_COUNT
};

static const char* const tags[] = {"b", "i", "u", "blockquote"};
static const char* const types[] = {"bold", "italic", "underline", "blockquote"};

struct range
{
    enum style style;
    const char* begin;
    const char* end;
};

static void trim(const char** begin, const char** end)
{
    while (*begin < *end && isspace((unsigned char)**begin))
    {
        (*begin)++;
    }
    while (*end > *begin && isspace((unsigned char)(*end)[-1]))
    {
        (*end)--;
    }
}

// UTF-8 has one leading byte per code point. Four-byte sequences occupy
// two UTF-16 units. Jansson verifies the actual UTF-8 before delivery.
static int units(unsigned char byte)
{
    if ((byte & 0xc0) == 0x80)
    {
        return 0;
    }
    return byte >= 0xf0 ? 2 : 1;
}

static int width(const char* begin, const char* end)
{
    int result = 0;
    for (const char* p = begin; p < end; p++)
    {
        result += units((unsigned char)*p);
    }
    return result;
}

static const char* advance(const char* at, json_int_t remaining)
{
    for (; *at; at++)
    {
        int step = units((unsigned char)*at);
        if (step && !remaining)
        {
            return at;
        }
        if (step > remaining)
        {
            return NULL;
        }
        remaining -= step;
    }
    return remaining ? NULL : at;
}

static bool valid_range(const char* text, const char* end, const struct range* ranges, size_t index)
{
    const struct range* current = &ranges[index];
    const char* a = current->begin;
    const char* b = current->end;
    if (a >= b || (current->style == QUOTE &&
                   ((a != text && a[-1] != '\n') || (b != end && *b != '\n' && *b != '\r'))))
    {
        return false;
    }

    for (size_t i = 0; i < index; i++)
    {
        const struct range* other = &ranges[i];
        if (a >= other->end || b <= other->begin)
        {
            continue;
        }
        bool inside = a >= other->begin && b <= other->end;
        bool outside = a <= other->begin && b >= other->end;
        if (current->style == other->style || (!inside && !outside))
        {
            return false;
        }
    }
    return true;
}

bool post_entities_valid(const char* text, const json_t* entities)
{
    if (!text || !json_is_array(entities) || json_array_size(entities) > MAX_RANGES || strlen(text) > MAX_POST_BYTES)
    {
        return false;
    }

    json_t* checked = json_string(text);
    if (!checked)
    {
        return false;
    }
    const char* end = text + json_string_length(checked);
    json_decref(checked);

    struct range ranges[MAX_RANGES];
    size_t i;
    json_t* entry;
    json_array_foreach(entities, i, entry)
    {
        json_t* name = json_object_get(entry, "type");
        json_t* offset = json_object_get(entry, "offset");
        json_t* length = json_object_get(entry, "length");
        if (json_object_size(entry) != 3 || !json_is_string(name) ||
            !json_is_integer(offset) || json_integer_value(offset) < 0 ||
            !json_is_integer(length) || json_integer_value(length) <= 0 ||
            json_string_length(name) != strlen(json_string_value(name)))
        {
            return false;
        }

        enum style style = BOLD;
        while (style < STYLE_COUNT && strcmp(types[style], json_string_value(name)))
        {
            style++;
        }
        const char* first = advance(text, json_integer_value(offset));
        const char* last = first ? advance(first, json_integer_value(length)) : NULL;
        ranges[i] = (struct range){style, first, last};
        if (style == STYLE_COUNT || !last || !valid_range(text, end, ranges, i))
        {
            return false;
        }
    }
    return true;
}

// Only the approved source list may add links. User and model formatting
// still goes through post_entities_valid, which rejects text_link entirely.
bool post_append_links(const char* text, json_t* entities, size_t body_bytes, const json_t* urls)
{
    if (!text || !json_is_array(entities) || !json_is_array(urls) ||
        json_array_size(urls) > 10 || body_bytes > strlen(text))
    {
        return false;
    }

    const char* cursor = text + body_bytes;
    if (!json_array_size(urls))
    {
        return !*cursor;
    }
    if (*cursor++ != '\n')
    {
        return false;
    }

    size_t i;
    json_t* entry;
    json_array_foreach(urls, i, entry)
    {
        const char* url = json_string_value(entry);
        if (!url || json_string_length(entry) != strlen(url) || strncmp(url, "https://", 8) ||
            !url[8] || url[8] == '/' || strpbrk(url, "@\\ \t\r\n") || *cursor++ != '\n')
        {
            return false;
        }

        const char* title = cursor;
        cursor += strcspn(cursor, "\n");
        if (title == cursor)
        {
            return false;
        }

        json_t* span = json_pack("{s:s,s:i,s:i,s:s}", "type", "text_link",
                                 "offset", width(text, title), "length", width(title, cursor), "url", url);
        if (!span || json_array_append_new(entities, span))
        {
            return false;
        }
    }
    return !*cursor;
}

static bool markup(const char* p)
{
    return *p == '<' && (isalpha((unsigned char)p[1]) || p[1] == '/' || p[1] == '!' || p[1] == '?');
}

static char unescape(const char** input)
{
    static const struct
    {
        const char* code;
        char value;
    } codes[] = {{"&amp;", '&'}, {"&lt;", '<'}, {"&gt;", '>'}, {"&quot;", '"'}, {"&#39;", '\''}};

    if (**input == '&')
    {
        for (size_t i = 0; i < sizeof(codes) / sizeof(*codes); i++)
        {
            size_t length = strlen(codes[i].code);
            if (!strncmp(*input, codes[i].code, length))
            {
                *input += length;
                return codes[i].value;
            }
        }
    }
    if (**input == '\r')
    {
        *input += (*input)[1] == '\n' ? 2 : 1;
        return '\n';
    }
    return *(*input)++;
}

static bool parse(const char* p, const char* end, char* text, struct range* ranges, size_t* count)
{
    char* out = text;
    bool quote_start = false;
    size_t stack[STYLE_COUNT];
    size_t depth = 0;
    while (p < end)
    {
        if (!markup(p))
        {
            if (quote_start && isspace((unsigned char)*p))
            {
                p++;
                continue;
            }
            quote_start = false;
            *out++ = unescape(&p);
            continue;
        }

        bool closing = p[1] == '/';
        p += closing ? 2 : 1;
        enum style style = BOLD;
        for (; style < STYLE_COUNT; style++)
        {
            size_t n = strlen(tags[style]);
            if ((size_t)(end - p) > n && !memcmp(p, tags[style], n) && p[n] == '>')
            {
                p += n + 1;
                break;
            }
        }
        if (style == STYLE_COUNT)
        {
            return false;
        }

        if (closing)
        {
            if (!depth || ranges[stack[depth - 1]].style != style)
            {
                return false;
            }
            depth--;
            struct range* current = &ranges[stack[depth]];
            if (style == QUOTE)
            {
                while (out > current->begin && isspace((unsigned char)out[-1]))
                {
                    out--;
                }
                quote_start = false;
            }
            current->end = out;
            trim(&current->begin, &current->end);
        }
        else
        {
            if (depth == STYLE_COUNT || *count == MAX_RANGES)
            {
                return false;
            }
            // Pretty-printed whitespace inside the quote would otherwise
            // move the entity away from the boundary of its first line.
            if (style == QUOTE && (out == text || out[-1] == '\n'))
            {
                quote_start = true;
            }
            stack[depth++] = *count;
            ranges[*count] = (struct range){style, out, NULL};
            (*count)++;
        }
    }

    *out = '\0';
    return depth == 0;
}

static size_t plain_ranges(const char* text, const char* end, struct range* ranges)
{
    const char* line = memchr(text, '\n', (size_t)(end - text));
    const char* title = line ? line : end;
    trim(&text, &title);
    if (width(text, title) > 160)
    {
        return 0;
    }

    ranges[0] = (struct range){BOLD, text, title};
    if (!line)
    {
        return 1;
    }
    trim(&line, &end);
    const char* next = strstr(line, "\n\n");
    const char* lead = next && next < end ? next : end;
    trim(&line, &lead);
    ranges[1] = (struct range){ITALIC, line, lead};
    return line < lead ? 2 : 1;
}

static json_t* render(const char* text, struct range* ranges, size_t count)
{
    const char* end = text + strlen(text);
    trim(&text, &end);
    if (text == end || end - text > MAX_POST_BYTES)
    {
        return NULL;
    }

    // Reject escaped markup as well. A second decoding pass would turn
    // literal data into controls, while showing the raw tags spoils the post.
    for (const char* p = text; p < end; p++)
    {
        if (markup(p))
        {
            return NULL;
        }
    }
    if (!count)
    {
        count = plain_ranges(text, end, ranges);
    }

    json_t* entities = json_array();
    if (!entities)
    {
        return NULL;
    }
    for (size_t i = 0; i < count; i++)
    {
        if (!valid_range(text, end, ranges, i))
        {
            json_decref(entities);
            return NULL;
        }

        struct range r = ranges[i];
        json_t* entry = json_pack("{s:s,s:i,s:i}", "type", types[r.style],
                                  "offset", width(text, r.begin), "length", width(r.begin, r.end));
        if (!entry || json_array_append_new(entities, entry))
        {
            json_decref(entities);
            return NULL;
        }
    }
    json_t* result = json_pack("{s:s%,s:O}", "text", text, (size_t)(end - text), "entities", entities);
    json_decref(entities);
    return result;
}

json_t* post_format(const char* raw)
{
    if (!raw || strlen(raw) > MAX_MODEL_BYTES)
    {
        return NULL;
    }

    const char* end = raw + strlen(raw);
    trim(&raw, &end);
    if (!strncmp(raw, "```", 3))
    {
        raw += 3;
        if (!strncmp(raw, "html", 4))
        {
            raw += 4;
        }
        if (end - raw < 4 || (*raw != '\n' && *raw != '\r') || memcmp(end - 3, "```", 3))
        {
            return NULL;
        }
        end -= 3;
        trim(&raw, &end);
    }

    char* text = malloc((size_t)(end - raw) + 1);
    if (!text)
    {
        return NULL;
    }
    struct range ranges[MAX_RANGES];
    size_t count = 0;
    json_t* result = NULL;
    if (parse(raw, end, text, ranges, &count))
    {
        result = render(text, ranges, count);
    }
    free(text);
    return result;
}
