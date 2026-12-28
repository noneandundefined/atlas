#include "integrations/markdown.h"

#include <ctype.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

enum
{
    MAX_MESSAGE_BYTES = 4096 * 4,
    MAX_PART_UNITS = 4096,
    MAX_ANSWER_MARKDOWN_BYTES = 256 * 1024,
    MAX_ENTITIES = 100,
    MAX_DEPTH = 4
};

struct visible_run
{
    size_t rendered;
    size_t original;
};

struct source_map
{
    const char* text;
    size_t count;
    struct visible_run runs[3 * MAX_ENTITIES + 2];
};

struct output
{
    char* text;
    size_t bytes;
    int units;
    json_t* entities;
    struct source_map* map;
};

struct span
{
    const char* type;
    const char* start;
    const char* end;
    const char* next;
    const char* link;
    bool literal;
};

static void append(struct output* out, const char* start, const char* end)
{
    if (out->map && start < end)
    {
        struct source_map* map = out->map;
        if (map->count < sizeof(map->runs) / sizeof(map->runs[0]))
        {
            map->runs[map->count] = (struct visible_run){out->bytes, (size_t)(start - map->text)};
        }
        map->count++;
    }

    // Jansson validated UTF-8. Each leading byte represents one UTF-16
    // code unit, except a four-byte sequence which represents a pair.
    for (const char* p = start; p < end; p++)
    {
        unsigned char byte = (unsigned char)*p;
        if ((byte & 0xc0) != 0x80)
        {
            out->units += byte >= 0xf0 ? 2 : 1;
        }
    }

    memcpy(out->text + out->bytes, start, (size_t)(end - start));
    out->bytes += (size_t)(end - start);
}

static bool link_span(const char* p, const char* limit, struct span* span)
{
    const char* end = strchr(p + 1, ']');
    if (!end || end == p + 1 || end >= limit || strncmp(end, "](https://", 10) ||
        memchr(p, '\n', (size_t)(end - p)))
    {
        return false;
    }

    const char* host = end + 10;
    const char* close = strchr(host, ')');
    if (!close || close >= limit || close - host > 2000 ||
        host + strcspn(host, " \t\r\n\\@(<>\")") != close)
    {
        return false;
    }

    const char* domain = host + strcspn(host, "/?#)");
    const char* alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.";
    if (domain == host || host + strspn(host, alphabet) != domain ||
        !memchr(host, '.', (size_t)(domain - host)) || !isalnum((unsigned char)*host) || !isalnum((unsigned char)domain[-1]))
    {
        return false;
    }

    *span = (struct span){.type = "text_link", .start = p + 1, .end = end, .next = close + 1, .link = end + 2};
    return true;
}

static bool code_span(const char* p, const char* limit, struct span* span)
{
    bool block = !strncmp(p, "```", 3);
    const char* start = p + (block ? 3 : 1);
    const char* close = strstr(start, block ? "```" : "`");
    if (!close || close + (block ? 3 : 1) > limit)
    {
        return false;
    }

    const char* end = close;
    if (block)
    {
        const char* line = memchr(start, '\n', (size_t)(end - start));
        if (line && start + strspn(start, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_+#.-\r") == line)
        {
            start = line + 1;
        }
        if (end > start && end[-1] == '\n')
        {
            end--;
        }
    }

    *span = (struct span){
        .type = block ? "pre" : "code",
        .start = start,
        .end = end,
        .next = close + (block ? 3 : 1),
        .literal = true,
    };
    return end > start;
}

static bool identifier(char c)
{
    return isalnum((unsigned char)c) || (unsigned char)c >= 0x80;
}

static bool markdown_span(const char* first, const char* p, const char* limit, bool line_start, struct span* span)
{
    if (p > first && p[-1] == '\\')
    {
        return false;
    }

    if (*p == '[')
    {
        return link_span(p, limit, span);
    }
    if (*p == '`')
    {
        return code_span(p, limit, span);
    }

    if (line_start && (*p == '#' || *p == '>'))
    {
        size_t marks = *p == '#' ? strspn(p, "#") : 1;
        if (marks <= 6 && p[marks] == ' ')
        {
            const char* start = p + marks + 1;
            const char* end = start + strcspn(start, "\r\n");
            const char* type = *p == '#' ? "bold" : "blockquote";
            *span = (struct span){.type = type, .start = start, .end = end, .next = end};
            return start < end && end <= limit;
        }
    }

    // Preserve identifiers and arithmetic such as BTC_USDT and 2*3*4.
    if (!strchr("*_~", *p) || (p > first && (p[-1] == *p || (*p == '_' && identifier(p[-1])) ||
                                             (*p == '*' && isdigit((unsigned char)p[-1])))))
    {
        return false;
    }

    size_t width = p[1] == *p ? 2 : 1;
    const char* start = p + width;
    if (start >= limit || isspace((unsigned char)*start) || (*p == '~' && width != 2) ||
        (*start == *p && (start + 1 == limit || start[1] == *p || isspace((unsigned char)start[1]))))
    {
        return false;
    }

    for (const char* end = start + 1; end < limit && *end != '\n'; end++)
    {
        if (*end != *p || isspace((unsigned char)end[-1]) || end[-1] == '\\' ||
            (size_t)(limit - end) < width || memcmp(end, p, width) ||
            (*p == '_' && end + width < limit && identifier(end[width])))
        {
            continue;
        }

        if (width == 2 && end + width < limit && end[width] == *p)
        {
            end++;
        }

        const char* type = width == 2 ? "bold" : "italic";
        *span = (struct span){
            .type = *p == '~' ? "strikethrough" : type,
            .start = start,
            .end = end,
            .next = end + width,
        };
        return true;
    }

    return false;
}

static bool add_entity(struct output* out, const struct span* span, size_t index, int offset)
{
    int length = out->units - offset;
    if (!length || json_array_size(out->entities) >= MAX_ENTITIES)
    {
        return true;
    }

    // Telegram forbids nesting code in emphasis. Keep the inner code
    // intact and avoid duplicate bold entities on e.g. "## **Title**".
    for (size_t i = index; i < json_array_size(out->entities); i++)
    {
        json_t* inner = json_array_get(out->entities, i);
        const char* type = json_string_value(json_object_get(inner, "type"));
        if (!strcmp(type, "code") || !strcmp(type, "pre") ||
            (!strcmp(type, span->type) && json_integer_value(json_object_get(inner, "length")) == length))
        {
            return true;
        }
    }

    json_t* entity = json_pack("{s:s,s:i,s:i}", "type", span->type, "offset", offset, "length", length);
    if (!entity)
    {
        return false;
    }

    if (span->link)
    {
        size_t size = (size_t)(span->next - 1 - span->link);
        if (json_object_set_new(entity, "url", json_stringn(span->link, size)))
        {
            json_decref(entity);
            return false;
        }
    }

    return !json_array_insert_new(out->entities, index, entity);
}

static bool render(struct output* out, const char* first, const char* limit, unsigned depth)
{
    const char* begin = first;
    for (const char* p = first; p < limit;)
    {
        if (depth == MAX_DEPTH || json_array_size(out->entities) >= MAX_ENTITIES)
        {
            break;
        }

        if (!strncmp(p, "https://", 8) || !strncmp(p, "http://", 7))
        {
            const char* end = p + strcspn(p, " \t\r\n");
            p = end < limit ? end : limit;
            continue;
        }

        bool line_start = !depth && (p == begin || p[-1] == '\n');
        struct span span;
        if (!markdown_span(begin, p, limit, line_start, &span))
        {
            p++;
            continue;
        }

        append(out, first, p);
        int offset = out->units;
        size_t index = json_array_size(out->entities);
        if (span.literal || span.link)
        {
            append(out, span.start, span.end);
        }
        else if (!render(out, span.start, span.end, depth + 1))
        {
            return false;
        }

        if (!add_entity(out, &span, index, offset))
        {
            return false;
        }

        first = span.next;
        p = first;
    }

    append(out, first, limit);
    return true;
}

static bool format_markdown(json_t* body, bool caption, size_t limit, struct source_map* map)
{
    const char* field = caption ? "caption" : "text";
    const char* key = caption ? "caption_entities" : "entities";
    json_t* original = json_object_get(body, field);
    const char* text = json_string_value(original);
    size_t size = json_string_length(original);
    if (!text || !size || size > limit || !strpbrk(text, "#>*_~[`") ||
        json_object_get(body, "parse_mode") || json_object_get(body, key) || strstr(text, "code_challenge="))
    {
        return true;
    }

    // Only strip recognized delimiters. Unfinished streamed markers and
    // arbitrary HTML remain plain text and cannot invalidate the request.
    struct output out = {.text = malloc(size), .entities = json_array(), .map = map};
    bool ok = out.text && out.entities && render(&out, text, text + size, 0);
    if (ok && json_array_size(out.entities))
    {
        ok = !json_object_set_new(body, field, json_stringn(out.text, out.bytes)) &&
             !json_object_set(body, key, out.entities);
    }

    json_decref(out.entities);
    free(out.text);
    return ok;
}

bool telegram_markdown(json_t* body, bool caption)
{
    return format_markdown(body, caption, MAX_MESSAGE_BYTES, NULL);
}

// The original array is ordered outermost first. Preserve that order and
// repeat only the portion of a span visible in this Telegram message.
static bool clip_entities(json_t* body, int start, int end)
{
    json_t* entities = json_object_get(body, "entities");
    for (size_t i = json_array_size(entities); i > 0; i--)
    {
        json_t* item = json_array_get(entities, i - 1);
        json_int_t left = json_integer_value(json_object_get(item, "offset"));
        json_int_t length = json_integer_value(json_object_get(item, "length"));
        if (left < 0 || left > INT_MAX || length < 1 || length > INT_MAX - left)
        {
            return false;
        }

        json_int_t right = left + length;
        if (right <= start || left >= end)
        {
            json_array_remove(entities, i - 1);
            continue;
        }

        left = left < start ? start : left;
        right = right > end ? end : right;
        if (json_object_set_new(item, "offset", json_integer(left - start)) ||
            json_object_set_new(item, "length", json_integer(right - left)))
        {
            return false;
        }
    }

    if (!json_array_size(entities))
    {
        json_object_del(body, "entities");
    }
    return true;
}

static json_t* visible_ranges(struct source_map* map, size_t first, size_t end)
{
    // Plain text needs only the zero origin of the identity mapping.
    size_t count = map->count ? map->count : 1;
    json_t* ranges = json_array();
    if (count > sizeof(map->runs) / sizeof(map->runs[0]))
    {
        return ranges;
    }
    for (size_t i = 0; i < count; i++)
    {
        struct visible_run run = map->runs[i];
        size_t left = run.rendered < first ? first : run.rendered;
        size_t right = i + 1 < count ? map->runs[i + 1].rendered : end;
        right = right > end ? end : right;
        if (left < right && json_array_append_new(ranges, json_pack("[i,i]", (int)(run.original + left - run.rendered), (int)(right - left))))
        {
            json_decref(ranges);
            return NULL;
        }
    }
    return ranges;
}

bool telegram_message_part(json_t* body, int start, int* end, bool* last, json_t** ranges)
{
    struct source_map map = {.text = json_string_value(json_object_get(body, "text"))};
    if (!body || !end || !last || !ranges || start < 0 || !format_markdown(body, false, MAX_ANSWER_MARKDOWN_BYTES, &map))
    {
        return false;
    }

    json_t* value = json_object_get(body, "text");
    const char* text = json_string_value(value);
    if (!text || json_string_length(value) > INT_MAX)
    {
        return false;
    }

    // Break only at a UTF-8 boundary. Prefer paragraphs, then lines and
    // spaces when they use at least half the page. Keep separators intact.
    const char* first = NULL;
    const char* preferred = NULL;
    int preferred_units = 0;
    int rank = 0;
    int units = 0;
    const char* p = text;
    while (*p)
    {
        if (units == start)
        {
            first = p;
        }
        int width = (unsigned char)*p >= 0xf0 ? 2 : 1;
        if (units - start + width > MAX_PART_UNITS)
        {
            break;
        }

        int candidate = 0;
        if (*p == '\n')
        {
            candidate = p > text && p[-1] == '\n' ? 3 : 2;
        }
        else if (*p == ' ' || *p == '\t')
        {
            candidate = 1;
        }

        units += width;
        do
        {
            p++;
        } while (((unsigned char)*p & 0xc0) == 0x80);
        if (candidate && candidate >= rank && units - start >= MAX_PART_UNITS / 2)
        {
            preferred = p;
            preferred_units = units;
            rank = candidate;
        }
    }
    if (!first || p <= first)
    {
        return false;
    }

    bool complete = !*p;
    if (!complete && preferred)
    {
        p = preferred;
        units = preferred_units;
    }
    json_t* visible = visible_ranges(&map, (size_t)(first - text), (size_t)(p - text));
    if (!visible || !clip_entities(body, start, units) ||
        json_object_set_new(body, "text", json_stringn(first, (size_t)(p - first))))
    {
        json_decref(visible);
        return false;
    }
    if (!complete)
    {
        json_object_del(body, "reply_markup");
    }
    *end = units;
    *last = complete;
    *ranges = visible;
    return true;
}
