import { useEffect, useRef, useState } from 'react'
import { Select } from './Select'
import { DateTime, futureTime, scheduledLabel } from './DateTime'
import { FeatureSwitch, type Features } from './Features'
import { TelegramPreview } from './TelegramPreview'
import { TelegramPost, editEntities, type PostEntity } from './TelegramPost'
import {
    ArrowDown,
    ArrowLeft,
    ArrowRight,
    ArrowUpRight,
    CalendarClock,
    Check,
    ChevronRight,
    CircleAlert,
    Clapperboard,
    Clock3,
    Download,
    FileText,
    ImagePlus,
    Link2,
    LoaderCircle,
    Pause,
    PenLine,
    Play,
    Plus,
    Save,
    Search,
    Send,
    Trash2,
    X,
} from 'lucide-react'
import {
    ApiError,
    confirmAction,
    date,
    errorText,
    get,
    go,
    onReturn,
    post,
    size,
    toast,
    uid,
    useData,
} from './shared'
import type { Catalog, PageProps } from './shared'
import './publishing.css'

type Channel = 'telegram' | 'threads'
type Origin = 'custom' | 'news' | 'signal' | 'analysis' | 'course'
type Category = 'rates' | 'regulation' | 'markets' | 'all'
type Reaction = {
    url: string
    comments?: number
    points?: number
    excerpts?: string[]
}
type Article = {
    id: number
    title: string
    summary: string
    url: string
    image_url: string | null
    category: Category
    published_at: string
    checked_at: string
    publisher?: string | null
    coverage?: number
    reactions?: Reaction[]
    withdrawn: boolean
    demo: boolean
}
type Feed = {
    items: Article[]
    next_before: number | null
    enabled: boolean
    updated_at: string | null
    next_at: string | null
    error: string | null
}
type Rule = {
    id: number
    category: Category
    output: 'post' | 'video'
    prompt: string
    channels: Channel[]
    auto_publish: boolean
    enabled: boolean
}
type Run = {
    rule: number
    article: number
    status: string
    error: string | null
    attempts: number
    due_at: string
    output_id: number | null
    analysis: string | null
}
type TextFields = {
    text: string
    entities?: PostEntity[]
    links: string[]
    source: Origin
    source_id: number | null
}
type Suggestion = TextFields & { demo: boolean }
type PostRow = { id: number; title: string; status: string; updated_at: string; error: string | null }
type Publication = Omit<PostRow, 'title'> &
    TextFields & {
        version: number
        link_titles: string[] | null
        channels: Channel[]
        threads_text: string | null
        telegram: string | null
        threads: string | null
        has_image: boolean
        file_name: string | null
        logo: boolean
        channel_id: string | null
        ready_at: string | null
        due_at: string | null
        auto_publish: boolean
        snapshot: { text: string; links: string[]; title?: string; summary?: string }
        deliveries: { channel: Channel; status: string; remote_id: string | null; error: string | null }[]
    }

const categories: Record<Category, string> = {
    all: 'Все темы',
    rates: 'Ставки',
    regulation: 'Регулирование',
    markets: 'Рынки',
}
const promptLimit = 2000
const origins: Record<Origin, string> = {
    custom: 'Своя идея',
    news: 'Новость',
    course: 'Урок',
    signal: 'Сигнал',
    analysis: 'Анализ',
}
const editorTitles: Record<Origin, string> = {
    custom: 'Новый пост',
    news: 'Пост по новости',
    course: 'Пост по уроку',
    signal: 'Пост по сигналу',
    analysis: 'Обзор рынка',
}
const destinations: Record<Channel, string> = { telegram: 'Telegram', threads: 'Threads' }
const statuses: Record<string, string> = {
    draft: 'Черновик',
    review: 'На проверке',
    scheduled: 'Запланировано',
    sending: 'Отправка',
    published: 'Опубликовано',
    cancelled: 'Отменено',
    failed: 'Ошибка',
    unknown: 'Нужна сверка',
    queued: 'В очереди',
    running: 'Анализ',
    rendering: 'Создаётся видео',
}
const messages: Record<string, string> = {
    publishing_disabled: 'Включите публикации в разделе «Настройки → Функции».',
    channel_changed: 'Канал изменён. Проверьте пост и подтвердите новый адрес.',
    invalid_schedule: 'Укажите дату и время в будущем.',
    invalid_text: 'Сократите текст до 12 000 символов.',
    invalid_entities: 'Проверьте выделения текста и границы цитат.',
    post_format_unavailable: 'Не удалось оформить пост. Попробуйте подготовить текст ещё раз.',
    post_incomplete:
        'Модель вернула только заголовок или короткий фрагмент. Попробуйте ещё раз или дополните материал.',
    invalid_generation: 'Сократите описание до 4 000 байт.',
    invalid_rule_prompt: 'Сократите промпт до 2 000 символов.',
    revalidation_failed: 'Повторная проверка не пройдена. Сверьте факты, время и доступ к источнику.',
    manual_review_required: 'Для этой версии нужно ручное одобрение. Отключите автовыпуск.',
    generation_unavailable: 'Не удалось написать текст. Проверьте модель для постов и доступный бюджет.',
    brief_unavailable: 'Не удалось создать записку. Проверьте модель для постов и бюджет.',
    image_unavailable: 'Иллюстрация недоступна. Проверьте модель изображений и ключ Tooken Club.',
    course_file_unavailable: 'Сервер не смог подтвердить файл урока. Проверьте его в библиотеке.',
    news_disabled: 'Сбор приостановлен. Включите его вверху ленты.',
    invalid_links: 'Проверьте адреса. Можно добавить до 10 ссылок HTTPS.',
    invalid_link_titles: 'Укажите текст ссылки до 80 символов без адреса сайта.',
    source_unavailable: 'Источник не найден, устарел или был отозван.',
    stale_version: 'Пост изменён в другой вкладке. Сверьте версии перед сохранением.',
    final_or_sending: 'Выпуск уже начат или завершён. Статус изменится автоматически.',
    threads_requires_short_text_only:
        'Для Threads нужен короткий текст без вложения. Лимит сервера — 500 байт вместе со ссылками.',
    telegram_length: 'Сократите текст вместе со ссылками до 4096 символов или до 1024 с вложением.',
    course_manual_telegram_only: 'Урок можно отправить только вручную в Telegram.',
    disabled_or_expired: 'Правило на паузе или новость устарела.',
    analysis_unavailable: 'Не удалось подготовить анализ.',
    render_unavailable: 'Studio не приняла задание.',
    model_unavailable_or_invalid: 'Не удалось подготовить сценарий. Проверьте модель для Studio.',
    invalid_or_repeated_story: 'Сценарий не прошёл проверку или повторяет предыдущий ролик.',
    render_failed: 'Не удалось собрать видео. Откройте задание в Studio.',
    authorization_changed: 'Изменились адресат, права или источник.',
    interrupted: 'Отправка прервана. Сверьте результат на площадке.',
    unverified_delivery: 'Площадка не подтвердила отправку. Сверьте результат перед новым выпуском.',
    platform_rejected: 'Площадка отклонила материал.',
    rate_limit: 'Площадка ограничила частоту запросов.',
    key_conflict: 'Запрос уже обработан. Проверьте список перед повторной отправкой.',
}

function message(code: string | null) {
    return code && (messages[code] || 'Операция недоступна. Проверьте подключение.')
}

function useAction() {
    const locked = useRef(false)
    const [busy, setBusy] = useState('')
    const [problem, setProblem] = useState('')
    async function run(label: string, task: () => Promise<void>) {
        if (locked.current) return
        locked.current = true
        setBusy(label)
        setProblem('')
        try {
            await task()
        } catch (e) {
            setProblem((e instanceof ApiError && messages[e.code]) || errorText(e))
        } finally {
            setBusy('')
            locked.current = false
        }
    }
    return { busy, problem, run }
}

function Feedback({ busy, problem }: { busy: string; problem: string }) {
    return (
        <>
            {busy && (
                <div className="row small muted" role="status">
                    <LoaderCircle className="pub-spin" size={16} />
                    {busy}
                </div>
            )}
            {problem && (
                <div className="error" role="alert">
                    {problem}
                </div>
            )}
        </>
    )
}

function Remote({ error, reload }: { error: string; reload: () => void }) {
    if (!error)
        return (
            <div className="pub-loading row muted" role="status" aria-busy="true">
                <LoaderCircle className="pub-spin" size={18} />
                Загрузка…
            </div>
        )
    return (
        <div className="error between" role="alert">
            {error}
            <button className="btn compact" onClick={reload}>
                Повторить
            </button>
        </div>
    )
}

function Status({ value }: { value: string }) {
    return (
        <span className="pub-state" data-state={value}>
            {statuses[value] ?? 'Статус не определён'}
        </span>
    )
}

function safeUrl(link: string | null) {
    try {
        const url = new URL(link || '')
        if (url.protocol === 'https:' && !url.username && !url.password && !url.hostname.endsWith('.invalid'))
            return url
    } catch {
        /* Missing or malformed source metadata. */
    }
}

function Source({ link, publisher }: { link: string; publisher?: string | null }) {
    const url = safeUrl(link)
    return url ? (
        <a className="pub-link" href={url.href} target="_blank" rel="noopener noreferrer">
            {publisher?.trim() ||
                (url.hostname === 'news.google.com' ? 'Источник' : url.hostname.replace(/^www\./, ''))}
            <ArrowUpRight size={14} />
        </a>
    ) : (
        <span className="muted small">
            {link.includes('.invalid/') ? 'Тестовый источник' : 'Ссылка недоступна'}
        </span>
    )
}

const plurals = new Intl.PluralRules('ru')

function counted(value: number, one: string, few: string, many: string) {
    const form = plurals.select(value)
    return value + ' ' + (form === 'one' ? one : form === 'few' ? few : many)
}

function Reactions({ entries }: { entries: Reaction[] }) {
    const discussions = entries
        .filter((entry) => safeUrl(entry.url))
        .map(({ url, points = 0, comments = 0, excerpts }) => ({
            url,
            points,
            comments,
            quotes: excerpts?.filter((text) => text.trim()).slice(0, 2) ?? [],
        }))
        .filter(({ points, comments, quotes }) => points > 0 || comments > 0 || quotes.length)
    if (!discussions.length) return null
    return (
        <section className="pub-reactions" aria-label="Обсуждения новости">
            <h2>Обсуждения</h2>
            {discussions.map(({ url, points, comments, quotes }) => (
                <div key={url}>
                    <div className="row small muted">
                        <Source link={url} />
                        {comments > 0 && (
                            <span>{counted(comments, 'комментарий', 'комментария', 'комментариев')}</span>
                        )}
                        {points > 0 && <span>{counted(points, 'балл', 'балла', 'баллов')}</span>}
                    </div>
                    {quotes.map((text, index) => (
                        <blockquote cite={url} key={index}>
                            {text}
                        </blockquote>
                    ))}
                </div>
            ))}
        </section>
    )
}

// A direct link, page reload or history navigation must never start a paid request.
let requestedArticle: number | undefined
window.addEventListener('hashchange', () => {
    if (location.hash !== '#/editor/news/' + requestedArticle) requestedArticle = undefined
})

function ArticleCard({ item, expanded = false }: { item: Article; expanded?: boolean }) {
    const [failed, setFailed] = useState(false)
    const image = safeUrl(item.image_url)
    const heading = expanded ? (
        <h1 className="page-title">{item.title}</h1>
    ) : (
        <h2>
            <button className="pub-headline" onClick={() => go('news', item.id)}>
                {item.title}
                <ChevronRight size={19} />
            </button>
        </h2>
    )
    return (
        <article className={'pub-story' + (expanded ? ' expanded' : '')}>
            {image && !failed && (
                <img
                    alt=""
                    referrerPolicy="no-referrer"
                    loading="lazy"
                    src={image.href}
                    onError={() => setFailed(true)}
                />
            )}
            <div className="pub-stack">
                <div className="row small muted pub-source">
                    <Source link={item.url} publisher={item.publisher} />
                    <span>{categories[item.category]}</span>
                    <time dateTime={item.published_at}>{date(item.published_at)}</time>
                    {item.coverage && item.coverage > 1 ? (
                        <span>{counted(item.coverage, 'издание', 'издания', 'изданий')}</span>
                    ) : null}
                    {expanded && <span>Проверено {date(item.checked_at)}</span>}
                </div>
                {heading}
                {item.summary && item.summary !== item.title && <p className="pub-summary">{item.summary}</p>}
                {item.withdrawn ? (
                    <div className="error">Источник изменил материал. Подготовка выпуска остановлена.</div>
                ) : (
                    <div className="row pub-story-actions">
                        <button
                            className={expanded ? 'btn compact primary' : 'btn compact ghost'}
                            onClick={() => {
                                requestedArticle = item.id
                                go('editor', 'news/' + item.id)
                            }}
                        >
                            <PenLine size={15} />
                            Создать пост с ИИ
                        </button>
                        <button className="btn compact ghost" onClick={() => go('studio', 'news/' + item.id)}>
                            <Clapperboard size={16} />
                            Создать видео
                        </button>
                    </div>
                )}
                {expanded && item.reactions && <Reactions entries={item.reactions} />}
            </div>
        </article>
    )
}

type NewsBatch = Pick<Feed, 'items' | 'next_before'>

function mergeStories(current: NewsBatch, page: NewsBatch, newest: boolean): NewsBatch {
    if (current === page || (newest && !page.next_before)) return page
    // Replace the overlapping range on refresh, including any withdrawn stories.
    // For a full page of new items, use its cursor so scrolling can fill the gap.
    const overlap = newest ? current.items.findIndex((story) => story.id === page.next_before) : -1
    if (overlap >= 0) {
        return { items: [...page.items, ...current.items.slice(overlap + 1)], next_before: current.next_before }
    }
    const stories = new Map(current.items.map((item) => [item.id, item]))
    for (const item of page.items) stories.set(item.id, item)
    return {
        items: Array.from(stories.values()).sort(
            (a, b) => Date.parse(b.published_at) - Date.parse(a.published_at) || b.id - a.id,
        ),
        next_before: page.next_before,
    }
}

function Stories({ path, first }: { path: string; first: NewsBatch }) {
    const [page, setPage] = useState(first)
    const [cursor, request] = useState<number | null>(null)
    const [error, fail] = useState('')
    const anchor = useRef<HTMLDivElement>(null)
    const next = page.next_before

    useEffect(() => {
        setPage((current) => mergeStories(current, first, true))
    }, [first])

    useEffect(() => {
        if (!cursor) return
        const controller = new AbortController()
        const { signal } = controller
        fail('')
        get<NewsBatch>(path + '&before=' + cursor, signal)
            .then((batch) => {
                if (!signal.aborted) setPage((current) => mergeStories(current, batch, false))
            })
            .catch((e) => {
                if (!signal.aborted) fail(errorText(e))
            })
            .finally(() => {
                if (!signal.aborted) request(null)
            })
        return () => controller.abort()
    }, [cursor, path])

    useEffect(() => {
        const node = anchor.current
        if (!node || !next || cursor || error || typeof IntersectionObserver === 'undefined') return
        const observer = new IntersectionObserver(
            ([entry]) => {
                if (entry.isIntersecting) request(next)
            },
            { root: node.closest('main'), rootMargin: '0px 0px 240px' },
        )
        observer.observe(node)
        return () => observer.disconnect()
    }, [next, cursor, error])

    return (
        <div className="pub-stories">
            {page.items.map((item) => (
                <ArticleCard key={item.id} item={item} />
            ))}
            {next && (
                <div ref={anchor} className="pub-next">
                    {error ? (
                        <Remote error={error} reload={() => request(next)} />
                    ) : (
                        <button className="btn compact" disabled={!!cursor} onClick={() => request(next)}>
                            {cursor ? 'Загрузка…' : 'Показать ещё'}
                        </button>
                    )}
                </div>
            )}
        </div>
    )
}

function News({ param }: { param: string }) {
    const item = useData<Article>(param ? '/news/item?id=' + encodeURIComponent(param) : null, 30000)
    if (!param) return <NewsFeed />
    return (
        <div className="stack pub-article">
            <div className="desktop-back">
                <button className="btn ghost compact" onClick={() => go('news')}>
                    <ArrowLeft size={16} />
                    Все новости
                </button>
            </div>
            {(!item.data || item.error) && <Remote {...item} />}
            {item.data && <ArticleCard item={item.data} expanded />}
        </div>
    )
}

function NewsFeed() {
    const [watch, setWatch] = useState(false)
    const [category, setCategory] = useState<Category>('all')
    const [query, setQuery] = useState('')
    const [term, setTerm] = useState('')
    const action = useAction()
    const params = new URLSearchParams({ limit: '8' })
    if (category !== 'all') params.set('category', category)
    if (term) params.set('q', term)
    const path = '/news?' + params
    const list = useData<Feed>(path, watch ? 3000 : 30000)
    const data = list.data
    const filtered = category !== 'all' || !!term
    useEffect(() => {
        const timer = window.setTimeout(() => setTerm(query.trim().replace(/\s+/g, ' ')), query.trim() ? 250 : 0)
        return () => window.clearTimeout(timer)
    }, [query])
    useEffect(() => {
        if (!watch) return
        const timer = window.setTimeout(() => setWatch(false), 30000)
        return () => window.clearTimeout(timer)
    }, [watch])
    const toggleFeed = () =>
        action.run('Сохраняю…', async () => {
            const result = await post<Features>('/settings/update', { news: !data?.enabled })
            if (watch === result.news) list.reload()
            setWatch(result.news)
        })
    return (
        <div className="stack pub-feed">
            <header className="between">
                <h1 className="page-title">Новости</h1>
                {data && (
                    <label className="feed-control">
                        Сбор новостей
                        <FeatureSwitch
                            label="Сбор новостей"
                            checked={data.enabled}
                            busy={!!action.busy || list.loading}
                            onChange={toggleFeed}
                        />
                    </label>
                )}
            </header>
            <Feedback {...action} />
            <div className="pub-filters">
                <label className="pub-search">
                    <Search size={17} />
                    <input
                        type="search"
                        aria-label="Поиск по новостям"
                        placeholder="Поиск по новостям"
                        maxLength={120}
                        value={query}
                        onChange={(e) => setQuery(e.target.value)}
                    />
                </label>
                <Select
                    aria-label="Тема новости"
                    value={category}
                    onChange={(key) => setCategory(key as Category)}
                >
                    {Object.entries(categories).map(([k, v]) => (
                        <option key={k} value={k}>
                            {v}
                        </option>
                    ))}
                </Select>
            </div>
            {(!data || list.error) && <Remote {...list} />}
            {data && (
                <>
                    {data.enabled && data.updated_at && (
                        <time
                            className="small muted pub-feed-check"
                            dateTime={data.updated_at}
                            title={data.next_at ? 'Следующая проверка ' + date(data.next_at) : undefined}
                        >
                            Обновлено {date(data.updated_at)}
                        </time>
                    )}
                    {data.error && (
                        <div className="error" role="alert">
                            {message(data.error)}
                        </div>
                    )}
                    {data.items.length ? (
                        <Stories key={path} first={data} path={path} />
                    ) : (
                        <div className="pub-empty">
                            {filtered
                                ? 'Новостей по запросу нет'
                                : data.enabled
                                  ? data.next_at && !data.updated_at
                                      ? 'Проверяем источники…'
                                      : 'Новостей пока нет'
                                  : 'Сбор новостей приостановлен'}
                            {filtered && (
                                <button
                                    className="btn compact"
                                    onClick={() => {
                                        setQuery('')
                                        setTerm('')
                                        setCategory('all')
                                    }}
                                >
                                    Сбросить фильтры
                                </button>
                            )}
                        </div>
                    )}
                </>
            )}
        </div>
    )
}

function Channels({
    channels,
    change,
    telegramOnly = false,
}: {
    channels: Channel[]
    change: (value: Channel[]) => void
    telegramOnly?: boolean
}) {
    return (
        <div className="row" role="group" aria-label="Площадки">
            {(Object.keys(destinations) as Channel[]).map((id) => {
                const active = channels.includes(id)
                return (
                    <button
                        key={id}
                        type="button"
                        className="btn compact pub-chip"
                        aria-pressed={active}
                        disabled={telegramOnly || (active && channels.length === 1)}
                        onClick={() => change(active ? channels.filter((x) => x !== id) : [...channels, id])}
                    >
                        {active ? <Check size={15} /> : <Plus size={15} />}
                        {destinations[id]}
                    </button>
                )
            })}
        </div>
    )
}

function autoHint(auto: boolean) {
    return auto ? 'Автопубликация через 48 часов' : 'После одобрения'
}

function ruleNotice(video: boolean, prompt: string, channels: Channel[], automatic: boolean) {
    const data = prompt ? 'каждую важную новость по теме и ваш промпт' : 'каждую важную новость по теме'
    const notice = `Tooken Club получит ${data}. Каждый запуск расходует токены. `
    if (video) return notice + 'Готовые ролики требуют одобрения в Studio.'
    const where = channels.map((key) => destinations[key]).join(' и ')
    return (
        notice +
        (automatic
            ? `Если вы не ответите за 48 часов, исходный текст может выйти в ${where} без одобрения.`
            : `Публикация в ${where} только после вашего одобрения.`)
    )
}

function Automations() {
    const preferences = useData<Features>('/settings', 30000)
    const [enabled, setEnabled] = useState(false)
    const overview = useData<{ rules: Rule[]; runs: Run[] }>('/automations', 12000)
    const [category, setCategory] = useState<Category>('all')
    const [output, setOutput] = useState<'post' | 'video'>('post')
    const [prompt, setPrompt] = useState('')
    const [channels, setChannels] = useState<Channel[]>(['telegram'])
    const [automatic, setAutomatic] = useState(false)
    const [showBuilder, setShowBuilder] = useState(false)
    const [filter, setFilter] = useState(0)
    const pending = useRef({ key: '', payload: '' })
    const action = useAction()
    const data = overview.data
    const video = output === 'video'
    const instruction = prompt.trim()
    const count = Array.from(prompt).length
    const tooLong = count > promptLimit
    const autoPublish = !video && !instruction && !!preferences.data?.automatic && automatic
    const create = () =>
        action.run('Сохраняю правило…', async () => {
            if (tooLong) return
            if (
                enabled &&
                !(await confirmAction(
                    'Запустить правило?',
                    ruleNotice(video, instruction, channels, autoPublish),
                    'Запустить',
                ))
            )
                return
            const body = {
                category,
                output,
                prompt: instruction,
                enabled,
                ...(video ? {} : { channels, auto_publish: autoPublish }),
            }
            const payload = JSON.stringify(body)
            if (pending.current.payload !== payload) pending.current = { payload, key: uid() }
            const result = await post<Rule>('/automations/create', {
                ...body,
                key: pending.current.key,
            })
            pending.current = { key: '', payload: '' }
            toast(result.enabled ? 'Правило включено' : 'Правило сохранено на паузе', 'ok')
            setPrompt('')
            setAutomatic(false)
            setEnabled(false)
            setShowBuilder(false)
            setFilter(0)
            overview.reload()
        })
    const toggle = (rule: Rule) =>
        action.run('Меняю состояние…', async () => {
            if (
                !rule.enabled &&
                !(await confirmAction(
                    'Включить правило №' + rule.id + '?',
                    ruleNotice(rule.output === 'video', rule.prompt, rule.channels, rule.auto_publish),
                    'Включить',
                ))
            )
                return
            await post('/automations/toggle', { id: rule.id, enabled: !rule.enabled })
            overview.reload()
        })
    const retry = (run: Run) =>
        action.run('Возвращаю в очередь…', async () => {
            await post('/automations/retry', { id: run.rule, article: run.article })
            overview.reload()
        })
    const runs = data?.runs.filter((run) => filter === 0 || run.rule === filter)
    return (
        <div className="stack pub-automations">
            <header className="between">
                <h1 className="page-title">Автоматизации</h1>
                {!!data?.rules.length && (
                    <button
                        className="btn primary"
                        aria-expanded={showBuilder}
                        onClick={() => setShowBuilder(!showBuilder)}
                    >
                        {showBuilder ? (
                            <>
                                <X size={16} />
                                Закрыть
                            </>
                        ) : (
                            <>
                                <Plus size={16} />
                                Новое правило
                            </>
                        )}
                    </button>
                )}
            </header>
            <Feedback {...action} />
            {(!data || overview.error) && <Remote {...overview} />}
            {preferences.data && !preferences.data.news && (
                <div className="between">
                    <span className="muted">Сбор новостей приостановлен</span>
                    <button
                        className="btn compact"
                        disabled={!!action.busy}
                        onClick={() =>
                            action.run('Включаю сбор…', async () => {
                                await post('/settings/update', { news: true })
                                preferences.reload()
                            })
                        }
                    >
                        Включить сбор
                    </button>
                </div>
            )}
            {data && (showBuilder || !data.rules.length) && (
                <section className="panel stack pub-rule-builder">
                    <h2>Новое правило</h2>
                    <fieldset disabled={!!action.busy} className="pub-stack">
                        <div className="pub-form-row">
                            <label className="field">
                                Тема новости
                                <Select
                                    aria-label="Тема новости"
                                    value={category}
                                    onChange={(key) => setCategory(key as Category)}
                                >
                                    {Object.entries(categories).map(([k, v]) => (
                                        <option value={k} key={k}>
                                            {v}
                                        </option>
                                    ))}
                                </Select>
                            </label>
                            <label className="field">
                                Что подготовить
                                <Select
                                    aria-label="Что подготовить"
                                    value={output}
                                    onChange={(key) => setOutput(key === 'video' ? 'video' : 'post')}
                                >
                                    <option value="post">Пост</option>
                                    <option value="video">Видео для Studio</option>
                                </Select>
                            </label>
                        </div>
                        <div className="field pub-rule-prompt">
                            <div className="between">
                                <label htmlFor="rule-prompt">Промпт</label>
                                <span className={tooLong ? 'small negative' : 'small muted'} id="prompt-count">
                                    {count} / {promptLimit}
                                </span>
                            </div>
                            <textarea
                                id="rule-prompt"
                                rows={4}
                                value={prompt}
                                aria-invalid={tooLong}
                                aria-describedby={tooLong ? 'prompt-error' : 'prompt-count'}
                                placeholder="Необязательно"
                                onChange={(e) => {
                                    setPrompt(e.target.value)
                                    if (e.target.value.trim()) setAutomatic(false)
                                }}
                            />
                            {tooLong && (
                                <span className="negative" id="prompt-error" role="alert">
                                    {messages.invalid_rule_prompt}
                                </span>
                            )}
                        </div>
                        {!video && (
                            <>
                                <div className="between">
                                    <Channels channels={channels} change={setChannels} />
                                    {(instruction || !preferences.data?.automatic) && (
                                        <span className="small muted">После одобрения</span>
                                    )}
                                </div>
                                {!instruction && preferences.data?.automatic && (
                                    <>
                                        <label className="pub-check">
                                            <input
                                                type="checkbox"
                                                checked={automatic}
                                                onChange={(e) => setAutomatic(e.target.checked)}
                                            />
                                            Опубликовать через 48 часов, если я не отвечу
                                        </label>
                                        {automatic && (
                                            <p className="small muted">
                                                Автоматически выйдет только исходный текст после повторной проверки
                                                источника.
                                            </p>
                                        )}
                                    </>
                                )}
                            </>
                        )}
                        <div className="between pub-rule-footer">
                            <label className="pub-check">
                                <input
                                    type="checkbox"
                                    checked={enabled}
                                    onChange={(e) => setEnabled(e.target.checked)}
                                />
                                Включить сразу
                            </label>
                            <button className="btn primary" disabled={tooLong} onClick={create}>
                                <Save size={16} />
                                Сохранить правило
                            </button>
                        </div>
                    </fieldset>
                </section>
            )}
            {!!data?.rules.length && (
                <section className="pub-stack">
                    <h2>Правила</h2>
                    {data.rules.map((rule) => (
                        <div className="between pub-rule" key={rule.id}>
                            <div className="pub-stack">
                                <div className="row">
                                    <strong>
                                        №{rule.id} - {categories[rule.category]}
                                    </strong>
                                    <span className={rule.enabled ? 'small positive' : 'small muted'}>
                                        {rule.enabled ? 'Включено' : 'На паузе'}
                                    </span>
                                </div>
                                <span className="small muted">
                                    {rule.output === 'video'
                                        ? 'Видео в Atlas Studio'
                                        : 'Пост для ' +
                                          rule.channels.map((k) => destinations[k]).join(' и ') +
                                          ' - ' +
                                          autoHint(rule.auto_publish)}
                                </span>
                                {rule.prompt && (
                                    <details className="pub-saved-prompt">
                                        <summary>
                                            Промпт <ChevronRight size={15} />
                                        </summary>
                                        <p>{rule.prompt}</p>
                                    </details>
                                )}
                            </div>
                            <button className="btn compact" disabled={!!action.busy} onClick={() => toggle(rule)}>
                                {rule.enabled ? (
                                    <>
                                        <Pause size={15} />
                                        Приостановить
                                    </>
                                ) : (
                                    <>
                                        <Play size={15} />
                                        Включить
                                    </>
                                )}
                            </button>
                        </div>
                    ))}
                </section>
            )}
            {!!data?.runs.length && (
                <section className="pub-stack">
                    <header className="between">
                        <h2>История запусков</h2>
                        {data.rules.length > 1 && (
                            <Select
                                className="pub-select"
                                aria-label="Правило"
                                value={filter}
                                onChange={(id) => setFilter(Number(id))}
                            >
                                <option value={0}>Все правила</option>
                                {data.rules.map((r) => (
                                    <option value={r.id} key={r.id}>
                                        №{r.id} - {categories[r.category]}
                                    </option>
                                ))}
                            </Select>
                        )}
                    </header>
                    {runs?.length ? (
                        runs.map((run) => {
                            const rule = data.rules.find((r) => r.id === run.rule)
                            return (
                                <article className="pub-run pub-stack" key={run.rule + '-' + run.article}>
                                    <div className="between">
                                        <div className="row">
                                            <Status value={run.status} />
                                            <strong>Правило №{run.rule}</strong>
                                        </div>
                                        <span className="small muted">
                                            Попыток - {run.attempts}
                                            {run.status === 'queued' ? ' - Старт ' + date(run.due_at) : ''}
                                        </span>
                                    </div>
                                    {run.analysis && <p className="pub-copy">{run.analysis}</p>}
                                    {run.error && <div className="small negative">{message(run.error)}</div>}
                                    <div className="row">
                                        <button
                                            className="btn compact ghost"
                                            onClick={() => go('news', run.article)}
                                        >
                                            Новость №{run.article}
                                            <ChevronRight size={15} />
                                        </button>
                                        {run.output_id && (
                                            <button
                                                className="btn compact"
                                                onClick={() =>
                                                    go(
                                                        rule?.output === 'video' ? 'studio' : 'editor',
                                                        run.output_id!,
                                                    )
                                                }
                                            >
                                                {rule?.output === 'video' ? 'К видео' : 'Открыть пост'}
                                                <ArrowRight size={14} />
                                            </button>
                                        )}
                                        {!run.output_id && run.status === 'failed' && rule?.enabled && (
                                            <button
                                                className="btn compact"
                                                onClick={() => retry(run)}
                                                disabled={!!action.busy}
                                            >
                                                <Play size={15} />
                                                Повторить
                                            </button>
                                        )}
                                    </div>
                                </article>
                            )
                        })
                    ) : (
                        <div className="pub-empty">Запусков пока нет</div>
                    )}
                </section>
            )}
        </div>
    )
}

type LinkField = { url: string; title: string }

type Form = {
    source: Origin
    source_id: number | null
    text: string
    entities: PostEntity[]
    links: LinkField[]
    channels: Channel[]
    threads_text: string
}

type Course = { id: number; title: string; sources: string[] }
type SignalSet = { items: { id: string; expired: boolean; data: { summary: string; source: string } }[] }
type Seed = Article | Course | SignalSet | Publication

function fields(source: Origin, data?: Seed): Form | null {
    const base: Form = {
        source,
        source_id: null,
        text: '',
        entities: [],
        links: [],
        channels: ['telegram'],
        threads_text: '',
    }
    if (!data) return base
    if ('version' in data)
        return {
            source: data.source,
            source_id: data.source_id,
            text: data.text,
            entities: data.entities ?? [],
            links: linkFields(data.links, data.link_titles),
            channels: data.channels,
            threads_text: data.threads_text ?? '',
        }
    if ('items' in data) {
        const item = data.items[0]
        if (!item || item.expired) return null
        return {
            ...base,
            source_id: Number(item.id),
            text: item.data.summary,
            links: linkFields([item.data.source]),
        }
    }
    if ('sources' in data)
        return { ...base, source_id: data.id, text: data.title, links: linkFields(data.sources) }
    if (data.withdrawn) return null
    return { ...base, source_id: data.id, links: linkFields([data.url]) }
}

function defaultLinkTitle(count: number, index: number) {
    return count === 1 ? 'Читать источник' : 'Источник ' + (index + 1)
}

function linkFields(urls: string[], titles?: string[] | null) {
    return urls.map((url, i) => ({
        url,
        title: titles?.[i] === defaultLinkTitle(urls.length, i) ? '' : (titles?.[i] ?? ''),
    }))
}

function linkTitles(links: LinkField[]) {
    return links.map(({ title }, i) => title.trim() || defaultLinkTitle(links.length, i))
}

function linkSuffix(values: string[]) {
    return values.length ? '\n\n' + values.join('\n') : ''
}

function LinkEditor({
    links,
    change,
    telegram,
}: {
    links: LinkField[]
    change: (links: LinkField[]) => void
    telegram: boolean
}) {
    function update(index: number, patch: Partial<LinkField>) {
        change(links.map((link, i) => (i === index ? { ...link, ...patch } : link)))
    }
    return (
        <div className="field pub-links">
            <div className="between">
                <span className="row">
                    <Link2 size={16} />
                    Источники
                </span>
                {links.length < 10 && (
                    <button
                        type="button"
                        className="btn compact ghost"
                        onClick={() => change([...links, { url: '', title: '' }])}
                    >
                        <Plus size={15} />
                        Добавить ссылку
                    </button>
                )}
            </div>
            {links.map(({ url, title }, i) => (
                <div className="pub-link-row" key={i}>
                    {telegram && (
                        <input
                            type="text"
                            aria-label={'Текст ссылки ' + (i + 1)}
                            value={title}
                            placeholder={defaultLinkTitle(links.length, i)}
                            onChange={(e) => update(i, { title: e.target.value })}
                        />
                    )}
                    <input
                        type="url"
                        aria-label={'Адрес источника ' + (i + 1)}
                        value={url}
                        spellCheck={false}
                        autoComplete="off"
                        placeholder="https://"
                        onChange={(e) => update(i, { url: e.target.value })}
                        onPaste={(e) => {
                            const urls = e.clipboardData
                                .getData('text')
                                .split(/\r?\n/)
                                .map((s) => s.trim())
                                .filter(Boolean)
                            if (urls.length < 2) return
                            e.preventDefault()
                            if (links.length + urls.length - 1 > 10) return toast(messages.invalid_links, 'error')
                            change([...links.slice(0, i), ...linkFields(urls), ...links.slice(i + 1)])
                        }}
                    />
                    <button
                        className="icon-btn negative"
                        type="button"
                        aria-label={'Убрать ссылку ' + (i + 1)}
                        onClick={() => change(links.filter((_, n) => n !== i))}
                    >
                        <Trash2 size={16} />
                    </button>
                </div>
            ))}
        </div>
    )
}

function PostPreview({
    channel,
    text,
    entities,
    links,
    titles,
    attachment,
    item,
}: {
    item?: Publication
    attachment?: PostAttachment
    channel: Channel
    text: string | null
    entities?: PostEntity[]
    links: string[]
    titles?: string[]
}) {
    if (channel === 'threads') return <p className="pub-copy">{text || 'Нет текста для предпросмотра'}</p>
    if (!text && !attachment) return <p className="muted">Нет текста для предпросмотра</p>
    const message = text || ''
    const labels = item ? (item.link_titles ?? links) : (titles ?? links)
    const suffix = linkSuffix(labels)
    // Keep the exact approved message, including any source suffix returned by the server.
    const sources = suffix && message.endsWith(suffix)
    return (
        <TelegramPreview
            attachment={attachment && <ChannelAttachment attachment={attachment} />}
            scheduled={item?.status === 'scheduled' ? item.due_at : null}
            published={item?.status === 'published' ? item.updated_at : undefined}
        >
            <TelegramPost text={sources ? message.slice(0, -suffix.length) : message} entities={entities}>
                {sources &&
                    links.map((link, index) => {
                        const url = safeUrl(link)
                        return (
                            <span key={index}>
                                {index ? '\n' : '\n\n'}
                                {url ? (
                                    <a href={url.href} target="_blank" rel="noopener noreferrer">
                                        {labels[index]}
                                    </a>
                                ) : (
                                    labels[index]
                                )}
                            </span>
                        )
                    })}
            </TelegramPost>
        </TelegramPreview>
    )
}

function Editor({ param, profile }: PageProps) {
    const recent = useData<{ items: PostRow[] }>('/posts', 15000)
    const match = /^(news|signal|analysis|course)\/([1-9]\d*)$/.exec(param)
    const id = /^[1-9]\d*$/.test(param) ? param : null
    const source = (match?.[1] || 'custom') as Origin
    const sourcePath = {
        news: '/news/item',
        course: '/courses/item',
        signal: '/market/signals',
        analysis: '/market/signals',
        custom: '',
    }[source]
    const path = id ? '/posts/preview?id=' + id : match ? sourcePath + '?id=' + match[2] : null
    const seed = useData<Seed>(path, 0, false)
    const initial = fields(source, seed.data)
    const invalid = !!param && param !== 'new' && !path
    const saved = seed.data && 'version' in seed.data ? seed.data : undefined
    return (
        <div className="stack">
            <header className="between">
                <h1 className="page-title">{id ? 'Пост №' + id : editorTitles[source]}</h1>
                {(id || match || invalid) && (
                    <button
                        className="btn compact pub-new-post"
                        aria-label="Новый пост"
                        onClick={() => go('editor', 'new')}
                    >
                        <Plus size={16} />
                        <span>Новый пост</span>
                    </button>
                )}
            </header>
            {invalid || !initial ? (
                <div className="error" role="alert">
                    Материал не найден или срок действия истёк.
                </div>
            ) : path && !seed.data ? (
                <Remote {...seed} />
            ) : (
                <Composer
                    initial={initial}
                    article={source === 'news' ? (seed.data as Article) : undefined}
                    saved={saved}
                    demo={profile.demo}
                    refresh={recent.reload}
                    scope={profile.id + '/' + (param || 'new')}
                />
            )}
            {(!recent.data || recent.error) && <Remote {...recent} />}
            {!!recent.data?.items.length && (
                <section className="pub-stack">
                    <h2>Недавние посты</h2>
                    <div className="pub-recent">
                        {recent.data.items.map((item) => (
                            <button
                                key={item.id}
                                className="pub-list-item"
                                aria-current={String(item.id) === id ? 'page' : undefined}
                                onClick={() => go('editor', item.id)}
                            >
                                <div>
                                    <strong>{item.title || 'Пост без текста'}</strong>
                                    <span className="small muted">
                                        №{item.id} - {date(item.updated_at)}
                                    </span>
                                </div>
                                <Status value={item.status} />
                                <ChevronRight size={16} />
                            </button>
                        ))}
                    </div>
                </section>
            )}
        </div>
    )
}

type Attachment = { name: string; version: number; base64: string }
type LocalFile = { data: Attachment; url: string; bytes: number; text?: string }

// One download and one URL per revision, shared by the editor, the AI suggestion
// and the channel preview. A late response cannot replace a newer attachment.
function usePostAttachment(item?: Publication) {
    const path =
        item && (item.has_image || item.file_name)
            ? '/posts/download?id=' + item.id + '&version=' + item.version
            : null
    const part = useData<Attachment>(path, 0, false)
    const [file, setFile] = useState<LocalFile>()
    const [invalid, setInvalid] = useState<Attachment>()
    const { data } = part
    const version = item?.version
    const image = item?.has_image === true
    useEffect(() => {
        if (!data || data.version !== version) {
            setFile(undefined)
            setInvalid(undefined)
            return
        }
        let url = ''
        try {
            const bytes = Uint8Array.from(atob(data.base64), (c) => c.charCodeAt(0))
            const txt = data.name.endsWith('.txt')
            const type = image
                ? 'image/png'
                : txt
                  ? 'text/plain;charset=utf-8'
                  : data.name.endsWith('.pdf')
                    ? 'application/pdf'
                    : 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
            url = URL.createObjectURL(new Blob([bytes], { type }))
            setFile({ data, url, bytes: bytes.length, text: txt ? new TextDecoder().decode(bytes) : undefined })
            setInvalid(undefined)
        } catch {
            setInvalid(data)
        }
        return () => {
            if (url) URL.revokeObjectURL(url)
        }
    }, [data, version, image])

    if (!path) return undefined
    const error =
        data && (invalid === data || data.version !== version)
            ? 'Не удалось открыть текущую версию вложения.'
            : part.error
    return {
        image,
        error,
        reload: part.reload,
        file: !error && data && file?.data === data ? file : undefined,
    }
}

type PostAttachment = NonNullable<ReturnType<typeof usePostAttachment>>

function fileSize(bytes: number) {
    if (bytes < 1024) return bytes + ' Б'
    const mb = bytes >= 1024 * 1024
    return (
        (bytes / (mb ? 1024 * 1024 : 1024)).toLocaleString('ru-RU', { maximumFractionDigits: 1 }) +
        (mb ? ' МБ' : ' КБ')
    )
}

function ChannelAttachment({ attachment }: { attachment: PostAttachment }) {
    const { file, error, reload, image } = attachment
    if (!file)
        return (
            <div className="tg-media-status" role={error ? 'alert' : 'status'}>
                {error || 'Загрузка вложения…'}
                {error && (
                    <>
                        {' '}
                        <button type="button" onClick={reload}>
                            Повторить
                        </button>
                    </>
                )}
            </div>
        )
    if (image)
        return (
            <a
                className="tg-photo"
                href={file.url}
                target="_blank"
                rel="noopener noreferrer"
                aria-label="Открыть обложку"
            >
                <img src={file.url} alt="Иллюстрация к посту" />
            </a>
        )
    return (
        <a className="tg-document" href={file.url} download={file.data.name}>
            <span className="tg-document-icon">
                <ArrowDown size={26} strokeWidth={2.2} aria-hidden />
            </span>
            <span>
                <span className="tg-document-name">{file.data.name}</span>
                <small>{fileSize(file.bytes)}</small>
            </span>
        </a>
    )
}

function AttachmentTools({
    file,
    courseId,
    remove,
    preview,
}: {
    file: LocalFile
    courseId?: number | null
    remove?: () => void
    preview?: boolean
}) {
    const { name } = file.data
    return (
        <div className="tg-attachment-tools">
            {name.endsWith('.pdf') && (
                <a className="btn compact" target="_blank" rel="noopener noreferrer" href={file.url}>
                    Открыть PDF
                </a>
            )}
            {name.endsWith('.docx') && !!courseId && (
                <button className="btn compact" onClick={() => go('courses', courseId)}>
                    Читать урок
                </button>
            )}
            {(!preview || name.endsWith('.png')) && (
                <a className="btn compact" download={name} href={file.url}>
                    <Download size={15} /> Скачать
                </a>
            )}
            {remove && (
                <button className="icon-btn negative" aria-label="Удалить вложение" onClick={remove}>
                    <Trash2 size={16} />
                </button>
            )}
            {file.text && (
                <details>
                    <summary>
                        Предпросмотр файла <ChevronRight size={15} />
                    </summary>
                    <p className="pub-copy">{file.text}</p>
                </details>
            )}
        </div>
    )
}

function AttachmentView({
    item,
    attachment,
    remove,
}: {
    item: Publication
    attachment: PostAttachment
    remove?: () => void
}) {
    const { file } = attachment
    if (!file) return <Remote {...attachment} />
    return (
        <section className="pub-stack">
            {item.has_image && <img className="pub-cover" src={file.url} alt="Иллюстрация к посту" />}
            <div className="between">
                <div className="row">
                    <FileText size={17} />
                    {file.data.name}
                    <span className="muted small">{fileSize(file.bytes)}</span>
                </div>
                <AttachmentTools file={file} courseId={item.source_id} remove={remove} />
            </div>
        </section>
    )
}

const modes = {
    idea: 'Своя идея',
    topic: 'Подобрать тему',
    news: 'Новость',
    signal: 'Сигнал',
    analysis: 'Разбор рынка',
    education: 'Урок',
}
type Mode = keyof typeof modes
const sourceMode: Record<Origin, Mode> = {
    news: 'news',
    course: 'education',
    custom: 'idea',
    analysis: 'analysis',
    signal: 'signal',
}

function Writer({
    form,
    saved,
    showByDefault,
    apply,
    attachment,
}: {
    form: Form
    saved: boolean
    showByDefault?: boolean
    apply: (next: Form) => void
    attachment?: PostAttachment
}) {
    const [mode, setMode] = useState<Mode>(sourceMode[form.source])
    const [idea, setIdea] = useState('')
    const [result, setResult] = useState<Suggestion>()
    const task = useAction()
    const linked = mode === sourceMode[form.source] && form.source_id
    const tooLong = size(idea.trim()) > 4000
    const userLinks = form.links.filter(({ url }) => url.trim())
    const combinedLinks = [
        ...userLinks,
        ...linkFields((result?.links ?? []).filter((url) => !userLinks.some((field) => field.url.trim() === url))),
    ]
    const urls = combinedLinks.map(({ url }) => url.trim())
    const titles = linkTitles(combinedLinks)
    const telegram = form.channels.includes('telegram') || result?.source === 'course'
    function generate() {
        void task.run('Подготовка текста…', async () => {
            const body = { mode, idea: idea.trim(), ...(linked ? { source_id: linked } : {}) }
            const next = await post<Suggestion>('/posts/generate', body)
            setResult(next)
        })
    }
    async function accept(value: Suggestion) {
        if (
            form.text.trim() &&
            !(await confirmAction(
                'Заменить текст?',
                'Ссылки сохранятся. Новый текст появится в черновике после сохранения.',
                'Применить',
            ))
        )
            return
        apply({
            ...form,
            source: value.source,
            source_id: value.source_id,
            text: value.text,
            entities: value.entities ?? [],
            links: combinedLinks,
            channels: value.source === 'course' ? ['telegram'] : form.channels,
        })
        setResult(undefined)
        setMode(sourceMode[value.source])
    }
    return (
        <details className="pub-writer" open={showByDefault || undefined}>
            <summary>
                <PenLine size={16} />
                Написать с ИИ
                <ChevronRight size={16} />
            </summary>
            <div className="pub-stack">
                {!saved && (
                    <label className="field">
                        Основа поста
                        <Select
                            aria-label="Основа поста"
                            value={mode}
                            disabled={!!task.busy}
                            onChange={(next) => {
                                setMode(next as Mode)
                                setResult(undefined)
                            }}
                        >
                            {Object.entries(modes).map(([m, label]) => (
                                <option key={m} value={m}>
                                    {label}
                                </option>
                            ))}
                        </Select>
                    </label>
                )}
                <label className="field">
                    {mode === 'idea' ? 'Тема поста' : 'Пожелания к тексту'}
                    <textarea
                        rows={3}
                        value={idea}
                        disabled={!!task.busy}
                        onChange={(e) => {
                            setIdea(e.target.value)
                            setResult(undefined)
                        }}
                    />
                    {tooLong && <span className="negative small">{messages.invalid_generation}</span>}
                </label>
                <div className="between">
                    <span className="small muted">Tooken Club</span>
                    <button
                        className="btn compact"
                        disabled={!!task.busy || tooLong || (mode === 'idea' && !idea.trim())}
                        onClick={generate}
                    >
                        Подготовить текст
                    </button>
                </div>
                <Feedback {...task} />
                {result && (
                    <div className="pub-sample pub-stack">
                        <div className="row small muted">Вариант ИИ{result.demo && ' - Демо'}</div>
                        <PostPreview
                            channel={telegram ? 'telegram' : 'threads'}
                            text={result.text + linkSuffix(telegram ? titles : urls)}
                            entities={result.entities}
                            links={urls}
                            titles={titles}
                            attachment={attachment}
                        />
                        <div className="row">
                            <button
                                className="btn primary compact"
                                onClick={() => accept(result)}
                                disabled={!!task.busy}
                            >
                                Применить вариант
                            </button>
                            <button className="btn ghost compact" onClick={() => setResult(undefined)}>
                                Отклонить
                            </button>
                        </div>
                    </div>
                )}
            </div>
        </details>
    )
}

type EditState = { form: Form; key: string; version: number; payload?: string; generated?: boolean }
// Route changes keep unsaved text in memory, isolated by owner and source.
// No private writing is put into a URL or persistent browser storage.
const unsaved = new Map<string, EditState>()
const writingNews = new Map<string, Promise<EditState>>()
window.addEventListener('atlas-forget', () => {
    unsaved.clear()
    writingNews.clear()
    requestedArticle = undefined
})

// Keep a single in-flight request if the owner switches sections during generation.
function writeNews(scope: string, id: number, draft: EditState) {
    const active = writingNews.get(scope)
    if (active) return active
    const request = post<Suggestion>('/posts/generate', { mode: 'news', source_id: id })
        .then((result) => {
            if (result.source_id !== id || result.source !== 'news') throw new ApiError(409, 'source_unavailable')
            const next = {
                ...draft,
                generated: true,
                form: {
                    ...draft.form,
                    text: result.text,
                    entities: result.entities ?? [],
                    links: linkFields(result.links),
                },
            }
            if (writingNews.get(scope) === request && !unsaved.has(scope)) unsaved.set(scope, next)
            return next
        })
        .finally(() => {
            if (writingNews.get(scope) === request) writingNews.delete(scope)
        })
    writingNews.set(scope, request)
    return request
}

function modeLabel(form: Form) {
    return origins[form.source] + (form.source_id ? ' №' + form.source_id : '')
}

function Composer({
    saved,
    article,
    initial,
    scope,
    refresh,
    demo,
}: {
    saved?: Publication
    article?: Article
    initial: Form
    scope: string
    refresh: () => void
    demo: boolean
}) {
    const [draft, setDraft] = useState<EditState>(
        () => unsaved.get(scope) || { form: initial, key: uid(), version: saved?.version || 0 },
    )
    const [item, setItem] = useState(saved)
    const [logo, setLogo] = useState(saved?.logo ?? false)
    const [format, setFormat] = useState(initial.source === 'course' ? 'pdf' : 'txt')
    const [automatic, setAutomatic] = useState(false)
    const [time, setTime] = useState('')
    const [syncError, setSyncError] = useState('')
    const [preview, setPreview] = useState(
        !!draft.generated || saved?.status === 'review' || saved?.status === 'scheduled',
    )
    const [start, setStart] = useState(() => !!article && !unsaved.has(scope))
    const generation = useAction()
    const mounted = useRef(false)
    const action = useAction()
    const form = draft.form
    const original = item ? fields(item.source, item)! : initial
    const dirty = JSON.stringify(form) !== JSON.stringify(original)
    const mismatch = !!item && draft.version !== item.version && dirty
    const unlocked = !item || ['draft', 'review', 'scheduled'].includes(item.status)
    const editable = unlocked && !mismatch
    const busy = !!action.busy
    const attachment = usePostAttachment(item)
    const hasAttachment = !!attachment
    const course = form.source === 'course'
    const inThreads = form.channels.includes('threads')
    const links = form.links.map(({ url }) => url.trim())
    const titles = linkTitles(form.links)
    const suffix = linkSuffix(links)
    const wire = form.text + linkSuffix(titles)
    const bodyLength = Array.from(form.text).length
    const invalidLinks =
        links.length > 10 ||
        links.some(
            (url) =>
                Array.from(url).length > 600 || !/^https:\/\/[a-zA-Z0-9.-]+(\/[^\s@\\\x00-\x1f\x7f]*)?$/.test(url),
        )
    const invalidTitles = titles.some(
        (title) => Array.from(title).length > 80 || /[\x00-\x1f\x7f]|https?:\/\//i.test(title),
    )
    const invalidThreads =
        inThreads && !dirty && !!item?.threads && (size(item.threads) > 500 || item.threads.startsWith('…'))
    const canSave = !invalidLinks && !invalidTitles && bodyLength <= 12000 && !!form.text.trim()
    const maxLength = hasAttachment ? 1024 : 4096
    const tooLong = form.channels.includes('telegram') && Array.from(wire).length > maxLength
    const invalidMedia = inThreads && hasAttachment
    const preferences = useData<Features>('/settings', 30000)
    const needsChannel = form.channels.includes('telegram') && preferences.data?.channel_id === null
    const publicationsOff = preferences.data?.publishing === false
    const canAuto =
        preferences.data?.automatic &&
        item?.source === 'news' &&
        !!item.snapshot.summary &&
        item.snapshot.summary !== item.snapshot.title &&
        !hasAttachment &&
        !item.threads_text &&
        !form.entities.length &&
        item.text === item.snapshot.text &&
        JSON.stringify(item.snapshot.links) === JSON.stringify(item.links) &&
        !form.links.some((link) => link.title.trim()) &&
        (!item.threads || item.threads === form.text + suffix)
    const mediaReady = !!item && !dirty && editable && !inThreads
    const catalog = useData<Catalog>(mediaReady && !hasAttachment ? '/ai/models' : null)
    const imageAvailable =
        catalog.data?.connected &&
        catalog.data.models.some((m) => m.model === catalog.data?.assignments.image && m.capability === 'image')
    const locked = !editable || busy
    const formats = course ? ['pdf', 'docx', 'txt', 'brief'] : ['txt', 'brief']
    const filenames: Record<string, string> = {
        txt: 'Текст и ссылки',
        brief: 'Записка от ИИ',
        pdf: 'Урок в PDF',
        docx: 'Урок в Word',
    }

    useEffect(() => {
        mounted.current = true
        return () => {
            mounted.current = false
        }
    }, [])

    function generateNews() {
        if (!article) return
        void generation.run('ИИ готовит пост по новости…', async () => {
            const next = await writeNews(scope, article.id, draft)
            if (!mounted.current || unsaved.get(scope) !== next) return
            setDraft(next)
            setPreview(true)
            setStart(false)
        })
    }

    useEffect(() => {
        const requested = article && requestedArticle === article.id
        requestedArticle = undefined
        if (start && (requested || writingNews.has(scope))) generateNews()
    }, [])

    useEffect(() => {
        if (!dirty) return
        const warn = (event: BeforeUnloadEvent) => {
            event.preventDefault()
            event.returnValue = true
        }
        window.addEventListener('beforeunload', warn)
        return () => window.removeEventListener('beforeunload', warn)
    }, [dirty])

    function remember(next: EditState) {
        setDraft(next)
        if (JSON.stringify(next.form) !== JSON.stringify(original) || next.payload) unsaved.set(scope, next)
        else unsaved.delete(scope)
    }
    function change(patch: Partial<Form>) {
        remember({ ...draft, form: { ...form, ...patch } })
        setAutomatic(false)
    }
    function replace(next: Publication) {
        setItem(next)
        setDraft({ form: fields(next.source, next)!, version: next.version, key: draft.key })
        unsaved.delete(scope)
        setAutomatic(false)
        setSyncError('')
        refresh()
    }
    function reset() {
        setDraft({ form: original, key: uid(), version: item?.version || 0 })
        unsaved.delete(scope)
        setAutomatic(false)
        if (article) setStart(true)
    }

    // Never replay mutations on a network timeout. Read the receipt instead.
    useEffect(() => {
        if (!item || busy) return
        const controller = new AbortController()
        const delay = ['scheduled', 'sending'].includes(item.status) ? 2500 : 15000
        let timer: number
        let fetching = false
        const pause = () => window.clearTimeout(timer)
        const poll = async () => {
            if (fetching || document.hidden || !navigator.onLine || controller.signal.aborted) return
            pause()
            fetching = true
            try {
                const value = await get<Publication>('/posts/preview?id=' + item.id, controller.signal)
                if (controller.signal.aborted) return
                if (
                    value.status !== item.status ||
                    value.version !== item.version ||
                    value.updated_at !== item.updated_at ||
                    JSON.stringify(value.deliveries) !== JSON.stringify(item.deliveries)
                ) {
                    if (dirty || unsaved.has(scope)) setItem(value)
                    else replace(value)
                }
                setSyncError('')
            } catch (e) {
                if (!controller.signal.aborted) setSyncError(errorText(e))
            } finally {
                fetching = false
                if (!controller.signal.aborted && !document.hidden && navigator.onLine)
                    timer = window.setTimeout(poll, delay)
            }
        }
        const unsubscribe = onReturn(poll, pause)
        timer = window.setTimeout(poll, action.problem ? 500 : delay)
        return () => {
            unsubscribe()
            pause()
            controller.abort()
        }
    }, [item, busy, dirty, action.problem, scope])

    function save() {
        void action.run('Сохраняю текст…', async () => {
            if (
                item &&
                item.status !== 'draft' &&
                !(await confirmAction(
                    'Вернуть пост в черновики?',
                    'Проверку и отправку придётся назначить заново.',
                    'Сохранить изменения',
                ))
            )
                return
            const body = {
                text: form.text,
                entities: form.entities,
                links,
                link_titles: titles,
                channels: form.channels,
                threads_text: inThreads && form.threads_text.trim() ? form.threads_text : null,
            }
            if (item) {
                const value = await post<Publication>('/posts/edit', {
                    ...body,
                    id: item.id,
                    version: item.version,
                })
                if (mounted.current) replace(value)
            } else {
                const payload = JSON.stringify({ ...body, source: form.source, source_id: form.source_id })
                if (
                    draft.payload &&
                    payload !== draft.payload &&
                    !(await confirmAction(
                        'Создать отдельный черновик?',
                        'Предыдущий запрос мог сохраниться. Сначала проверьте список недавних материалов.',
                        'Создать отдельно',
                    ))
                )
                    return
                const key = draft.payload && payload !== draft.payload ? uid() : draft.key
                const submitted = { ...draft, key, payload }
                remember(submitted)
                let value: Publication
                try {
                    value = await post<Publication>('/posts/create', {
                        ...body,
                        key,
                        source: form.source,
                        source_id: form.source_id,
                    })
                } catch (e) {
                    if (
                        mounted.current &&
                        e instanceof ApiError &&
                        e.status >= 400 &&
                        e.status < 500 &&
                        e.code !== 'key_conflict'
                    ) {
                        remember({ ...submitted, payload: undefined })
                    }
                    throw e
                }
                if (unsaved.get(scope) === submitted) unsaved.delete(scope)
                if (!mounted.current) return
                go('editor', value.id)
            }
            toast('Черновик сохранён', 'ok')
        })
    }

    function perform(name: 'image' | 'file' | 'remove' | 'review' | 'approve' | 'schedule' | 'cancel') {
        if (!item) return
        const labels = {
            image: 'Создаю изображение…',
            file: 'Готовлю файл…',
            remove: 'Удаляю вложение…',
            review: 'Передаю на проверку…',
            approve: 'Подтверждаю отправку…',
            schedule: 'Планирую выпуск…',
            cancel: 'Отменяю выпуск…',
        }
        void action.run(labels[name], async () => {
            const body: Record<string, unknown> = { id: item.id, version: item.version }
            if (name === 'image') body.logo = logo
            if (name === 'file') body.format = format
            if (name === 'review') body.auto_publish = !!canAuto && automatic
            if (name === 'schedule') {
                const scheduled = futureTime(time)
                if (!scheduled) throw new Error(messages.invalid_schedule)
                body.due_at = scheduled.toISOString().replace('.000Z', 'Z')
            }
            if (
                name === 'cancel' &&
                !(await confirmAction(
                    'Отменить выпуск?',
                    'Пост №' +
                        item.id +
                        ' не будет отправлен. Вернуть отменённый пост в работу нельзя.' +
                        (dirty ? ' Несохранённые изменения пропадут.' : ''),
                    'Отменить выпуск',
                ))
            )
                return
            if (
                name === 'remove' &&
                !(await confirmAction(
                    'Убрать вложение?',
                    'Текст и ссылки останутся в черновике.' +
                        (item.status === 'draft' ? '' : ' Проверку и отправку придётся назначить заново.'),
                    'Убрать',
                ))
            )
                return
            if (
                (name === 'file' || name === 'image') &&
                item.status !== 'draft' &&
                !(await confirmAction(
                    'Вернуть пост в черновики?',
                    'Вложение изменит версию поста. Проверку и отправку придётся назначить заново.',
                    'Добавить вложение',
                ))
            )
                return
            if (name === 'approve' || name === 'schedule' || body.auto_publish) {
                const when = body.auto_publish
                    ? 'через 48 часов, если не отмените выпуск и проверки пройдут'
                    : name === 'approve'
                      ? 'сразу после подтверждения'
                      : scheduledLabel(time)
                const channel = body.auto_publish ? preferences.data?.channel_id : item.channel_id
                const where = item.channels
                    .map((c) => (c === 'telegram' && channel ? 'Telegram ' + channel : destinations[c]))
                    .join(' и ')
                if (
                    !(await confirmAction(
                        body.auto_publish ? 'Разрешить выпуск без ответа?' : 'Подтвердить публикацию?',
                        'Пост №' +
                            item.id +
                            ' - версия ' +
                            item.version +
                            ' - ' +
                            where +
                            ' - ' +
                            when +
                            '.' +
                            (demo ? ' Демо без отправки на реальные площадки.' : ''),
                        body.auto_publish ? 'Разрешить' : 'Подтвердить',
                    ))
                )
                    return
            }
            if (!mounted.current) return
            const next = await post<Publication>('/posts/' + name, body)
            if (!mounted.current) return
            replace(next)
            if (name === 'review' || name === 'schedule' || name === 'approve') setPreview(true)
            if (name === 'review') toast('Пост на проверке')
            if (name === 'approve' || name === 'schedule') toast('Отправка запланирована')
        })
    }

    if (start && article)
        return (
            <section className="panel pub-stack pub-news-start">
                <Source link={article.url} publisher={article.publisher} />
                <h2>{article.title}</h2>
                <Feedback {...generation} />
                {!generation.busy && (
                    <div className="row">
                        <button className="btn primary" onClick={generateNews}>
                            <PenLine size={16} />{' '}
                            {generation.problem ? 'Попробовать ещё раз' : 'Создать пост с ИИ'}
                        </button>
                        <button
                            className="btn ghost"
                            onClick={() => {
                                setStart(false)
                                setPreview(false)
                            }}
                        >
                            Написать самому
                        </button>
                    </div>
                )}
            </section>
        )

    const writing = !preview && editable
    const canEdit = editable && !busy
    const multi = form.channels.length > 1
    const postNow = item?.status === 'review' && !dirty && !!preview
    return (
        <div className="pub-layout">
            <article className="pub-composer pub-stack">
                <div className="between">
                    {(item || form.source !== 'custom') && (
                        <div className="row">
                            {form.source !== 'custom' && <span className="pub-category">{modeLabel(form)}</span>}
                            {draft.generated && !item && <span className="small muted">Черновик ИИ</span>}
                            {item && <span className="small muted">Версия {item.version}</span>}
                        </div>
                    )}
                    {editable && (
                        <div className="tabs">
                            <button
                                className={!preview ? 'active' : ''}
                                aria-pressed={!preview}
                                onClick={() => setPreview(false)}
                            >
                                Текст
                            </button>
                            <button
                                className={preview ? 'active' : ''}
                                aria-pressed={preview}
                                onClick={() => setPreview(true)}
                            >
                                Предпросмотр
                            </button>
                        </div>
                    )}
                </div>
                {writing && attachment && item && (
                    <AttachmentView
                        attachment={attachment}
                        item={item}
                        remove={canEdit && !dirty ? () => perform('remove') : undefined}
                    />
                )}
                {editable && (
                    <fieldset hidden={!writing} disabled={locked} className="pub-stack">
                        <label className="field">
                            <span className="between">
                                Текст поста
                                <span
                                    className={'small ' + (tooLong || bodyLength > 12000 ? 'negative' : 'muted')}
                                >
                                    {form.channels.includes('telegram')
                                        ? Array.from(wire).length + ' / ' + maxLength
                                        : bodyLength + ' / 12 000'}
                                </span>
                            </span>
                            <textarea
                                className="pub-text"
                                aria-label="Текст поста"
                                value={form.text}
                                onChange={(e) => {
                                    const { value, selectionStart } = e.currentTarget
                                    change({
                                        text: value,
                                        entities: editEntities(form.text, form.entities, value, selectionStart),
                                    })
                                }}
                                rows={9}
                            />
                        </label>
                        <Writer
                            form={form}
                            saved={!!item}
                            apply={change}
                            attachment={attachment}
                            showByDefault={!!item && item.source === 'news' && item.snapshot.text === item.text}
                        />
                        <LinkEditor
                            links={form.links}
                            change={(links) => change({ links })}
                            telegram={form.channels.includes('telegram')}
                        />
                        {invalidLinks && links.every(Boolean) && (
                            <span className="negative small">
                                {messages.invalid_links} До 600 символов каждая, без пробелов и знака @.
                            </span>
                        )}
                        {invalidTitles && <span className="negative small">{messages.invalid_link_titles}</span>}
                        {inThreads && (
                            <label className="field">
                                Короткий вариант для Threads
                                <textarea
                                    rows={3}
                                    value={form.threads_text}
                                    placeholder="Сократить автоматически"
                                    onChange={(e) => change({ threads_text: e.target.value })}
                                />
                                <span
                                    className={
                                        'small ' +
                                        (form.threads_text.trim() && size(form.threads_text + suffix) > 500
                                            ? 'negative'
                                            : 'muted')
                                    }
                                >
                                    {form.threads_text.trim()
                                        ? size(form.threads_text + suffix) + ' / 500 байт со ссылками'
                                        : 'До 500 байт со ссылками'}
                                </span>
                            </label>
                        )}
                        {!hasAttachment && mediaReady && (
                            <div className="pub-media">
                                <div className="pub-image-tools">
                                    {!catalog.data || catalog.error ? (
                                        <Remote {...catalog} />
                                    ) : imageAvailable ? (
                                        <>
                                            <button
                                                className="btn compact"
                                                disabled={busy || !form.text.trim()}
                                                onClick={() => perform('image')}
                                            >
                                                <ImagePlus size={16} />
                                                Создать обложку
                                            </button>
                                            <label className="pub-check">
                                                <input
                                                    type="checkbox"
                                                    checked={logo}
                                                    disabled={busy}
                                                    onChange={(e) => setLogo(e.target.checked)}
                                                />
                                                Логотип Atlas
                                            </label>
                                        </>
                                    ) : (
                                        <button className="pub-link" onClick={() => go('settings', 'ai')}>
                                            <ImagePlus size={17} />
                                            Выбрать модель для обложек
                                            <ArrowRight size={14} />
                                        </button>
                                    )}
                                </div>
                                <div className="pub-file-row">
                                    <Select aria-label="Вид файла" value={format} onChange={setFormat}>
                                        {formats.map((type) => (
                                            <option value={type} key={type}>
                                                {filenames[type]}
                                            </option>
                                        ))}
                                    </Select>
                                    <button
                                        className="btn compact"
                                        disabled={!mediaReady || !form.text.trim()}
                                        onClick={() => perform('file')}
                                    >
                                        <FileText size={16} />
                                        {format === 'docx' || format === 'pdf' ? 'Прикрепить' : 'Создать файл'}
                                    </button>
                                </div>
                            </div>
                        )}
                    </fieldset>
                )}
                {!writing && (
                    <div className="pub-stack">
                        {dirty && !editable && (
                            <div className="error">Не удалось сохранить правки. Ниже показан ваш текст.</div>
                        )}
                        {dirty && !editable && item && (
                            <details>
                                <summary>
                                    Версия на сервере - №{item.version} <ChevronRight size={15} />
                                </summary>
                                {item.channels.map((channel) => (
                                    <div key={channel} className="pub-sample" data-channel={channel}>
                                        {channel === 'threads' && <strong>{destinations[channel]}</strong>}
                                        <PostPreview
                                            item={item}
                                            attachment={attachment}
                                            channel={channel}
                                            text={item[channel]}
                                            entities={item.entities}
                                            links={item.links}
                                        />
                                    </div>
                                ))}
                                {unlocked && (
                                    <button
                                        className="btn compact"
                                        onClick={() => {
                                            remember({ ...draft, version: item.version })
                                            setAutomatic(false)
                                            setPreview(false)
                                        }}
                                    >
                                        Продолжить с моим текстом
                                    </button>
                                )}
                            </details>
                        )}
                        {form.channels.map((channel) => {
                            const content =
                                item && !dirty
                                    ? item[channel]
                                    : channel === 'threads'
                                      ? (form.threads_text || form.text) + suffix
                                      : wire
                            return (
                                <section className="pub-sample pub-stack" key={channel} data-channel={channel}>
                                    {channel === 'threads' && <strong>{destinations[channel]}</strong>}
                                    <PostPreview
                                        item={dirty ? undefined : item}
                                        attachment={mismatch ? undefined : attachment}
                                        channel={channel}
                                        text={content}
                                        entities={form.entities}
                                        links={links}
                                        titles={titles}
                                    />
                                    {channel === 'telegram' && !mismatch && attachment?.file && (
                                        <AttachmentTools
                                            file={attachment.file}
                                            courseId={item?.source_id}
                                            preview
                                        />
                                    )}
                                    {channel === 'threads' && (
                                        <span className="small muted">
                                            {!item || dirty
                                                ? 'Точный вариант будет доступен после сохранения.'
                                                : size(content || '') + ' из 500 байт'}
                                        </span>
                                    )}
                                </section>
                            )
                        })}
                    </div>
                )}
                {article && !item && (
                    <details>
                        <summary>
                            Исходная новость <ChevronRight size={15} />
                        </summary>
                        <p className="pub-copy">{article.title}</p>
                        {article.summary !== article.title && <p className="pub-copy">{article.summary}</p>}
                        <Source link={article.url} publisher={article.publisher} />
                    </details>
                )}
                {item?.source !== 'custom' && item?.snapshot.text && (
                    <details>
                        <summary>
                            Исходный материал <ChevronRight size={15} />
                        </summary>
                        <p className="pub-copy">{item.snapshot.text}</p>
                        {item.snapshot.links.map((link, index) => (
                            <Source key={index} link={link} />
                        ))}
                    </details>
                )}
                {(mismatch || dirty || draft.payload) && (
                    <div className="between">
                        <span className={'small ' + (mismatch ? 'negative' : 'muted')}>
                            {mismatch ? messages.stale_version : 'Изменения не сохранены'}
                        </span>
                        <button
                            className="btn ghost compact"
                            disabled={busy}
                            onClick={async () => {
                                if (
                                    await confirmAction(
                                        'Отменить правки?',
                                        'Несохранённые изменения будут потеряны.',
                                        'Сбросить',
                                    )
                                )
                                    reset()
                            }}
                        >
                            Сбросить
                        </button>
                    </div>
                )}
            </article>
            <aside className="pub-stack">
                <section className="panel pub-stack">
                    <h2>{item?.deliveries.length ? 'Отправка' : 'Публикация'}</h2>
                    {item && (
                        <div className="row">
                            {(!item.deliveries.length || item.status !== 'published') && (
                                <Status value={item.status} />
                            )}
                            <span className="small muted">
                                {item.status === 'published' && item.deliveries.length > 0 && 'Отправлено '}
                                {date(item.updated_at)}
                            </span>
                        </div>
                    )}
                    {syncError && (
                        <div className="error" role="alert">
                            {syncError}
                        </div>
                    )}
                    {item?.error && (
                        <div className="error" role="status">
                            {message(item.error)}
                        </div>
                    )}
                    {item?.auto_publish && item.status === 'review' && (
                        <div className="pub-note">
                            <Clock3 size={16} />
                            Ожидание решения до {scheduledLabel(item.due_at)}
                        </div>
                    )}
                    {item?.status === 'scheduled' && (
                        <div className="pub-note">
                            <CalendarClock size={16} />
                            Отправка {scheduledLabel(item.due_at)}
                        </div>
                    )}
                    {dirty && (item?.status === 'scheduled' || item?.auto_publish) && (
                        <div className="error">Пока вы не сохраните правки, может выйти предыдущая версия.</div>
                    )}
                    {item?.deliveries.map((d) => (
                        <div key={d.channel} className="pub-delivery">
                            <div className="between">
                                <strong>{destinations[d.channel]}</strong>
                                <Status value={d.status} />
                            </div>
                            {d.remote_id && <div className="small muted">ID - {d.remote_id}</div>}
                            {d.error && <div className="small negative">{message(d.error)}</div>}
                        </div>
                    ))}
                    {editable && (
                        <>
                            {!preview && !course && (
                                <fieldset className="pub-stack" disabled={busy}>
                                    <Channels
                                        channels={form.channels}
                                        change={(channels) => change({ channels })}
                                        telegramOnly={hasAttachment && !inThreads}
                                    />
                                    {hasAttachment && !inThreads && (
                                        <span className="small muted">Threads недоступен с вложением.</span>
                                    )}
                                </fieldset>
                            )}
                            {course && <p className="muted small">Уроки публикуются вручную в Telegram.</p>}
                            {tooLong && <div className="negative small">{messages.telegram_length}</div>}
                            {bodyLength > 12000 && <div className="negative small">{messages.invalid_text}</div>}
                            {invalidThreads && (
                                <div className="negative small">{messages.threads_requires_short_text_only}</div>
                            )}
                            {invalidMedia && (
                                <div className="negative small">
                                    Для Threads доступен только текст. Уберите вложение или выберите только
                                    Telegram.
                                </div>
                            )}
                            {(!item || dirty) && (
                                <button className="btn primary" disabled={busy || !canSave} onClick={save}>
                                    <Save size={16} />
                                    {item ? 'Сохранить изменения' : 'Сохранить черновик'}
                                </button>
                            )}
                            {item &&
                                !dirty &&
                                (item.status === 'draft' || postNow) &&
                                (needsChannel || publicationsOff) && (
                                    <button className="btn compact" onClick={() => go('settings', 'features')}>
                                        {publicationsOff ? 'Включить публикации' : 'Указать канал Telegram'}
                                        <ArrowRight size={15} />
                                    </button>
                                )}
                            {item && !dirty && item.status === 'draft' && !needsChannel && (
                                <>
                                    {canAuto && (
                                        <label className="pub-check">
                                            <input
                                                type="checkbox"
                                                checked={automatic}
                                                disabled={busy}
                                                onChange={(e) => setAutomatic(e.target.checked)}
                                            />
                                            Автовыпуск через 48 ч после проверки источника
                                        </label>
                                    )}
                                    <button
                                        className="btn primary"
                                        disabled={busy || invalidMedia || invalidThreads || tooLong || !canSave}
                                        onClick={() => perform('review')}
                                    >
                                        <Check size={17} />
                                        Отправить на проверку
                                    </button>
                                </>
                            )}
                            {item?.status === 'review' && !dirty && !preview && (
                                <button className="btn primary" onClick={() => setPreview(true)}>
                                    Проверить {multi ? 'варианты' : 'выпуск'}
                                    <ArrowRight size={16} />
                                </button>
                            )}
                            {postNow && !needsChannel && !publicationsOff && (
                                <>
                                    <button
                                        className="btn primary"
                                        disabled={busy}
                                        onClick={() => perform('approve')}
                                    >
                                        <Send size={16} />
                                        Одобрить и опубликовать
                                    </button>
                                    {!course && (
                                        <div className="pub-stack pub-schedule">
                                            <DateTime
                                                label="Отложить публикацию"
                                                value={time}
                                                onChange={setTime}
                                                disabled={busy}
                                            />
                                            <button
                                                className="btn"
                                                disabled={busy || !futureTime(time)}
                                                onClick={() => perform('schedule')}
                                            >
                                                <CalendarClock size={16} />
                                                Запланировать
                                            </button>
                                        </div>
                                    )}
                                </>
                            )}
                            {item && (
                                <button
                                    className="btn ghost negative"
                                    disabled={busy}
                                    onClick={() => perform('cancel')}
                                >
                                    <X size={15} />
                                    Отменить выпуск
                                </button>
                            )}
                        </>
                    )}
                    {item?.status === 'unknown' && (
                        <div className="pub-note">
                            <CircleAlert size={18} />
                            Проверьте площадку перед созданием нового выпуска.
                        </div>
                    )}
                    <Feedback {...action} />
                </section>
                {demo && (
                    <p className="pub-note">
                        <CircleAlert size={16} />
                        Демо. Посты не отправляются.
                    </p>
                )}
            </aside>
        </div>
    )
}

export function Publishing(props: PageProps) {
    const view =
        props.page === 'news' ? (
            <News param={props.param} />
        ) : props.page === 'automations' ? (
            <Automations />
        ) : (
            <Editor {...props} />
        )
    return (
        <div className="pub" key={props.profile.id + '/' + props.page + '/' + props.param}>
            {view}
        </div>
    )
}
