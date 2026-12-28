import { lazy, Suspense, useState, useEffect, useRef } from 'react'
import { createRoot } from 'react-dom/client'
import {
    Activity,
    Bell,
    BookOpen,
    ChartNoAxesCombined,
    CheckCheck,
    ChevronRight,
    Clapperboard,
    CornerDownLeft,
    Menu,
    MessageCircle,
    Newspaper,
    NotebookPen,
    PanelLeft,
    PenLine,
    Radio,
    Search,
    Settings,
    Star,
    Workflow,
    Ellipsis,
    ArrowLeft,
    WifiOff,
} from 'lucide-react'
import '@fontsource-variable/manrope'
import './theme.css'
import './chat.css'
import {
    type Profile,
    type PageProps,
    post,
    useData,
    go,
    uid,
    toast,
    date,
    session,
    confirmAction,
    errorText,
} from './shared'
import { boot, mini, target } from './telegram'
import { Avatar, Boundary, Loading, Modal, Overlays, Problem } from './ui'
import { Login } from './Login'
import { ThemeSwitch } from './ThemeSwitch'
import { Chat, type ChatDraft } from './Chat'

const Market = lazy(() => import('./Market').then((m) => ({ default: m.Market })))
const Studio = lazy(() => import('./Studio').then((m) => ({ default: m.Studio })))
const Publishing = lazy(() => import('./Publishing').then((m) => ({ default: m.Publishing })))
const Preferences = lazy(() => import('./Settings'))
const Notes = lazy(() => import('./Notes'))
const Statistics = lazy(() => import('./Statistics'))

const groups = [
    { label: '', items: [['chat', 'Чат', MessageCircle]] },
    {
        label: 'Рынок',
        items: [
            ['trades', 'Сделки', ChartNoAxesCombined],
            ['signals', 'Сигналы', Radio],
            ['favorites', 'Избранное', Star],
            ['news', 'Новости', Newspaper],
        ],
    },
    {
        label: 'Контент',
        items: [
            ['editor', 'Конструктор', PenLine],
            ['studio', 'Atlas Studio', Clapperboard],
            ['courses', 'Курсы', BookOpen],
            ['automations', 'Автоматизации', Workflow],
        ],
    },
    {
        label: 'Личное',
        items: [
            ['statistics', 'Статистика', Activity],
            ['notes', 'Дневник и заметки', NotebookPen],
            ['settings', 'Настройки', Settings],
        ],
    },
] as const
const items = groups.flatMap((g) => [...g.items])
const pinned = ['chat', 'trades', 'news', 'studio']
const shortcut = /Mac|iPad|iPhone/.test(navigator.platform) ? '⌘ K' : 'Ctrl K'
const aliases: Record<string, string> = {
    settings: 'профиль аккаунт',
    chat: 'ассистент диалог',
    news: 'лента',
    studio: 'студия видео shorts ролик',
    editor: 'посты публикации',
    trades: 'терминал позиции walt pnl',
    favorites: 'избранное рынок',
    courses: 'библиотека уроки обучение',
    automations: 'правила расписание',
}
const destinations = [
    ...items.map(([path, title, icon]) => ({ path, title, icon, keywords: aliases[path] || '' })),
    { path: 'editor/new', title: 'Новый пост', icon: PenLine, keywords: 'написать создать публикацию' },
    { path: 'studio/new', title: 'Новый ролик', icon: Clapperboard, keywords: 'видео создать смонтировать' },
    { path: 'settings/ai', title: 'Модели и ключ Tooken Club', icon: Settings, keywords: 'ии нейросеть' },
    {
        path: 'settings/features',
        title: 'Функции',
        icon: Settings,
        keywords: 'новости уведомления торговля публикации маржа',
    },
    {
        path: 'settings/integrations',
        title: 'Сервисы',
        icon: Settings,
        keywords: 'интеграции подключения токены walt github trello notion google figma youtube threads',
    },
    { path: 'settings/system', title: 'Система', icon: Settings, keywords: 'статус сервер процессы' },
    { path: 'statistics/goals', title: 'Финансовые цели', icon: Activity, keywords: 'капитал' },
    { path: 'statistics/expenses', title: 'Расходы на ИИ', icon: Activity, keywords: 'стоимость' },
]

function SearchPanel({ close }: { close: () => void }) {
    const [query, filter] = useState('')
    const [index, select] = useState(0)
    const input = useRef<HTMLInputElement>(null)
    const pointer = useRef(false)
    const normalize = (text: string) => text.toLowerCase().replaceAll('ё', 'е')
    const terms = normalize(query).trim().split(/\s+/)
    const matches = destinations.filter(({ title, keywords }) =>
        terms.every((t) => normalize(title + ' ' + keywords).includes(t)),
    )
    const active = matches[index]
    useEffect(() => {
        input.current?.focus()
    }, [])
    useEffect(() => {
        if (pointer.current) return
        document.getElementById('match-' + index)?.scrollIntoView({ block: 'nearest' })
    }, [index, query])
    function visit(path: string) {
        close()
        go(path)
    }
    return (
        <Modal label="Найти раздел" close={close} style="search-modal">
            <input
                ref={input}
                placeholder="Раздел или действие"
                aria-label="Название раздела"
                role="combobox"
                aria-autocomplete="list"
                aria-expanded="true"
                aria-controls="sections"
                aria-activedescendant={active ? 'match-' + index : undefined}
                value={query}
                onChange={(e) => {
                    pointer.current = false
                    filter(e.target.value)
                    select(0)
                }}
                onKeyDown={(e) => {
                    if (!active || e.nativeEvent.isComposing) return
                    if (e.key === 'Enter') {
                        e.preventDefault()
                        visit(active.path)
                    }
                    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
                        e.preventDefault()
                        pointer.current = false
                        select((index + (e.key === 'ArrowDown' ? 1 : -1) + matches.length) % matches.length)
                    }
                }}
            />
            <div className="matches" id="sections" role="listbox" aria-label="Разделы">
                {matches.map(({ path, title, icon: Icon }, i) => (
                    <button
                        id={'match-' + i}
                        key={path}
                        tabIndex={-1}
                        role="option"
                        aria-selected={i === index}
                        onPointerMove={(e) => {
                            if (e.pointerType === 'mouse' && i !== index) {
                                pointer.current = true
                                select(i)
                            }
                        }}
                        onClick={() => visit(path)}
                    >
                        <Icon size={18} />
                        {title}
                        {i === index && <CornerDownLeft size={15} />}
                    </button>
                ))}
            </div>
            {!matches.length && (
                <p className="empty" role="status">
                    Такого раздела нет
                </p>
            )}
        </Modal>
    )
}
function route() {
    const hash = location.hash.match(/^#\/([a-z]+)(?:\/([A-Za-z0-9_/-]{1,120}))?$/)
    if (hash && items.some(([key]) => key === hash[1])) return { page: hash[1], param: hash[2] || '' }
    return { page: 'chat', param: '' }
}
function Brand() {
    return (
        <span className="brand">
            <img className="wordmark" src="/atlas-wordmark.svg" alt="Atlas" width="98" height="15" />
        </span>
    )
}
interface Notice {
    id: number
    kind: string
    summary: string
    created_at: string
    read_at: string | null
    target: string
}
type Inbox = { items: Notice[]; unread_count: number }
const noticeKinds: Record<string, string> = {
    signal: 'Сигнал',
    news: 'Новость',
    review: 'Проверка',
    publication: 'Публикация',
    material: 'Материал',
    trade: 'Заявка',
    market: 'Рынок',
    studio: 'Studio',
    course: 'Курс',
}
type Popup = { name: 'search' | 'nav' | 'notices'; hash: string }

function Workspace({ profile, setProfile }: { profile: Profile; setProfile: (p: Profile | null) => void }) {
    const [{ page, param }, setRoute] = useState(route)
    const [collapsed, toggle] = useState(() => {
        try {
            return localStorage.getItem('atlas.sidebar') === 'compact'
        } catch {
            return false
        }
    })
    function resizeMenu() {
        toggle(!collapsed)
        try {
            localStorage.setItem('atlas.sidebar', collapsed ? 'full' : 'compact')
        } catch {
            /* Optional preference. */
        }
    }
    const [overlay, setOverlay] = useState<Popup>()
    const popup = overlay?.name
    const [draft, update] = useState<ChatDraft>(() => ({ text: '', key: uid() }))
    const notices = useData<Inbox>('/notifications?summary=1', 45000)
    const entries = notices.data?.items
    const unread = notices.data?.unread_count ?? 0
    const [markingAll, setMarkingAll] = useState(false)
    const [readError, setReadError] = useState('')
    const main = useRef<HTMLElement>(null)
    const [online, connect] = useState(navigator.onLine)
    const open = (name: Popup['name']) => setOverlay({ name, hash: location.hash })
    const close = () => setOverlay(undefined)
    useEffect(() => {
        function navigate() {
            const hash = location.hash
            setRoute(route())
            // Ctrl+K can reopen search on the new URL before its hashchange event arrives.
            setOverlay((current) => (current?.hash === hash ? current : undefined))
            main.current?.scrollTo(0, 0)
        }
        function command(e: KeyboardEvent) {
            if (
                (e.ctrlKey || e.metaKey) &&
                (e.code === 'KeyK' || e.key.toLowerCase() === 'k') &&
                !document.querySelector('dialog[open]')
            ) {
                e.preventDefault()
                open('search')
            }
        }
        const change = () => connect(navigator.onLine)
        window.addEventListener('hashchange', navigate)
        window.addEventListener('keydown', command)
        window.addEventListener('online', change)
        window.addEventListener('offline', change)
        return () => {
            window.removeEventListener('hashchange', navigate)
            window.removeEventListener('keydown', command)
            window.removeEventListener('online', change)
            window.removeEventListener('offline', change)
        }
    }, [])
    const label = items.find(([key]) => key === page)![1]
    const subpage = !!param && !(page === 'editor' && param === 'new')
    function back() {
        const dialog = document.querySelector<HTMLDialogElement>('dialog[open]')
        if (dialog) {
            dialog.dispatchEvent(new Event('cancel', { cancelable: true }))
            return
        }
        if (popup) close()
        else go(subpage ? page : 'chat')
    }
    useEffect(() => {
        document.title = label + ' - Atlas Investing'
        const button = mini?.BackButton
        if (!button || !mini?.isVersionAtLeast?.('6.1')) return
        if (page !== 'chat' || popup) button.show()
        else button.hide()
        button.onClick(back)
        return () => button.offClick(back)
    }, [page, param, popup])
    async function logout() {
        if (!(await confirmAction('Выйти из Atlas?', 'При следующем входе понадобится Telegram.', 'Выйти'))) return
        try {
            await post('/auth/logout')
        } catch (e) {
            toast(errorText(e), 'error')
            return
        }
        session('')
        history.replaceState(null, '', '#/chat')
        setProfile(null)
        if (mini) window.dispatchEvent(new Event('atlas-expired'))
    }
    const props: PageProps = { profile, page, param }
    function body() {
        switch (page) {
            case 'chat':
                return <Chat draft={draft} update={update} nickname={profile.nickname} />
            case 'trades':
            case 'signals':
            case 'favorites':
                return <Market {...props} />
            case 'studio':
            case 'courses':
                return <Studio {...props} />
            case 'news':
            case 'editor':
            case 'automations':
                return <Publishing {...props} />
            case 'notes':
                return <Notes />
            case 'statistics':
                return <Statistics {...props} />
            case 'settings':
                return <Preferences {...props} update={setProfile} logout={logout} />
        }
    }
    function navigation() {
        return (
            <nav aria-label="Разделы">
                {groups.map((group) => (
                    <div key={group.label}>
                        {group.label && <p className="eyebrow">{group.label}</p>}
                        {group.items.map(([key, title, Icon]) => (
                            <a
                                href={'#/' + key}
                                aria-label={title}
                                aria-current={page === key ? 'page' : undefined}
                                key={key}
                                onClick={close}
                            >
                                <Icon size={18} />
                                <span>{title}</span>
                            </a>
                        ))}
                    </div>
                ))}
            </nav>
        )
    }
    async function readAll() {
        const head = entries?.[0]
        if (!head || !unread || markingAll || notices.loading) return
        setMarkingAll(true)
        setReadError('')
        try {
            await post('/notifications/read-all', { through_id: head.id })
            notices.reload()
        } catch (e) {
            setReadError(errorText(e))
        } finally {
            setMarkingAll(false)
        }
    }
    async function view(n: Notice) {
        setReadError('')
        if (!n.read_at) {
            try {
                await post('/notifications/read', { id: n.id })
                notices.reload()
            } catch (e) {
                setReadError(errorText(e))
                return
            }
        }
        const to = target(n.target)
        if (to) {
            close()
            go(to)
        } else if (n.read_at) close()
    }

    return (
        <div className={'workspace' + (collapsed ? ' collapsed' : '')}>
            <aside className="sidebar">
                <div className="sidebar-brand">
                    <a href="#/chat" aria-label="Atlas">
                        <Brand />
                    </a>
                    <button
                        className="icon-btn sidebar-search"
                        title={'Найти раздел - ' + shortcut}
                        aria-label="Найти раздел"
                        aria-keyshortcuts="Control+k Meta+k"
                        onClick={() => open('search')}
                    >
                        <Search size={18} />
                    </button>
                    <button
                        className="icon-btn"
                        onClick={resizeMenu}
                        aria-label={collapsed ? 'Развернуть меню' : 'Свернуть меню'}
                        title={collapsed ? 'Развернуть меню' : 'Свернуть меню'}
                        aria-expanded={!collapsed}
                    >
                        <PanelLeft size={18} />
                    </button>
                </div>
                {navigation()}
                <button className="account" aria-label="Профиль" onClick={() => go('settings', 'profile')}>
                    <Avatar profile={profile} />
                    <span>
                        <b>{profile.nickname || profile.username || 'Профиль'}</b>
                        {profile.username && <small>@{profile.username}</small>}
                    </span>
                    <ChevronRight size={16} />
                </button>
            </aside>
            <div className="content">
                <header className="top">
                    {subpage ? (
                        <button aria-label={'Назад - ' + label} className="mobile back" onClick={back}>
                            <ArrowLeft size={20} />
                            <span>{label}</span>
                        </button>
                    ) : (
                        <>
                            <button aria-label="Меню" className="icon-btn mobile menu" onClick={() => open('nav')}>
                                <Menu size={21} />
                            </button>
                            <strong className="mobile">
                                <Brand />
                            </strong>
                        </>
                    )}
                    <button
                        className="icon-btn find"
                        aria-label="Найти раздел"
                        aria-keyshortcuts="Control+k Meta+k"
                        onClick={() => open('search')}
                    >
                        <Search size={18} />
                        <span className="desktop">Поиск</span>
                        <kbd>{shortcut}</kbd>
                    </button>
                    <div className="spacer" />
                    {!online && <WifiOff size={17} className="negative" aria-label="Нет сети" />}
                    {profile.demo && (
                        <span className="demo" title="Тестовые данные. Внешние действия отключены.">
                            Демо
                        </span>
                    )}
                    <ThemeSwitch />
                    <button
                        className="icon-btn bell"
                        aria-label="Уведомления"
                        title={unread ? 'Непрочитанных уведомлений: ' + unread : 'Уведомления'}
                        onClick={() => {
                            open('notices')
                            setReadError('')
                            notices.reload()
                        }}
                    >
                        <Bell size={20} />
                        {unread > 0 && <i />}
                    </button>
                    <button className="mobile" onClick={() => go('settings', 'profile')} aria-label="Профиль">
                        <Avatar profile={profile} />
                    </button>
                </header>
                <main className={page === 'chat' ? 'chat-main' : 'section-main'} ref={main}>
                    <div className={page === 'chat' ? 'chat-main' : 'page'} key={page}>
                        <Boundary key={page}>
                            <Suspense fallback={<Loading />}>{body()}</Suspense>
                        </Boundary>
                    </div>
                </main>
                <nav className="dock" aria-label="Быстрый доступ">
                    {items
                        .filter(([key]) => pinned.includes(key))
                        .map(([key, title, Icon]) => (
                            <a key={key} href={'#/' + key} aria-current={page === key ? 'page' : undefined}>
                                <Icon size={21} />
                                {key === 'chat' ? 'Чат' : key === 'studio' ? 'Studio' : title}
                            </a>
                        ))}
                    <button onClick={() => open('nav')} aria-current={!pinned.includes(page) ? 'page' : undefined}>
                        <Ellipsis size={21} />
                        Ещё
                    </button>
                </nav>
            </div>
            {popup === 'nav' && (
                <Modal label="Все разделы" close={close} style="drawer">
                    {navigation()}
                </Modal>
            )}
            {popup === 'search' && <SearchPanel close={close} />}
            {popup === 'notices' && (
                <Modal label="Уведомления" close={close} style="right-modal">
                    {notices.error && <Problem text={notices.error} retry={notices.reload} />}
                    {!notices.data && notices.loading && <Loading />}
                    {entries?.length === 0 && <div className="empty">Новых событий пока нет</div>}
                    {!!entries?.length && (
                        <div className="between">
                            <span className="small muted" role="status">
                                {unread ? 'Новые - ' + unread : 'Все прочитаны'}
                            </span>
                            <button
                                type="button"
                                className="btn compact"
                                disabled={!unread || markingAll || notices.loading}
                                aria-busy={markingAll}
                                onClick={() => void readAll()}
                            >
                                <CheckCheck size={16} aria-hidden />
                                Прочитать все
                            </button>
                        </div>
                    )}
                    {readError && (
                        <div className="error" role="alert">
                            {readError}
                        </div>
                    )}
                    <div className="events">
                        {entries?.map((n) => (
                            <button
                                key={n.id}
                                onClick={() => void view(n)}
                                className={n.read_at ? '' : 'unread'}
                                disabled={!!n.read_at && !target(n.target)}
                            >
                                <span className="between small">
                                    <b>{noticeKinds[n.kind] || 'Atlas'}</b>
                                    <time dateTime={n.created_at}>{date(n.created_at)}</time>
                                </span>
                                {n.summary}
                            </button>
                        ))}
                    </div>
                </Modal>
            )}
        </div>
    )
}

function App() {
    const [profile, set] = useState<Profile | null>(null)
    const [problem, fail] = useState('')
    const [busy, working] = useState(true)
    function start() {
        working(true)
        fail('')
        boot()
            .then(set)
            .catch((e) =>
                fail(
                    mini && e.status && e.status < 500
                        ? 'Не удалось подтвердить вход. Закройте Mini App и откройте его заново из Telegram.'
                        : errorText(e),
                ),
            )
            .finally(() => working(false))
    }
    useEffect(() => {
        start()
        const expire = () => {
            set(null)
            fail(mini ? 'Сессия завершена. Закройте и заново откройте Mini App.' : '')
        }
        window.addEventListener('atlas-expired', expire)
        return () => window.removeEventListener('atlas-expired', expire)
    }, [])
    if (busy) return <Loading />
    return profile ? (
        <Workspace profile={profile} setProfile={set} />
    ) : (
        <Login accept={set} problem={problem} retry={start} />
    )
}

createRoot(document.getElementById('root')!).render(
    <Boundary>
        <App />
        <Overlays />
    </Boundary>,
)
