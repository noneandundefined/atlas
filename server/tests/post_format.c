#include "server/post_format.h"

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static json_t* check(const char* raw, const char* text, size_t count)
{
    json_t* data = post_format(raw);
    assert(data);
    assert(!strcmp(json_string_value(json_object_get(data, "text")), text));
    json_t* entities = json_incref(json_object_get(data, "entities"));
    assert(json_array_size(entities) == count);
    assert(post_entities_valid(text, entities));
    json_decref(data);
    return entities;
}

static void span(json_t* entities, size_t index, const char* type, int offset, int length)
{
    json_t* expected = json_pack("{s:s,s:i,s:i}", "type", type, "offset", offset, "length", length);
    assert(expected && json_equal(json_array_get(entities, index), expected));
    json_decref(expected);
}

static void generated(void)
{
    json_t* entities = check("  ```html\r\n<b>📈 Отчёт</b>\r\n\r\n<i>База <b>10 ₽</b>.</i>\n\n"
                             "<blockquote>■ <u>Итог</u>\nЦена &lt;5% &amp; &gt;0.</blockquote>\n```  ",
                             "📈 Отчёт\n\nБаза 10 ₽.\n\n■ Итог\nЦена <5% & >0.", 5);
    span(entities, 0, "bold", 0, 8);
    span(entities, 1, "italic", 10, 10);
    span(entities, 2, "bold", 15, 4);
    span(entities, 3, "blockquote", 22, 21);
    span(entities, 4, "underline", 24, 4);
    json_decref(entities);

    entities = check("<blockquote>\n<b> Тест </b>\n</blockquote>", "Тест", 2);
    span(entities, 0, "blockquote", 0, 4);
    span(entities, 1, "bold", 0, 4);
    json_decref(entities);

    entities = check("A\n\n<blockquote>\n  <b> B </b> \n</blockquote>\n\nC", "A\n\nB\n\nC", 2);
    span(entities, 0, "blockquote", 3, 1);
    span(entities, 1, "bold", 3, 1);
    json_decref(entities);

    entities = check("Рост <5%\n\nДоход > расхода\n\nДалее", "Рост <5%\n\nДоход > расхода\n\nДалее", 2);
    span(entities, 0, "bold", 0, 8);
    span(entities, 1, "italic", 10, 15);
    json_decref(entities);

    const char* invalid[] = {
        "",
        "   \n",
        "<i> </i>",
        "<b>без конца",
        "a</b>",
        "<u><i>x</u></i>",
        "<a href=\"https://example.org\">x</a>",
        "<b id='x'>x</b>",
        "<script>alert(1)</script>",
        "&lt;b&gt;теги&lt;/b&gt;",
        "не в начале <blockquote>строки</blockquote>",
        "<blockquote><blockquote>x</blockquote></blockquote>",
        "```html\nbad",
        "\xff",
    };
    assert(!post_format(NULL));
    for (size_t i = 0; i < sizeof(invalid) / sizeof(*invalid); i++)
    {
        assert(!post_format(invalid[i]));
    }
}

static void manual(void)
{
    json_t* entities = json_array();
    assert(post_entities_valid("", entities));
    assert(post_entities_valid("Текст <i>без обработки</i>", entities));
    assert(!post_entities_valid(NULL, entities));
    assert(!post_entities_valid("", NULL));
    assert(!post_entities_valid("\xff", entities));

    const char* text = "📊 Строка";
    json_t* entry = json_pack("{s:s,s:i,s:i}", "type", "bold", "offset", 0, "length", 2);
    assert(!json_array_append_new(entities, entry));
    assert(post_entities_valid(text, entities));
    json_object_set_new(entry, "offset", json_integer(1));
    assert(!post_entities_valid(text, entities));
    json_object_set_new(entry, "offset", json_integer(0));
    json_object_set_new(entry, "length", json_integer(1));
    assert(!post_entities_valid(text, entities));
    json_object_set_new(entry, "length", json_integer(INT64_MAX));
    assert(!post_entities_valid(text, entities));
    json_object_set_new(entry, "length", json_integer(0));
    assert(!post_entities_valid(text, entities));
    json_object_set_new(entry, "length", json_integer(3));
    json_object_set_new(entry, "type", json_string("text_link"));
    assert(!post_entities_valid(text, entities));
    json_object_set_new(entry, "type", json_string("bold"));
    json_object_set_new(entry, "url", json_string("https://example.org"));
    assert(!post_entities_valid(text, entities));
    json_object_del(entry, "url");

    json_t* parent = json_pack("{s:s,s:i,s:i}", "type", "italic", "offset", 2, "length", 3);
    assert(!json_array_append_new(entities, parent));
    assert(!post_entities_valid(text, entities));
    json_object_set_new(parent, "offset", json_integer(0));
    json_object_set_new(parent, "length", json_integer(9));
    assert(post_entities_valid(text, entities));
    json_object_set_new(parent, "type", json_string("bold"));
    assert(!post_entities_valid(text, entities));
    json_decref(entities);
}

static void limits(void)
{
    char input[81 * 8 + 1] = {0};
    for (size_t i = 0; i < 80; i++)
    {
        strcat(input, "<b>x</b>");
    }
    json_t* data = post_format(input);
    json_t* entities = json_object_get(data, "entities");
    const char* text = json_string_value(json_object_get(data, "text"));
    assert(data && json_array_size(entities) == 80 && post_entities_valid(text, entities));
    strcat(input, "<b>x</b>");
    assert(!post_format(input));
    assert(!json_array_append(entities, json_array_get(entities, 0)));
    assert(!post_entities_valid(text, entities));
    json_decref(data);
}

int main(void)
{
    generated();
    manual();
    limits();
    puts("Telegram post formatting, UTF-16 offsets and validation OK");
    return 0;
}
