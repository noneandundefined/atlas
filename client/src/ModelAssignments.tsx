import { useState } from 'react'
import { Select } from './Select'
import { ArrowRight, AudioLines, Check, Film, Image, Search, Type } from 'lucide-react'
import { type Catalog, type CatalogModel, type ModelCategory, go, modelName, textTasks } from './shared'

const categories = [
    { key: 'text', label: 'Текст', icon: Type },
    { key: 'image', label: 'Изображения', icon: Image },
    { key: 'video', label: 'Видео', icon: Film },
    { key: 'audio', label: 'Аудио', icon: AudioLines },
] as const

const descriptions = {
    image: 'Для иллюстраций в конструкторе постов.',
    video: 'Модель создаёт сцены для Studio. Стоимость зависит от длительности видео.',
    audio: 'Для озвучки в Studio используется локальный голос.',
}

function modelKey(name: string) {
    return name.toLowerCase().replace(/[\s_-]/g, '')
}

type Props = {
    data: Catalog
    initialCategory?: ModelCategory
    disabled: boolean
    busy: string
    assign: (task: string, model: string | null) => void
    applyChat: () => void
}

function TextAssignments({
    data,
    disabled,
    assign,
    applyChat,
    options,
}: Pick<Props, 'data' | 'disabled' | 'assign' | 'applyChat'> & { options: CatalogModel[] }) {
    const current = data.assignments.chat
    const canApply = current && Object.keys(textTasks).some((task) => data.assignments[task] !== current)
    return (
        <div>
            {Object.entries(textTasks).map(([task, label]) => {
                const value = data.assignments[task] || ''
                const selected = data.models.find((m) => m.model === value)
                return (
                    <label className="between assignment" key={task}>
                        {label}
                        <Select
                            aria-label={label}
                            value={value}
                            disabled={disabled}
                            onChange={(id) => assign(task, id || null)}
                        >
                            <option value="">{value ? 'Сбросить выбор' : 'Выберите модель'}</option>
                            {selected && !options.includes(selected) && (
                                <option value={value} hidden>
                                    {modelName(selected)}
                                </option>
                            )}
                            {options.map((m) => (
                                <option key={m.model} value={m.model}>
                                    {modelName(m)}
                                    {m.verified ? ' ✓' : ''}
                                </option>
                            ))}
                        </Select>
                    </label>
                )
            })}
            {canApply && (
                <button className="btn compact apply-chat" disabled={disabled} onClick={applyChat}>
                    Применить модель чата ко всем текстам
                </button>
            )}
        </div>
    )
}

export function ModelAssignments({ data, disabled, busy, assign, applyChat, initialCategory = 'text' }: Props) {
    const [active, setActive] = useState<ModelCategory>(initialCategory)
    const [query, search] = useState('')
    const models = data.models.filter((model) => model.capability === active)
    const term = query.trim().toLowerCase()
    const visible = models.filter(
        (m) => m.model.toLowerCase().includes(term) || m.display_name?.toLowerCase().includes(term),
    )
    const selected = models.find((m) => m.model === data.assignments[active])
    const saving = !!busy && !['connect', 'disconnect'].includes(busy)
    function chooseCategory(key: ModelCategory) {
        setActive(key)
        search('')
    }

    function choices() {
        if (!models.length)
            return (
                <p className="muted" role="status">
                    В этой категории пока нет моделей.
                </p>
            )
        if (!visible.length)
            return (
                <div className="row">
                    <p className="muted" role="status">
                        Модели не найдены.
                    </p>
                    <button className="btn compact" onClick={() => search('')}>
                        Очистить поиск
                    </button>
                </div>
            )
        if (active === 'text')
            return (
                <TextAssignments
                    data={data}
                    disabled={disabled}
                    assign={assign}
                    applyChat={applyChat}
                    options={visible}
                />
            )
        return (
            <div className="model-list">
                {visible.map((item) => {
                    const chosen = selected === item
                    return (
                        <button
                            key={item.model}
                            aria-label={modelName(item)}
                            title={item.model}
                            aria-pressed={chosen}
                            disabled={disabled}
                            onClick={() => {
                                if (!chosen) assign(active, item.model)
                            }}
                        >
                            <span>
                                <strong>{modelName(item)}</strong>
                                {item.display_name && modelKey(item.display_name) !== modelKey(item.model) && (
                                    <span className="small muted">{item.model}</span>
                                )}
                            </span>
                            <span className="model-mark" aria-hidden="true">
                                {chosen && <Check size={14} />}
                            </span>
                        </button>
                    )
                })}
            </div>
        )
    }

    return (
        <section className="panel stack model-catalog">
            <div className="between">
                <h2>Модели по задачам</h2>
                <span className="small muted" role="status">
                    {saving && 'Сохранение…'}
                </span>
            </div>
            <div className="model-tools">
                <div className="model-categories" role="group" aria-label="Тип модели">
                    {categories.map(({ key, label, icon: Icon }) => (
                        <button key={key} aria-pressed={active === key} onClick={() => chooseCategory(key)}>
                            <Icon size={16} aria-hidden="true" />
                            {label}
                            <span aria-hidden="true">
                                {data.models.filter((m) => m.capability === key).length}
                            </span>
                        </button>
                    ))}
                </div>
                {models.length > 0 && (
                    <label className="model-search">
                        <Search size={16} aria-hidden="true" />
                        <input
                            type="search"
                            aria-label="Найти модель"
                            placeholder="Найти модель"
                            value={query}
                            onChange={(e) => search(e.target.value)}
                        />
                    </label>
                )}
            </div>
            {active !== 'text' && models.length > 0 && (
                <p className="small muted model-status">
                    {descriptions[active]}
                    {selected && !visible.includes(selected) && ' Выбрана модель ' + modelName(selected) + '.'}
                </p>
            )}
            {choices()}
            {selected && (
                <button
                    className="btn compact ghost model-reset"
                    disabled={disabled}
                    onClick={() => assign(active, null)}
                >
                    Сбросить выбор
                </button>
            )}
            {active === 'text' && models.some((item) => item.verified) && (
                <p className="small muted">✓ Модель уже ответила на запрос.</p>
            )}
            <div className="between model-links">
                <button className="btn ghost" onClick={() => go('statistics', 'expenses')}>
                    Расходы на ИИ
                </button>
                {data.assignments.chat && (
                    <button className="btn primary" onClick={() => go('chat')}>
                        Открыть чат <ArrowRight size={17} />
                    </button>
                )}
            </div>
        </section>
    )
}
