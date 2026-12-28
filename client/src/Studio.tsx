import { useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react'
import { Select } from './Select'
import {
    ArrowLeft,
    ArrowRight,
    BookOpen,
    Check,
    ChevronDown,
    ChevronRight,
    CircleAlert,
    CirclePlay,
    Clapperboard,
    Clock3,
    Download,
    ExternalLink,
    FileText,
    Film,
    Image,
    LoaderCircle,
    Mic,
    Minus,
    Music2,
    Newspaper,
    Pause,
    PenLine,
    Play,
    Plus,
    SlidersHorizontal,
    Subtitles,
    Timer,
    Lightbulb,
    VolumeX,
    X,
} from 'lucide-react'
import {
    ApiError,
    confirmAction,
    date,
    download,
    errorText,
    file,
    get,
    go,
    modelName,
    post,
    size,
    toast,
    uid,
    useData,
    type Catalog,
    type PageProps,
} from './shared'
import './studio.css'

type Folder = 'studio' | 'courses'
type Preferences = { daily: number; youtube: string; auto_release: boolean }
type Job = {
    id: number
    state: string
    issue?: string
    progress?: { stage: string; frame: number; shot?: number; total?: number }
    video_model?: string
    title?: string
    created_at: string
    ready_at?: string
    duration?: number
    destination?: string
    auto_release: boolean
    receipt?: { external_id?: string; reason?: string }
}
type Gallery = Preferences & { items: Job[] }
type Video = Job & {
    attempt: number
    spec: { kind: string; seconds?: number; idea?: string; news_id?: number; video_model?: string; style?: string }
    result?: {
        video_model?: string
        title: string
        source?: string
        description: string
        files: Record<string, string>
        mechanic: string
        concepts: { id: string; hook: string; reason: string }[]
        quality: { ok: boolean }
        manifest: {
            width: number
            height: number
            duration: number
            audio: string
            fps: number
            sha256: string
            bytes: number
        }
    }
}
type Lesson = { id: number; day: string; course: number; chapter: number; title: string }
type Library = { enabled: boolean; latest?: { state: string; issue?: string }; items: Lesson[] }
type Chapter = {
    id: number
    reprint?: string | null
    expanded?: (Pick<Chapter['metadata'], 'sections' | 'chart'> & { sources: string[] }) | null
    expandable?: boolean
    previous_id: number | null
    next_id: number | null
    title: string
    day: string
    sources: string[]
    metadata: {
        edition?: number
        course: number
        chapter: number
        reviewed: boolean
        sections: { heading: string; text: string }[]
        chart: { amount: string; label: string; currency: string }[]
    }
}
type Article = { id: number; title: string; summary: string; url: string; withdrawn: boolean; demo: boolean }

const states: Record<string, string> = {
    queued: 'В очереди',
    rendering: 'Создаётся',
    review: 'На проверке',
    approved: 'Одобрен',
    sending: 'Отправляется',
    published: 'Опубликован',
    failed: 'Ошибка',
    cancelled: 'Отменён',
    blocked: 'Выпуск заблокирован',
    unknown: 'Статус не подтверждён',
    export_only: 'Для скачивания',
}
const errors: Record<string, string> = {
    video_model_required: 'Выберите модель видео и модель для сценариев Studio.',
    video_model_changed: 'Модель видео изменилась. Проверьте выбор и длительность перед запуском.',
    video_provider_error: 'Сервис генерации видео отклонил запрос. Проверьте подключение и баланс.',
    video_unknown:
        'Статус генерации неизвестен. Проверьте историю запросов в Tooken Club, чтобы избежать повторной оплаты.',
    video_unavailable: 'Выбранная модель видео недоступна. Проверьте список моделей.',
    video_invalid: 'Не удалось прочитать видео от провайдера.',
    video_budget: 'Недостаточно бюджета для генерации видео.',
    video_plan_invalid: 'Сценарий не удалось разбить на сцены. Уточните замысел ролика.',
    media_changed: 'Файл изменился. Загрузка остановлена.',
    missing_file: 'Файл пока недоступен.',
    invalid_story: 'Проверьте тему, длительность и настройки ролика.',
    queue_full_or_conflict:
        'Очередь заполнена или источник недоступен. Проверьте последние ролики и повторите позже.',
    review_expired: 'Статус ролика изменился. Проверьте его перед подтверждением.',
    invalid_studio_settings: 'Проверьте число роликов и идентификатор канала.',
    invalid_or_repeated_story: 'Сценарий не прошёл проверку или повторяет предыдущий. Попробуйте другую тему.',
    repeated_topic: 'Урок на эту тему уже есть в библиотеке. Новый материал не добавлен.',
    render_failed: 'Не удалось подготовить файлы.',
    render_interrupted: 'Подготовка видео прервалась. Создайте ролик заново.',
    media_storage: 'Не удалось сохранить файлы. Проверьте место на сервере.',
    model_unavailable_or_invalid:
        'Нет доступной модели или её ответ не прошёл проверку. Проверьте настройки Tooken Club.',
    check_destination_or_policy: 'Проверьте доступ к каналу и актуальность источника.',
}
const sounds = [
    { id: 'music', label: 'Музыка', icon: Music2 },
    { id: 'speech', label: 'Озвучка', icon: Mic },
    { id: 'silent', label: 'Тишина', icon: VolumeX },
]
const topics = {
    investments: 'Инвестиции',
    shares: 'Акции и дивиденды',
    bonds: 'Облигации и купоны',
    coins: 'Удвоение суммы',
    scales: 'Прибыль и убытки на весах',
    hands: 'Движение денег',
    rewind: 'Разбор сделок в обратном порядке',
    audit: 'Поиск ошибки в расчёте',
    receipt: 'Повторное списание',
    chart: 'Продолжение графика',
    towers: 'Сравнение величин',
    pipe: 'Влияние комиссии',
}
const isActive = (state: string) => ['queued', 'rendering', 'approved', 'sending'].includes(state)
const formatError = (reason: unknown) => (reason instanceof ApiError && errors[reason.code]) || errorText(reason)
const resource = (section: Folder, id: number, ext: string) => '/' + section + '/file?id=' + id + '&format=' + ext
const ordinal = (i: number) => String(i).padStart(2, '0')
const lessonDate = (day: string) =>
    new Date(day + 'T12:00:00').toLocaleDateString('ru-RU', {
        day: 'numeric',
        month: 'long',
        year: 'numeric',
    })

function Back({ folder }: { folder: Folder }) {
    return (
        <button className="btn ghost compact au-back desktop-back" onClick={() => go(folder)}>
            <ArrowLeft size={16} /> {folder === 'studio' ? 'Все ролики' : 'Библиотека'}
        </button>
    )
}

function Problem({ message, retry }: { message: string; retry?: () => void }) {
    return (
        <div role="alert" className="au-problem">
            <CircleAlert size={18} />
            <span>{message}</span>
            {retry && (
                <button className="btn compact" onClick={retry}>
                    Повторить
                </button>
            )}
        </div>
    )
}

function Loading({ children }: { children: ReactNode }) {
    return (
        <div className="au-wait" role="status" aria-busy="true">
            <LoaderCircle size={20} />
            {children}
        </div>
    )
}

function Source({ url }: { url: string }) {
    try {
        const link = new URL(url)
        if (link.protocol !== 'https:' || link.username || link.password) return null
        return (
            <a className="au-link" target="_blank" rel="noopener noreferrer" href={link.href}>
                {link.hostname}
                <ExternalLink size={14} />
            </a>
        )
    } catch {
        return null
    }
}

// Blob links are local to the authenticated view. Never expose a session in a media URL.
function useAsset(path: string | null) {
    const [item, setItem] = useState<{ path: string; url?: string; error?: string }>()
    const [version, setVersion] = useState(0)
    useEffect(() => {
        if (!path) return
        const controller = new AbortController()
        let previous = ''
        file(path, controller.signal)
            .then((data) => {
                if (!controller.signal.aborted) {
                    previous = URL.createObjectURL(data)
                    setItem({ path, url: previous })
                }
            })
            .catch((reason) => {
                if (!controller.signal.aborted) setItem({ path, error: formatError(reason) })
            })
        return () => {
            controller.abort()
            if (previous) URL.revokeObjectURL(previous)
        }
    }, [path, version])
    return {
        ...(item?.path === path ? item : undefined),
        retry: () => {
            setItem(undefined)
            setVersion((v) => v + 1)
        },
    }
}

function Save({
    folder,
    id,
    ext,
    label,
    icon,
    reprint = false,
}: {
    folder: Folder
    id: number
    ext: string
    label: string
    icon?: ReactNode
    reprint?: boolean
}) {
    const [busy, setBusy] = useState(false)
    async function start() {
        setBusy(true)
        try {
            const path = resource(folder, id, ext) + (reprint ? '&edition=2' : '')
            await download(path, 'atlas-' + folder + '-' + id + (reprint ? '-print' : '') + '.' + ext)
        } catch (reason) {
            toast(formatError(reason), 'error')
        } finally {
            setBusy(false)
        }
    }
    return (
        <button className="btn compact" onClick={start} disabled={busy} aria-busy={busy}>
            {busy ? <LoaderCircle className="au-spin" size={16} /> : (icon ?? <Download size={16} />)} {label}
        </button>
    )
}

function Status({ state }: { state: string }) {
    return (
        <span className="au-status" data-state={state}>
            {isActive(state) && <LoaderCircle className="au-spin" size={14} />}
            {states[state] ?? 'Статус уточняется'}
        </span>
    )
}

function useVideoModels(enabled = true) {
    const catalog = useData<Catalog>(enabled ? '/ai/models' : null, 60000)
    const models = catalog.data?.connected ? catalog.data.models : []
    const video = models.find((m) => m.capability === 'video' && m.model === catalog.data?.assignments.video)
    const writer = models.find((m) => m.capability === 'text' && m.model === catalog.data?.assignments.studio)
    return { catalog, video, writer }
}

function Settings({ data, demo, done }: { data: Preferences; demo: boolean; done: (saved: boolean) => void }) {
    const features = useData<{ automatic: boolean }>(data.auto_release ? '/settings' : null)
    const [daily, setDaily] = useState(String(data.daily))
    const [channel, setChannel] = useState(data.youtube)
    const [requestedAuto, setAuto] = useState(data.auto_release)
    const legacy = data.auto_release && !!features.data?.automatic && data.youtube === channel.trim()
    const auto = legacy && requestedAuto
    const [busy, setBusy] = useState(false)
    const [error, setError] = useState('')
    const count = Number(daily)
    const limit = 12
    const { catalog, video, writer } = useVideoModels(count > 0)
    const missingModels = count > 0 && (!video || !writer || !!catalog.error || catalog.loading)
    const disabled = busy || missingModels || (data.auto_release && !features.data)

    function step(amount: number) {
        setDaily(String(Math.min(limit, Math.max(0, Math.trunc(count) + amount))))
    }

    async function submit(event: FormEvent) {
        event.preventDefault()
        if (disabled) return
        const youtube = channel.trim()
        if ((youtube || auto) && !/^UC[A-Za-z0-9_-]{22}$/.test(youtube)) {
            setError('Укажите ID канала YouTube из 24 символов. Он начинается с UC.')
            return
        }
        if (
            !demo &&
            count > data.daily &&
            !(await confirmAction(
                'Готовить ролики каждый день?',
                `Роликов в день - ${count}. Каждый оплачивается по тарифу Tooken Club. Публикацию вы подтверждаете отдельно.`,
                'Сохранить план',
            ))
        )
            return
        setBusy(true)
        setError('')
        try {
            await post('/studio/settings', { daily: Number(daily), youtube, auto_release: auto })
            toast('План выпуска сохранён', 'ok')
            done(true)
        } catch (reason) {
            setError(formatError(reason))
        } finally {
            setBusy(false)
        }
    }
    return (
        <form className="panel stack" onSubmit={submit}>
            <h2>План выпуска</h2>
            <div className="au-settings">
                <div className="field">
                    <label htmlFor="daily-videos">Роликов в день</label>
                    <div className="au-stepper">
                        <button
                            aria-label="На один ролик меньше"
                            type="button"
                            className="icon-btn"
                            disabled={busy || count <= 0}
                            onClick={() => step(-1)}
                        >
                            <Minus size={16} />
                        </button>
                        <input
                            id="daily-videos"
                            type="number"
                            inputMode="numeric"
                            min="0"
                            max={limit}
                            step="1"
                            required
                            value={daily}
                            onChange={(e) => setDaily(e.target.value)}
                        />
                        <button
                            aria-label="На один ролик больше"
                            type="button"
                            className="icon-btn"
                            disabled={busy || count >= limit}
                            onClick={() => step(1)}
                        >
                            <Plus size={16} />
                        </button>
                    </div>
                    <span className="muted small">
                        {count === 0 ? 'Расписание отключено' : 'До ' + limit + ' роликов в день'}
                    </span>
                </div>
                <label className="field">
                    ID канала YouTube
                    <input
                        value={channel}
                        onChange={(e) => setChannel(e.target.value)}
                        placeholder="UC…"
                        maxLength={24}
                    />
                    <span className="muted small">Оставьте пустым, чтобы только скачивать ролики.</span>
                </label>
            </div>
            {count > 0 && (
                <div className="au-notes" role="status">
                    <strong>
                        {demo
                            ? 'В рабочем режиме каждый ролик оплачивается по тарифу Tooken Club.'
                            : 'Каждый ролик оплачивается по тарифу Tooken Club.'}
                    </strong>
                    {catalog.error ? (
                        <Problem message={catalog.error} retry={catalog.reload} />
                    ) : !catalog.data ? (
                        <Loading>Получаем модели</Loading>
                    ) : video && writer ? (
                        <span>
                            Видео - {modelName(video)}. Сценарий - {modelName(writer)}.
                        </span>
                    ) : (
                        <span>
                            {errors.video_model_required} <a href="#/settings/ai">Настройки моделей</a>
                        </span>
                    )}
                </div>
            )}
            <p className="small muted">Каждый новый ролик нужно одобрить перед публикацией.</p>
            {features.error && <Problem message={features.error} retry={features.reload} />}
            {legacy && (
                <label className="au-toggle">
                    <input type="checkbox" checked={auto} onChange={(e) => setAuto(e.target.checked)} />
                    Сохранить автовыпуск ранее подготовленных роликов
                </label>
            )}
            {(data.youtube !== channel.trim() || (features.data && data.auto_release !== auto)) && (
                <p className="au-note">
                    При смене канала или режима выпуска прежние одобрения перестанут действовать.
                </p>
            )}
            {error && <Problem message={error} />}
            <div className="row">
                <button type="submit" className="btn primary" disabled={disabled}>
                    Сохранить
                </button>
                <button type="button" className="btn ghost" onClick={() => done(false)} disabled={busy}>
                    Закрыть
                </button>
            </div>
        </form>
    )
}

function Poster({ job }: { job: Job }) {
    const target = useRef<HTMLButtonElement>(null)
    const [visible, setVisible] = useState(false)
    useEffect(() => {
        const el = target.current
        if (!el || !job.ready_at || job.state === 'cancelled') return
        if (!('IntersectionObserver' in window)) {
            setVisible(true)
            return
        }
        const observer = new IntersectionObserver(
            ([entry]) => {
                if (entry.isIntersecting) {
                    setVisible(true)
                    observer.disconnect()
                }
            },
            { rootMargin: '140px' },
        )
        observer.observe(el)
        return () => observer.disconnect()
    }, [job.ready_at, job.state])
    const image = useAsset(visible && job.state !== 'cancelled' ? resource('studio', job.id, 'jpg') : null)
    return (
        <button className="au-card" ref={target} onClick={() => go('studio', job.id)}>
            <span className="au-poster">
                {image.url ? (
                    <>
                        <img src={image.url} alt="" />
                        <CirclePlay className="au-play" size={46} />
                    </>
                ) : (
                    <Film size={44} strokeWidth={1.2} />
                )}
                <Status state={job.state} />
                {job.duration && <span className="au-time">0:{ordinal(job.duration)}</span>}
            </span>
            <strong>{job.title || 'Ролик №' + job.id}</strong>
            <small>{date(job.created_at)}</small>
        </button>
    )
}

function StudioHome({ demo }: { demo: boolean }) {
    const { data, error, reload } = useData<Gallery>('/studio', 10000)
    const [editing, setEditing] = useState(false)
    const [review, setReview] = useState(false)
    const items = data?.items.filter((j) => !review || j.state === 'review') ?? []
    const empty = data?.items.length === 0
    const create = (
        <button className="btn primary" onClick={() => go('studio', 'new')}>
            <Plus size={18} /> Новый ролик
        </button>
    )
    return (
        <div className="stack">
            <header className="between au-head">
                <div>
                    <h1 className="page-title">Короткие видео</h1>
                    {!!data?.daily && <p>Роликов в день — {data.daily}</p>}
                </div>
                <div className="row">
                    {data && (
                        <button
                            className="btn ghost au-schedule"
                            aria-label="План выпуска"
                            aria-expanded={editing}
                            onClick={() => setEditing(!editing)}
                        >
                            <SlidersHorizontal size={16} aria-hidden />{' '}
                            <span>
                                План<span> выпуска</span>
                            </span>
                        </button>
                    )}
                    {!empty && create}
                </div>
            </header>
            {data && editing && (
                <Settings
                    data={data}
                    demo={demo}
                    done={(saved) => {
                        setEditing(false)
                        if (saved) reload()
                    }}
                />
            )}
            {error && <Problem message={error} retry={reload} />}
            {!data && !error && <Loading>Загружаем ролики</Loading>}
            {data && (
                <>
                    {data.items.length > 0 && (
                        <div className="tabs">
                            <button
                                aria-pressed={!review}
                                className={!review ? 'active' : ''}
                                onClick={() => setReview(false)}
                            >
                                Все
                            </button>
                            <button
                                aria-pressed={review}
                                className={review ? 'active' : ''}
                                onClick={() => setReview(true)}
                            >
                                На проверке ({data.items.filter((j) => j.state === 'review').length})
                            </button>
                        </div>
                    )}
                    {items.length > 0 ? (
                        <div className="au-gallery">
                            {items.map((job) => (
                                <Poster key={job.id} job={job} />
                            ))}
                        </div>
                    ) : (
                        !editing && (
                            <div className="au-empty">
                                <Film size={30} aria-hidden />
                                <h2>{empty ? 'Роликов пока нет' : 'Нет роликов на проверке'}</h2>
                                {empty && create}
                            </div>
                        )
                    )}
                </>
            )}
        </div>
    )
}

// The renderer accepts only integer amounts in minor currency units.
const ledgerFields = [
    'Получено за сделку, ₽',
    'Потеряно за сделку, ₽',
    'Порядок сделок. Введите П для прибыли и У для убытка',
]
const fields: Record<string, string[]> = {
    scales: ledgerFields,
    hands: ledgerFields,
    rewind: ledgerFields,
    coins: ['Удвоений от 1 до 20', 'Сумма для сравнения, ₽'],
    pipe: ['Начальная сумма, ₽', 'Комиссия, ₽'],
    chart: ['Цены в целых пунктах через пробел', 'Сколько значений показать до паузы'],
    towers: ['Высота A', 'Высота B', 'Высота C'],
    receipt: ['Шесть записей через пробел в формате P1=сумма, ₽. Одну запись повторите'],
    audit: ['Пять сумм в рублях через пробел', 'Те же суммы с одной подменой', 'Ответ модели от 1 до 5'],
}

function example(kind: string, values: string[]) {
    const [a = '', b = '', c = ''] = values.map((value) => value.trim())
    function check(ok: boolean, explanation: string) {
        if (!ok) throw new Error(explanation)
    }
    function count(value: string, max: number, min = 1) {
        const digits = Number(value)
        check(
            /^\d+$/.test(value) && digits >= min && digits <= max,
            'Введите целое число от ' + min + ' до ' + max + '.',
        )
        return digits
    }
    function money(value: string, max = 999999) {
        check(/^\d{1,7}([.,]\d{1,2})?$/.test(value), 'Укажите сумму в рублях, максимум две цифры после запятой.')
        const [units, minor = ''] = value.split(/[.,]/)
        const amount = Number(units + minor.padEnd(2, '0'))
        check(amount > 0 && amount <= max, 'Сумма должна быть положительной и не превышать ' + max / 100 + ' ₽.')
        return amount
    }
    if (kind === 'coins') return { steps: count(a, 20), target_minor: money(b, 999999999) }
    if (kind === 'pipe') {
        const total = money(a, 99999999)
        return { total_minor: total, fee_minor: money(b, total - 1) }
    }
    if (kind === 'chart') {
        const prices = a.split(/\s+/).map((v) => count(v, 99999999))
        check(prices.length >= 3 && prices.length <= 30, 'Нужны от 3 до 30 значений.')
        return { prices, cut: count(b, prices.length - 1, 2) }
    }
    if (kind === 'towers') return { heights: [a, b, c].map((v) => count(v, 99999)), labels: ['A', 'B', 'C'] }
    if (kind === 'receipt') {
        const seen = new Map<string, number>()
        const rows = a.split(/\s+/).map((row) => {
            const [id, value] = row.split('=')
            check(
                /^P[1-9]\d?=\d+([.,]\d{1,2})?$/.test(row),
                'Нужны коды от P1 до P99 и суммы через знак равенства.',
            )
            const amount = money(value)
            check(!seen.has(id) || seen.get(id) === amount, 'У повторной записи должна совпадать сумма.')
            seen.set(id, amount)
            return { id, amount_minor: amount }
        })
        check(rows.length === 6 && seen.size === 5, 'Введите шесть записей с одним повтором.')
        return { rows }
    }
    if (kind === 'audit') {
        const original = a.split(/\s+/).map((v) => money(v))
        const rows = b.split(/\s+/).map((v) => money(v))
        check(
            rows.length === 5 && original.length === 5 && rows.filter((n, i) => n !== original[i]).length === 1,
            'Нужны два ряда по пять значений с одним отличием.',
        )
        return { original, rows, answer: count(c, 5) }
    }
    const sequence = c.toUpperCase().replace(/\s/g, '')
    check(
        /^[ПУ]{2,16}$/.test(sequence) && sequence.includes('П') && sequence.includes('У'),
        'Нужны обе буквы П и У, всего от 2 до 16 сделок.',
    )
    const order = Array.from(sequence, (ch) => (ch === 'П' ? 'win' : 'loss'))
    const wins = order.filter((v) => v === 'win').length
    return { gain_minor: money(a), loss_minor: money(b), order, wins, losses: order.length - wins }
}

const modes = [
    { id: 'idea', label: 'Моя идея', icon: PenLine },
    { id: 'atlas', label: 'Идея Atlas', icon: Lightbulb },
    { id: 'topic', label: 'По теме', icon: BookOpen },
    { id: 'news', label: 'Новость', icon: Newspaper },
]

const styles: Record<string, string> = {
    auto: 'Автовыбор',
    story: 'Мини-сюжет с героями',
    report: 'Новостной монтаж',
    animation: 'Анимация',
}

function durations(model?: string) {
    if (model === 'happywan-720p') return [10, 15, 20, 25]
    if (model === 'grok-imagine-video-480p') return [12, 15, 18, 24]
    return [12, 16, 20, 24]
}

// Keep the brief in memory only while visiting model settings.
type Brief = {
    articleId?: number
    mode: string
    topic: string
    idea: string
    prompt: string
    style: string
    audio: string
    seconds: number
    custom: boolean
    values: string[]
    selected?: number
    request: { spec: string; key: string }
}
let retained: Brief | undefined
window.addEventListener('atlas-forget', () => {
    retained = undefined
})

function Composer({ articleId, demo }: { articleId?: number; demo: boolean }) {
    const saved = retained?.articleId === articleId ? retained : undefined
    const [mode, setMode] = useState(saved?.mode ?? (articleId ? 'news' : 'idea'))
    const [topic, setTopic] = useState(saved?.topic ?? 'investments')
    const [idea, setIdea] = useState(saved?.idea ?? '')
    const [prompt, setPrompt] = useState(saved?.prompt ?? '')
    const [style, setStyle] = useState(saved?.style ?? 'auto')
    const [audio, setAudio] = useState(saved?.audio ?? 'music')
    const [duration, setDuration] = useState(saved?.seconds ?? 16)
    const [custom, setCustom] = useState(saved?.custom ?? false)
    const [values, setValues] = useState<string[]>(saved?.values ?? [])
    const [selected, setSelected] = useState(saved?.selected ?? articleId)
    const [error, setError] = useState('')
    const [busy, setBusy] = useState(false)
    const request = useRef(saved?.request ?? { spec: '', key: '' })
    useEffect(() => {
        retained = undefined
    }, [])
    const { catalog, video, writer } = useVideoModels()
    const options = durations(video?.model)
    const seconds = options.includes(duration) ? duration : options[1]
    function settings() {
        retained = {
            articleId,
            mode,
            topic,
            idea,
            prompt,
            style,
            audio,
            seconds,
            custom,
            values,
            selected,
            request: request.current,
        }
        const category = !writer && video ? 'studio' : 'video'
        go('settings', 'ai/' + category + (articleId ? '/' + articleId : ''))
    }
    const news = useData<{ items: Article[] }>(mode === 'news' && !articleId ? '/news' : null)
    const linked = useData<Article>(mode === 'news' && articleId ? '/news/item?id=' + articleId : null)
    const newsState = articleId ? linked : news
    const article = articleId ? linked.data : news.data?.items.find((n) => n.id === selected)
    const text = idea.replace(/[\n\r]+/g, ' ').trim()
    const bytes = size(text)
    const promptBytes = size(prompt.trim())
    const sensitivePrompt = /sk-|Bearer /.test(prompt)
    const unsafe = /[@{}<>\\]|sk-|Bearer /.test(text)
    const valid =
        mode === 'idea'
            ? text && !unsafe && bytes <= 1800
            : mode !== 'news' || (article && !article.withdrawn && !sensitivePrompt && promptBytes <= 3600)

    function generationNote() {
        if (!catalog.data || catalog.error) return 'MP4, 9:16'
        if (!catalog.data.connected) return 'Подключите Tooken Club в настройках моделей.'
        if (!video && !writer) return errors.video_model_required
        if (!video) return 'Выберите модель видео в настройках.'
        if (!writer) return 'Выберите текстовую модель для сценариев Studio.'
        if (demo) return 'MP4, 9:16. Демо без списаний.'
        return `MP4, 9:16. Генерация ${seconds} с видео оплачивается по тарифу Tooken Club.`
    }

    async function submit(event: FormEvent) {
        event.preventDefault()
        if (!valid || busy || !writer || !video || catalog.error || catalog.loading) return
        setError('')
        let inputs
        try {
            if (mode === 'topic' && custom) inputs = example(topic, values)
        } catch (reason) {
            setError((reason as Error).message)
            return
        }
        const spec = {
            kind: mode === 'topic' ? topic : mode,
            idea: mode === 'idea' ? text : undefined,
            news_id: mode === 'news' ? article?.id : undefined,
            prompt: mode === 'news' && prompt.trim() ? prompt.trim() : undefined,
            audio,
            seconds,
            inputs,
            style,
            video_model: video.model,
        }
        // A timeout may happen after a commit. Retrying an unchanged brief reuses its key.
        const encoded = JSON.stringify(spec)
        if (request.current.spec !== encoded) request.current = { spec: encoded, key: uid() }
        setBusy(true)
        try {
            const job = await post<{ id: number }>('/studio/create', { key: request.current.key, ...spec })
            go('studio', job.id)
        } catch (reason) {
            setError(formatError(reason))
            if (
                reason instanceof ApiError &&
                ['video_model_required', 'video_model_changed', 'video_unavailable'].includes(reason.code)
            )
                catalog.reload()
        } finally {
            setBusy(false)
        }
    }
    return (
        <div className="stack au-editor">
            <Back folder="studio" />
            <h1 className="page-title">Новый ролик</h1>
            <form className="stack au-form" onSubmit={submit}>
                <div className="au-models">
                    {catalog.error ? (
                        <Problem message={catalog.error} retry={catalog.reload} />
                    ) : !catalog.data ? (
                        <Loading>Получаем модели</Loading>
                    ) : (
                        <div className="au-model-list">
                            <span>
                                Видео{' '}
                                <strong title={video?.model}>
                                    {video ? modelName(video) : 'Не выбрана модель'}
                                </strong>
                            </span>
                            <span>
                                Сценарий{' '}
                                <strong title={writer?.model}>
                                    {writer ? modelName(writer) : 'Не выбрана модель'}
                                </strong>
                            </span>
                        </div>
                    )}
                    <button
                        className="btn compact"
                        type="button"
                        disabled={busy}
                        onClick={settings}
                        aria-label="Настройки моделей"
                    >
                        <SlidersHorizontal size={15} /> <span>Настройки моделей</span>
                        <span className="au-model-short">Модели</span>
                    </button>
                </div>
                <div className="au-options" role="group" aria-label="Источник ролика">
                    {modes.map(({ id, icon: Icon, label }) => (
                        <button
                            className="au-option"
                            key={id}
                            type="button"
                            aria-pressed={mode === id}
                            onClick={() => {
                                setMode(id)
                                setError('')
                            }}
                        >
                            <Icon size={19} />
                            {label}
                        </button>
                    ))}
                </div>
                {mode === 'idea' && (
                    <label className="field">
                        Тема ролика
                        <textarea
                            rows={3}
                            value={idea}
                            required
                            maxLength={1800}
                            placeholder="Инвестор едет в лифте вниз, а его портфель растёт. Покажи его реакцию."
                            onChange={(e) => setIdea(e.target.value)}
                        />
                        {bytes > 1500 && (
                            <span className={'small ' + (bytes > 1800 ? 'negative' : 'muted')} aria-live="polite">
                                {bytes > 1800
                                    ? 'Сократите текст. Превышение лимита на ' + (bytes - 1800) + ' байт.'
                                    : bytes + ' из 1800 байт'}
                            </span>
                        )}
                        {unsafe && (
                            <span className="negative small" role="alert">
                                Уберите ключи доступа, упоминания, обратную косую черту и фигурные или угловые
                                скобки.
                            </span>
                        )}
                    </label>
                )}
                {mode === 'atlas' && <p className="muted">Atlas предложит сюжет с учётом последних роликов.</p>}
                {mode === 'topic' && (
                    <>
                        <label className="field">
                            Тема
                            <Select
                                aria-label="Тема"
                                value={topic}
                                onChange={(id) => {
                                    setTopic(id)
                                    setCustom(false)
                                    setValues([])
                                    setError('')
                                }}
                            >
                                {Object.entries(topics).map(([id, name]) => (
                                    <option key={id} value={id}>
                                        {name}
                                    </option>
                                ))}
                            </Select>
                        </label>
                        {fields[topic] && (
                            <label className="au-toggle">
                                <input
                                    type="checkbox"
                                    checked={custom}
                                    onChange={(e) => setCustom(e.target.checked)}
                                />
                                Указать свои данные
                            </label>
                        )}
                        {custom &&
                            fields[topic]?.map((label, i) => (
                                <label key={label} className="field">
                                    {label}
                                    <input
                                        required
                                        value={values[i] || ''}
                                        maxLength={300}
                                        onChange={(e) => {
                                            const next = values.slice()
                                            next[i] = e.target.value
                                            setValues(next)
                                        }}
                                    />
                                </label>
                            ))}
                    </>
                )}
                {mode === 'news' && (
                    <>
                        {newsState.error && <Problem message={newsState.error} retry={newsState.reload} />}
                        {!newsState.data && !newsState.error && <Loading>Получаем новости</Loading>}
                        {!articleId && news.data && (
                            <label className="field">
                                Новость
                                <Select
                                    aria-label="Новость"
                                    required
                                    value={selected || ''}
                                    onChange={(id) => setSelected(Number(id))}
                                >
                                    <option value="">
                                        {news.data.items.length ? 'Выберите новость' : 'Пока нет новостей'}
                                    </option>
                                    {news.data.items.map((n) => (
                                        <option key={n.id} value={n.id} disabled={n.withdrawn}>
                                            {n.title}
                                        </option>
                                    ))}
                                </Select>
                            </label>
                        )}
                        {article && (
                            <div className="au-news">
                                <strong>{article.title}</strong>
                                {article.summary !== article.title && <p>{article.summary}</p>}
                                <Source url={article.url} />
                                {article.demo && <span className="badge">Демо</span>}
                                {article.withdrawn && (
                                    <Problem message="Источник отозвал новость. Выберите другую." />
                                )}
                            </div>
                        )}
                        {articleId && (
                            <button className="btn compact au-back" type="button" onClick={() => go('news')}>
                                Выбрать другую новость
                            </button>
                        )}
                        <label className="field">
                            Идея для съёмки
                            <textarea
                                rows={3}
                                maxLength={2000}
                                placeholder="Например, показать реакцию двух героев на одну и ту же новость."
                                value={prompt}
                                onChange={(event) => setPrompt(event.target.value)}
                            />
                            {promptBytes > 3600 && (
                                <span className="negative small" role="alert">
                                    Сократите текст на {promptBytes - 3600} байт.
                                </span>
                            )}
                            {sensitivePrompt && (
                                <span className="negative small" role="alert">
                                    Уберите ключи доступа.
                                </span>
                            )}
                        </label>
                    </>
                )}
                <div className="au-setup">
                    <label className="field">
                        Визуальный стиль
                        <Select aria-label="Визуальный стиль" value={style} onChange={setStyle}>
                            {Object.entries(styles).map(([id, label]) => (
                                <option key={id} value={id}>
                                    {label}
                                </option>
                            ))}
                        </Select>
                    </label>
                    <div className="field">
                        Длительность
                        <div className="au-options" role="group" aria-label="Длительность">
                            {options.map((n) => (
                                <button
                                    key={n}
                                    type="button"
                                    className="au-option"
                                    aria-pressed={seconds === n}
                                    onClick={() => setDuration(n)}
                                >
                                    {n} с
                                </button>
                            ))}
                        </div>
                    </div>
                    <div className="field au-sound">
                        Звук
                        <div className="au-options" role="group" aria-label="Звуковая дорожка">
                            {sounds.map(({ id, label, icon: Icon }) => (
                                <button
                                    key={id}
                                    type="button"
                                    className="au-option"
                                    aria-pressed={audio === id}
                                    onClick={() => setAudio(id)}
                                >
                                    <Icon size={16} />
                                    {label}
                                </button>
                            ))}
                        </div>
                    </div>
                </div>
                {error && <Problem message={error} />}
                <div className="between au-generate">
                    <span className="small muted" aria-live="polite">
                        {generationNote()}
                    </span>
                    <button
                        type="submit"
                        className="btn primary"
                        disabled={!valid || busy || !writer || !video || !!catalog.error || catalog.loading}
                        aria-busy={busy}
                    >
                        <Clapperboard size={18} />
                        {busy ? 'Отправляем…' : 'Создать ролик'}
                    </button>
                </div>
            </form>
        </div>
    )
}

function Player({ video }: { video: Video }) {
    const media = useAsset(resource('studio', video.id, 'mp4'))
    const cover = useAsset(resource('studio', video.id, 'jpg'))
    const captions = useAsset(video.result?.files.vtt ? resource('studio', video.id, 'vtt') : null)
    const [broken, setBroken] = useState(false)
    return (
        <div className="au-player">
            {media.error || broken ? (
                <Problem
                    message={media.error || 'Браузер не смог воспроизвести ролик. Скачайте MP4.'}
                    retry={() => {
                        setBroken(false)
                        media.retry()
                    }}
                />
            ) : media.url ? (
                <video
                    key={media.url}
                    controls
                    playsInline
                    src={media.url}
                    poster={cover.url}
                    aria-label={video.result?.title}
                    onError={() => setBroken(true)}
                    preload="metadata"
                >
                    {captions.url && <track kind="captions" src={captions.url} srcLang="ru" label="Русский" />}
                </video>
            ) : (
                <Loading>Загружаем видео</Loading>
            )}
        </div>
    )
}

function Preparation({ video }: { video: Video }) {
    const stages: Record<string, string> = {
        script: 'Пишем сценарий',
        video: 'Генерируем видео',
        editing: 'Монтируем ролик',
        planning: 'Составляем сценарий',
        validating: 'Проверяем данные',
        rendering: 'Создаём кадры',
        checking: 'Проверяем видео и звук',
    }
    const progress = video.progress
    const scene =
        progress?.stage === 'video' && progress.shot && progress.total
            ? `Сцена ${progress.shot} из ${progress.total}`
            : ''
    return (
        <div className="au-empty" role="status">
            <Clapperboard size={36} />
            <h2>
                {video.state === 'queued'
                    ? 'Ролик в очереди'
                    : progress
                      ? (stages[progress.stage] ?? 'Готовим ролик')
                      : 'Готовим ролик'}
            </h2>
            {scene && <span>{scene}</span>}
            {progress?.stage === 'rendering' && progress.frame > 0 && (
                <>
                    <progress
                        max={(video.spec.seconds || 16) * 30}
                        value={progress.frame}
                        aria-label="Готовые кадры"
                    />
                    <span>
                        Готово кадров - {progress.frame} из {(video.spec.seconds || 16) * 30}
                    </span>
                </>
            )}
            <p>Можно закрыть страницу. Ролик сохранится в Studio.</p>
        </div>
    )
}

function VideoDetail({ id, demo }: { id: number; demo: boolean }) {
    const features = useData<{ publishing: boolean; automatic: boolean }>('/settings', 30000)
    const [interval, setIntervalMs] = useState(2000)
    const { data: video, error, reload } = useData<Video>('/studio/item?id=' + id, interval)
    const [busy, setBusy] = useState(false)
    const [message, setMessage] = useState('')
    useEffect(() => {
        if (video) setIntervalMs(isActive(video.state) ? 2000 : video.state === 'review' ? 20000 : 0)
    }, [video?.state])
    const result = video?.state === 'cancelled' ? undefined : video?.result
    const modelId = result?.video_model ?? video?.video_model ?? video?.spec.video_model
    const catalog = useData<Catalog>(modelId ? '/ai/models' : null)
    const usedModel = catalog.data?.models.find((m) => m.model === modelId)
    const m = result?.manifest
    const review = video?.state === 'review'
    const external = video?.receipt?.external_id
    const target = video?.destination
    const automatic = !modelId && features.data?.automatic && review && video?.auto_release && video.ready_at
    const needsPermission = target && !demo && !features.data?.publishing
    async function act(approve: boolean) {
        if (!video || busy) return
        const destination =
            demo || !target
                ? 'Видео можно будет скачать. Оно не появится на YouTube.'
                : 'Опубликовать на YouTube? Канал ' + target + '.'
        const accepted = approve
            ? await confirmAction('Одобрить ролик?', '«' + result?.title + '». ' + destination, 'Одобрить')
            : await confirmAction(
                  'Отменить ролик?',
                  'Подготовка или выпуск остановится. Файлы станут недоступны.',
                  'Отменить ролик',
              )
        if (!accepted) return
        setBusy(true)
        setMessage('')
        try {
            await post('/studio/' + (approve ? 'approve' : 'cancel'), approve ? { id, sha256: m?.sha256 } : { id })
            toast(approve ? 'Ролик одобрен' : 'Ролик отменён', 'ok')
        } catch (reason) {
            setMessage(formatError(reason))
        } finally {
            setBusy(false)
            reload()
        }
    }
    return (
        <div className="stack">
            <div className="between">
                <Back folder="studio" />
                {video && <Status state={video.state} />}
            </div>
            {error && <Problem message={error} retry={reload} />}
            {!video && !error && <Loading>Загружаем ролик</Loading>}
            {video && (
                <div className={result ? 'au-preview' : 'stack'}>
                    {result && <Player video={video} />}
                    <section className="stack">
                        <header className="au-heading">
                            <span className="au-kicker">
                                <Film size={16} />
                                {result?.title || video.spec.idea ? 'Ролик №' + id + ' - ' : ''}
                                {date(video.created_at)}
                            </span>
                            <h1 className="page-title">{result?.title || video.spec.idea || 'Ролик №' + id}</h1>
                            {modelId && (
                                <span className="au-kicker" title={modelId}>
                                    <Clapperboard size={16} /> {usedModel ? modelName(usedModel) : modelId}
                                    {video.spec.style &&
                                        video.spec.style !== 'auto' &&
                                        styles[video.spec.style] &&
                                        ' - ' + styles[video.spec.style]}
                                </span>
                            )}
                        </header>
                        {['queued', 'rendering'].includes(video.state) && <Preparation video={video} />}
                        {result && m && (
                            <>
                                <div className="row au-meta">
                                    <span>
                                        <Timer size={15} />
                                        {m.duration} с
                                    </span>
                                    <span>
                                        {m.width} × {m.height}
                                    </span>
                                    <span>{m.fps} кадров/с</span>
                                    <span>{sounds.find((s) => s.id === m.audio)?.label}</span>
                                    <span>
                                        {(m.bytes / 1000000).toLocaleString('ru-RU', { maximumFractionDigits: 2 })}{' '}
                                        МБ
                                    </span>
                                </div>
                                <div className="au-desc">
                                    <h2>Описание</h2>
                                    <p>
                                        {result.source
                                            ? result.description
                                                  .replace(result.source, '')
                                                  .replace(/\n{3,}/g, '\n\n')
                                            : result.description}
                                    </p>
                                    {result.source && <Source url={result.source} />}
                                </div>
                                <div className="row">
                                    <Save folder="studio" id={id} ext="mp4" label="Скачать MP4" />
                                    <details className="au-downloads">
                                        <summary>
                                            Другие файлы <ChevronDown size={16} aria-hidden />
                                        </summary>
                                        <div className="row">
                                            <Save
                                                folder="studio"
                                                id={id}
                                                ext="txt"
                                                label="Скачать описание"
                                                icon={<FileText size={16} />}
                                            />
                                            <Save
                                                folder="studio"
                                                id={id}
                                                ext="jpg"
                                                label="Скачать обложку"
                                                icon={<Image size={16} />}
                                            />
                                            {['srt', 'vtt']
                                                .filter((ext) => result.files[ext])
                                                .map((ext) => (
                                                    <Save
                                                        key={ext}
                                                        folder="studio"
                                                        id={id}
                                                        ext={ext}
                                                        label={ext.toUpperCase()}
                                                        icon={<Subtitles size={16} />}
                                                    />
                                                ))}
                                        </div>
                                    </details>
                                </div>
                                {review && (
                                    <div className="au-notes">
                                        <p>
                                            {!result.quality.ok
                                                ? 'Ролик не прошёл техническую проверку.'
                                                : target && !demo
                                                  ? 'После одобрения ролик станет общедоступным на YouTube. Канал ' +
                                                    target +
                                                    '.'
                                                  : 'Публикация на YouTube отключена.'}
                                        </p>
                                        {automatic && !demo && !!target && result.quality.ok && (
                                            <p>
                                                Автовыпуск после{' '}
                                                {date(
                                                    new Date(Date.parse(automatic) + 48 * 3600000).toISOString(),
                                                )}
                                                , если ролик пройдёт повторную проверку.
                                            </p>
                                        )}
                                    </div>
                                )}
                            </>
                        )}
                        {video.state === 'unknown' && video.issue !== 'video_unknown' && (
                            <Problem message="Площадка не подтвердила публикацию. Проверьте канал перед новой загрузкой." />
                        )}
                        {video.state === 'export_only' && (
                            <p className="au-note">
                                Ролик не опубликован. Скачайте MP4 и описание для ручного размещения.
                            </p>
                        )}
                        {video.state === 'blocked' && (
                            <p className="au-note">Проверьте доступ к каналу и разрешение на загрузку видео.</p>
                        )}
                        {external && /^[a-zA-Z0-9_-]{11}$/.test(external) && (
                            <a
                                className="au-link"
                                target="_blank"
                                rel="noopener noreferrer"
                                href={'https://www.youtube.com/watch?v=' + external}
                            >
                                Открыть на YouTube <ExternalLink size={16} />
                            </a>
                        )}
                        {video.issue && (
                            <Problem
                                message={errors[video.issue] || 'Проверьте настройки и попробуйте ещё раз.'}
                            />
                        )}
                        {message && <Problem message={message} retry={reload} />}
                        <div className="row">
                            {review &&
                                result?.quality.ok &&
                                m &&
                                (needsPermission ? (
                                    <button className="btn compact" onClick={() => go('settings', 'features')}>
                                        Настроить публикации
                                    </button>
                                ) : (
                                    <button
                                        className="btn primary"
                                        disabled={busy || !!error}
                                        onClick={() => act(true)}
                                    >
                                        <Check size={18} />
                                        {target && !demo ? 'Одобрить публикацию' : 'Одобрить без публикации'}
                                    </button>
                                ))}
                            {['queued', 'rendering', 'review', 'approved', 'export_only', 'blocked'].includes(
                                video.state,
                            ) && (
                                <button className="btn danger" onClick={() => act(false)} disabled={busy}>
                                    <X size={16} />
                                    Отменить
                                </button>
                            )}
                            {['failed', 'cancelled', 'published'].includes(video.state) && (
                                <button className="btn" onClick={() => go('studio', 'new')}>
                                    <Plus size={16} />
                                    Новый ролик
                                </button>
                            )}
                        </div>
                    </section>
                </div>
            )}
        </div>
    )
}

function CourseIndex() {
    const [interval, setIntervalMs] = useState(20000)
    const { data, error, reload } = useData<Library>('/courses', interval)
    const [older, setOlder] = useState<Lesson[]>([])
    const [end, setEnd] = useState(false)
    const [busy, setBusy] = useState(false)
    const [more, setMore] = useState(false)
    const [warning, setWarning] = useState('')
    const active = data?.enabled
    const last = data?.latest
    const waiting = active && (!last || isActive(last.state))
    useEffect(() => {
        setIntervalMs(waiting ? 2000 : 20000)
    }, [waiting])
    const items = Array.from(new Map([...(data?.items || []), ...older].map((item) => [item.id, item])).values())
    const groups = new Map<number, Lesson[]>()
    for (const lesson of items) {
        const group = groups.get(lesson.course) || []
        group.unshift(lesson)
        groups.set(lesson.course, group)
    }
    async function toggle(enabled: boolean) {
        if (busy) return
        if (
            !enabled &&
            !(await confirmAction(
                'Остановить программу?',
                'Незавершённое занятие будет отменено. Готовые уроки останутся в библиотеке.',
                'Остановить',
            ))
        )
            return
        setBusy(true)
        setWarning('')
        try {
            await post('/courses/settings', { enabled })
            toast(enabled ? 'Ежедневные уроки включены' : 'Подготовка уроков остановлена', 'ok')
            reload()
        } catch (reason) {
            setWarning(formatError(reason))
        } finally {
            setBusy(false)
        }
    }
    async function load() {
        setMore(true)
        setWarning('')
        try {
            const page = await get<Library>('/courses?before=' + items[items.length - 1].id)
            // A new daily lesson can shift the boundary of the first page during a refresh.
            setOlder([...items, ...page.items])
            setEnd(page.items.length < 50)
        } catch (reason) {
            setWarning(formatError(reason))
        } finally {
            setMore(false)
        }
    }
    const empty = !items.length && !active
    const control = (
        <button className={'btn ' + (active ? '' : 'primary')} onClick={() => toggle(!active)} disabled={busy}>
            {active ? <Pause size={16} /> : <Play size={16} />}
            {active ? 'Остановить' : 'Запустить'}
        </button>
    )
    return (
        <div className="stack">
            <header className="between au-head">
                <div>
                    <h1 className="page-title">Библиотека</h1>
                    {data && !empty && <p>{active ? 'Новый урок каждый день' : 'Ежедневные уроки выключены'}</p>}
                </div>
                {data && !empty && control}
            </header>
            {error && <Problem message={error} retry={reload} />}
            {warning && <Problem message={warning} />}
            {!data && !error && <Loading>Открываем библиотеку</Loading>}
            {data && (
                <>
                    {waiting && (
                        <div className="au-note" role="status">
                            <LoaderCircle className="au-spin" size={18} />
                            Готовим следующий урок
                        </div>
                    )}
                    {active && last?.state === 'failed' && (
                        <div className="au-problem" role="alert">
                            <CircleAlert size={18} />
                            <span>{errors[last.issue || ''] || 'Не удалось создать урок.'}</span>
                            <button className="btn compact" onClick={() => toggle(true)} disabled={busy}>
                                Повторить
                            </button>
                        </div>
                    )}
                    {empty && (
                        <div className="au-empty">
                            <BookOpen size={30} aria-hidden />
                            <h2>Основы инвестирования</h2>
                            <p>По одному уроку в день с материалами в PDF и Word.</p>
                            {control}
                        </div>
                    )}
                    {Array.from(groups).map(([course, lessons]) => (
                        <section key={course} className="au-shelf">
                            <h2>Курс {ordinal(course)}</h2>
                            {lessons.map((lesson) => (
                                <button
                                    key={lesson.id}
                                    className="au-lesson"
                                    onClick={() => go('courses', lesson.id)}
                                >
                                    <span className="au-number">{ordinal(lesson.chapter)}</span>
                                    <span>
                                        <strong>{lesson.title}</strong>
                                        <small>{lessonDate(lesson.day)}</small>
                                    </span>
                                    <ChevronRight size={20} />
                                </button>
                            ))}
                        </section>
                    ))}
                    {!end && data.items.length >= 50 && (
                        <button className="btn" disabled={more} onClick={load}>
                            <ChevronDown size={16} />
                            {more ? 'Загружаем…' : 'Предыдущие курсы'}
                        </button>
                    )}
                </>
            )}
        </div>
    )
}

function Illustration({ chapter }: { chapter: Chapter }) {
    const src = useAsset(resource('courses', chapter.id, 'png') + (chapter.expanded ? '&edition=2' : ''))
    const caption = (chapter.expanded ?? chapter.metadata).chart
        .map((row) => row.label + ' — ' + row.amount + ' ' + row.currency)
        .join('. ')
    return (
        <figure className="au-illustration">
            {src.url ? (
                <img src={src.url} alt={caption} />
            ) : src.error ? (
                <Problem message={src.error} retry={src.retry} />
            ) : (
                <Loading>Загружаем иллюстрацию</Loading>
            )}
            <figcaption>{caption}</figcaption>
        </figure>
    )
}

function CourseFiles({ chapter, reload }: { chapter: Chapter; reload: () => void }) {
    const [busy, setBusy] = useState(false)
    const { id, reprint } = chapter
    const pending = reprint === 'queued' || reprint === 'rendering'
    useEffect(() => {
        if (!pending) return
        const timer = window.setTimeout(reload, 2500)
        return () => window.clearTimeout(timer)
    }, [chapter, pending, reload])
    async function typeset() {
        if (busy || pending) return
        setBusy(true)
        try {
            await post('/courses/reprint', { id })
            reload()
        } catch (reason) {
            toast(formatError(reason), 'error')
        } finally {
            setBusy(false)
        }
    }

    const ready = reprint === 'ready'
    return (
        <>
            <Save folder="courses" id={id} ext="pdf" label="Скачать PDF" reprint={ready} />
            <Save folder="courses" id={id} ext="docx" label="Скачать Word" reprint={ready} />
            <Save
                folder="courses"
                id={id}
                ext="png"
                label="Иллюстрация"
                reprint={ready}
                icon={<Image size={16} />}
            />
            {ready ? (
                <details className="au-downloads">
                    <summary>
                        Исходные файлы <ChevronDown size={16} aria-hidden />
                    </summary>
                    <div className="row">
                        <Save folder="courses" id={id} ext="pdf" label="PDF" />
                        <Save folder="courses" id={id} ext="docx" label="Word" />
                        <Save folder="courses" id={id} ext="png" label="PNG" />
                    </div>
                </details>
            ) : !chapter.metadata.edition ? (
                <>
                    <button className="btn compact" disabled={busy || pending} onClick={typeset}>
                        <FileText size={16} />
                        {pending || busy
                            ? 'Готовим файлы…'
                            : chapter.expandable
                              ? 'Расширить и переоформить'
                              : 'Переоформить для печати'}
                    </button>
                    <p className="small muted" role="status">
                        {reprint === 'failed'
                            ? 'Не удалось подготовить копии. Исходные файлы доступны.'
                            : chapter.expandable
                              ? 'Добавим разборы и примеры в копии PDF и Word без расхода токенов. Оригиналы сохранятся.'
                              : 'Чёрно-белые копии PDF и Word без расхода токенов. Оригиналы сохранятся.'}
                    </p>
                </>
            ) : null}
        </>
    )
}

function ChapterView({ id }: { id: number }) {
    const materials = useRef<HTMLElement>(null)
    const { data: chapter, error, reload } = useData<Chapter>('/courses/item?id=' + id)
    const previous = chapter?.previous_id
    const next = chapter?.next_id
    return (
        <div className="stack">
            <Back folder="courses" />
            {error && <Problem message={error} retry={reload} />}
            {!error && !chapter && <Loading>Открываем урок</Loading>}
            {chapter && (
                <div className="au-reader">
                    <article>
                        <header className="au-heading">
                            <span className="au-kicker">
                                Курс {ordinal(chapter.metadata.course)}, тема {ordinal(chapter.metadata.chapter)}
                            </span>
                            <h1 className="page-title">{chapter.title}</h1>
                            <div className="au-meta row">
                                <span>
                                    <Clock3 size={15} />
                                    {lessonDate(chapter.day)}
                                </span>
                                <button
                                    className="btn compact ghost au-jump"
                                    onClick={() => {
                                        materials.current?.focus({ preventScroll: true })
                                        materials.current?.scrollIntoView({ block: 'start' })
                                    }}
                                >
                                    Материалы
                                    <ChevronDown size={16} />
                                </button>
                            </div>
                            {!chapter.metadata.reviewed && (
                                <p className="au-note">
                                    Материал подготовлен моделью. Проверьте его по первоисточнику.
                                </p>
                            )}
                        </header>
                        <div className="au-prose">
                            {(chapter.expanded ?? chapter.metadata).sections.map((s, i) => (
                                <section key={i}>
                                    <h2>{s.heading}</h2>
                                    <p>{s.text}</p>
                                    {i === 2 && <Illustration chapter={chapter} />}
                                </section>
                            ))}
                            <section>
                                <h2>Источники</h2>
                                {(chapter.expanded ?? chapter).sources.map((url) => (
                                    <Source key={url} url={url} />
                                ))}
                            </section>
                        </div>
                        {(previous || next) && (
                            <nav aria-label="Занятия" className="between au-pager">
                                {previous && (
                                    <button className="btn" onClick={() => go('courses', previous)}>
                                        <ArrowLeft size={16} />
                                        Предыдущий урок
                                    </button>
                                )}
                                {next && (
                                    <button className="btn" onClick={() => go('courses', next)}>
                                        Следующий урок
                                        <ArrowRight size={16} />
                                    </button>
                                )}
                            </nav>
                        )}
                    </article>
                    <aside className="au-editions" ref={materials} tabIndex={-1} aria-label="Материалы урока">
                        <h2>Материалы</h2>
                        <CourseFiles key={id} chapter={chapter} reload={reload} />
                        <button className="btn primary compact" onClick={() => go('editor', 'course/' + id)}>
                            <PenLine size={16} />В конструктор
                        </button>
                        <p className="small muted">
                            {chapter.reprint === 'ready' && 'Конструктор использует исходные файлы. '}
                            Для публикации в Telegram нужно ваше подтверждение.
                        </p>
                    </aside>
                </div>
            )}
        </div>
    )
}

export function Studio({ page, param, profile }: PageProps) {
    const course = page === 'courses'
    const id = Number(param)
    const newsId = param.match(/^news\/([1-9]\d*)$/)?.[1]
    let content: ReactNode
    if (!param) content = course ? <CourseIndex /> : <StudioHome demo={profile.demo} />
    else if (!course && (param === 'new' || (newsId && Number.isSafeInteger(Number(newsId))))) {
        content = <Composer articleId={newsId ? Number(newsId) : undefined} demo={profile.demo} />
    } else if (/^[1-9]\d*$/.test(param) && Number.isSafeInteger(id)) {
        content = course ? <ChapterView id={id} /> : <VideoDetail id={id} demo={profile.demo} />
    } else
        content = (
            <>
                <Back folder={course ? 'courses' : 'studio'} />
                <Problem message="Неверная ссылка." />
            </>
        )
    return (
        <div className="atlas-atelier" key={page + '/' + param}>
            {content}
        </div>
    )
}
