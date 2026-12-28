import { useState, type FormEvent } from 'react'
import {
    UserRound,
    Settings2,
    SlidersHorizontal,
    Blocks,
    Server,
    Check,
    LogOut,
    KeyRound,
    Github,
    Trello,
    Youtube,
    Calendar,
    FileSpreadsheet,
    AtSign,
    Folder,
    Figma,
    Notebook,
} from 'lucide-react'
import {
    type PageProps,
    type Profile,
    type Catalog,
    go,
    post,
    toast,
    date,
    confirmAction,
    errorText,
    size,
    useData,
    useServiceSync,
} from './shared'
import { Loading, Problem, Avatar } from './ui'
import { WaltSettings } from './Market'
import { ModelAssignments } from './ModelAssignments'
import { FeatureSettings } from './Features'
import './settings.css'

type Props = PageProps & { update: (profile: Profile) => void; logout: () => void }
const tabs = [
    ['profile', 'Профиль', UserRound],
    ['features', 'Функции', SlidersHorizontal],
    ['ai', 'Модели', Settings2],
    ['integrations', 'Сервисы', Blocks],
    ['system', 'Система', Server],
] as const

function Personal({ profile, update, logout }: Props) {
    const [name, rename] = useState(profile.nickname || '')
    const [avatar, photo] = useState(profile.avatar || '')
    const [bio, about] = useState(profile.description || '')
    const [busy, working] = useState(false)
    const [problem, fail] = useState('')
    async function save(e: FormEvent) {
        e.preventDefault()
        if (busy) return
        if (size(name.trim()) > 160) return fail('Никнейм слишком длинный. Попробуйте сократить его до 80 букв.')
        if (size(bio.trim()) > 3000)
            return fail('Описание слишком длинное. Попробуйте сократить его до 1500 букв.')
        if (size(avatar.trim()) > 2048) return fail('Ссылка на аватар слишком длинная.')
        if (avatar.trim() && !/^https:\/\/[^\s@]+$/.test(avatar.trim()))
            return fail('Укажите HTTPS-ссылку без пробелов и знака @.')
        const changes: Partial<Profile> = {}
        if (name !== (profile.nickname || '')) changes.nickname = name.trim()
        if (avatar !== (profile.avatar || '')) changes.avatar = avatar.trim()
        if (bio !== (profile.description || '')) changes.description = bio.trim()
        if (!Object.keys(changes).length) return
        working(true)
        fail('')
        try {
            const data = await post<Profile>('/profile/update', changes)
            update(data)
            rename(data.nickname || '')
            photo(data.avatar || '')
            about(data.description || '')
            toast('Профиль сохранён')
        } catch (e) {
            fail(errorText(e))
        } finally {
            working(false)
        }
    }
    return (
        <div className="settings-personal">
            <form className="stack panel" onSubmit={save}>
                <div className="row profile-card">
                    <Avatar profile={profile} />
                    <div>
                        <h2>{profile.nickname || 'Владелец'}</h2>
                        {profile.username && <p className="muted">@{profile.username}</p>}
                    </div>
                </div>
                <label className="field">
                    Никнейм
                    <input
                        value={name}
                        onChange={(e) => rename(e.target.value)}
                        placeholder="Имя из Telegram"
                        maxLength={160}
                    />
                </label>
                <label className="field">
                    Ссылка на аватар
                    <input
                        type="url"
                        value={avatar}
                        onChange={(e) => photo(e.target.value)}
                        placeholder="Фото из Telegram"
                        maxLength={2048}
                    />
                </label>
                {((profile.nickname && !name.trim()) || (profile.avatar && !avatar.trim())) && (
                    <p className="muted small">Для пустых полей Atlas возьмёт данные из Telegram.</p>
                )}
                <label className="field">
                    Описание
                    <textarea rows={4} value={bio} onChange={(e) => about(e.target.value)} maxLength={3000} />
                </label>
                {problem && (
                    <div role="alert" className="error">
                        {problem}
                    </div>
                )}
                <div>
                    <button
                        className="btn primary"
                        disabled={
                            busy ||
                            (name === (profile.nickname || '') &&
                                avatar === (profile.avatar || '') &&
                                bio === (profile.description || ''))
                        }
                    >
                        <Check size={17} />
                        Сохранить профиль
                    </button>
                </div>
            </form>
            <div className="panel stack">
                <h2>Аккаунт Telegram</h2>
                <div className="between">
                    <span className="muted">ID</span>
                    <strong>{profile.id}</strong>
                </div>
                <div className="between">
                    <span className="muted">Сессия</span>
                    {profile.mini ? 'Mini App' : 'Браузер'}
                </div>
                <button onClick={logout} className="btn danger">
                    <LogOut size={17} />
                    Выйти из Atlas
                </button>
            </div>
        </div>
    )
}

function AI({ video = false }: { video?: boolean }) {
    const { data, loading, error, reload } = useData<Catalog>('/ai/models', 60000)
    const [key, enter] = useState('')
    const [replacing, setReplacing] = useState(false)
    const [busy, work] = useState('')
    const [failure, fail] = useState('')
    useServiceSync('catalog', data?.connected && !replacing && !error && !busy && data, reload)
    function resetKey() {
        enter('')
        setReplacing(false)
        fail('')
    }
    async function change(action: 'connect' | 'disconnect' | 'assign', task?: string, model?: string | null) {
        if (
            busy ||
            (loading && action !== 'assign') ||
            (action === 'disconnect' &&
                !(await confirmAction(
                    'Отключить Tooken Club?',
                    'Ключ и назначения моделей будут удалены. Незавершённые ответы чата будут отменены.',
                    'Отключить',
                )))
        )
            return
        work(task || action)
        fail('')
        try {
            await post(
                '/ai/' + action,
                action === 'connect' ? { key: key.trim() } : action === 'assign' ? { task, model } : {},
            )
            if (action === 'connect' || action === 'disconnect') {
                resetKey()
                if (action === 'disconnect') toast('Ключ удалён')
                else if (replacing) toast('Ключ заменён')
            }
        } catch (e) {
            fail(errorText(e))
        } finally {
            reload()
            work('')
        }
    }
    if (error && !data) return <Problem text={error} retry={reload} />
    if (!data) return <Loading />
    const showKey = !data.connected || replacing
    return (
        <div className="stack">
            <section className="panel stack key-card">
                <div className="between">
                    <div className="row">
                        <h2>Tooken Club</h2>
                        {data.connected && (
                            <span className="small muted service-status" role="status">
                                <Check size={15} aria-hidden /> Подключено
                            </span>
                        )}
                    </div>
                    {data.connected && !replacing && (
                        <div className="row">
                            <button
                                className="btn compact"
                                disabled={!!busy || loading}
                                onClick={() => setReplacing(true)}
                            >
                                <KeyRound size={16} /> Заменить ключ
                            </button>
                            <button
                                className="btn compact ghost"
                                disabled={!!busy || loading}
                                onClick={() => void change('disconnect')}
                            >
                                Отключить
                            </button>
                        </div>
                    )}
                </div>
                {showKey && (
                    <form
                        className="stack"
                        onSubmit={(e) => {
                            e.preventDefault()
                            void change('connect')
                        }}
                    >
                        <label className="field">
                            {data.connected ? 'Новый API-ключ' : 'API-ключ'}
                            <input
                                aria-label="Ключ Tooken Club"
                                type="password"
                                autoComplete="new-password"
                                value={key}
                                onChange={(e) => enter(e.target.value)}
                                required
                                minLength={16}
                                disabled={!!busy}
                            />
                        </label>
                        <div className="row">
                            <button className="btn primary" disabled={!!busy || loading || !key.trim()}>
                                {busy === 'connect'
                                    ? 'Проверка…'
                                    : data.connected
                                      ? 'Проверить и заменить'
                                      : 'Подключить'}
                            </button>
                            {data.connected && (
                                <button className="btn ghost" type="button" disabled={!!busy} onClick={resetKey}>
                                    Отмена
                                </button>
                            )}
                        </div>
                    </form>
                )}
            </section>
            {error && <Problem text={error} retry={reload} />}
            {failure && (
                <div className="error" role="alert">
                    {failure}
                </div>
            )}
            {data.connected && (
                <ModelAssignments
                    data={data}
                    initialCategory={video ? 'video' : 'text'}
                    disabled={!!busy}
                    busy={busy}
                    assign={(task, model) => void change('assign', task, model)}
                    applyChat={() => void change('assign', 'text', data.assignments.chat)}
                />
            )}
        </div>
    )
}

const services = [
    ['github', 'GitHub', Github, 'Профиль'],
    ['trello', 'Trello', Trello, 'Аккаунт'],
    ['notion', 'Notion', Notebook, 'Рабочее пространство'],
    ['drive', 'Google Drive', Folder, 'Файлы на диске'],
    ['calendar', 'Google Calendar', Calendar, 'Календари аккаунта'],
    ['sheets', 'Google Sheets', FileSpreadsheet, 'Поиск таблиц на Google Диске'],
    ['figma', 'Figma', Figma, 'Доступ к профилю'],
    ['youtube', 'YouTube', Youtube, 'Загрузка видео и статистика канала'],
    ['threads', 'Threads', AtSign, 'Публикации и статистика'],
] as const
type Link = { available: boolean; checked_at: string } | null
function Connector({
    service,
    status,
    reload,
}: {
    service: (typeof services)[number]
    status: Link
    reload: () => void
}) {
    const [id, name, Icon, detail] = service
    const [token, enter] = useState('')
    const [unfolded, toggle] = useState(false)
    const [busy, work] = useState(false)
    const [problem, fail] = useState('')
    async function submit(action: 'check' | 'disconnect' | 'connect') {
        if (
            busy ||
            (action === 'disconnect' &&
                !(await confirmAction(
                    'Отключить ' + name + '?',
                    'Atlas удалит локальный токен. Для полного отзыва доступа откройте настройки сервиса.',
                    'Отключить',
                )))
        )
            return
        work(true)
        fail('')
        try {
            await post('/integrations/' + action, {
                service: id,
                token: action === 'connect' ? token.trim() : undefined,
            })
            enter('')
            toggle(false)
            toast(name + (action === 'disconnect' ? ' отключён' : ' - доступ подтверждён'))
        } catch (e) {
            fail(errorText(e))
        } finally {
            reload()
            work(false)
        }
    }
    return (
        <article className="connector" aria-label={name}>
            <Icon size={20} className="muted" />
            <div>
                <h3>{name}</h3>
                <p className="muted small">{detail}</p>
                {status && (
                    <p className="small muted service-status">
                        <span className={status.available ? '' : 'negative'}>
                            {status.available ? 'Доступ есть' : 'Нет доступа'}
                        </span>
                        <time dateTime={status.checked_at}>{date(status.checked_at)}</time>
                    </p>
                )}
            </div>
            {problem && (
                <div className="error" role="alert">
                    {problem}
                </div>
            )}
            {unfolded ? (
                <form
                    className="stack"
                    onSubmit={(e) => {
                        e.preventDefault()
                        void submit('connect')
                    }}
                >
                    <label className="field">
                        {id === 'trello' ? 'Ключ приложения и токен через двоеточие' : 'Токен доступа ' + name}
                        <input
                            type="password"
                            value={token}
                            required
                            autoComplete="new-password"
                            onChange={(e) => enter(e.target.value)}
                            placeholder={id === 'trello' ? 'appKey:token' : undefined}
                        />
                    </label>
                    <div className="row">
                        <button className="btn compact primary" disabled={busy || !token.trim()}>
                            Проверить и сохранить
                        </button>
                        <button
                            className="btn compact ghost"
                            disabled={busy}
                            type="button"
                            onClick={() => {
                                toggle(false)
                                enter('')
                                fail('')
                            }}
                        >
                            Отмена
                        </button>
                    </div>
                </form>
            ) : (
                <div className={'row connector-actions' + (status ? ' connected' : '')}>
                    <button
                        className="btn compact"
                        disabled={busy}
                        onClick={() => {
                            fail('')
                            toggle(true)
                        }}
                    >
                        {status ? 'Заменить' : 'Подключить'}
                    </button>
                    {status && (
                        <>
                            <button
                                className="btn compact ghost"
                                disabled={busy}
                                onClick={() => void submit('check')}
                            >
                                Проверить
                            </button>
                            <button
                                className="btn compact ghost"
                                disabled={busy}
                                onClick={() => void submit('disconnect')}
                            >
                                Отключить
                            </button>
                        </>
                    )}
                </div>
            )}
        </article>
    )
}
function Integrations() {
    const links = useData<Record<string, Link>>('/integrations', 60000)
    return (
        <div className="stack">
            <WaltSettings />
            <h2>Другие сервисы</h2>
            {links.error && <Problem text={links.error} retry={links.reload} />}
            {links.data ? (
                <div className="panel connectors">
                    {services.map((s) => (
                        <Connector key={s[0]} service={s} status={links.data![s[0]]} reload={links.reload} />
                    ))}
                </div>
            ) : (
                links.loading && <Loading />
            )}
        </div>
    )
}
function System() {
    const status = useData<{ workers: Record<string, string>; utc: string; demo: boolean }>('/status', 30000)
    const labels: Record<string, string> = {
        worker: 'Фоновые задания',
        scheduler: 'Планировщик',
        media: 'Медиаматериалы',
        'trade-executor': 'Исполнитель Walt',
    }
    return (
        <div className="panel stack process-list">
            <div className="between">
                <h2>Фоновые процессы</h2>
                <span className="muted small">Последний запуск по местному времени</span>
            </div>
            {status.error && <Problem text={status.error} retry={status.reload} />}
            {status.data ? (
                <>
                    {status.data.demo && <p className="muted small">Деморежим с тестовыми данными</p>}
                    <div>
                        {Object.entries(labels).map(([key, title]) => (
                            <div className="between process-row" key={key}>
                                <span>{title}</span>
                                <span className="muted">
                                    {status.data!.workers[key] ? date(status.data!.workers[key]) : 'Нет данных'}
                                </span>
                            </div>
                        ))}
                    </div>
                    <p className="small muted">Обновлено {date(status.data.utc)}</p>
                </>
            ) : (
                status.loading && <Loading />
            )}
        </div>
    )
}
export default function Preferences(props: Props) {
    const studio = /^ai\/(video|studio)(?:\/([1-9]\d*))?$/.exec(props.param)
    const tab = studio ? 'ai' : tabs.find(([key]) => key === props.param)?.[0] || 'profile'
    return (
        <div className="stack settings">
            <div className="between">
                <h1>Настройки</h1>
                {studio && (
                    <button
                        className="btn compact"
                        onClick={() => go('studio', studio[2] ? 'news/' + studio[2] : 'new')}
                    >
                        Вернуться к ролику
                    </button>
                )}
            </div>
            <div className="tabs">
                {tabs.map(([key, title, Icon]) => (
                    <button
                        key={key}
                        aria-pressed={tab === key}
                        className={tab === key ? 'active' : ''}
                        onClick={() => go('settings', key)}
                    >
                        <Icon size={16} />
                        {title}
                    </button>
                ))}
            </div>
            {tab === 'features' ? (
                <FeatureSettings />
            ) : tab === 'ai' ? (
                <AI key={props.param} video={studio?.[1] === 'video'} />
            ) : tab === 'integrations' ? (
                <Integrations />
            ) : tab === 'system' ? (
                <System />
            ) : (
                <Personal {...props} />
            )}
        </div>
    )
}
