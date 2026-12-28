import { useEffect, useRef, useState } from 'react'
import {
    ArrowLeft,
    BookOpen,
    Check,
    ChevronRight,
    FileText,
    LoaderCircle,
    PenLine,
    Plus,
    Search,
    Trash2,
    X,
} from 'lucide-react'
import { ApiError, confirmAction, date, errorText, get, onReturn, post, size, toast, uid } from './shared'
import { Loading, Problem } from './ui'
import './notes.css'

type Kind = 'diary' | 'note'
type Entry = {
    id: number
    request_id: string
    kind: Kind
    title: string
    body: string
    version: number
    created_at: string
    updated_at: string
}
type Form = Pick<Entry, 'request_id' | 'kind' | 'title' | 'body'> & { base?: Entry }

const name = (entry: Entry) =>
    entry.title.trim() || (entry.kind === 'diary' ? day(entry.created_at) : 'Без заголовка')
const day = (value: string) =>
    new Date(value).toLocaleDateString('ru-RU', { day: 'numeric', month: 'long', year: 'numeric' })
const normalize = (text: string) => text.toLowerCase().replaceAll('ё', 'е')
const same = (form: Form, record: Entry) =>
    form.title === record.title && form.body === record.body && form.kind === record.kind

// No record text goes into storage, routing or requests outside the notes API.
export default function Notes() {
    const [entries, setEntries] = useState<Entry[]>([])
    const [cursor, setCursor] = useState<number>()
    const [loading, setLoading] = useState(true)
    const [loadError, setLoadError] = useState('')
    const [kind, setKind] = useState<Kind>('diary')
    const [query, setQuery] = useState('')
    const [selected, setSelected] = useState<number>()
    const [detail, setDetail] = useState(false)
    const [form, setForm] = useState<Form>()
    const [conflict, setConflict] = useState('')
    const [saving, setSaving] = useState(false)
    const [issue, setIssue] = useState('')
    const reading = useRef<AbortController | null>(null)
    const locked = useRef(false)
    const mounted = useRef(false)
    const view = useRef<HTMLElement>(null)

    const dirty = !!form && (form.base ? !same(form, form.base) : !!(form.body || form.title))
    const diary = kind === 'diary'
    const createLabel = diary ? 'Новая запись' : 'Новая заметка'
    const needle = normalize(query.trim())
    const section = entries.filter((row) => row.kind === kind)
    const filtered = needle
        ? section.filter((row) => normalize(row.title + '\n' + row.body).includes(needle))
        : section
    const empty = !section.length && !cursor && !loading && !loadError && !form && !needle
    const active = filtered.find((row) => row.id === selected) || filtered[0]
    const titleSize = size(form?.title || '')
    const bodySize = size(form?.body || '')
    const valid = dirty && !!form?.body.trim() && titleSize <= 512 && bodySize <= 32768
    const editing = !!form?.base

    async function load(before?: number, background = false) {
        if (locked.current || (background && reading.current)) return
        reading.current?.abort()
        const request = (reading.current = new AbortController())
        if (!background) setLoading(true)
        setLoadError('')
        try {
            const result = await get<Entry[]>(before ? '/notes?before=' + before : '/notes', request.signal)
            if (request.signal.aborted) return
            const next = result.length === 50 ? result[result.length - 1].id : undefined
            setEntries((previous) => {
                if (before)
                    return [...previous, ...result.filter((row) => !previous.some((old) => old.id === row.id))]
                if (!background || !next) return result
                // Refresh the first page without discarding already opened history.
                return [...result, ...previous.filter((row) => row.id < next)]
            })
            setCursor((old) => (background && old && next ? Math.min(old, next) : next))
        } catch (e) {
            if (!request.signal.aborted) setLoadError(errorText(e))
        } finally {
            if (reading.current === request) reading.current = null
            if (!request.signal.aborted && !background) setLoading(false)
        }
    }

    useEffect(() => {
        mounted.current = true
        void load()
        return () => {
            mounted.current = false
            reading.current?.abort()
        }
    }, [])

    useEffect(() => {
        if (form || saving) return
        let timer: number | undefined
        const pause = () => window.clearTimeout(timer)
        function schedule() {
            pause()
            if (!document.hidden && navigator.onLine) timer = window.setTimeout(sync, 60000)
        }
        function sync() {
            if (!document.hidden && navigator.onLine) void load(undefined, true)
            schedule()
        }
        schedule()
        const unsubscribe = onReturn(sync, pause)
        return () => {
            pause()
            unsubscribe()
        }
    }, [!!form, saving])

    useEffect(() => {
        if (!dirty) return
        const origin = location.hash
        const warn = (event: BeforeUnloadEvent) => {
            event.preventDefault()
            event.returnValue = true
        }
        async function guard(event: HashChangeEvent) {
            if (!mounted.current || location.hash === origin) return
            const next = location.hash
            event.stopImmediatePropagation()
            history.replaceState(history.state, '', origin)
            if (locked.current) return
            if (
                (await confirmAction(
                    'Покинуть редактор?',
                    'Изменения не сохранены и будут потеряны.',
                    'Выйти без сохранения',
                )) &&
                mounted.current
            ) {
                window.removeEventListener('hashchange', guard, true)
                location.hash = next
            }
        }
        window.addEventListener('beforeunload', warn)
        window.addEventListener('hashchange', guard, true)
        return () => {
            window.removeEventListener('beforeunload', warn)
            window.removeEventListener('hashchange', guard, true)
        }
    }, [dirty])

    useEffect(() => {
        if (!detail) return
        const reader = view.current
        if (!reader) return
        if (form) reader.querySelector('input')?.focus({ preventScroll: true })
        else reader.focus({ preventScroll: true })
        reader.closest('main')?.scrollTo(0, 0)
    }, [detail, selected, editing, !!form])

    async function leave() {
        if (locked.current) return false
        if (
            dirty &&
            !(await confirmAction('Отменить правки?', 'Несохранённый текст будет потерян.', 'Отменить правки'))
        )
            return false
        setForm(undefined)
        setConflict('')
        setIssue('')
        return true
    }
    async function choose(next: Kind) {
        if (next === kind || !(await leave())) return
        setKind(next)
        setSelected(undefined)
        setDetail(false)
        setQuery('')
    }
    async function read(row: Entry) {
        if (!(await leave())) return
        setSelected(row.id)
        setDetail(true)
    }
    function edit(row?: Entry) {
        setIssue('')
        setConflict('')
        setForm(row ? { ...row, base: row } : { kind, title: '', body: '', request_id: uid() })
        if (row) setSelected(row.id)
        setDetail(true)
    }
    function merge(record: Entry) {
        setEntries((list) => [record, ...list.filter((row) => row.id !== record.id)].sort((a, b) => b.id - a.id))
    }
    function saved(record: Entry) {
        merge(record)
        setForm(undefined)
        setConflict('')
        setIssue('')
        setSelected(record.id)
        setQuery('')
        setDetail(true)
    }
    function forget(id: number) {
        setEntries((list) => list.filter((row) => row.id !== id))
        setSelected(undefined)
        setDetail(false)
    }
    function startWriting() {
        // A previous page request cannot be allowed to replace a newer revision.
        reading.current?.abort()
        reading.current = null
        setLoading(false)
        locked.current = true
        setSaving(true)
        setIssue('')
    }

    // The list is ordered by descending ID. Asking just above a record gives
    // its current revision even when it is on an older page.
    async function current(id: number) {
        const rows = await get<Entry[]>('/notes?before=' + (id + 1))
        return rows.find((row) => row.id === id)
    }
    async function reconcile(input: Form) {
        if (!input.base) return
        const latest = await current(input.base.id)
        if (!mounted.current) return
        if (!latest) {
            setEntries((all) => all.filter((row) => row.id !== input.base!.id))
            setConflict('Запись уже удалена. Текст можно сохранить отдельно.')
        } else if (same(input, latest)) {
            saved(latest)
        } else {
            merge(latest)
            setConflict('В другой вкладке запись изменили. Сравните версии перед сохранением.')
        }
    }

    async function save(copy = false) {
        if (!form || !valid || locked.current || (!copy && conflict)) return
        if (
            copy &&
            !(await confirmAction(
                'Сохранить копию?',
                'В списке появится отдельная запись с вашим текстом.',
                'Создать копию',
            ))
        )
            return
        if (locked.current || !mounted.current) return
        const input: Form = copy ? { kind, title: form.title, body: form.body, request_id: uid() } : form
        if (copy) {
            setForm(input)
            setConflict('')
        }
        startWriting()
        try {
            const fields = { title: input.title, body: input.body }
            const result = input.base
                ? await post<Entry>('/notes/update', { ...fields, id: input.base.id, version: input.base.version })
                : await post<Entry>('/notes/create', { ...fields, kind, request_id: input.request_id })
            if (mounted.current) saved(result)
        } catch (e) {
            if (!mounted.current) return
            if (e instanceof ApiError && e.status === 409) {
                if (input.base) {
                    try {
                        await reconcile(input)
                    } catch (error) {
                        setIssue(errorText(error))
                    }
                } else setConflict('Предыдущая версия уже сохранена. Можно сохранить текущий текст отдельно.')
            } else setIssue(errorText(e))
        } finally {
            locked.current = false
            setSaving(false)
        }
    }
    async function remove(row: Entry) {
        if (
            locked.current ||
            !(await confirmAction(
                diary ? 'Удалить запись?' : 'Удалить заметку?',
                'Это действие нельзя отменить.',
                'Удалить',
            )) ||
            locked.current ||
            !mounted.current
        )
            return
        startWriting()
        try {
            await post('/notes/delete', { id: row.id, version: row.version })
            if (mounted.current) {
                forget(row.id)
                toast(diary ? 'Запись удалена' : 'Заметка удалена')
            }
        } catch (e) {
            if (e instanceof ApiError && e.status === 409) {
                try {
                    const latest = await current(row.id)
                    if (latest) {
                        merge(latest)
                        setQuery('')
                        setSelected(latest.id)
                        setIssue('Запись изменилась. Удаление отменено. Открыта последняя версия.')
                    } else {
                        forget(row.id)
                        toast('Запись уже удалена')
                    }
                } catch (error) {
                    setIssue(errorText(error))
                }
            } else setIssue(errorText(e))
        } finally {
            setSaving(false)
            locked.current = false
        }
    }
    const newer =
        form?.base && entries.find((row) => row.id === form.base!.id && row.version !== form.base!.version)
    const add = (
        <button className="btn primary journal-create" disabled={saving || loading} onClick={() => edit()}>
            <Plus size={17} />
            {createLabel}
        </button>
    )
    const today = new Date().toLocaleDateString('ru-RU', { weekday: 'long', day: 'numeric', month: 'long' })
    return (
        <section className={'journal stack' + (detail && (form || active) ? ' reading' : '')}>
            <header className="between journal-top">
                <div className="tabs" aria-label="Тип записи" role="group">
                    <button
                        className={diary ? 'active' : ''}
                        aria-pressed={diary}
                        disabled={saving}
                        onClick={() => choose('diary')}
                    >
                        <BookOpen size={16} />
                        Дневник
                    </button>
                    <button
                        className={!diary ? 'active' : ''}
                        aria-pressed={!diary}
                        disabled={saving}
                        onClick={() => choose('note')}
                    >
                        <FileText size={16} />
                        Заметки
                    </button>
                </div>
                {!form && !empty && add}
            </header>
            {empty ? (
                <div className="journal-empty">
                    <h1 className="page-title">{diary ? 'В дневнике пока нет записей' : 'Заметок пока нет'}</h1>
                    {add}
                </div>
            ) : (
                <div
                    className={
                        'journal-layout' + (form && !section.length && !cursor && !needle ? ' first-entry' : '')
                    }
                >
                    <section className="journal-list" aria-label="Список записей">
                        <div className="journal-tools">
                            <label className="journal-search">
                                <Search size={17} />
                                <input
                                    type="search"
                                    autoComplete="off"
                                    disabled={!!form || saving}
                                    value={query}
                                    aria-label="Поиск по записям"
                                    placeholder={diary ? 'Поиск по дневнику' : 'Поиск по заметкам'}
                                    onChange={(event) => {
                                        setSelected(undefined)
                                        setQuery(event.target.value)
                                    }}
                                />
                            </label>
                        </div>
                        {(needle || cursor) && (
                            <div className="between journal-count small muted">
                                <span aria-live="polite">
                                    {needle ? 'Найдено' : 'Загружено'} - {filtered.length}
                                </span>
                                {needle && cursor && <span>Только загруженные</span>}
                            </div>
                        )}
                        <div className="journal-results">
                            {filtered.map((entry) => (
                                <button
                                    key={entry.id}
                                    disabled={saving}
                                    className="journal-entry"
                                    aria-current={
                                        active?.id === entry.id && (!form || editing) ? 'true' : undefined
                                    }
                                    onClick={() => read(entry)}
                                >
                                    <span className="between small">
                                        <time dateTime={entry.updated_at}>{date(entry.updated_at)}</time>
                                        <ChevronRight size={15} />
                                    </span>
                                    {entry.title.trim() && <strong>{entry.title}</strong>}
                                    <span className="journal-snippet">{entry.body}</span>
                                </button>
                            ))}
                            {!filtered.length && !loading && !loadError && (
                                <p className="empty small">
                                    {cursor
                                        ? 'Среди загруженных записей совпадений нет'
                                        : needle
                                          ? 'Ничего не найдено'
                                          : diary
                                            ? 'Записей пока нет'
                                            : 'Заметок пока нет'}
                                    {needle && (
                                        <button className="btn ghost compact" onClick={() => setQuery('')}>
                                            Сбросить поиск
                                        </button>
                                    )}
                                </p>
                            )}
                            {loading && <Loading />}
                            {loadError && <Problem text={loadError} retry={() => void load(cursor)} />}
                            {!loading && cursor && !loadError && (
                                <button
                                    className="btn ghost journal-more"
                                    disabled={saving}
                                    onClick={() => load(cursor)}
                                >
                                    Показать ещё
                                </button>
                            )}
                        </div>
                    </section>

                    {(form || active) && (
                        <article className="journal-reader" tabIndex={-1} ref={view} aria-label="Запись">
                            {detail && (!form || editing) && (
                                <div className="journal-back">
                                    <button
                                        className="btn compact ghost"
                                        disabled={saving}
                                        onClick={async () => {
                                            if (await leave()) setDetail(false)
                                        }}
                                    >
                                        <ArrowLeft size={16} />К списку
                                    </button>
                                </div>
                            )}
                            {issue && (
                                <p className="error" role="alert">
                                    {issue}
                                </p>
                            )}
                            {form ? (
                                <form
                                    className="stack"
                                    autoComplete="off"
                                    onSubmit={(event) => {
                                        event.preventDefault()
                                        void save()
                                    }}
                                    onKeyDown={(event) => {
                                        if ((event.ctrlKey || event.metaKey) && event.key === 'Enter') {
                                            event.preventDefault()
                                            void save()
                                        }
                                    }}
                                >
                                    <div className="between small muted">
                                        <span className="journal-date">
                                            {editing ? day(form.base!.created_at) : today}
                                        </span>
                                        <span aria-live="polite">
                                            {saving ? 'Сохранение…' : dirty ? 'Не сохранено' : ''}
                                        </span>
                                    </div>
                                    <input
                                        className="journal-title"
                                        aria-label="Заголовок"
                                        placeholder="Заголовок"
                                        aria-invalid={titleSize > 512}
                                        value={form.title}
                                        disabled={saving}
                                        onChange={(e) => setForm({ ...form, title: e.target.value })}
                                    />
                                    <textarea
                                        className="journal-body"
                                        aria-label={diary ? 'Текст записи' : 'Текст заметки'}
                                        rows={8}
                                        value={form.body}
                                        placeholder={diary ? 'Текст записи' : 'Текст заметки'}
                                        aria-invalid={bodySize > 32768}
                                        disabled={saving}
                                        onChange={(e) => setForm({ ...form, body: e.target.value })}
                                    />
                                    {(titleSize > 450 || bodySize > 29000) && (
                                        <div className="small muted between" role="status">
                                            {titleSize > 450 && (
                                                <span className={titleSize > 512 ? 'negative' : ''}>
                                                    Заголовок - {titleSize} / 512 байт
                                                </span>
                                            )}
                                            {bodySize > 29000 && (
                                                <span className={bodySize > 32768 ? 'negative' : ''}>
                                                    Текст - {bodySize} / 32 768 байт
                                                </span>
                                            )}
                                        </div>
                                    )}
                                    {conflict && (
                                        <div role="alert" className="error">
                                            {conflict}
                                            {newer && (
                                                <details>
                                                    <summary>Версия на сервере</summary>
                                                    <strong>{name(newer)}</strong>
                                                    <p className="preserve">{newer.body}</p>
                                                </details>
                                            )}
                                        </div>
                                    )}
                                    <div className="row end">
                                        <button
                                            type="button"
                                            className="btn ghost"
                                            disabled={saving}
                                            onClick={async () => {
                                                if ((await leave()) && (!editing || !active)) setDetail(false)
                                            }}
                                        >
                                            <X size={15} />
                                            Отмена
                                        </button>
                                        {conflict ? (
                                            <button
                                                className="btn primary"
                                                type="button"
                                                disabled={!valid || saving}
                                                onClick={() => save(true)}
                                            >
                                                Сохранить копию
                                            </button>
                                        ) : (
                                            <button className="btn primary" disabled={!valid || saving}>
                                                {saving ? (
                                                    <LoaderCircle className="spin" size={16} />
                                                ) : (
                                                    <Check size={16} />
                                                )}
                                                Сохранить
                                            </button>
                                        )}
                                    </div>
                                </form>
                            ) : active ? (
                                <>
                                    <div className="between">
                                        <time className="journal-date" dateTime={active.created_at}>
                                            {day(active.created_at)}
                                        </time>
                                        {active.version > 1 && (
                                            <span className="small muted">Изменено {date(active.updated_at)}</span>
                                        )}
                                    </div>
                                    {active.title.trim() && <h1 className="page-title">{active.title}</h1>}
                                    <p className="preserve journal-text">{active.body}</p>
                                    <div className="between journal-footer">
                                        <button className="btn" disabled={saving} onClick={() => edit(active)}>
                                            <PenLine size={16} />
                                            Редактировать
                                        </button>
                                        <button
                                            className="btn danger"
                                            disabled={saving}
                                            onClick={() => remove(active)}
                                        >
                                            <Trash2 size={16} />
                                            Удалить
                                        </button>
                                    </div>
                                </>
                            ) : null}
                        </article>
                    )}
                </div>
            )}
        </section>
    )
}
