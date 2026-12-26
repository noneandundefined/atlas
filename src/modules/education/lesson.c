#include "lesson.h"

#include <inttypes.h>
#include <stdio.h>
#include <string.h>

struct example
{
    int64_t buy;
    int64_t sell;
    int64_t basis_points;
};

struct figures
{
    char buy[32];
    char sell[32];
    char rate[32];
    char gross[32];
    char first[32];
    char second[32];
    char fees[32];
    char net[32];
};

// Monetary fields use kopecks, percentage fields use basis points.
static bool decimal(const char** cursor, char separator, int64_t maximum, int64_t* value)
{
    const char* p = *cursor;
    while (*p == ' ')
    {
        p++;
    }
    if (*p < '0' || *p > '9')
    {
        return false;
    }

    int64_t amount = 0;
    while (*p >= '0' && *p <= '9')
    {
        amount = amount * 10 + (*p++ - '0');
        if (amount > maximum / 100)
        {
            return false;
        }
    }

    amount *= 100;
    if (*p == '.' || *p == ',')
    {
        p++;
        if (*p < '0' || *p > '9')
        {
            return false;
        }
        amount += 10 * (*p++ - '0');
        if (*p >= '0' && *p <= '9')
        {
            amount += *p++ - '0';
        }
    }
    while (*p == ' ')
    {
        p++;
    }
    if (*p != separator || amount > maximum)
    {
        return false;
    }
    *cursor = p + (separator != 0);
    *value = amount;
    return true;
}

static bool parameters(const char* text, struct example* example)
{
    if (!strcmp(text, "Проверка") || !strcmp(text, "комиссии") || !strcmp(text, "Комиссии"))
    {
        *example = (struct example){1000000, 1020000, 10};
        return true;
    }
    const char name[] = "комиссии |";
    if (strncmp(text, name, sizeof(name) - 1))
    {
        return false;
    }

    const char* next = text + sizeof(name) - 1;
    // The bound keeps each product with the rate inside int64_t.
    const int64_t max_kopecks = INT64_C(1000000000000);
    return decimal(&next, '|', max_kopecks, &example->buy) && example->buy > 0 &&
           decimal(&next, '|', max_kopecks, &example->sell) &&
           decimal(&next, 0, 10000, &example->basis_points);
}

static bool formatted(char dest[32], int64_t amount)
{
    int64_t absolute = amount < 0 ? -amount : amount;
    int n = snprintf(dest, 32, "%s%" PRId64 ",%02" PRId64, amount < 0 ? "−" : "", absolute / 100, absolute % 100);
    return n > 0 && n < 32;
}

static bool calculate(struct example e, struct figures* f)
{
    // Round each positive charge separately, half a kopeck rounds up.
    int64_t first = (e.buy * e.basis_points + 5000) / 10000;
    int64_t second = (e.sell * e.basis_points + 5000) / 10000;
    int64_t gross = e.sell - e.buy;
    return formatted(f->buy, e.buy) && formatted(f->sell, e.sell) &&
           formatted(f->rate, e.basis_points) && formatted(f->gross, gross) &&
           formatted(f->first, first) && formatted(f->second, second) &&
           formatted(f->fees, first + second) && formatted(f->net, gross - first - second);
}

static bool section(json_t* sections, const char* heading, json_t* content)
{
    if (!content)
    {
        return false;
    }
    json_t* item = json_pack("{s:s,s:o}", "title", heading, "body", content);
    return item && !json_array_append_new(sections, item);
}

static bool lesson(json_t* pages, const struct figures* f)
{
    return section(pages, "Комиссии за две операции", json_sprintf("Цель — посчитать итог до копейки. Покупка за %s ₽, продажа за %s ₽. "
                                                                   "Ставка %s%% на каждую операцию. Налоги и другие расходы исключены.",
                                                                   f->buy, f->sell, f->rate)) &&
           section(pages, "Разница цен", json_sprintf("%s ₽ − %s ₽ = %s ₽ до комиссий.", f->sell, f->buy, f->gross)) &&
           section(pages, "Две разные базы", json_sprintf("Покупка · %s ₽ × %s%% = %s ₽.\nПродажа · %s ₽ × %s%% = %s ₽. Каждую "
                                                          "сумму округляем до копейки.",
                                                          f->buy, f->rate, f->first, f->sell, f->rate, f->second)) &&
           section(pages, "Проверь себя", json_string("Вычти оба платежа из разницы цен. Частая ошибка — начислить процент только на эту разницу.")) &&
           section(pages, "Ответ", json_sprintf("%s ₽ − %s ₽ − %s ₽ = %s ₽. Суммарная комиссия %s ₽.", f->gross, f->first, f->second, f->net, f->fees));
}

static bool quiz(json_t* pages, const struct figures* f)
{
    return section(pages, "Задача", json_sprintf("Купили за %s ₽, продали за %s ₽. Комиссия %s%% при каждой операции. "
                                                 "Других расходов нет.",
                                                 f->buy, f->sell, f->rate)) &&
           section(pages, "Три вопроса", json_string("1. Какова разница цен?\n2. Сколько списали за каждую операцию?\n3. Что осталось после комиссий?")) &&
           section(pages, "Ответы", json_sprintf("1. %s ₽ — продажа за вычетом покупки.\n2. %s ₽ и %s ₽ — применяем "
                                                 "ставку к каждой сумме отдельно.\n3. %s ₽ — вычитаем оба платежа общей "
                                                 "суммой %s ₽.",
                                                 f->gross, f->first, f->second, f->net, f->fees));
}

static bool course(json_t* pages, const struct figures* f)
{
    return section(pages, "Занятие 1 · Денежный результат", json_sprintf("Покупка уменьшает остаток на %s ₽, продажа увеличивает его на %s ₽. "
                                                                         "Найди изменение. Проверь знак — продажа минус покупка даёт %s ₽.",
                                                                         f->buy, f->sell, f->gross)) &&
           section(pages, "Занятие 2 · Процент от суммы", json_sprintf("Переведи %s%% в долю делением на 100. Умножь каждую сумму операции на "
                                                                       "эту долю. После округления получаются %s ₽ и %s ₽.",
                                                                       f->rate, f->first, f->second)) &&
           section(pages, "Занятие 3 · Сверка", json_sprintf("Найди итог без налогов и прочих расходов. Проверь обратным счётом — "
                                                             "прибавь комиссии %s ₽ к результату %s ₽. Должно получиться %s ₽.",
                                                             f->fees, f->net, f->gross));
}

static bool sentence(json_t* text, size_t limit)
{
    const char* value = json_string_value(text);
    return value && *value && strlen(value) <= limit && !strpbrk(value, "\r\n\t") &&
           !strstr(value, "://") && !strstr(value, "t.me/") && !strpbrk(value, "0123456789");
}

static bool add_quiz(json_t* pages, const char* question, const char* first, const char* second,
                     const char* third, int correct, const char* reason)
{
    json_t* quiz = json_pack("{s:s,s:[s,s,s],s:i,s:s}", "question", question, "choices", first, second, third,
                             "correct", correct, "reason", reason);
    return quiz && !json_object_set_new(json_array_get(pages, json_array_size(pages) - 1), "quiz", quiz);
}

// Synthetic whole-ruble examples. No account data or market prices are used.
static bool exit_levels(json_t* pages, bool alternate)
{
    const int entry = alternate ? 200 : 100;
    const int stop = alternate ? 195 : 98;
    const int target = alternate ? 215 : 104;
    const int loss = entry - stop;
    const int gain = target - entry;

    return section(pages, "Два уровня выхода", json_sprintf("Учебный пример. Купили одну единицу за %d ₽. "
                                                            "Сравним результат выхода по цели и по стопу без комиссий.",
                                                            entry)) &&
           section(pages, "Для чего нужны TP и SL", json_string("Тейк-профит (TP) задаёт цель для фиксации прибыли. "
                                                                "Стоп-лосс (SL) служит для ограничения убытка.")) &&
           add_quiz(pages, "Какой уровень связан с ограничением убытка?", "Вход", "SL", "Размер позиции", 1,
                    "Стоп задаёт условие выхода при движении против позиции.") &&
           section(pages, "Считаем разницу", json_sprintf("Если исполнение точно по уровням, цель %d ₽ даёт %d − %d = %d ₽. "
                                                          "Стоп %d ₽ означает потерю %d − %d = %d ₽.",
                                                          target, target, entry, gain, stop, entry, stop, loss)) &&
           add_quiz(pages, "От какой цены считаем обе разницы?", "От цены входа", "От нуля", "От вчерашней цены", 0,
                    "В обоих вариантах сравниваем цену выхода с ценой покупки.") &&
           section(pages, "Цена исполнения", json_string("Рынок может перескочить уровень. Тогда стоп сработает, "
                                                         "а сделка пройдёт по другой цене. Итоговый убыток может оказаться больше.")) &&
           section(pages, "Проверь себя", json_sprintf("Во сколько раз плановый выигрыш больше потери? "
                                                       "Делим %d ₽ на %d ₽ и получаем %d. Эта величина не показывает вероятность успеха.",
                                                       gain, loss, gain / loss)) &&
           add_quiz(pages, "Что мы нашли?", "Доходность за год", "Вероятность выигрыша", "Отношение двух сумм", 2,
                    "Мы разделили плановый выигрыш на плановую потерю.");
}

static bool question_valid(json_t* question, const char* body)
{
    json_t* choices = json_object_get(question, "choices");
    json_t* correct = json_object_get(question, "correct");
    if (json_object_size(question) != 4 || !sentence(json_object_get(question, "question"), 240) ||
        !sentence(json_object_get(question, "reason"), 320) || !json_is_integer(correct) ||
        json_integer_value(correct) < 0 || json_integer_value(correct) > 2 || json_array_size(choices) != 3)
    {
        return false;
    }

    for (size_t i = 0; i < 3; i++)
    {
        json_t* choice = json_array_get(choices, i);
        if (!sentence(choice, 120) || json_equal(choice, json_array_get(choices, (i + 1) % 3)))
        {
            return false;
        }
        bool quoted = strstr(body, json_string_value(choice)) != NULL;
        if (quoted != (i == (size_t)json_integer_value(correct)))
        {
            return false;
        }
    }
    return true;
}

static json_t* validated_sections(const char* text)
{
    json_t* data = json_loads(text, JSON_REJECT_DUPLICATES, NULL);
    json_t* sections = json_object_get(data, "sections");
    bool ok = json_array_size(sections) == 5;
    for (size_t i = 0; ok && i < 5; i++)
    {
        json_t* part = json_array_get(sections, i);
        json_t* body = json_object_get(part, "body");
        bool quiz = i == 1 || i == 2 || i == 4;
        ok = json_object_size(part) == (quiz ? 3U : 2U) && sentence(json_object_get(part, "title"), 100) &&
             sentence(body, 500) && (!quiz || question_valid(json_object_get(part, "quiz"), json_string_value(body)));
    }
    json_t* result = ok ? json_incref(sections) : NULL;
    json_decref(data);
    return result;
}

json_t* lesson_sections(const char* tool, const char* topic)
{
    if (!strcmp(tool, "education.validate_lesson"))
    {
        return validated_sections(topic);
    }

    struct example example;
    struct figures f;
    json_t* pages = json_array();
    if (!pages)
    {
        return NULL;
    }

    bool ok = false;
    if (!strcmp(topic, "TP/SL") || !strcmp(topic, "TP/SL alternate"))
    {
        ok = exit_levels(pages, !strcmp(topic, "TP/SL alternate"));
    }
    else if (!strncmp(topic, "source ", 7) && topic[7])
    {
        ok = section(pages, "Чтение источника", json_string(topic + 7)) &&
             section(pages, "Разбор", json_string("Найди основной тезис и укажи его источник.")) &&
             section(pages, "Проверка", json_string("Отдели цитату от своей интерпретации."));
    }
    else if (!parameters(topic, &example))
    {
        ok = section(pages, "Проверь параметры расчёта", json_string("Укажи покупку, продажу и процент за каждую операцию. "
                                                                     "Пример — комиссии | 10000 | 10200 | 0,1. До двух знаков после запятой."));
    }
    else if (calculate(example, &f))
    {
        if (!strcmp(tool, "education.generate_lesson"))
        {
            ok = lesson(pages, &f);
        }
        else if (!strcmp(tool, "education.generate_quiz"))
        {
            ok = quiz(pages, &f);
        }
        else if (!strcmp(tool, "education.generate_course"))
        {
            ok = course(pages, &f);
        }

        // Export the exact rounded fields once for all interactive views.
        if (ok)
        {
            json_t* values = json_pack("{s:s,s:s,s:s,s:s,s:s,s:s,s:s,s:s}",
                                       "buy", f.buy, "sell", f.sell, "rate", f.rate, "gross", f.gross,
                                       "first", f.first, "second", f.second, "fees", f.fees, "net", f.net);
            ok = values && !json_object_set_new(json_array_get(pages, 0), "figures", values);
        }
    }
    if (!ok)
    {
        json_decref(pages);
        return NULL;
    }
    return pages;
}
