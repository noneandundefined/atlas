#include "integrations/buttons.h"

#include <string.h>

// Wizard, module and scheduled replies share a single Telegram renderer.
// The label is presentation only. Callback IDs remain opaque.
static const char* icon_for(const char* label)
{
    static const struct
    {
        const char* label;
        const char* icon;
    } icons[] = {
        {"Назад", "⬅️"},
        {"К началу", "⏮️"},
        {"Дальше", "➡️"},
        {"Отмена", "✖️"},
        {"Отменить", "✖️"},
        {"Отклонить", "❌"},
        {"Одобрить", "✅"},
        {"Сохранить", "💾"},
        {"Очистить память", "🧹"},
        {"Удалить", "🗑️"},
        {"Да, удалить", "🗑️"},

        {"OpenAI", "🟢"},
        {"DeepSeek", "🐋"},
        {"Gemini", "✨"},
        {"Tooken Club", "🪙"},
        {"Другой провайдер", "➕"},
        {"Мои подключения", "🔌"},
        {"К подключениям", "🔌"},
        {"Выбрать ключ", "🔑"},
        {"Другой ключ", "🔑"},
        {"Заменить ключ", "🔑"},
        {"Ввести ключ Tooken Club", "🔑"},
        {"Обновить список", "🔄"},
        {"Проверить снова", "🔄"},
        {"Изменить адрес", "🌐"},
        {"Другой адрес", "🌐"},
        {"Обновить модели", "🔄"},
        {"Ввести ID вручную", "⌨️"},
        {"Поиск", "🔍"},
        {"Проверить и подключить", "✅"},
        {"Проверить и включить", "✅"},
        {"Переименовать", "✏️"},
        {"Исправить", "🛠️"},
        {"Удалить и снять назначения", "🗑️"},
        {"Назначить по умолчанию", "⭐"},
        {"Чат", "💬"},
        {"Посты", "📝"},
        {"Аналитика", "📊"},
        {"Уроки", "📚"},
        {"Обложки", "🖼️"},
        {"Речь", "🎙️"},

        {"Подключить Walt", "🔌"},
        {"Отключить Walt", "⏏️"},
        {"Проверить счёт", "👛"},
        {"Позиции Walt", "📈"},
        {"Настроить торговлю", "⚙️"},
        {"Лонг", "↗️"},
        {"Шорт", "↘️"},
        {"Проверить в Walt", "🔍"},
        {"Подтвердить демо", "✅"},
        {"Добавить MCP-сервер", "➕"},
        {"Войти через OAuth", "🔐"},
        {"Завершить вход", "✅"},
        {"Указать Bearer-токен", "🔑"},
        {"Обновить инструменты", "🔄"},
        {"Подключить", "🔌"},
        {"Включить", "✅"},
        {"Включить версию", "✅"},
        {"Отключить", "⏏️"},

        {"В план", "📌"},
        {"Обсудить", "💬"},
        {"Отложить", "⏰"},
        {"Сохранить функцию", "💾"},
        {"Выполнить", "▶️"},
        {"Выполнить сейчас", "▶️"},
        {"Выполнить один раз", "▶️"},
        {"Проверить", "🔍"},
        {"Доработать", "✏️"},
        {"Каталог", "🗂️"},
        {"История", "🕘"},
        {"Все задания", "📋"},
        {"Пауза", "⏸️"},
        {"Возобновить", "▶️"},
        {"Пауза внешних действий", "⏸️"},
        {"Снять общую паузу", "▶️"},

        {"Карточки", "🗂️"},
        {"Текст", "📄"},
        {"Пройти тест", "🧩"},
        {"К уроку", "📚"},
        {"Следующий вопрос", "➡️"},
        {"Экспортировать", "📤"},
        {"Сократить", "✂️"},
        {"Объяснить проще", "💡"},
        {"Сменить пример", "🔄"},
        {"Изменить оформление", "🎨"},
        {"В редакцию", "📝"},
        {"Atlas Studio", "🎬"},
        {"Другой сюжет", "🎞️"},
        {"Другие идеи", "💡"},
        {"Мои ролики", "🎥"},
        {"Скачать", "⬇️"},
        {"Изменить", "✏️"},
        {"Ещё вариант", "🔄"},
        {"Оригинал", "🖼️"},
        {"В пост", "📝"},
        {"PDF", "📄"},
        {"XLSX", "📊"},
        {"Рассчитать размер · 1%", "🧮"},
        {"15 минут", "🕒"},
        {"1 час", "🕐"},
        {"4 часа", "🕓"},
    };

    for (size_t i = 0; i < sizeof(icons) / sizeof(icons[0]); i++)
    {
        if (!strcmp(label, icons[i].label))
        {
            return icons[i].icon;
        }
    }

    if (*label == '$' || !strcmp(label, "+") || !strcmp(label, "Min") || !strcmp(label, "Max"))
    {
        return NULL;
    }

    if (*label == '/')
    {
        return "🛠️";
    }

    // Dynamic choices include model names and keys. Leave existing symbols
    // and emoji in front of labels intact, even on repeat delivery.
    unsigned char first = (unsigned char)*label;
    return first < 0x80 || first == 0xd0 || first == 0xd1 ? "🔹" : NULL;
}

bool telegram_buttons(json_t* body)
{
    json_t* original = json_object_get(body, "reply_markup");
    if (!json_object_get(original, "inline_keyboard"))
    {
        return true;
    }

    json_t* markup = json_deep_copy(original);
    if (!markup)
    {
        return false;
    }

    json_t* rows = json_object_get(markup, "inline_keyboard");
    size_t i;
    json_t* row;
    json_array_foreach(rows, i, row)
    {
        size_t j;
        json_t* button;
        json_array_foreach(row, j, button)
        {
            const char* label = json_string_value(json_object_get(button, "text"));
            const char* icon = label && *label ? icon_for(label) : NULL;
            if (icon && json_object_set_new(button, "text", json_sprintf("%s %s", icon, label)))
            {
                json_decref(markup);
                return false;
            }
        }
    }

    return !json_object_set_new(body, "reply_markup", markup);
}
