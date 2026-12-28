import { useEffect, useId, useRef, useState, type FormEvent, type ReactNode } from 'react'
import {
    Activity,
    ArrowDownRight,
    ArrowLeft,
    ArrowRight,
    ArrowUpRight,
    BadgeCheck,
    CandlestickChart,
    ChevronDown,
    ChevronRight,
    Clock3,
    ExternalLink,
    FilePenLine,
    Newspaper,
    Radio,
    LoaderCircle,
    Search,
    ShieldCheck,
    Star,
    Wallet,
} from 'lucide-react'
import {
    ApiError,
    confirmAction,
    date,
    errorText,
    get,
    go,
    post,
    toast,
    uid,
    useData,
    type PageProps,
} from './shared'
import './market.css'

type Side = 'long' | 'short'
type Candle = [number, number, number, number, number, number | null]
type Items<T> = { items: T[] }
type Access = {
    state: 'disconnected' | 'connecting' | 'consent' | 'connected' | 'failed'
    login_url?: string | null
    trade: boolean
    error: string | null
    demo: boolean
    checked_at: string | null
    refreshed_at: string | null
}
type Contract = {
    symbol: string
    quote: { price?: string; rate?: string; funding_rate?: string; max_leverage?: number | string }
    observed_at: string
    scanned_at: string | null
    favorite: boolean
    error: string | null
}
type Catalog = Items<Contract> & Pick<Access, 'state' | 'demo'> & { updated_at: string | null }
type MarketNews = {
    id: string
    title: string
    summary: string
    url: string
    image_url?: string
    published_at: string
}
type Snapshot = {
    candles: Candle[]
    instrument: { step_units: number }
    closed_ms: number | null
    observed_ms: number
}
type Setup = {
    pattern: 'breakout' | 'engulfing_breakout' | 'retest' | 'none'
    level: number
    structure: 'up' | 'down' | 'mixed'
    body_bps: number
    close_bps: number
    range_atr_bps: number
    volume_bps: number | null
    fresh: boolean
}
type Report = {
    symbol: string
    snapshot: Snapshot
    decision: {
        version: number
        status: 'candidate' | 'no_signal' | 'insufficient_data'
        reason?: string
        setup?: Setup | null
        levels?: {
            entry: number
            stop: number
            target: number
            side: Side
            risk_ticks: number
            cost_ticks: number
        }
        indicators?: { rsi_bps: number; ema12: number; ema26: number; atr: number } | null
    }
    demo: boolean
    source: string
    summary: string
    risk: string
    invalidation: string
    commentary?: string
}
type Asset = Contract & {
    stale: boolean
    analysis: Report | null
    cache_hit: boolean
    news: MarketNews[]
}
type Signal = {
    id: string
    symbol: string
    created_at: string
    expires_at: string
    expired: boolean
    data: Report
}
type Proposal = {
    request_id: string
    symbol: string
    side: Side
    amount: string
    leverage: number
    take_profit: string
    stop_loss: string
}
type Review = {
    summary: string | Record<string, unknown>
    check: {
        arguments: {
            price: string
            margin: string
            takeProfit: string
            stopLoss: string
            leverage: number
            side: Side
        }
        contract: { contract_name?: string; name?: string }
        available_usdt?: string
        risk_budget_usdc?: string
        ratio?: string
        fee_estimate_usdc: string
        loss_at_stop_usdc: string
    }
    checks_passed: boolean
    liquidation_price?: string
    expires_at_ms: number
    demo: boolean
    warnings: string[]
}
type Position = {
    id?: string
    contract_name: string
    status: string
    side: Side
    avg_entry_price?: string
    value_base?: string
    notional_quote?: string
    funding_paid_quote?: string
    auto_close?: Record<'take_profit' | 'stop_loss', { trigger_price?: string; status?: string } | undefined>
}
type Order = {
    order_id?: string
    position_id?: string
    status?: string
    category?: string
    side?: Side
    filled_price?: string
    filled_base_amount?: string
    total_fee_charged?: string
    pnl_quote?: string
}
type Trade = {
    id: string
    request_id: string
    state: string
    proposal: Proposal
    demo: boolean
    review: Review | null
    created_at: string
    expires_at: string
    confirmed_at: string | null
    submitted_at: string | null
    checked_at: string | null
    receipt: { order?: Order; position?: Position } | null
    protection: boolean | null
    order_id: string | null
}
type Account = {
    accounts: {
        currency?: string
        asset?: string
        available_balance?: string
        available?: string
        balance?: string
    }[]
    positions: Position[]
    day_results: { net_result_quote?: string; net_pnl_quote?: string }
    orders_by_contract: { symbol: string; orders: Order[]; checked_at: string }[]
    observed_at: string
    history_available: boolean
}
type Performance = {
    open: number
    closed: number
    positive: number
    negative: number
    unknown: number
    known_net: string | null
    currency: string
    daily: { day: string; trades: number; wins: number; known_net: string | null }[]
    positions: {
        position_id: string | null
        symbol: string
        side: Side
        status: string
        day: string | null
        fees: string | null
        gross: string | null
        funding: string | null
        net: string | null
    }[]
    repeated_losses: { symbol: string; side: Side; losses: number }[]
}

const sideName = (side?: Side) => (side === 'long' ? 'Лонг' : side === 'short' ? 'Шорт' : '—')
const quote = (asset: Contract) => asset.quote.rate ?? asset.quote.price
const numberText = (value?: string | null) => {
    if (value == null || value === '') return '—'
    const [whole, fraction] = String(value).split('.')
    const tail = fraction?.replace(/0+$/, '')
    return whole.replace(/\B(?=(\d{3})+(?!\d))/g, ' ') + (tail ? ',' + tail : '')
}
const signed = (value?: string | null) =>
    value && !value.startsWith('-') && /[1-9]/.test(value) ? '+' + numberText(value) : numberText(value)
const tone = (value?: string | null) =>
    !value || !/[1-9]/.test(value) ? '' : value.startsWith('-') ? 'mk-down' : 'mk-up'
const direction = (side: Side) => (side === 'long' ? 'mk-up' : 'mk-down')

// Only chart coordinates use floating-point ratios. Labels and prices keep the exact tick scale.
function tickPrice(ticks: number, snapshot: Snapshot, decimals = 8) {
    const scale = snapshot.instrument.step_units
    if (!Number.isSafeInteger(ticks) || !Number.isSafeInteger(scale)) return '—'
    const digits = (BigInt(ticks) * BigInt(scale)).toString().padStart(decimals + 1, '0')
    return numberText(digits.slice(0, -decimals) + '.' + digits.slice(-decimals))
}

function decimalUnits(value?: string) {
    if (!value || !/^\d{1,12}([.,]\d{1,8})?$/.test(value)) return null
    const [integer, fraction = ''] = value.split(/[.,]/)
    return BigInt(integer + fraction.padEnd(8, '0'))
}

function shortTime(stamp: number, full = false) {
    return new Date(stamp).toLocaleString('ru-RU', {
        day: '2-digit',
        month: full ? 'short' : '2-digit',
        hour: '2-digit',
        minute: '2-digit',
    })
}

function Sparkline({ snapshot }: { snapshot: Snapshot }) {
    const id = useId()
    const rows = snapshot.candles.slice(-36)
    if (rows.length < 2) return null
    const values = rows.map((row) => row[4])
    const low = Math.min(...values)
    const span = Math.max(...values) - low
    const path = values
        .map(
            (value, i) =>
                `${i === 0 ? 'M' : 'L'}${(i * 160) / (values.length - 1)} ${span ? 42 - (36 * (value - low)) / span : 24}`,
        )
        .join(' ')
    return (
        <svg className="mk-spark" viewBox="0 0 160 50" preserveAspectRatio="none" aria-hidden="true">
            <defs>
                <linearGradient id={id} x1="0" x2="0" y1="0" y2="1">
                    <stop stopColor="currentColor" stopOpacity=".23" />
                    <stop offset="1" stopColor="currentColor" stopOpacity="0" />
                </linearGradient>
            </defs>
            <path d={path + ' L160 50 H0 Z'} fill={`url(#${id})`} />
            <path
                d={path}
                fill="none"
                stroke="currentColor"
                strokeWidth="1.7"
                strokeLinejoin="round"
                vectorEffect="non-scaling-stroke"
            />
        </svg>
    )
}

function PriceChart({ report }: { report: Report }) {
    const { snapshot, symbol, decision } = report
    const setup = decision.setup
    const [length, setLength] = useState(24)
    const [index, setIndex] = useState<number | null>(null)
    const [width, setWidth] = useState(580)
    const container = useRef<HTMLDivElement>(null)
    const rows = snapshot.candles.slice(-length)
    useEffect(() => {
        if (!container.current) return
        const resize = new ResizeObserver((entries) =>
            setWidth(Math.max(210, Math.floor(entries[0].contentRect.width))),
        )
        resize.observe(container.current)
        return () => resize.disconnect()
    }, [])
    if (!rows.length) return <p className="mk-hint">Ещё нет закрытых свечей.</p>
    const last = rows.length - 1
    const selected = Math.min(index ?? last, last)
    const [time, open, high, low, close] = rows[selected]
    const max = Math.max(...rows.map((row) => row[2]))
    const min = Math.min(...rows.map((row) => row[3]))
    // Keep the pivot from this exact snapshot when zooming or viewing the archive.
    const pivot =
        setup && setup.pattern !== 'none' && setup.level > 0 && setup.level >= min && setup.level <= max
            ? setup.level
            : null
    const height = width < 430 ? 180 : 225
    const plot = width - Math.max(66, tickPrice(max, snapshot).length * 7 + 12)
    const step = plot / rows.length
    const x = (i: number) => step * (i + 0.5)
    const y = (value: number) => (max === min ? height / 2 : 13 + ((max - value) * (height - 26)) / (max - min))
    const price = (value: number) => tickPrice(value, snapshot)
    const ranges = [24, 72].filter((n) => n < snapshot.candles.length).concat(snapshot.candles.length)
    return (
        <div ref={container} className="mk-chart">
            <div className="mk-row">
                <span className="mk-hint">Свечи за час - USDC</span>
                <div className="mk-segment" role="group" aria-label="Период графика">
                    {ranges.map((n) => (
                        <button
                            key={n}
                            type="button"
                            aria-pressed={Math.min(length, snapshot.candles.length) === n}
                            onClick={() => {
                                setLength(n)
                                setIndex(null)
                            }}
                        >
                            {n === 24 ? '1 д' : n === 72 ? '3 д' : 'Всё'}
                        </button>
                    ))}
                </div>
            </div>
            <svg
                viewBox={`0 0 ${width} ${height + 24}`}
                width="100%"
                role="slider"
                tabIndex={0}
                aria-label={`Часовые свечи ${symbol}`}
                aria-valuemin={1}
                aria-valuemax={rows.length}
                aria-valuenow={selected + 1}
                aria-valuetext={`${shortTime(time, true)}, открытие ${price(open)}, максимум ${price(high)}, минимум ${price(low)}, закрытие ${price(close)}`}
                onPointerMove={(event) => {
                    const pos = event.clientX - event.currentTarget.getBoundingClientRect().left
                    setIndex(Math.max(0, Math.min(last, Math.floor(pos / step))))
                }}
                onPointerLeave={() => setIndex(null)}
                onBlur={() => setIndex(null)}
                onKeyDown={(e) => {
                    if (['ArrowLeft', 'ArrowDown', 'ArrowRight', 'ArrowUp', 'Home', 'End'].includes(e.key)) {
                        e.preventDefault()
                        if (e.key === 'Home') setIndex(0)
                        else if (e.key === 'End') setIndex(last)
                        else
                            setIndex(
                                Math.max(
                                    0,
                                    Math.min(
                                        last,
                                        selected + (['ArrowRight', 'ArrowUp'].includes(e.key) ? 1 : -1),
                                    ),
                                ),
                            )
                    }
                }}
            >
                {Array.from(new Set([0, 0.25, 0.5, 0.75, 1].map((n) => Math.round(min + n * (max - min))))).map(
                    (v) => (
                        <g key={v}>
                            <line
                                x1="0"
                                y1={y(v)}
                                x2={plot}
                                y2={y(v)}
                                stroke="currentColor"
                                strokeOpacity=".2"
                                strokeDasharray="3 4"
                            />
                            <text x={width - 1} textAnchor="end" y={y(v) + 4}>
                                {price(v)}
                            </text>
                        </g>
                    ),
                )}
                {rows.map((row, i) => (
                    <g key={row[0]} className={row[1] > row[4] ? 'mk-down' : 'mk-up'}>
                        <line x1={x(i)} x2={x(i)} y1={y(row[2])} y2={y(row[3])} stroke="currentColor" />
                        <rect
                            x={x(i) - step * 0.31}
                            y={Math.min(y(row[1]), y(row[4]))}
                            height={Math.max(1.3, Math.abs(y(row[1]) - y(row[4])))}
                            width={step * 0.62}
                            rx={Math.min(1.4, step * 0.12)}
                            fill="currentColor"
                        />
                    </g>
                ))}
                {pivot !== null && (
                    <line
                        x1="0"
                        x2={plot}
                        y1={y(pivot)}
                        y2={y(pivot)}
                        stroke="var(--amber)"
                        strokeWidth="1.5"
                        strokeDasharray="5 4"
                    />
                )}
                {index !== null && (
                    <line
                        x1={x(selected)}
                        x2={x(selected)}
                        y1="0"
                        y2={height}
                        stroke="currentColor"
                        strokeDasharray="2 3"
                    />
                )}
                <text x="0" y={height + 16}>
                    {shortTime(rows[0][0])}
                </text>
                <text x={width} y={height + 16} textAnchor="end">
                    {shortTime(rows[last][0])}
                </text>
            </svg>
            {pivot !== null && (
                <span className="mk-pivot">
                    {setup?.pattern === 'retest' ? 'Уровень повторного теста' : 'Уровень пробоя'} {price(pivot)}{' '}
                    USDC
                </span>
            )}
            <div className="mk-quote-line">
                <span>{shortTime(time, true)}</span>
                <span>
                    Откр. <b>{price(open)}</b>
                </span>
                <span>
                    Макс. <b>{price(high)}</b>
                </span>
                <span>
                    Мин. <b>{price(low)}</b>
                </span>
                <span>
                    Закр. <b className={open > close ? 'mk-down' : 'mk-up'}>{price(close)}</b>
                </span>
            </div>
        </div>
    )
}

function message(error: unknown) {
    const hints: Record<string, string> = {
        trading_disabled: 'Включите сделки в разделе «Настройки → Функции».',
        already_connected: 'Подключение уже есть. Проверьте его состояние.',
        unknown_contract: 'Этого контракта больше нет в каталоге Walt.',
        snapshot_changed: 'Данные меняются. Следующий снимок появится автоматически.',
        analysis_busy: 'Анализ уже выполняется. Повторите запрос через полминуты.',
        analysis_unavailable: 'Не удалось получить анализ. Проверьте модель для аналитики в настройках.',
        invalid_order: 'Проверьте контракт и направление.',
        preview_unavailable: 'Новый предпросмотр недоступен. Проверьте активные заявки и подключение Walt.',
        review_required: 'Подтверждение не принято. Проверьте актуальный статус заявки.',
        cannot_cancel: 'Заявку уже нельзя отменить. Проверьте её статус.',
    }
    return (error instanceof ApiError && hints[error.code]) || errorText(error)
}

function safeLink(url?: string | null, walt = false) {
    try {
        const link = new URL(url || '')
        if (link.protocol !== 'https:' || link.username || link.password) return undefined
        if (walt && link.origin !== 'https://wallettg.net') return undefined
        return link.href
    } catch {
        return undefined
    }
}

function Loading({ children = 'Обновляем данные…' }: { children?: ReactNode }) {
    return (
        <div className="mk-loading" role="status" aria-busy="true">
            <LoaderCircle size={17} />
            {children}
        </div>
    )
}

function Problem({ error, reload }: { error: string; reload: () => void }) {
    return (
        <div role="alert" className="mk-row error">
            <span>{error}</span>
            <button className="btn compact" onClick={reload}>
                Повторить
            </button>
        </div>
    )
}

function WaltIssue() {
    return (
        <div className="mk-row mk-issue" role="alert">
            <p>Walt не передал обзор рынка. Проверьте время котировок.</p>
            <button className="btn compact" onClick={() => go('settings', 'integrations')}>
                Настройки Walt <ArrowRight size={14} />
            </button>
        </div>
    )
}

function EmptyMarket({ icon: Icon, title, children }: { icon: typeof Star; title: string; children?: ReactNode }) {
    return (
        <div className="mk-empty">
            <Icon size={24} strokeWidth={1.6} aria-hidden />
            <h2>{title}</h2>
            {children}
        </div>
    )
}

function Back({ page, children }: { page: string; children: ReactNode }) {
    return (
        <button className="mk-back desktop-back" onClick={() => go(page)}>
            <ArrowLeft size={17} />
            {children}
        </button>
    )
}

function ConnectPanel({
    access,
    reload,
    compact = false,
    startWithRead = false,
}: {
    access: Access
    reload: () => void
    compact?: boolean
    startWithRead?: boolean
}) {
    const preferences = useData<{ trading: boolean }>('/settings')
    const [busy, setBusy] = useState(false)
    const [checking, setChecking] = useState<number>()
    const connected = access.state === 'connected'
    const pending = access.state === 'connecting' || access.state === 'consent'
    const href = safeLink(access.login_url, true)
    const state = access.trade ? 'С торговлей' : 'Только чтение'

    useEffect(() => {
        if (!checking) return
        if (checking !== Date.parse(access.checked_at ?? '') || !connected) {
            setChecking(undefined)
            if (connected)
                toast(access.error ? 'Walt не ответил' : 'Доступ к Walt проверен', access.error ? 'error' : 'ok')
            return
        }
        const timer = setTimeout(() => {
            setChecking(undefined)
            toast('Проверка ещё идёт. Статус появится автоматически.', 'error')
        }, 35000)
        return () => clearTimeout(timer)
    }, [checking, access.checked_at, access.error, connected])

    async function change(action: 'connect' | 'check' | 'disconnect', trade = false) {
        if (busy) return
        setBusy(true)
        try {
            if (
                trade &&
                !(await confirmAction(
                    'Запросить торговый доступ?',
                    'Walt запросит доступ к торговле на выбранном счёте. Перед отправкой каждой заявки Atlas покажет расчёт и запросит ваше подтверждение.',
                    'Запросить доступ',
                ))
            )
                return
            if (
                action === 'disconnect' &&
                !(await confirmAction(
                    'Отключить Walt?',
                    'Atlas отменит неотправленные заявки. Открытые позиции останутся в Walt. Удалите разрешение в самом Walt, чтобы полностью отозвать доступ.',
                    'Отключить',
                ))
            )
                return
            await post('/walt/' + action, action === 'connect' ? { trade } : {})
            if (action === 'check') setChecking(Date.parse(access.checked_at || '') || 1)
            if (action === 'disconnect') toast('Walt отключён в Atlas', 'ok')
        } catch (e) {
            toast(message(e), 'error')
        } finally {
            reload()
            setBusy(false)
        }
    }

    const upgrade = preferences.data?.trading ? (
        <button
            className={startWithRead ? 'btn' : 'btn primary'}
            disabled={busy}
            onClick={() => change('connect', true)}
        >
            {connected ? 'Подключить торговлю' : 'С торговлей'}
        </button>
    ) : !preferences.data && !preferences.error ? (
        <button className="btn" disabled>
            Проверяем доступ…
        </button>
    ) : (
        <button className="btn" onClick={() => go('settings', 'features')}>
            Включить сделки
        </button>
    )
    if (compact) return upgrade
    const readFirst = startWithRead || !preferences.data?.trading
    const read = (
        <button className={readFirst ? 'btn primary' : 'btn'} disabled={busy} onClick={() => change('connect')}>
            Только чтение
        </button>
    )

    return (
        <section className="panel mk-connect">
            <div className="mk-row">
                <div className="row">
                    <span className="mk-emblem">
                        <Wallet size={23} />
                    </span>
                    <div>
                        <h2>Walt</h2>
                        <p className="mk-hint">Бессрочные контракты</p>
                    </div>
                </div>
                {connected && <span className="mk-chip mk-up">{state}</span>}
            </div>
            {connected ? (
                <>
                    <p className="mk-hint">
                        {access.demo ? 'Тестовый счёт' : 'Личный счёт'} - Проверено {date(access.checked_at)}
                    </p>
                    {access.error && (
                        <p className="error" role="alert">
                            Обзор рынка временно недоступен. Проверьте время котировок.
                        </p>
                    )}
                    <div className="row mk-access-tools">
                        {!access.trade && upgrade}
                        <button
                            className="btn compact"
                            disabled={busy || !!checking}
                            onClick={() => change('check')}
                        >
                            <ShieldCheck size={15} />
                            {checking ? 'Проверяем…' : 'Проверить доступ'}
                        </button>
                        <button
                            className="btn compact ghost mk-disconnect"
                            disabled={busy}
                            onClick={() => change('disconnect')}
                        >
                            Отключить
                        </button>
                    </div>
                </>
            ) : pending ? (
                <>
                    {access.state === 'connecting' ? (
                        <Loading>Проверяем доступ в Walt…</Loading>
                    ) : (
                        <p>Выберите счёт в Walt и разрешите доступ.</p>
                    )}
                    <div className="row">
                        {href && (
                            <a className="btn primary" href={href} target="_blank" rel="noopener noreferrer">
                                Открыть Walt <ExternalLink size={16} />
                            </a>
                        )}
                        <button className="btn compact" disabled={busy} onClick={() => change('disconnect')}>
                            Отменить вход
                        </button>
                    </div>
                </>
            ) : (
                <>
                    {access.state === 'failed' && (
                        <p className="error" role="alert">
                            Вход не подтверждён. Повторите подключение в Walt.
                        </p>
                    )}
                    <p className="mk-hint">
                        Для котировок и сигналов достаточно чтения. Торговый доступ позволяет отправлять заявки.
                    </p>
                    <div className="row mk-access">
                        {readFirst ? read : upgrade}
                        {readFirst ? upgrade : read}
                    </div>
                </>
            )}
        </section>
    )
}

export function WaltSettings() {
    const status = useData<Access>('/walt/status', 3500)
    return (
        <div className="mk">
            {status.error ? (
                <Problem {...status} />
            ) : status.data ? (
                <ConnectPanel access={status.data} reload={status.reload} />
            ) : (
                <Loading />
            )}
        </div>
    )
}

function Favorite({ item, reload }: { item: Contract; reload: () => void }) {
    const [busy, setBusy] = useState(false)
    const label = (item.favorite ? 'Удалить из избранного ' : 'Добавить в избранное ') + item.symbol
    async function toggle() {
        setBusy(true)
        try {
            await post('/market/favorite', { symbol: item.symbol, enabled: !item.favorite })
            toast(item.favorite ? 'Удалено из избранного' : 'Добавлено в избранное', 'ok')
        } catch (e) {
            toast(message(e), 'error')
        } finally {
            reload()
            setBusy(false)
        }
    }
    return (
        <button
            type="button"
            className="icon-btn mk-fav"
            title={label}
            aria-label={label}
            aria-pressed={item.favorite}
            disabled={busy}
            onClick={toggle}
        >
            <Star size={19} fill={item.favorite ? 'currentColor' : 'none'} />
        </button>
    )
}

function CatalogView({ terminal = false, unavailable }: { terminal?: boolean; unavailable: boolean }) {
    const catalog = useData<Catalog>('/market/contracts', 12000)
    const [search, setSearch] = useState('')
    const [filter, setFilter] = useState<'all' | 'favorites'>('all')
    const [limit, setLimit] = useState(30)
    const items = catalog.data?.items ?? []
    const favorites = items.filter((item) => item.favorite)
    const query = search.trim().toUpperCase()
    const list = (filter === 'all' ? items : favorites)
        .filter((item) => item.symbol.includes(query))
        .sort((a, b) => Number(b.favorite) - Number(a.favorite))
    return (
        <section className="stack">
            <h1 className="page-title">{terminal ? 'Терминал' : 'Избранное'}</h1>
            <div className="mk-row mk-filters">
                <div className="mk-segment" role="group" aria-label="Контракты">
                    <button aria-pressed={filter === 'all'} onClick={() => setFilter('all')}>
                        Все <span className="mk-count">{items.length}</span>
                    </button>
                    <button aria-pressed={filter === 'favorites'} onClick={() => setFilter('favorites')}>
                        Избранные <span className="mk-count">{favorites.length}</span>
                    </button>
                </div>
                <label className="mk-search">
                    <Search size={17} />
                    <input
                        aria-label="Поиск контракта по тикеру"
                        placeholder="Поиск по тикеру"
                        type="search"
                        value={search}
                        onChange={(event) => {
                            setSearch(event.target.value)
                            setLimit(30)
                        }}
                    />
                </label>
            </div>
            {unavailable && <WaltIssue />}
            {catalog.error && <Problem {...catalog} />}
            {!catalog.data && catalog.loading && <Loading />}
            {catalog.data &&
                !list.length &&
                !catalog.error &&
                (!items.length ? (
                    !unavailable && <EmptyMarket icon={CandlestickChart} title="Контрактов пока нет" />
                ) : query ? (
                    <EmptyMarket icon={Search} title="Контракт не найден">
                        <button className="btn compact" onClick={() => setSearch('')}>
                            Сбросить поиск
                        </button>
                    </EmptyMarket>
                ) : (
                    <EmptyMarket icon={Star} title="В избранном пока пусто">
                        <p className="mk-hint">Отметьте звёздочкой нужные контракты.</p>
                        <button className="btn compact" onClick={() => setFilter('all')}>
                            Все контракты
                        </button>
                    </EmptyMarket>
                ))}
            <div className="mk-catalog">
                {!!list.length && (
                    <div className="mk-catalog-head" aria-hidden>
                        <span>Контракт</span>
                        <span>Цена, USDC</span>
                        <span>Макс. плечо</span>
                        <span>Котировка</span>
                    </div>
                )}
                {list.slice(0, limit).map((item) => (
                    <article key={item.symbol} className="mk-contract">
                        <Favorite item={item} reload={catalog.reload} />
                        <button
                            type="button"
                            className="mk-contract-link"
                            aria-label={`${terminal ? 'Терминал' : 'Открыть'} ${item.symbol}`}
                            aria-describedby={`price-${item.symbol} quote-${item.symbol}`}
                            onClick={() =>
                                terminal ? go('trades', 'asset/' + item.symbol) : go('favorites', item.symbol)
                            }
                        >
                            <span className="mk-name">{item.symbol}</span>
                            <span className="mk-price" id={`price-${item.symbol}`}>
                                {numberText(quote(item))} <small>USDC</small>
                            </span>
                            <span className="mk-leverage">
                                {item.quote.max_leverage ? item.quote.max_leverage + '×' : '—'}
                            </span>
                            <span className="mk-hint" id={`quote-${item.symbol}`}>
                                {Date.parse(item.observed_at) < Date.now() - 90000 && (
                                    <span className="mk-warn">Устарела - </span>
                                )}
                                {date(item.observed_at)}
                                {item.error ? (
                                    <span className="mk-warn"> - Нет свечей</span>
                                ) : (
                                    !item.scanned_at && ' - Ждём свечи'
                                )}
                            </span>
                            <ChevronRight size={17} />
                        </button>
                    </article>
                ))}
            </div>
            {list.length > limit && (
                <button className="btn" onClick={() => setLimit((n) => n + 30)}>
                    Показать ещё <ChevronDown size={16} />
                </button>
            )}
        </section>
    )
}

function Metrics({ rows }: { rows: [string, ReactNode][] }) {
    return (
        <dl className="mk-metrics">
            {rows.map(
                ([name, value]) =>
                    value != null && (
                        <div key={name}>
                            <dt>{name}</dt>
                            <dd>{value}</dd>
                        </div>
                    ),
            )}
        </dl>
    )
}

const patternNames: Record<Setup['pattern'], string> = {
    breakout: 'Пробой уровня',
    engulfing_breakout: 'Пробой с поглощением',
    retest: 'Повторный тест уровня',
    none: 'Нет подтверждения',
}
const structureNames: Record<Setup['structure'], string> = {
    up: 'Восходящая',
    down: 'Нисходящая',
    mixed: 'Смешанная',
}

function SignalChecks({ report }: { report: Report }) {
    const { snapshot, decision } = report
    const { setup, indicators } = decision
    if (!setup && !indicators) return null

    const rows: [string, string][] = []
    if (setup) {
        rows.push(['Структура рынка', structureNames[setup.structure]], ['Паттерн', patternNames[setup.pattern]])
        if (setup.level > 0) {
            rows.push(['Повтор за 3 свечи', setup.fresh ? 'Нет' : 'Да'])
        }
        rows.push(
            ['Тело свечи', numberText(String(setup.body_bps / 100)) + '%'],
            ['Закрытие от минимума', numberText(String(setup.close_bps / 100)) + '%'],
            ['Размах свечи', numberText(String(setup.range_atr_bps / 10000)) + ' ATR'],
            [
                'Объём к среднему за 20 ч',
                setup.volume_bps == null ? 'Нет данных' : numberText(String(setup.volume_bps / 10000)) + '×',
            ],
        )
    }
    if (indicators) {
        rows.push(
            ['EMA 12', tickPrice(indicators.ema12, snapshot, 11)],
            ['EMA 26', tickPrice(indicators.ema26, snapshot, 11)],
            ['RSI 14', numberText(String(indicators.rsi_bps / 100))],
            ['ATR 14', tickPrice(indicators.atr, snapshot, 11)],
        )
    }
    return (
        <details className="mk-check-details">
            <summary>
                {setup ? 'Проверки сигнала' : 'Индикаторы'}
                <ChevronDown size={16} aria-hidden />
            </summary>
            <dl className="mk-checks">
                {rows.map(([name, value]) => (
                    <div key={name}>
                        <dt>{name}</dt>
                        <dd>{value}</dd>
                    </div>
                ))}
            </dl>
        </details>
    )
}

function ReportDetails({
    report,
    signalId,
    analysis = false,
    expired = false,
}: {
    report: Report
    signalId?: string
    analysis?: boolean
    expired?: boolean
}) {
    const { snapshot, decision } = report
    const levels = decision.status === 'candidate' ? decision.levels : undefined
    const heading = {
        candidate: 'Торговая идея',
        no_signal: 'Нет сигнала',
        insufficient_data: 'Недостаточно данных',
    }[decision.status]
    const price = (value: number) => tickPrice(value, snapshot)
    return (
        <section className="panel mk-report">
            <div className="mk-row">
                <h2>{analysis && levels ? 'Анализ' : heading}</h2>
                {expired ? (
                    <span className="mk-chip">В архиве</span>
                ) : (
                    levels && <span className={`mk-chip ${direction(levels.side)}`}>{sideName(levels.side)}</span>
                )}
            </div>
            <p>{report.summary}</p>
            {report.commentary && <p className="mk-commentary">{report.commentary}</p>}
            {levels && (
                <div className="mk-levels">
                    <span>
                        Вход<b>{price(levels.entry)}</b>
                    </span>
                    <span>
                        Цель<b className="mk-up">{price(levels.target)}</b>
                    </span>
                    <span>
                        Стоп<b className="mk-down">{price(levels.stop)}</b>
                    </span>
                </div>
            )}
            {levels && (
                <p className="mk-hint">
                    Цены в USDC. Риск на единицу с учётом расходов — {price(levels.risk_ticks)} USDC.
                </p>
            )}
            <SignalChecks report={report} />
            <p className="mk-hint">
                {report.risk} {levels && <>Условия отмены идеи — {report.invalidation}</>}
            </p>
            <div className="mk-row">
                {safeLink(report.source) && (
                    <a
                        className="mk-link"
                        href={safeLink(report.source)}
                        target="_blank"
                        rel="noopener noreferrer"
                    >
                        Источник данных Walt <ExternalLink size={14} />
                    </a>
                )}
                {signalId && levels && !expired && (
                    <button
                        className="btn compact"
                        onClick={() => go('editor', (analysis ? 'analysis/' : 'signal/') + signalId)}
                    >
                        <FilePenLine size={15} />В конструктор
                    </button>
                )}
            </div>
        </section>
    )
}

function MarketArticles({ articles }: { articles: MarketNews[] }) {
    return (
        <section className="panel mk-report">
            <h2>Связанные новости</h2>
            {!articles.length && <p className="mk-hint">По этому тикеру пока нет новостей.</p>}
            {articles.map((item) => (
                <article className="mk-article" key={item.id}>
                    <div className="mk-row">
                        <span className="mk-hint">{date(item.published_at)}</span>
                        {safeLink(item.url) && (
                            <a
                                className="mk-link"
                                target="_blank"
                                rel="noopener noreferrer"
                                href={safeLink(item.url)}
                            >
                                Источник <ExternalLink size={14} />
                            </a>
                        )}
                    </div>
                    <h3>{item.title}</h3>
                    <p className="mk-hint">{item.summary}</p>
                    <div className="row">
                        <button className="btn compact" onClick={() => go('news', item.id)}>
                            Открыть новость
                        </button>
                        <button className="btn compact ghost" onClick={() => go('editor', 'news/' + item.id)}>
                            В конструктор <ArrowRight size={15} />
                        </button>
                    </div>
                </article>
            ))}
        </section>
    )
}

function AssetActions({ asset, reload }: { asset: Asset; reload: () => void }) {
    type Action = 'signal' | 'analyze' | 'news'
    const [busy, setBusy] = useState<Action | null>(null)
    const [action, setAction] = useState<Action | null>(null)
    const [report, setReport] = useState<Report>()
    const [news, setNews] = useState<MarketNews[]>(asset.news)
    const [error, setError] = useState('')
    const [signal, setSignal] = useState<Signal>()
    // A background scan can invalidate a signal without opening a new chart.
    // Keep the commentary and publication link tied to the original decision.
    const current = asset.analysis
    const replaced =
        current &&
        report &&
        current.snapshot.observed_ms > report.snapshot.observed_ms &&
        (current.snapshot.closed_ms !== report.snapshot.closed_ms ||
            current.decision.version !== report.decision.version ||
            current.decision.status !== report.decision.status ||
            current.decision.reason !== report.decision.reason ||
            current.decision.levels?.side !== report.decision.levels?.side)
    const visibleReport = asset.error ? undefined : replaced ? current : report
    const mounted = useRef(true)
    useEffect(() => {
        mounted.current = true
        return () => {
            mounted.current = false
        }
    }, [])
    async function choose(next: Action) {
        if (busy) return
        setAction(next)
        setReport(undefined)
        setSignal(undefined)
        setBusy(next)
        setError('')
        try {
            if (next === 'news') {
                const feed = await get<Items<MarketNews>>(
                    '/market/news?symbol=' + encodeURIComponent(asset.symbol),
                )
                setNews(feed.items)
                return
            }
            const payload = { symbol: asset.symbol }
            const queued = await post<Report | { status: 'queued' }>('/market/signal', payload)
            let result = 'status' in queued ? undefined : queued
            // Read the scan from the asset endpoint. Do not resubmit a command while waiting.
            for (let attempt = 0; !result && attempt < 12 && mounted.current; attempt++) {
                await new Promise((resolve) => setTimeout(resolve, 2200))
                if (!mounted.current || document.hidden) continue
                const fresh = await get<Asset>('/market/asset?symbol=' + encodeURIComponent(asset.symbol))
                if (!mounted.current || fresh.scanned_at === asset.scanned_at) continue
                if (fresh.error) {
                    reload()
                    return
                }
                if (fresh.analysis) result = fresh.analysis
            }
            if (!mounted.current) return
            if (!result) return setError('Проверка ещё идёт. Дождитесь котировки Walt.')
            const reply =
                next === 'analyze' ? await post<Report | { status: 'queued' }>('/market/analyze', payload) : result
            if ('status' in reply) return setError('Котировка изменилась. Дождитесь завершения проверки.')
            setReport(reply)
            if (reply.decision.status === 'candidate') {
                const recent = await get<Items<Signal>>('/market/signals')
                setSignal(
                    recent.items.find(
                        (s) =>
                            s.symbol === reply.symbol &&
                            !s.expired &&
                            s.data.decision.version === reply.decision.version &&
                            s.data.decision.levels?.side === reply.decision.levels?.side &&
                            s.data.snapshot.closed_ms === reply.snapshot.closed_ms,
                    ),
                )
            }
            reload()
        } catch (e) {
            setError(message(e))
        } finally {
            setBusy(null)
        }
    }
    return (
        <>
            <div className="row mk-actions">
                <button className="btn primary" disabled={!!busy} onClick={() => choose('signal')}>
                    <Radio size={17} />
                    Проверить сигнал
                </button>
                <button className="btn" disabled={!!busy} onClick={() => choose('analyze')}>
                    <Activity size={17} />
                    Анализировать
                </button>
                <button className="btn" disabled={!!busy} onClick={() => choose('news')}>
                    <Newspaper size={17} />
                    Новости
                </button>
                <button className="btn ghost" onClick={() => go('trades', 'asset/' + asset.symbol)}>
                    <CandlestickChart size={17} />
                    Терминал
                </button>
            </div>
            {busy && <Loading>{busy === 'news' ? 'Проверяем новости…' : 'Обновляем котировки…'}</Loading>}
            {error && action && <Problem error={error} reload={() => choose(action)} />}
            {!busy && visibleReport && (
                <ReportDetails
                    report={visibleReport}
                    analysis={!replaced && action === 'analyze'}
                    signalId={replaced ? undefined : signal?.id}
                    expired={!replaced && !!signal && Date.parse(signal.expires_at) <= Date.now()}
                />
            )}
            {(!action || action === 'news') && !busy && <MarketArticles articles={action ? news : asset.news} />}
        </>
    )
}

function SignalBoard({ id, connected }: { id: string; connected: boolean }) {
    const feed = useData<Items<Signal>>('/market/signals' + (id ? '?id=' + encodeURIComponent(id) : ''), 20000)
    const [filter, setFilter] = useState<'all' | 'active' | 'expired'>(connected ? 'active' : 'all')
    const rows = feed.data?.items ?? []
    const active = rows.filter((item) => !item.expired)
    const filtered = filter === 'all' ? rows : filter === 'active' ? active : rows.filter((item) => item.expired)
    const item = rows[0]
    if (id)
        return (
            <>
                <Back page="signals">Все сигналы</Back>
                {feed.error && <Problem {...feed} />}
                {!feed.data && feed.loading && <Loading />}
                {feed.data && !item && <div className="panel empty">Сигнал не найден.</div>}
                {item && (
                    <div className="mk-layout">
                        <section className="panel mk-report">
                            <div className="mk-row">
                                <div className="mk-name">
                                    <h1>{item.symbol}</h1>
                                </div>
                                <span className="mk-hint">{date(item.created_at)}</span>
                            </div>
                            <PriceChart report={item.data} />
                            <p className="mk-hint">
                                {item.expired
                                    ? 'Сигнал больше не активен'
                                    : 'Актуально до ' + date(item.expires_at)}
                            </p>
                            {connected && (
                                <div className="row">
                                    <button className="btn compact" onClick={() => go('favorites', item.symbol)}>
                                        К контракту <ArrowRight size={15} />
                                    </button>
                                    {!item.expired && (
                                        <button
                                            className="btn compact ghost"
                                            onClick={() => go('trades', 'asset/' + item.symbol)}
                                        >
                                            <CandlestickChart size={16} />
                                            Терминал
                                        </button>
                                    )}
                                </div>
                            )}
                        </section>
                        <ReportDetails report={item.data} signalId={item.id} expired={item.expired} />
                    </div>
                )}
            </>
        )
    if (!connected && !rows.length) return feed.error ? <Problem {...feed} /> : null
    return (
        <>
            <div className="mk-row">
                <div>
                    {connected ? <h1 className="page-title">Сигналы</h1> : <h2>История сигналов</h2>}
                    <p className="mk-hint">По закрытым часовым свечам Walt. Прогноз не гарантирует прибыль.</p>
                </div>
                {connected && (
                    <button className="btn" onClick={() => go('favorites')}>
                        Выбрать контракт <ArrowRight size={15} />
                    </button>
                )}
            </div>
            {!!rows.length && (
                <div className="mk-segment mk-signal-filters" role="group" aria-label="Срок действия">
                    <button aria-pressed={filter === 'active'} onClick={() => setFilter('active')}>
                        Активные <span className="mk-count">{active.length}</span>
                    </button>
                    <button aria-pressed={filter === 'all'} onClick={() => setFilter('all')}>
                        Все
                    </button>
                    <button aria-pressed={filter === 'expired'} onClick={() => setFilter('expired')}>
                        Архив
                    </button>
                </div>
            )}
            {feed.error && <Problem {...feed} />}
            {!feed.data && feed.loading && <Loading />}
            {feed.data && !filtered.length && !feed.error && (
                <EmptyMarket
                    icon={Radio}
                    title={filter === 'expired' ? 'В архиве пока нет сигналов' : 'Активных сигналов пока нет'}
                >
                    {!!rows.length && (
                        <button className="btn compact" onClick={() => setFilter('all')}>
                            Все сигналы
                        </button>
                    )}
                </EmptyMarket>
            )}
            <div className="mk-signal-grid">
                {filtered.map((signal) => {
                    const { levels } = signal.data.decision
                    const { snapshot } = signal.data
                    return (
                        <article className="panel mk-report mk-signal" key={signal.id}>
                            <div className="mk-row">
                                <h2 className="mk-name">
                                    <span>
                                        {signal.symbol}
                                        <small>{date(signal.created_at)}</small>
                                    </span>
                                </h2>
                                {levels && (
                                    <span className={`mk-chip ${direction(levels.side)}`}>
                                        {levels.side === 'long' ? (
                                            <ArrowUpRight size={15} />
                                        ) : (
                                            <ArrowDownRight size={15} />
                                        )}
                                        {sideName(levels.side)}
                                    </span>
                                )}
                            </div>
                            {levels && (
                                <div className="mk-row">
                                    <div className="mk-entry">
                                        <span className="mk-hint">Вход, USDC</span>
                                        <b>{tickPrice(levels.entry, snapshot)}</b>
                                    </div>
                                    <div className={direction(levels.side)}>
                                        <Sparkline snapshot={snapshot} />
                                    </div>
                                </div>
                            )}
                            <p>{signal.data.summary}</p>
                            <div className="mk-row">
                                <span className="mk-hint">
                                    <Clock3 size={14} />{' '}
                                    {signal.expired ? 'В архиве' : 'До ' + date(signal.expires_at)}
                                </span>
                                <button
                                    className="mk-link mk-signal-detail"
                                    aria-label={'Подробнее о сигнале ' + signal.symbol}
                                    onClick={() => go('signals', signal.id)}
                                >
                                    Подробнее <ArrowRight size={15} />
                                </button>
                            </div>
                        </article>
                    )
                })}
            </div>
        </>
    )
}

const tradeLabels: Record<string, string> = {
    preparing: 'Подготовка',
    waiting_walt: 'Ожидает решения в Walt',
    review: 'Ждёт подтверждения',
    confirmed: 'Проверяем перед отправкой',
    expired: 'Время истекло',
    changed: 'Параметры изменились',
    cancelled: 'Отменена в Atlas',
    unknown: 'Исход неизвестен',
    pending: 'Проверяем исполнение',
    rejected: 'Отклонена',
    failed: 'Ошибка исполнения',
    canceled: 'Отменена в Walt',
    filled: 'Исполнена',
    partially_filled: 'Исполнена частично',
    processing: 'В обработке',
    processed: 'В обработке',
}
const canCancel = (trade: Trade) => ['preparing', 'waiting_walt', 'review', 'confirmed'].includes(trade.state)
const unresolved = (trade: Trade) => ['unknown', 'pending'].includes(trade.state)
const inProgress = (trade: Trade) => canCancel(trade) || unresolved(trade)
const warnings: Record<string, string> = {
    demo: 'Демонстрационная заявка',
    high_leverage: 'Высокое кредитное плечо',
    liquidation_risk: 'Риск ликвидации',
    slippage: 'Возможно проскальзывание',
}

function TradeStatus({ trade }: { trade: Trade }) {
    const good = ['filled', 'partially_filled'].includes(trade.state)
    return (
        <span className={`mk-chip ${good ? 'mk-up' : unresolved(trade) ? 'mk-warn' : ''}`}>
            {good && <BadgeCheck size={15} />}
            {tradeLabels[trade.state] ?? 'Статус уточняется'}
        </span>
    )
}

function OrderForm({ asset }: { asset: Asset }) {
    const [side, setSide] = useState<Side>('long')
    const [pending, setPending] = useState(false)
    const [error, setError] = useState('')
    const [unknown, setUnknown] = useState(false)
    const requestId = useRef('')
    const symbol = asset.symbol

    async function submit(event: FormEvent) {
        event.preventDefault()
        if (pending || unknown) return
        setError('')
        if (asset.stale || Date.now() - Date.parse(asset.observed_at) > 90000) {
            setError('Дождитесь следующей котировки Walt.')
            return
        }
        setPending(true)
        requestId.current ||= uid()
        try {
            const row = await post<Trade>('/trades/preview', { symbol, side, request_id: requestId.current })
            go('trades', row.id)
        } catch (e) {
            if (!(e instanceof ApiError) || !e.status || e.status >= 500) setUnknown(true)
            else requestId.current = ''
            setError(message(e))
        } finally {
            setPending(false)
        }
    }

    async function recover() {
        setPending(true)
        try {
            const result = await get<Items<Trade>>('/trades?request_id=' + encodeURIComponent(requestId.current))
            if (result.items.length) go('trades', result.items[0].id)
            else {
                setUnknown(false)
                setError('Заявка пока не найдена. Повторите предпросмотр.')
            }
        } catch (e) {
            setError(message(e))
        } finally {
            setPending(false)
        }
    }

    return (
        <form className="panel mk-report mk-order-form" onSubmit={submit}>
            <div className="mk-row">
                <h2>Новая заявка</h2>
                <span className="mk-chip">Рыночная</span>
            </div>
            <fieldset className="mk-fields" disabled={pending || unknown}>
                <div className="mk-segment mk-side" role="group" aria-label="Направление">
                    <button type="button" aria-pressed={side === 'long'} onClick={() => setSide('long')}>
                        <ArrowUpRight size={17} />
                        Лонг
                    </button>
                    <button type="button" aria-pressed={side === 'short'} onClick={() => setSide('short')}>
                        <ArrowDownRight size={17} />
                        Шорт
                    </button>
                </div>
            </fieldset>
            <Metrics
                rows={[
                    ['Плечо', '1×'],
                    ['Риск / цель', '1:3'],
                    ['Маржа', 'Авто'],
                    ['Риск на сделку', 'до 0,25%'],
                ]}
            />
            <p className="mk-hint">
                Сумма, стоп и цель появятся в предпросмотре. Для отправки понадобится подтверждение.
            </p>
            <details className="mk-summary">
                <summary>Как рассчитан риск</summary>
                <p>
                    Стоп — в двух часовых ATR от цены входа, минимум 0,5% с учётом шага цены и правил Walt. Цель в
                    три раза дальше.
                </p>
                <p>
                    На позицию выделяется до 10% свободного баланса. Убыток до стопа с оценкой комиссий рассчитан
                    на 0,25% баланса или меньше. Из-за проскальзывания и финансирования фактический убыток может
                    быть больше.
                </p>
            </details>
            {error && (
                <div className="error" role="alert">
                    {error}
                </div>
            )}
            {unknown ? (
                <button type="button" className="btn" disabled={pending} onClick={recover}>
                    Сверить статус
                </button>
            ) : (
                <button type="submit" className="btn primary" disabled={pending || asset.stale}>
                    {pending ? 'Проверяем…' : 'Предпросмотр заявки'} <ArrowRight size={17} />
                </button>
            )}
        </form>
    )
}

function Ongoing({ trade }: { trade: Trade }) {
    return (
        <section className="panel mk-report">
            <div className="mk-row">
                <h2>{trade.proposal.symbol}</h2>
                <TradeStatus trade={trade} />
            </div>
            <p>
                {unresolved(trade)
                    ? 'До сверки результата новые заявки заблокированы. Не повторяйте отправку.'
                    : 'Проверьте или отмените текущую заявку перед созданием новой.'}
            </p>
            <button className="btn" onClick={() => go('trades', trade.id)}>
                Открыть заявку <ArrowRight size={16} />
            </button>
        </section>
    )
}

function Instrument({
    symbol,
    terminal,
    access,
    reload,
}: {
    symbol: string
    terminal: boolean
    access: Access
    reload: () => void
}) {
    const asset = useData<Asset>('/market/asset?symbol=' + encodeURIComponent(symbol), 10000)
    const trades = useData<Items<Trade>>(terminal ? '/trades' : null, 8000)
    const active = trades.data?.items.find(inProgress)
    const item = asset.data
    return (
        <>
            <Back page={terminal ? 'trades' : 'favorites'}>{terminal ? 'Сделки' : 'Избранное'}</Back>
            {access.error && <WaltIssue />}
            {asset.error && <Problem {...asset} />}
            {!item && asset.loading && <Loading />}
            {item && (
                <div className={terminal ? 'mk-layout' : 'stack'}>
                    <div className="stack">
                        <section className="panel mk-report">
                            <div className="mk-row">
                                <div className="mk-name">
                                    <h1>{symbol}</h1>
                                    {terminal && (
                                        <button
                                            className="icon-btn mk-switch"
                                            aria-label="Сменить контракт"
                                            title="Сменить контракт"
                                            onClick={() => go('trades', 'terminal')}
                                        >
                                            <ChevronDown size={18} />
                                        </button>
                                    )}
                                </div>
                                <div className="row">
                                    <Favorite item={item} reload={asset.reload} />
                                </div>
                            </div>
                            <div className="mk-row">
                                <b className="mk-price">
                                    {numberText(quote(item))} <small>USDC</small>
                                </b>
                                <span className={item.stale ? 'mk-hint mk-warn' : 'mk-hint'}>
                                    {item.stale ? 'Котировка устарела' : 'Котировка'} - {date(item.observed_at)}
                                </span>
                            </div>
                            {item.analysis ? (
                                <PriceChart report={item.analysis} />
                            ) : (
                                <p className="mk-hint">
                                    {item.error ? 'Не удалось получить свечи Walt.' : 'Ждём свечи Walt…'}
                                </p>
                            )}
                            <div className="mk-row">
                                {item.analysis && item.scanned_at && (
                                    <span className="mk-hint">График обновлён {date(item.scanned_at)}</span>
                                )}
                                {item.quote.max_leverage && (
                                    <span className="mk-hint">Плечо Walt до {item.quote.max_leverage}×</span>
                                )}
                            </div>
                        </section>
                        {!terminal && <AssetActions asset={item} reload={asset.reload} />}
                    </div>
                    {terminal &&
                        (trades.error ? (
                            <Problem {...trades} />
                        ) : !trades.data ? (
                            <Loading />
                        ) : active ? (
                            <Ongoing trade={active} />
                        ) : !access.trade ? (
                            <ConnectPanel access={access} reload={reload} />
                        ) : (
                            <OrderForm asset={item} />
                        ))}
                </div>
            )}
        </>
    )
}

function reviewMatches(trade: Trade, review: Review) {
    const { arguments: args, contract } = review.check
    const proposal = trade.proposal
    return (
        review.checks_passed &&
        trade.demo === review.demo &&
        (contract.contract_name ?? contract.name) === proposal.symbol &&
        args.side === proposal.side &&
        args.leverage === proposal.leverage &&
        args.margin === proposal.amount &&
        args.takeProfit === proposal.take_profit &&
        args.stopLoss === proposal.stop_loss &&
        decimalUnits(args.price) !== null &&
        review.expires_at_ms === Date.parse(trade.expires_at)
    )
}

const fieldNames: Record<string, string> = {
    check: 'Проверка',
    available_usdt: 'Свободный баланс, USDT',
    risk_budget_usdc: 'Расчётный риск, USDC',
    ratio: 'Риск / цель',
    atr_ticks: 'ATR в тысячных долях шага',
    closed_ms: 'Закрытие свечи, мс UTC',
    summary: 'Сводка Walt',
    warnings: 'Предупреждения',
    demo: 'Демонстрация',
    checks_passed: 'Проверки пройдены',
    expires_at_ms: 'Действует до',
    arguments: 'Заявка',
    contract: 'Контракт',
    contractId: 'ID контракта',
    contract_id: 'ID контракта',
    contract_name: 'Тикер',
    side: 'Направление',
    leverage: 'Плечо',
    margin: 'Маржа',
    margin_currency: 'Валюта маржи',
    price: 'Цена',
    price_currency: 'Валюта цены',
    takeProfit: 'Тейк-профит',
    stopLoss: 'Стоп-лосс',
    fee_estimate_usdc: 'Комиссия, USDC',
    loss_at_stop_usdc: 'Риск до стопа, USDC',
    liquidation_price: 'Цена ликвидации',
    wallet_amount: 'Расчёт суммы в Wallet',
    base_asset: 'Базовый актив',
    min_size_base: 'Мин. объём',
    min_size_quote: 'Мин. стоимость',
    max_size_quote: 'Макс. стоимость',
    max_leverage: 'Макс. плечо',
    step_size: 'Шаг объёма',
    size_decimals: 'Точность объёма',
    tick_size: 'Шаг цены',
    tpsl_buffer_pct: 'Буфер TP/SL',
    taker_fee_pct: 'Ставка комиссии',
    taker_fee_rate: 'Ставка комиссии',
    min_margin_quote: 'Мин. маржа',
}

// Keep the provider's original decimal strings and every field of the signed-off preview.
function CheckFields({ value }: { value: Record<string, unknown> }) {
    return (
        <dl className="mk-checks">
            {Object.entries(value).map(([field, item]) => {
                let detail: ReactNode
                if (field === 'expires_at_ms' && typeof item === 'number') {
                    const deadline = new Date(item)
                    detail = Number.isNaN(deadline.getTime())
                        ? String(item)
                        : deadline.toISOString().replace('T', ' ').replace('Z', ' UTC')
                } else if (typeof item === 'boolean') detail = item ? 'Да' : 'Нет'
                else if (field === 'side' && (item === 'long' || item === 'short')) detail = sideName(item)
                else if (Array.isArray(item))
                    detail = item.map((code) => warnings[code] ?? code).join(', ') || 'Нет'
                else if (item && typeof item === 'object')
                    detail = <CheckFields value={item as Record<string, unknown>} />
                else detail = String(item ?? '—')
                return (
                    <div key={field}>
                        <dt>
                            {Object.hasOwn(fieldNames, field) ? fieldNames[field] : field.replaceAll('_', ' ')}
                        </dt>
                        <dd>{detail}</dd>
                    </div>
                )
            })}
        </dl>
    )
}

function ReviewPanel({ trade, reload, disabled }: { trade: Trade; reload: () => void; disabled: boolean }) {
    const [now, setNow] = useState(Date.now)
    const [busy, setBusy] = useState(false)
    const [attempted, setAttempted] = useState(false)
    const [error, setError] = useState('')
    const sent = useRef(false)
    const review = trade.review
    const state = trade.state
    const proposal = trade.proposal
    const deadline = Math.min(Date.parse(trade.expires_at), review?.expires_at_ms ?? Infinity)
    const remaining = Math.max(0, Math.ceil((deadline - now) / 1000))
    const valid = !!review && reviewMatches(trade, review)
    useEffect(() => {
        if (state !== 'review') return
        const clock = window.setInterval(() => setNow(Date.now()), 500)
        return () => clearInterval(clock)
    }, [state])
    async function confirm() {
        if (state !== 'review' || !review || !valid || sent.current || busy || disabled) return
        setBusy(true)
        setError('')
        try {
            const accepted = await confirmAction(
                'Подтвердить заявку?',
                `${trade.demo ? 'Тестовый счёт. ' : 'Реальный счёт. '}${proposal.symbol} - ${sideName(proposal.side)} - ${proposal.amount} USDT - ${proposal.leverage}×. Цена ${review.check.arguments.price}, TP ${proposal.take_profit}, SL ${proposal.stop_loss} USDC.`,
                'Подтвердить и отправить',
            )
            if (!accepted) return
            if (!(deadline > Date.now())) {
                setError('Срок действия истёк. Подготовьте новый предпросмотр.')
                return
            }
            sent.current = true
            setAttempted(true)
            await post('/trades/confirm', { request_id: trade.request_id, review })
            toast('Решение принято. Ожидаем сверку с Walt.')
        } catch (e) {
            setError(message(e) + ' Сверьте статус заявки. Не повторяйте отправку.')
        } finally {
            reload()
            setBusy(false)
        }
    }
    async function cancelTrade() {
        setBusy(true)
        setError('')
        try {
            if (
                !(await confirmAction(
                    'Отменить заявку?',
                    'Atlas остановит заявку, если отправка ещё не началась.',
                    'Отменить заявку',
                ))
            )
                return
            await post('/trades/cancel', { request_id: trade.request_id })
            toast('Заявка отменена')
        } catch (e) {
            setError(message(e))
        } finally {
            reload()
            setBusy(false)
        }
    }
    return (
        <section className="panel mk-report">
            <div className="mk-row">
                <h2>{state === 'review' ? 'Проверка заявки' : 'Параметры заявки'}</h2>
                {state === 'review' && (
                    <span className="mk-chip mk-warn" role="timer">
                        <Clock3 size={14} />
                        {remaining} с
                    </span>
                )}
            </div>
            {proposal.amount ? (
                <Metrics
                    rows={[
                        ['Сумма', numberText(proposal.amount) + ' USDT'],
                        ['Плечо', proposal.leverage + '×'],
                        ['Тейк-профит', numberText(proposal.take_profit) + ' USDC'],
                        ['Стоп-лосс', numberText(proposal.stop_loss) + ' USDC'],
                    ]}
                />
            ) : state === 'preparing' ? (
                <Loading>Проверяем баланс и рассчитываем уровни…</Loading>
            ) : null}
            {review && (
                <>
                    {review.check.available_usdt && (
                        <Metrics
                            rows={[
                                ['Доступно в Walt', numberText(review.check.available_usdt) + ' USDT'],
                                ['Риск / цель по цене', review.check.ratio ?? '—'],
                            ]}
                        />
                    )}
                    <Metrics
                        rows={[
                            ['Ожидаемая цена входа', numberText(review.check.arguments.price) + ' USDC'],
                            ['Комиссия за вход', numberText(review.check.fee_estimate_usdc) + ' USDC'],
                            ['Риск до стопа', numberText(review.check.loss_at_stop_usdc) + ' USDC'],
                            [
                                'Ликвидация',
                                review.liquidation_price ? numberText(review.liquidation_price) + ' USDC' : '—',
                            ],
                        ]}
                    />
                    <div className="mk-summary">
                        {state === 'review' && (
                            <>
                                <strong>Сводка Walt</strong>
                                {typeof review.summary === 'string' ? (
                                    <p dir="auto">{review.summary}</p>
                                ) : (
                                    <CheckFields value={review.summary} />
                                )}
                            </>
                        )}
                        {review.warnings.map((code) => (
                            <div key={code} className="mk-warn">
                                {warnings[code] ?? code}
                            </div>
                        ))}
                        <details>
                            <summary>Все параметры проверки</summary>
                            <CheckFields
                                value={Object.fromEntries(
                                    Object.entries(review).filter(
                                        ([field]) =>
                                            field !== 'warnings' && (field !== 'summary' || state !== 'review'),
                                    ),
                                )}
                            />
                        </details>
                    </div>
                </>
            )}
            {state === 'review' && (
                <>
                    {!valid ? (
                        <p className="error">
                            Параметры предпросмотра не совпадают. Отмените заявку и подготовьте новую.
                        </p>
                    ) : remaining <= 0 ? (
                        <p className="mk-warn">Срок действия истёк. Требуется новый предпросмотр.</p>
                    ) : (
                        <>
                            <p className="mk-hint">
                                Отношение 1:3 указано по цене до комиссий. Исполнение может отличаться. При
                                движении против позиции можно потерять всю маржу.
                            </p>
                            <button
                                className="btn primary"
                                onClick={confirm}
                                disabled={disabled || busy || attempted}
                            >
                                <ShieldCheck size={18} />
                                {attempted ? 'Сверяем решение…' : 'Подтвердить заявку'}
                            </button>
                        </>
                    )}
                </>
            )}
            {state === 'waiting_walt' && <p>Ответьте на запрос в Walt, затем проверьте заявку здесь.</p>}
            {state === 'confirmed' && <Loading>{tradeLabels[state]}</Loading>}
            {canCancel(trade) && (
                <button className="btn danger" onClick={cancelTrade} disabled={busy}>
                    Отменить заявку
                </button>
            )}
            {error && (
                <p role="alert" className="error">
                    {error}
                </p>
            )}
        </section>
    )
}

function TradeView({ id }: { id: string }) {
    const [poll, setPoll] = useState(true)
    const request = useData<Items<Trade>>('/trades?id=' + encodeURIComponent(id), poll ? 2500 : 0)
    const trade = request.data?.items[0]
    useEffect(() => {
        if (trade) setPoll(inProgress(trade))
    }, [trade])
    const order = trade?.receipt?.order
    const position = trade?.receipt?.position
    return (
        <>
            <Back page="trades">Все сделки</Back>
            {request.error && <Problem {...request} />}
            {!request.data && request.loading && <Loading />}
            {request.data && !trade && <div className="panel empty">Заявка не найдена.</div>}
            {trade && (
                <>
                    <div className="mk-row">
                        <div className="mk-name">
                            <h1>
                                {trade.proposal.symbol} - {sideName(trade.proposal.side)}
                            </h1>
                        </div>
                        <TradeStatus trade={trade} />
                    </div>
                    <div className="mk-layout">
                        <ReviewPanel trade={trade} reload={request.reload} disabled={!!request.error} />
                        <section className="panel mk-report">
                            <div className="mk-row">
                                <h2>Заявка №{trade.id}</h2>
                            </div>
                            <p className="mk-hint">
                                {trade.demo ? 'Демонстрация - тестовый счёт' : 'Walt - реальный счёт'}
                            </p>
                            <Metrics
                                rows={[
                                    ['Создана', date(trade.created_at)],
                                    ['Действительна до', date(trade.expires_at)],
                                    ['Подтверждена', trade.confirmed_at && date(trade.confirmed_at)],
                                    ['Передана на отправку', trade.submitted_at && date(trade.submitted_at)],
                                ]}
                            />
                            {unresolved(trade) && (
                                <div className="mk-warn" role="alert">
                                    {trade.state === 'unknown'
                                        ? 'Ответ Walt не получен. Проверьте историю вручную в Walt.'
                                        : 'Walt принял заявку. Ждём подтверждения исполнения.'}{' '}
                                    Новые заявки заблокированы. Не повторяйте отправку.
                                </div>
                            )}
                            {trade.order_id && <p className="mk-hint">ID Walt - {trade.order_id}</p>}
                            {order && (
                                <Metrics
                                    rows={[
                                        ['Цена исполнения', numberText(order.filled_price) + ' USDC'],
                                        ['Объём', numberText(order.filled_base_amount)],
                                        ['Комиссия, USDC', numberText(order.total_fee_charged)],
                                        ['Сверено', date(trade.checked_at)],
                                    ]}
                                />
                            )}
                            {position && <Metrics rows={protectionLevels(position)} />}
                            {trade.protection === false && (
                                <p className="error" role="alert">
                                    Защита не подтверждена. Проверьте TP и SL в Walt.
                                </p>
                            )}
                            {['changed', 'expired', 'rejected'].includes(trade.state) && (
                                <>
                                    <p className="mk-hint">
                                        {trade.state === 'changed'
                                            ? 'Условия изменились или подтверждение утратило силу.'
                                            : trade.state === 'expired'
                                              ? 'Срок действия истёк.'
                                              : 'Заявка не прошла проверку. Проверьте баланс, открытые позиции и доступность часовых свечей.'}{' '}
                                        Создайте заявку заново в терминале.
                                    </p>
                                    <button
                                        className="btn"
                                        onClick={() => go('trades', 'asset/' + trade.proposal.symbol)}
                                    >
                                        К терминалу <ArrowRight size={15} />
                                    </button>
                                </>
                            )}
                        </section>
                    </div>
                </>
            )}
        </>
    )
}

function protectionLevels(position: Position): [string, string][] {
    const legs = position.auto_close
    const level = (leg: 'take_profit' | 'stop_loss') => {
        const data = legs?.[leg]
        return data?.trigger_price
            ? numberText(data.trigger_price) + (data.status === 'active' ? '' : ' - проверьте')
            : '—'
    }
    return [
        ['TP, USDC', level('take_profit')],
        ['SL, USDC', level('stop_loss')],
    ]
}

function Balance({ balance }: { balance: Account }) {
    const today = balance.day_results.net_result_quote ?? balance.day_results.net_pnl_quote
    return (
        <section className="mk-report mk-balance">
            <div className="mk-row">
                <h2>Доступно в Walt</h2>
                <span className="mk-hint">{date(balance.observed_at)}</span>
            </div>
            {!balance.accounts.length && <p className="mk-hint">Walt не передал баланс.</p>}
            {balance.accounts.map((account, i) => (
                <div key={i} className="mk-price">
                    {numberText(account.available_balance ?? account.available ?? account.balance)}{' '}
                    <small>{account.currency ?? account.asset}</small>
                </div>
            ))}
            <div className="mk-row">
                <span className="mk-hint">PnL за сегодня</span>
                <strong className={tone(today)}>{today == null ? 'Нет расчёта' : signed(today) + ' USDC'}</strong>
            </div>
        </section>
    )
}

function DayChart({ stats }: { stats: Performance }) {
    const [mode, setMode] = useState<'pnl' | 'count'>('pnl')
    const rows = stats.daily.slice(-14)
    const [selection, setSelection] = useState<string>()
    const current = rows.find((row) => row.day === selection) ?? rows.at(-1)
    const value = (row: (typeof rows)[number]) => (mode === 'pnl' ? row.known_net : String(row.trades))
    const max = Math.max(0, ...rows.map((row) => Math.abs(Number(value(row)))))
    return (
        <section className="mk-report mk-day-chart">
            <div className="mk-row">
                <h2>По дням</h2>
                <div className="mk-segment" role="group" aria-label="Метрика активности">
                    <button aria-pressed={mode === 'pnl'} onClick={() => setMode('pnl')}>
                        PnL
                    </button>
                    <button aria-pressed={mode === 'count'} onClick={() => setMode('count')}>
                        Сделки
                    </button>
                </div>
            </div>
            {current && (
                <>
                    <div className={`mk-bars mk-bars-${mode}`} role="group" aria-label="Дни закрытия позиций">
                        {rows.map((row) => {
                            const raw = value(row)
                            const magnitude = max ? Math.abs(Number(raw)) / max : 0
                            const size = mode === 'pnl' ? 45 : 88
                            const bar = magnitude ? Math.max(2, size * magnitude) : 0
                            const y = mode === 'count' ? 94 - bar : raw?.startsWith('-') ? 50 : 50 - bar
                            return (
                                <button
                                    key={row.day}
                                    aria-pressed={row.day === current.day}
                                    onClick={() => setSelection(row.day)}
                                    onFocus={() => setSelection(row.day)}
                                    onPointerEnter={(event) => {
                                        if (event.pointerType === 'mouse') setSelection(row.day)
                                    }}
                                    title={
                                        row.day.split('-').reverse().join('.') +
                                        ' - ' +
                                        (raw == null
                                            ? 'Нет расчёта'
                                            : mode === 'pnl'
                                              ? signed(raw) + ' USDC'
                                              : 'Сделок — ' + raw)
                                    }
                                    aria-label={`${row.day}, сделок ${row.trades}, прибыльных ${row.wins}, PnL ${signed(row.known_net)} USDC`}
                                >
                                    <svg viewBox="0 0 24 100" preserveAspectRatio="none" aria-hidden="true">
                                        {raw !== null && (
                                            <rect
                                                x={3}
                                                y={y}
                                                width={18}
                                                height={bar}
                                                rx="3"
                                                className={mode === 'count' ? '' : tone(raw)}
                                                fill="currentColor"
                                            />
                                        )}
                                        {raw === null && (
                                            <path
                                                d="M8 46 L16 54 M8 54 L16 46"
                                                stroke="currentColor"
                                                strokeWidth="1.5"
                                            />
                                        )}
                                    </svg>
                                    <span>
                                        {rows.length < 7
                                            ? row.day.slice(5).split('-').reverse().join('.')
                                            : row.day.slice(8)}
                                    </span>
                                </button>
                            )
                        })}
                    </div>
                    <div className="mk-row" aria-live="polite">
                        <span className="mk-hint">
                            {current.day.split('-').reverse().join('.')} - прибыльных {current.wins} из{' '}
                            {current.trades}
                        </span>
                        <strong className={tone(current.known_net)}>
                            {current.known_net === null ? 'PnL не рассчитан' : signed(current.known_net) + ' USDC'}
                        </strong>
                    </div>
                </>
            )}
        </section>
    )
}

function TradeJournal({ trades, balance, stats }: { trades?: Trade[]; balance?: Account; stats?: Performance }) {
    const [tab, setTab] = useState('positions')
    const open = balance?.positions.filter((position) => position.status === 'open') ?? []
    const closed = stats?.positions.filter((position) => position.status === 'closed') ?? []
    const orders =
        balance?.orders_by_contract.flatMap((group) =>
            group.orders.map((order) => ({ ...order, symbol: group.symbol })),
        ) ?? []
    const groups = [
        { key: 'positions', title: 'Открытые', count: balance && open.length, empty: 'Открытых позиций нет.' },
        { key: 'closed', title: 'Закрытые', count: stats && closed.length, empty: 'Закрытых позиций нет.' },
        { key: 'requests', title: 'Заявки Atlas', count: trades?.length, empty: 'Заявок через Atlas ещё нет.' },
        {
            key: 'orders',
            title: 'Ордера Walt',
            count: balance && orders.length,
            empty: 'Walt пока не передал данные ордеров.',
        },
    ]
    const active = groups.find(({ key }) => key === tab)
    return (
        <section className="panel mk-report mk-journal">
            <div className="tabs mk-tabs">
                {groups.map(({ key, title, count }) => (
                    <button
                        key={key}
                        className={tab === key ? 'active' : ''}
                        aria-pressed={tab === key}
                        onClick={() => setTab(key)}
                    >
                        {title} <span className="mk-count">{count ?? '—'}</span>
                    </button>
                ))}
            </div>
            {active && !active.count && (
                <div className="empty">
                    {active.count === undefined ? 'Данные пока недоступны.' : active.empty}
                </div>
            )}
            {tab === 'positions' &&
                open.map((position, i) => (
                    <article key={position.id ?? i} className="mk-article mk-open">
                        <div className="mk-row">
                            <div className="mk-name">
                                {position.contract_name}{' '}
                                <span className={direction(position.side)}>{sideName(position.side)}</span>
                            </div>
                            <button className="mk-link" onClick={() => go('favorites', position.contract_name)}>
                                Контракт <ArrowRight size={15} />
                            </button>
                        </div>
                        <Metrics
                            rows={[
                                ['Вход, USDC', numberText(position.avg_entry_price)],
                                ['Объём', numberText(position.value_base)],
                                ['Стоимость, USDC', numberText(position.notional_quote)],
                                ['Фандинг, USDC', signed(position.funding_paid_quote)],
                                ...protectionLevels(position),
                            ]}
                        />
                    </article>
                ))}
            {tab === 'closed' &&
                closed.map((position, i) => (
                    <details className="mk-record" key={position.position_id ?? i}>
                        <summary>
                            <span className="mk-name">
                                <span>
                                    {position.symbol}
                                    <small>
                                        {sideName(position.side)} -{' '}
                                        {position.day?.split('-').reverse().join('.') ?? 'Дата не указана'}
                                    </small>
                                </span>
                            </span>
                            <b className={tone(position.net)}>
                                {position.net === null ? 'Нет расчёта' : signed(position.net) + ' USDC'}
                            </b>
                            <ChevronDown size={16} />
                        </summary>
                        <Metrics
                            rows={[
                                ['До расходов, USDC', signed(position.gross)],
                                ['Комиссии, USDC', numberText(position.fees)],
                                ['Фандинг, USDC', signed(position.funding)],
                                ['Результат, USDC', signed(position.net)],
                            ]}
                        />
                        {position.net === null && (
                            <p className="mk-hint">Недостаточно данных для сверки комиссий и результата.</p>
                        )}
                        {position.position_id && <p className="mk-hint">ID позиции - {position.position_id}</p>}
                    </details>
                ))}
            {tab === 'requests' &&
                trades?.map((trade) => (
                    <button
                        type="button"
                        className="mk-trade-row"
                        key={trade.id}
                        onClick={() => go('trades', trade.id)}
                    >
                        <span className="mk-name">
                            <span>
                                {trade.proposal.symbol}
                                <small>
                                    №{trade.id} - {date(trade.created_at)}
                                </small>
                            </span>
                        </span>
                        <span>
                            {sideName(trade.proposal.side)}
                            {trade.proposal.amount &&
                                ' - ' +
                                    numberText(trade.proposal.amount) +
                                    ' USDT - ' +
                                    trade.proposal.leverage +
                                    '×'}
                        </span>
                        <TradeStatus trade={trade} />
                        <ChevronRight size={17} />
                    </button>
                ))}
            {tab === 'orders' &&
                orders.map((order, i) => (
                    <details className="mk-record" key={order.order_id ?? i}>
                        <summary>
                            <span className="mk-name">
                                <span>
                                    {order.symbol}
                                    <small>
                                        {order.category === 'open'
                                            ? 'Открытие'
                                            : order.category === 'close'
                                              ? 'Закрытие'
                                              : 'Ордер'}
                                    </small>
                                </span>
                            </span>
                            <span className="mk-hint">
                                {order.status && (tradeLabels[order.status] ?? 'Статус уточняется')}
                            </span>
                            <ChevronDown size={16} />
                        </summary>
                        <Metrics
                            rows={[
                                ['Цена, USDC', numberText(order.filled_price)],
                                ['Объём', numberText(order.filled_base_amount)],
                                ['Комиссия, USDC', numberText(order.total_fee_charged)],
                                ['PnL до расходов', signed(order.pnl_quote)],
                            ]}
                        />
                        {order.order_id && <p className="mk-hint">ID Walt - {order.order_id}</p>}
                    </details>
                ))}
        </section>
    )
}

function TradeNotes({ stats, partial }: { stats: Performance; partial: boolean }) {
    if (!stats.unknown && !stats.repeated_losses.length && !partial) return null
    return (
        <div className="mk-review">
            {stats.unknown > 0 && (
                <p className="mk-hint">
                    В PnL учтено {stats.closed - stats.unknown} из {stats.closed} закрытых позиций.
                </p>
            )}
            {partial && <p className="mk-warn">Walt передал только часть истории.</p>}
            {stats.repeated_losses.map((loss) => (
                <p className="mk-hint" key={loss.symbol + loss.side}>
                    {loss.symbol} - {sideName(loss.side)} -{' '}
                    <span className="mk-down">Убыточных сделок — {loss.losses}</span>
                </p>
            ))}
        </div>
    )
}

function Trades({ access, reload }: { access: Access; reload: () => void }) {
    const analytics = useData<Performance>('/trades/analytics', 14000)
    const history = useData<Items<Trade>>('/trades', 9000)
    const balance = useData<Account>(access.refreshed_at ? '/walt/account' : null, 15000)
    const stats = access.refreshed_at || analytics.data?.closed ? analytics.data : undefined
    const active = history.data?.items.find(inProgress)
    return (
        <>
            <div className="mk-row mk-trades-heading">
                <div>
                    <h1 className="page-title">Сделки</h1>
                    <p className="mk-hint">Walt - {access.trade ? 'торговый доступ' : 'только чтение'}</p>
                </div>
                <div className="row">
                    {!access.trade && <ConnectPanel access={access} reload={reload} compact />}
                    <button
                        className={access.trade ? 'btn primary' : 'btn'}
                        onClick={() => go('trades', 'terminal')}
                    >
                        <CandlestickChart size={17} />
                        Терминал
                    </button>
                </div>
            </div>
            {active && <Ongoing trade={active} />}
            {access.error && <WaltIssue />}
            {analytics.error && <Problem {...analytics} />}
            {history.error && <Problem {...history} />}
            {!access.error && !balance.data && !balance.error && <Loading>Получаем данные счёта…</Loading>}
            {balance.error && <Problem {...balance} />}
            {(balance.data || stats) && (
                <section className="panel mk-overview">
                    <div className={stats?.daily.length ? 'mk-overview-columns' : 'mk-overview-compact'}>
                        <div className="mk-totals">
                            {balance.data && <Balance balance={balance.data} />}
                            {stats && (
                                <div className="mk-pnl">
                                    <h2>Чистый PnL</h2>
                                    <div className={`mk-price ${tone(stats.known_net)}`}>
                                        {stats.known_net === null ? (
                                            '—'
                                        ) : (
                                            <>
                                                {signed(stats.known_net)} <small>{stats.currency}</small>
                                            </>
                                        )}
                                    </div>
                                    <p className="mk-hint">
                                        {stats.closed ? 'С учётом комиссий и фандинга' : 'Нет закрытых позиций'}
                                    </p>
                                </div>
                            )}
                        </div>
                        {stats && stats.daily.length > 0 && <DayChart stats={stats} />}
                    </div>
                    {stats && stats.closed > 0 && (
                        <div className="mk-stats">
                            {(
                                [
                                    ['Открыто', stats.open],
                                    ['Закрыто', stats.closed],
                                    ['В плюсе', stats.positive, 'mk-up'],
                                    ['В минусе', stats.negative, 'mk-down'],
                                ] as const
                            ).map(([label, total, className]) => (
                                <div key={label}>
                                    <span className="mk-hint">{label}</span>
                                    <b className={className}>{total}</b>
                                </div>
                            ))}
                        </div>
                    )}
                    {stats && <TradeNotes stats={stats} partial={balance.data?.history_available === false} />}
                </section>
            )}
            <TradeJournal trades={history.data?.items} balance={balance.data} stats={stats} />
        </>
    )
}

export function Market({ page, param }: PageProps) {
    const status = useData<Access>('/walt/status', 4000)
    const access = status.data
    const connected = access?.state === 'connected'
    const asset = page === 'favorites' ? param : param.startsWith('asset/') ? param.slice(6) : ''
    const trade = page === 'trades' && param && !asset && param !== 'terminal'
    const title = page === 'signals' ? 'Сигналы' : page === 'favorites' ? 'Избранное' : 'Сделки'
    return (
        <div key={page + '/' + param} className="mk stack">
            {status.error && <Problem {...status} />}
            {trade ? (
                <TradeView id={param} />
            ) : page === 'signals' && param ? (
                <SignalBoard id={param} connected={connected} />
            ) : !access ? (
                status.loading && <Loading />
            ) : !connected ? (
                <>
                    <div className="mk-intro">
                        <h1 className="page-title">{title}</h1>
                        <ConnectPanel access={access} reload={status.reload} startWithRead={page !== 'trades'} />
                    </div>
                    {page === 'signals' && <SignalBoard id="" connected={false} />}
                </>
            ) : page === 'signals' ? (
                <SignalBoard id="" connected />
            ) : asset ? (
                <Instrument symbol={asset} terminal={page === 'trades'} access={access} reload={status.reload} />
            ) : page === 'favorites' ? (
                <CatalogView unavailable={!!access.error} />
            ) : param === 'terminal' ? (
                <>
                    <Back page="trades">Сделки</Back>
                    <CatalogView terminal unavailable={!!access.error} />
                </>
            ) : (
                <Trades access={access} reload={status.reload} />
            )}
        </div>
    )
}
