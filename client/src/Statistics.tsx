import { useEffect, useId, useRef, useState, type FormEvent, type PointerEvent, type ReactNode } from 'react'
import {
    Activity,
    AtSign,
    BarChart3,
    Check,
    ChevronDown,
    ChevronRight,
    CircleDollarSign,
    CirclePlay,
    Coins,
    Cpu,
    Eye,
    Goal,
    Heart,
    Layers3,
    LoaderCircle,
    Plus,
    Send,
    UsersRound,
    Wallet,
    type LucideIcon,
} from 'lucide-react'
import { date, errorText, go, post, tasks, toast, uid, useData, useServiceSync, type PageProps } from './shared'
import { Loading, Modal, Problem } from './ui'
import { Select } from './Select'
import './statistics.css'

const platforms = {
    telegram: { name: 'Telegram', color: 'var(--series-primary, #ededed)', icon: Send },
    youtube: { name: 'YouTube', color: 'var(--series-secondary, #bcbcbc)', icon: CirclePlay },
    threads: { name: 'Threads', color: 'var(--series-tertiary, #909090)', icon: AtSign },
}
type Platform = keyof typeof platforms
const networks = Object.keys(platforms) as Platform[]
const pages = [
    { key: '', name: 'Обзор' },
    ...networks.map((key) => ({ key, name: platforms[key].name })),
    { key: 'activity', name: 'Активность' },
    { key: 'expenses', name: 'Расходы на ИИ' },
    { key: 'goals', name: 'Финансовые цели' },
]

const ruNumber = new Intl.NumberFormat('ru-RU')
const shortDay = new Intl.DateTimeFormat('ru-RU', { day: 'numeric', month: 'short', timeZone: 'UTC' })
const snapshotDay = new Intl.DateTimeFormat('ru-RU', { day: 'numeric', month: 'short' })
const snapshotStamp = new Intl.DateTimeFormat('ru-RU', {
    day: 'numeric',
    month: 'short',
    year: 'numeric',
    hour: '2-digit',
    minute: '2-digit',
})
const utcStamp = new Intl.DateTimeFormat('ru-RU', {
    day: 'numeric',
    month: 'short',
    hour: '2-digit',
    minute: '2-digit',
    timeZone: 'UTC',
})
const compact = new Intl.NumberFormat('ru-RU', { notation: 'compact', maximumSignificantDigits: 4 })
const DASH = '—'
const SCALE = 100000000n
const int = (value?: number | null) => (value == null ? DASH : ruNumber.format(value))
const dayLabel = (day: string) => shortDay.format(new Date(day)).replace('.', '')
const measuredAt = (stamp: string) => utcStamp.format(new Date(stamp)) + ' UTC'
const isoDay = (stamp: number) => new Date(stamp).toISOString().slice(0, 10)
const sum = (values: (number | null)[]) =>
    values.reduce<number | null>((total, value) => (value == null ? total : (total ?? 0) + value), null)
const asCount = (value?: number | null) => (value == null ? null : BigInt(value))

// Keep monetary values in the server's 10^-8 units, including totals and differences.
function units(amount: string) {
    const [whole, fraction = ''] = amount.replace('-', '').split('.')
    return (BigInt(whole) * SCALE + BigInt(fraction.padEnd(8, '0'))) * (amount.startsWith('-') ? -1n : 1n)
}

function decimal(value: bigint, minimum = 0) {
    const magnitude = value < 0n ? -value : value
    const fraction = (magnitude % SCALE).toString().padStart(8, '0').replace(/0+$/, '').padEnd(minimum, '0')
    return (value < 0n ? '−' : '') + ruNumber.format(magnitude / SCALE) + (fraction ? ',' + fraction : '')
}
const money = (amount: string | null) => (amount == null ? DASH : decimal(units(amount)))
const rubles = (value: bigint | null) => (value == null ? DASH : decimal(value, 2) + ' ₽')

function Period({ value, choose }: { value: number; choose: (n: number) => void }) {
    return (
        <div className="st-segments" role="group" aria-label="Период">
            {[7, 30, 90].map((days) => (
                <button key={days} aria-pressed={value === days} onClick={() => choose(days)}>
                    {days} дней
                </button>
            ))}
        </div>
    )
}

function Placeholder({ title, children }: { title: string; children?: ReactNode }) {
    return (
        <div className="st-placeholder">
            <BarChart3 size={28} />
            <strong>{title}</strong>
            {children}
        </div>
    )
}

type Series = { name: string; color: string; values: (bigint | null)[] }
type ChartProps = {
    title: string
    labels: string[]
    lines: Series[]
    scale?: bigint
    zero?: boolean
    detail?: string[]
    format?: (value: bigint) => string
}

function Chart({ title, labels, lines, detail = labels, scale = 1n, zero = false, format }: ChartProps) {
    const region = useRef<HTMLDivElement>(null)
    const [width, resize] = useState(640)
    const [cursor, point] = useState<number>()
    const values = lines.flatMap((line) => line.values.filter((x): x is bigint => x != null))
    const present = values.length > 0
    useEffect(() => {
        const node = region.current
        if (!node) return
        const observer = new ResizeObserver(([entry]) => resize(Math.max(180, entry.contentRect.width)))
        observer.observe(node)
        return () => observer.disconnect()
    }, [present])

    if (!present) return <Placeholder title="За этот период данных нет" />

    const highest = values.reduce((a, b) => (a > b ? a : b))
    const lowest = values.reduce((a, b) => (a < b ? a : b))
    const floor = !zero && lowest > 0n && highest !== lowest ? lowest : 0n
    const step = (highest - floor + 3n) / 4n || 1n
    const ticks = Array.from({ length: 5 }, (_, i) => floor + step * BigInt(i))
    const tickText = ticks.map((t) => compact.format(Number(t) / Number(scale)))
    // Narrow price ranges can produce identical rounded ticks. The cursor always gives an exact value.
    const precise = new Set(tickText).size === ticks.length
    const left = precise ? Math.max(...tickText.map((t) => t.length)) * 7.5 + 11 : 9
    const bottom = 178
    const last = labels.length - 1
    const x = (n: number) => left + (width - left - 11) * (last ? n / last : 0.5)
    const y = (v: bigint) => bottom - (Number(v - floor) / Number(step * 4n)) * (bottom - 11)
    const lastKnown = Math.max(
        ...lines.map((line) => line.values.reduce<number>((i, v, j) => (v == null ? i : j), -1)),
    )
    const selected = Math.min(cursor ?? lastKnown, last)
    const plotWidth = width - left - 11
    const show = (v: bigint | null) => (v == null ? DASH : format ? format(v) : ruNumber.format(v))
    const count = Math.min(plotWidth < 196 ? 2 : plotWidth < 420 ? 3 : 5, labels.length)
    const aria = [detail[selected], ...lines.map((line) => line.name + ' ' + show(line.values[selected]))].join(
        ', ',
    )
    function inspect(event: PointerEvent<HTMLDivElement>) {
        const offset = event.clientX - event.currentTarget.getBoundingClientRect().left - left
        point(Math.max(0, Math.min(last, Math.round((offset / (width - left - 11)) * last))))
    }

    return (
        <div className="st-chart">
            <div
                ref={region}
                className="st-plot"
                role="slider"
                aria-label={title}
                aria-valuetext={aria}
                tabIndex={0}
                aria-valuemin={1}
                aria-valuemax={last + 1}
                aria-valuenow={selected + 1}
                onKeyDown={(event) => {
                    const next: Record<string, number> = {
                        ArrowLeft: selected - 1,
                        ArrowDown: selected - 1,
                        ArrowRight: selected + 1,
                        ArrowUp: selected + 1,
                        Home: 0,
                        End: last,
                    }
                    if (event.key in next) {
                        point(Math.max(0, Math.min(last, next[event.key])))
                        event.preventDefault()
                    }
                }}
                onPointerMove={inspect}
                onPointerDown={inspect}
                onPointerLeave={(event) => {
                    if (event.pointerType === 'mouse') point(undefined)
                }}
            >
                <svg width="100%" height="211" aria-hidden="true">
                    {ticks.map((v, i) => (
                        <g key={i}>
                            <line
                                x1={left}
                                x2={width - 8}
                                y1={y(v)}
                                y2={y(v)}
                                stroke="var(--line)"
                                strokeDasharray={i ? '3 4' : ''}
                            />
                            {precise && (
                                <text x="0" y={y(v) + 4}>
                                    {tickText[i]}
                                </text>
                            )}
                        </g>
                    ))}
                    {Array.from({ length: count }, (_, index) => {
                        const i = count > 1 ? Math.round((index * last) / (count - 1)) : 0
                        return (
                            <text
                                key={i}
                                x={x(i)}
                                y="202"
                                textAnchor={!last ? 'middle' : !i ? 'start' : i === last ? 'end' : 'middle'}
                            >
                                {labels[i]}
                            </text>
                        )
                    })}
                    <line
                        x1={x(selected)}
                        x2={x(selected)}
                        y1="8"
                        y2={bottom}
                        stroke="var(--muted)"
                        strokeDasharray="3 4"
                    />
                    {lines.map((line) => {
                        const runs: number[][] = []
                        line.values.forEach((v, i) => {
                            if (v == null) return
                            if (line.values[i - 1] == null) runs.push([])
                            runs[runs.length - 1].push(i)
                        })
                        const value = line.values[selected]
                        return (
                            <g key={line.name}>
                                {runs.map((run) => {
                                    const start = run[0]
                                    const path = 'M' + run.map((i) => x(i) + ' ' + y(line.values[i]!)).join(' L')
                                    return run.length === 1 ? (
                                        <circle
                                            key={start}
                                            cx={x(start)}
                                            cy={y(line.values[start]!)}
                                            r="3"
                                            fill={line.color}
                                        />
                                    ) : (
                                        <g key={start}>
                                            {lines.length === 1 && (
                                                <path
                                                    d={path + ' V' + bottom + ' H' + x(start) + ' Z'}
                                                    fill={line.color}
                                                    fillOpacity="0.07"
                                                />
                                            )}
                                            <path
                                                d={path}
                                                fill="none"
                                                stroke={line.color}
                                                strokeWidth="2.5"
                                                strokeLinecap="round"
                                                strokeLinejoin="round"
                                            />
                                        </g>
                                    )
                                })}
                                {value != null && (
                                    <g fill={line.color}>
                                        <circle cx={x(selected)} cy={y(value)} r="9" opacity=".16" />
                                        <circle
                                            cx={x(selected)}
                                            cy={y(value)}
                                            r="4.5"
                                            stroke="var(--panel)"
                                            strokeWidth="2"
                                        />
                                    </g>
                                )}
                            </g>
                        )
                    })}
                </svg>
            </div>
            <div className="st-legend">
                <time>{detail[selected]}</time>
                {lines.map((line) => (
                    <span key={line.name}>
                        <i style={{ background: line.color }} />
                        {line.name} <b>{show(line.values[selected])}</b>
                    </span>
                ))}
            </div>
        </div>
    )
}

function Table({
    headers,
    rows,
    title,
    expanded = false,
}: {
    headers: string[]
    rows: ReactNode[][]
    title: string
    expanded?: boolean
}) {
    const content = (
        <div className="st-table" role="region" aria-label={title} tabIndex={0}>
            <table aria-label={title}>
                <thead>
                    <tr>
                        {headers.map((text) => (
                            <th key={text} scope="col">
                                {text}
                            </th>
                        ))}
                    </tr>
                </thead>
                <tbody>
                    {rows.map((row, i) => (
                        <tr key={i}>
                            {row.map((cell, j) =>
                                j ? (
                                    <td key={j}>{cell}</td>
                                ) : (
                                    <th key={j} scope="row">
                                        {cell}
                                    </th>
                                ),
                            )}
                        </tr>
                    ))}
                </tbody>
            </table>
        </div>
    )
    return expanded ? (
        content
    ) : (
        <details className="st-details">
            <summary>
                {title}
                <ChevronDown size={16} />
            </summary>
            {content}
        </details>
    )
}

type CardProps = {
    name: string
    value: string
    description?: ReactNode
    icon: LucideIcon
    choose?: () => void
    active?: boolean
}
function Card({ name, value, description, icon: Icon, choose, active }: CardProps) {
    const content = (
        <>
            <span className="row">
                <Icon size={17} aria-hidden />
                {name}
            </span>
            <strong>{value}</strong>
            {description && <span className="muted small">{description}</span>}
        </>
    )
    return choose ? (
        <button className="st-card panel" aria-pressed={active} onClick={choose}>
            {content}
        </button>
    ) : (
        <div className="st-card panel">{content}</div>
    )
}

type Measurement = {
    day: string
    platform: Platform
    measured_at: string
    subscribers: number | null
    views: number | null
    engagement: number | null
}
type Audience = {
    subscriber_sum: number | null
    history: Measurement[]
    latest: Partial<Record<Platform, Measurement>>
    demo: boolean
}

const fields = {
    subscribers: { name: 'Подписчики', icon: UsersRound },
    views: { name: 'Просмотры', icon: Eye },
    engagement: { name: 'Вовлечённость', icon: Heart },
}
type Metric = keyof typeof fields
const metrics = Object.keys(fields) as Metric[]
const descriptions: Record<Platform, string> = {
    telegram: 'Telegram сообщает только число подписчиков канала.',
    youtube: 'Просмотры за всё время. YouTube может скрыть число подписчиков.',
    threads: 'Вовлечённость — сумма лайков, ответов, репостов и цитат. Нужны все четыре показателя.',
}

function Distribution({ available, total }: { available: Measurement[]; total: number }) {
    const parts = available.map((row) => ({
        ...platforms[row.platform],
        share: ((row.subscribers ?? 0) * 100) / total,
    }))
    const pct = new Intl.NumberFormat('ru-RU', { maximumFractionDigits: 1 })
    return (
        <figure className="st-distribution" aria-label="Доля подписок по площадкам">
            {parts
                .sort((a, b) => b.share - a.share)
                .map(({ name, color, share }) => (
                    <div key={name}>
                        <span>{name}</span>
                        <span className="st-bar">
                            <i style={{ background: color, width: share + '%' }} />
                        </span>
                        <b>{share > 0 && share < 0.1 ? '< 0,1' : pct.format(share)} %</b>
                    </div>
                ))}
        </figure>
    )
}

function AudienceReport({ data, platform, days }: { data: Audience; platform?: Platform; days: string[] }) {
    const [selection, select] = useState<Metric>('subscribers')
    const field = platform ? selection : 'subscribers'
    const latest = platform && data.latest[platform]
    const history = data.history.filter((row) => row.day >= days[0] && (!platform || row.platform === platform))
    const today = days[days.length - 1]
    const available = history.filter((row) => row.day === today && row.subscribers != null)
    const trend = days.map((day) =>
        asCount(sum(history.filter((row) => row.day === day).map((row) => row[field]))),
    )
    const color = platform ? platforms[platform].color : 'var(--accent)'
    const title = fields[field].name
    const hasTrend = trend.some((v) => v != null)
    return (
        <>
            {platform && (
                <div className="st-cards">
                    {metrics.map((key) => (
                        <Card
                            key={key}
                            {...fields[key]}
                            value={int(latest?.[key])}
                            choose={() => select(key)}
                            active={key === field}
                            description={latest?.[key] == null ? 'Нет данных' : measuredAt(latest.measured_at)}
                        />
                    ))}
                </div>
            )}
            <div className={!platform ? 'st-overview' : ''}>
                <section className="panel st-section">
                    {!platform ? (
                        <>
                            <h2>Всего подписок</h2>
                            <div className="st-total">{int(data.subscriber_sum)}</div>
                            <span className="small muted">
                                {available.length
                                    ? 'Площадок с данными за сегодня — ' +
                                      available.length +
                                      ' из ' +
                                      networks.length
                                    : 'Сегодня данные ещё не поступали'}
                            </span>
                        </>
                    ) : (
                        <h2>{title} по дням</h2>
                    )}
                    {!platform &&
                    data.subscriber_sum &&
                    available.length &&
                    trend.filter((v) => v != null).length === 1 ? (
                        <Distribution available={available} total={data.subscriber_sum} />
                    ) : hasTrend ? (
                        <Chart
                            title={title}
                            labels={days.map(dayLabel)}
                            lines={[{ name: title, color, values: trend }]}
                        />
                    ) : (
                        <Placeholder title="За этот период данных нет">
                            {platform === 'telegram' && data.demo ? (
                                <p>В деморежиме Telegram не опрашивается.</p>
                            ) : (
                                (!platform || (!latest && platform !== 'telegram')) && (
                                    <button className="btn compact" onClick={() => go('settings', 'integrations')}>
                                        Подключения
                                        <ChevronRight size={15} />
                                    </button>
                                )
                            )}
                        </Placeholder>
                    )}
                    <p className="muted small">
                        {platform
                            ? descriptions[platform]
                            : 'Подписки одного человека на разных площадках учитываются отдельно.'}
                    </p>
                </section>
                {!platform && (
                    <section className="panel st-section">
                        <h2>Подписчики по площадкам</h2>
                        <div className="st-networks">
                            {networks.map((key) => {
                                const { icon: Icon, color: networkColor, name } = platforms[key]
                                const row = data.latest[key]
                                return (
                                    <button
                                        key={key}
                                        onClick={() => go('statistics', key)}
                                        aria-label={'Открыть отчёт ' + name}
                                    >
                                        <i style={{ color: networkColor, background: networkColor + '17' }}>
                                            <Icon size={20} />
                                        </i>
                                        <span>
                                            {name}
                                            <small>{row ? measuredAt(row.measured_at) : 'Нет данных'}</small>
                                        </span>
                                        <b>{int(row?.subscribers)}</b>
                                        <ChevronRight size={15} />
                                    </button>
                                )
                            })}
                        </div>
                        <button className="btn compact" onClick={() => go('settings', 'integrations')}>
                            Управлять подключениями
                            <ChevronRight size={15} />
                        </button>
                    </section>
                )}
            </div>
            {history.length > 0 && (
                <Table
                    title="Показатели по дням"
                    headers={['Замер', 'Площадка', 'Подписчики', 'Просмотры', 'Вовлечённость']}
                    rows={history.map((row) => [
                        measuredAt(row.measured_at),
                        platforms[row.platform].name,
                        ...metrics.map((m) => int(row[m])),
                    ])}
                />
            )}
        </>
    )
}

type Usage = { day: string; actor: 'owner' | 'atlas'; actions: number; errors: number }
type Notice = { created_at: string; read_at: string | null }
function ActivityReport({ days }: { days: string[] }) {
    const usage = useData<Usage[]>('/activity', 60000)
    const notices = useData<Notice[]>('/notifications', 60000)
    const daily = days.map((day) => {
        const rows = usage.data?.filter((row) => row.day === day)
        const notifications = notices.data?.filter((row) => isoDay(Date.parse(row.created_at)) === day)
        return {
            day,
            owner: rows?.find((row) => row.actor === 'owner')?.actions ?? 0,
            atlas: rows?.find((row) => row.actor === 'atlas')?.actions ?? 0,
            errors: sum(rows?.map((row) => row.errors) ?? []) ?? 0,
            count: notifications?.length,
            unread: notifications?.filter((n) => n.read_at == null).length,
        }
    })
    return (
        <>
            {usage.error && <Problem text={usage.error} retry={usage.reload} />}
            {notices.error && <Problem text={notices.error} retry={notices.reload} />}
            {!usage.data && usage.loading && <Loading />}
            {usage.data && (
                <>
                    <div className="st-cards">
                        <Card
                            name="Ваши запросы"
                            value={int(sum(daily.map((d) => d.owner)))}
                            icon={Activity}
                            description="Включая автообновления"
                        />
                        <Card
                            name="Работа Atlas"
                            value={int(sum(daily.map((d) => d.atlas)))}
                            icon={Cpu}
                            description="Вызовы ИИ и уведомления"
                        />
                        <Card
                            name="Уведомления"
                            value={notices.data ? int(sum(daily.map((d) => d.count!))) : DASH}
                            icon={Layers3}
                            description={
                                notices.data
                                    ? 'Непрочитанных — ' + int(sum(daily.map((d) => d.unread!)))
                                    : 'Нет данных'
                            }
                        />
                    </div>
                    <section className="panel st-section">
                        <div className="between">
                            <h2>Активность по дням</h2>
                            <span className="small muted">Ошибок — {int(sum(daily.map((d) => d.errors)))}</span>
                        </div>
                        <Chart
                            title="Активность"
                            labels={days.map(dayLabel)}
                            zero
                            lines={[
                                { name: 'Вы', color: 'var(--accent)', values: daily.map((d) => BigInt(d.owner)) },
                                {
                                    name: 'Atlas',
                                    color: 'var(--series-tertiary, #939393)',
                                    values: daily.map((d) => BigInt(d.atlas)),
                                },
                            ]}
                        />
                        <p className="small muted">Последние 150 уведомлений входят в число действий Atlas.</p>
                    </section>
                    <Table
                        expanded
                        title="Активность по дням"
                        headers={['День', 'Вы', 'Atlas', 'Ошибки', 'Уведомления', 'Не прочитано']}
                        rows={daily
                            .reverse()
                            .map((d) => [
                                dayLabel(d.day),
                                int(d.owner),
                                int(d.atlas),
                                int(d.errors),
                                int(d.count),
                                int(d.unread),
                            ])}
                    />
                </>
            )}
        </>
    )
}

type Expense = {
    day: string
    model: string
    task: string
    attempts: number
    errors: number
    priced_attempts: number
    duration_ms: number | null
    input_tokens: number | null
    output_tokens: number | null
    estimated_rub: string | null
}

function aggregate(rows: Expense[]) {
    const prices = rows.flatMap((row) => (row.estimated_rub == null ? [] : [units(row.estimated_rub)]))
    const input = sum(rows.map((row) => row.input_tokens))
    const output = sum(rows.map((row) => row.output_tokens))
    return {
        input,
        output,
        tokens: sum([input, output]),
        price: prices.length ? prices.reduce((a, b) => a + b) : null,
        attempts: sum(rows.map((row) => row.attempts)) ?? 0,
        errors: sum(rows.map((row) => row.errors)) ?? 0,
        duration: sum(rows.map((row) => row.duration_ms)),
        priced: sum(rows.map((row) => row.priced_attempts)) ?? 0,
    }
}

const groupNames = { task: 'По задачам', model: 'По моделям', day: 'По дням' }
const chartNames = { attempts: 'Вызовы', tokens: 'Токены', price: 'Стоимость' }
type Group = keyof typeof groupNames
const seconds = (ms: number | null) =>
    ms == null ? DASH : (ms / 1000).toLocaleString('ru-RU', { maximumFractionDigits: 3 }) + ' с'

function Expenses({ days }: { days: string[] }) {
    const { data, error, loading, reload } = useData<Expense[]>('/ai/expenses', 60000)
    const [group, groupBy] = useState<Group>('task')
    const [field, select] = useState<keyof typeof chartNames>('attempts')
    const [model, filterModel] = useState('')
    const [task, filterTask] = useState('')
    const entries = (data || []).filter(
        (row) => row.day >= days[0] && (!model || row.model === model) && (!task || row.task === task),
    )
    const options = (key: Group) => [...new Set(data?.map((row) => row[key]))].sort()
    const keys = [...new Set(entries.map((row) => row[group]))]
    const totals = aggregate(entries)
    const daily = days.map((day) => aggregate(entries.filter((row) => row.day === day)))
    const lines = [
        {
            name: chartNames[field],
            color: 'var(--accent)',
            values: daily.map((row) => (field === 'price' ? row.price : asCount(row[field]))),
        },
    ]
    return (
        <>
            {error && <Problem text={error} retry={reload} />}
            {!data && loading && <Loading />}
            {data && !data.length && (
                <section className="panel">
                    <Placeholder title={`За ${days.length} дней запросов к ИИ не было`}>
                        <button className="btn compact" onClick={() => go('settings', 'ai')}>
                            Настроить ИИ
                            <ChevronRight size={15} />
                        </button>
                    </Placeholder>
                </section>
            )}
            {!!data?.length && (
                <>
                    <div className="st-filters">
                        <Select aria-label="Задача" value={task} onChange={filterTask}>
                            <option value="">Все задачи</option>
                            {options('task').map((key) => (
                                <option value={key} key={key}>
                                    {tasks[key] || key}
                                </option>
                            ))}
                        </Select>
                        <Select aria-label="Модель" value={model} onChange={filterModel}>
                            <option value="">Все модели</option>
                            {options('model').map((key) => (
                                <option key={key}>{key}</option>
                            ))}
                        </Select>
                    </div>
                    {!entries.length ? (
                        <section className="panel">
                            <Placeholder title="По этим фильтрам вызовов нет" />
                        </section>
                    ) : (
                        <>
                            <div className="st-cards">
                                <Card
                                    name="Вызовы"
                                    icon={Cpu}
                                    value={int(totals.attempts)}
                                    choose={() => select('attempts')}
                                    active={field === 'attempts'}
                                    description={
                                        'Ошибок — ' + int(totals.errors) + ', время — ' + seconds(totals.duration)
                                    }
                                />
                                <Card
                                    name="Токены"
                                    icon={Layers3}
                                    value={int(totals.tokens)}
                                    choose={() => select('tokens')}
                                    active={field === 'tokens'}
                                    description={'Вход — ' + int(totals.input) + ', выход — ' + int(totals.output)}
                                />
                                <Card
                                    name="Стоимость"
                                    icon={Coins}
                                    value={rubles(totals.price)}
                                    choose={() => select('price')}
                                    active={field === 'price'}
                                    description={
                                        totals.priced === 0
                                            ? 'Тариф недоступен'
                                            : 'Учтено вызовов — ' +
                                              int(totals.priced) +
                                              ' из ' +
                                              int(totals.attempts)
                                    }
                                />
                            </div>
                            <section className="panel st-section">
                                <h2>{chartNames[field]} по дням</h2>
                                <Chart
                                    title={chartNames[field]}
                                    labels={days.map(dayLabel)}
                                    lines={lines}
                                    zero
                                    scale={field === 'price' ? SCALE : 1n}
                                    format={field === 'price' ? rubles : undefined}
                                />
                                <p className="muted small">В сумму входят только вызовы с известным тарифом.</p>
                            </section>
                            <section className="panel st-section">
                                <div className="between">
                                    <h2>Детализация</h2>
                                    <div className="st-segments" role="group" aria-label="Группировка">
                                        {(Object.keys(groupNames) as Group[]).map((key) => (
                                            <button
                                                key={key}
                                                aria-pressed={group === key}
                                                onClick={() => groupBy(key)}
                                            >
                                                {groupNames[key]}
                                            </button>
                                        ))}
                                    </div>
                                </div>
                                <Table
                                    expanded
                                    title={groupNames[group]}
                                    headers={[
                                        { day: 'День', model: 'Модель', task: 'Задача' }[group],
                                        'Вызовы',
                                        'Вход',
                                        'Выход',
                                        'Время',
                                        'Ошибки',
                                        'С ценой',
                                        'Стоимость',
                                    ]}
                                    rows={keys.map((key) => {
                                        const t = aggregate(entries.filter((row) => row[group] === key))
                                        const name =
                                            group === 'task'
                                                ? tasks[key] || key
                                                : group === 'day'
                                                  ? dayLabel(key)
                                                  : key
                                        return [
                                            name,
                                            int(t.attempts),
                                            int(t.input),
                                            int(t.output),
                                            seconds(t.duration),
                                            int(t.errors),
                                            int(t.priced) + ' / ' + int(t.attempts),
                                            rubles(t.price),
                                        ]
                                    })}
                                />
                            </section>
                        </>
                    )}
                </>
            )}
        </>
    )
}

type Snapshot = {
    id: string
    currency: string
    recorded_at: string
    change: string | null
    capital: string
    target: string
    infrastructure: string
    income: string | null
}

const amounts = {
    target: 'Желаемый капитал',
    capital: 'Текущий капитал',
    infrastructure: 'Расходы на инфраструктуру',
    income: 'Доход проекта',
}
type Amount = keyof typeof amounts
const amountKeys = Object.keys(amounts) as Amount[]
const MAX_AMOUNT = 9223372036854775807n
function parseAmount(text: string) {
    const normalized = text.trim().replace(',', '.')
    if (!/^\d{1,11}(?:\.\d{1,8})?$/.test(normalized) || units(normalized) > MAX_AMOUNT) return ''
    return normalized
}

function NewSnapshot({
    records,
    initial,
    close,
    done,
}: {
    records: Snapshot[]
    initial: string
    close: () => void
    done: (currency: string) => void
}) {
    const [code, setCode] = useState(initial || 'RUB')
    const [busy, saving] = useState(false)
    const [problem, fail] = useState('')
    const pending = useRef({ payload: '', key: '' })
    const options = useId()
    const previous = records.find((row) => row.currency === code)
    const currencies = new Set([...records.map((row) => row.currency), 'RUB', 'USD', 'USDT', 'USDC', 'EUR', 'BTC'])
    async function submit(event: FormEvent<HTMLFormElement>) {
        event.preventDefault()
        if (busy) return
        if (!/^[A-Z]{3,6}$/.test(code)) {
            fail('Укажите код валюты из 3–6 латинских букв.')
            return
        }
        const values = new FormData(event.currentTarget)
        const body: Record<string, string> = { currency: code }
        for (const key of amountKeys) {
            const text = String(values.get(key) || '').trim()
            if (!text && key === 'income') continue
            const value = parseAmount(text)
            if (!value) {
                fail(
                    'Поле «' +
                        amounts[key] +
                        '» принимает суммы от 0 до ' +
                        decimal(MAX_AMOUNT) +
                        ' с точностью до 8 знаков.',
                )
                return
            }
            if (key === 'target' && units(value) === 0n) {
                fail('Желаемый капитал должен быть больше нуля.')
                return
            }
            body[key] = value
        }

        fail('')
        saving(true)
        try {
            const payload = JSON.stringify(body)
            if (pending.current.payload !== payload) pending.current = { payload, key: uid() }
            await post('/goals/record', { ...body, request_id: pending.current.key })
            done(code)
        } catch (e) {
            fail(errorText(e))
        } finally {
            saving(false)
        }
    }

    return (
        <Modal
            label="Новый снимок"
            close={() => {
                if (!busy) close()
            }}
        >
            <form className="stack st-form" onSubmit={submit}>
                <label className="field">
                    Валюта
                    <input
                        list={options}
                        value={code}
                        required
                        autoCapitalize="characters"
                        autoComplete="off"
                        disabled={busy}
                        onChange={(event) => setCode(event.target.value.toUpperCase())}
                    />
                    <datalist id={options}>
                        {[...currencies].map((currency) => (
                            <option value={currency} key={currency} />
                        ))}
                    </datalist>
                </label>
                {amountKeys.map((key) => (
                    <label key={key} className="field">
                        {amounts[key]}
                        <input
                            name={key}
                            type="text"
                            inputMode="decimal"
                            disabled={busy}
                            required={key !== 'income'}
                            autoComplete="off"
                            placeholder={key === 'income' ? 'Необязательно' : '0,00'}
                            key={key === 'target' ? previous?.id || 'empty' : key}
                            defaultValue={
                                key === 'target' && previous ? money(previous.target).replace(/\s/g, '') : ''
                            }
                        />
                    </label>
                ))}
                <p className="muted small">Укажите суммы в одной валюте, до 8 знаков после запятой.</p>
                {problem && (
                    <div role="alert" className="error">
                        {problem}
                    </div>
                )}
                <button type="submit" className="btn primary" disabled={busy}>
                    {busy ? <LoaderCircle className="spin" size={17} /> : <Check size={17} />}Сохранить снимок
                </button>
            </form>
        </Modal>
    )
}

function Change({ value }: { value: string | null }) {
    if (value == null) return <>{DASH}</>
    const delta = units(value)
    return (
        <span className={delta > 0n ? 'positive' : delta < 0n ? 'negative' : 'muted'}>
            {delta > 0n ? '+' : ''}
            {decimal(delta)}
        </span>
    )
}

function Progress({ item }: { item: Snapshot }) {
    const target = units(item.target)
    const capital = units(item.capital)
    const basis = (capital * 10000n) / target
    const filled = Number(basis > 10000n ? 10000n : basis) / 100
    const percent = basis === 0n && capital ? '< 0,01' : decimal(basis * 1000000n)
    const reached = capital >= target
    return (
        <section className="panel st-section st-progress">
            <span className="st-overline row">
                <Goal size={17} />
                Цель - {item.currency}
            </span>
            <div className="st-ring">
                <svg viewBox="0 0 170 170" aria-hidden="true">
                    <circle cx="85" cy="85" r="75" stroke="var(--line)" />
                    <circle
                        cx="85"
                        cy="85"
                        r="75"
                        stroke={reached ? 'var(--green)' : 'var(--accent)'}
                        pathLength="100"
                        strokeDasharray={filled + ' 100'}
                        strokeLinecap={filled ? 'round' : 'butt'}
                    />
                </svg>
                <span>{basis > 999999n ? '> 9 999' : percent} %</span>
            </div>
            <strong>{reached ? 'Цель достигнута' : 'Осталось ' + decimal(target - capital)}</strong>
            <span className="small muted">
                Желаемый капитал - {money(item.target)} {item.currency}
            </span>
        </section>
    )
}

const goalCharts = {
    capital: { name: 'Капитал', color: 'var(--accent)' },
    infrastructure: { name: 'Инфраструктура', color: 'var(--accent)' },
    income: { name: 'Доход проекта', color: 'var(--accent)' },
}
type GoalChart = keyof typeof goalCharts

function Goals() {
    const { data, error, loading, reload } = useData<{ items: Snapshot[] }>('/goals', 60000)
    const [open, show] = useState(false)
    const [choice, choose] = useState('')
    const [field, select] = useState<GoalChart>('capital')
    const all = data?.items || []
    const codes = [...new Set(all.map((row) => row.currency))]
    const code = codes.includes(choice) ? choice : codes[0]
    const rows = all.filter((row) => row.currency === code)
    const latest = rows[0]
    const timeline = [...rows].reverse()
    const add = (
        <button className="btn primary" onClick={() => show(true)} disabled={!data || loading}>
            <Plus size={18} />
            Добавить снимок
        </button>
    )
    return (
        <>
            {latest && (
                <div className="between">
                    <div className="row">
                        {!!codes.length && (
                            <Select
                                className="st-currency"
                                aria-label="Валюта отчёта"
                                value={code}
                                onChange={choose}
                            >
                                {codes.map((currency) => (
                                    <option key={currency}>{currency}</option>
                                ))}
                            </Select>
                        )}
                        <span className="muted small">Снимок от {date(latest.recorded_at)}</span>
                    </div>
                    {add}
                </div>
            )}
            {error && <Problem text={error} retry={reload} />}
            {!data && loading && <Loading />}
            {open && (
                <NewSnapshot
                    records={all}
                    initial={code}
                    close={() => show(false)}
                    done={(currency) => {
                        show(false)
                        choose(currency)
                        select('capital')
                        reload()
                        toast('Снимок сохранён')
                    }}
                />
            )}
            {data && !latest && (
                <Placeholder title="Первый снимок капитала">
                    <p>Укажите текущую сумму и цель в одной валюте.</p>
                    {add}
                </Placeholder>
            )}
            {latest && (
                <>
                    <div className="st-cards">
                        <Card
                            name="Капитал"
                            value={money(latest.capital)}
                            icon={Wallet}
                            active={field === 'capital'}
                            choose={() => select('capital')}
                            description={
                                latest.change == null ? (
                                    'Первый снимок'
                                ) : (
                                    <>
                                        Изменение <Change value={latest.change} />
                                    </>
                                )
                            }
                        />
                        <Card
                            name="Инфраструктура"
                            value={money(latest.infrastructure)}
                            icon={Cpu}
                            active={field === 'infrastructure'}
                            choose={() => select('infrastructure')}
                            description={'Расходы в ' + code}
                        />
                        <Card
                            name="Доход проекта"
                            value={money(latest.income)}
                            icon={CircleDollarSign}
                            active={field === 'income'}
                            choose={() => select('income')}
                            description={latest.income == null ? 'Нет данных' : code}
                        />
                    </div>
                    <div className="st-overview">
                        <section className="panel st-section">
                            <div className="between">
                                <h2>
                                    {goalCharts[field].name}, {code}
                                </h2>
                                <span className="small muted">Снимков — {rows.length}</span>
                            </div>
                            <Chart
                                title={goalCharts[field].name}
                                scale={SCALE}
                                format={(value) => decimal(value) + ' ' + code}
                                labels={timeline.map((row) => snapshotDay.format(new Date(row.recorded_at)))}
                                detail={timeline.map((row) => snapshotStamp.format(new Date(row.recorded_at)))}
                                lines={[
                                    {
                                        ...goalCharts[field],
                                        values: timeline.map((row) =>
                                            row[field] == null ? null : units(row[field]),
                                        ),
                                    },
                                ]}
                            />
                            <p className="muted small">Изменение капитала включает пополнения и выводы.</p>
                        </section>
                        <Progress item={latest} />
                    </div>
                    <section className="panel st-section">
                        <h2>История, {code}</h2>
                        <Table
                            expanded
                            title="История снимков"
                            headers={['Дата', 'Цель', 'Капитал', 'Изменение', 'Инфраструктура', 'Доход проекта']}
                            rows={rows.map((row) => [
                                snapshotStamp.format(new Date(row.recorded_at)),
                                money(row.target),
                                money(row.capital),
                                <Change value={row.change} />,
                                money(row.infrastructure),
                                money(row.income),
                            ])}
                        />
                        <p className="muted small">Последние 365 снимков сгруппированы по валюте.</p>
                    </section>
                </>
            )}
        </>
    )
}

function AudienceTab({
    platform,
    days,
    choose,
}: {
    platform?: Platform
    days: string[]
    choose: (value: number) => void
}) {
    const { data, loading, error, reload } = useData<Audience>('/statistics', 60000)
    useServiceSync('audience', !error && data, reload)
    const empty =
        data &&
        !data.history.some((row) => !platform || row.platform === platform) &&
        !(platform ? data.latest[platform] : networks.some((key) => data.latest[key]))
    if (empty && !error) {
        const telegram = platform === 'telegram'
        return (
            <Placeholder title="Нет данных об аудитории">
                {telegram && data.demo ? (
                    <p>В деморежиме Telegram не опрашивается.</p>
                ) : (
                    <>
                        <p>
                            {platform
                                ? 'Проверьте подключение ' + platforms[platform].name + '.'
                                : 'Подключите канал YouTube или профиль Threads.'}
                        </p>
                        <button
                            className="btn primary"
                            onClick={() => go('settings', telegram ? 'features' : 'integrations')}
                        >
                            {telegram ? 'Настроить канал' : 'Настроить подключения'}
                        </button>
                    </>
                )}
            </Placeholder>
        )
    }
    return (
        <>
            <div className="row st-actions">
                <Period value={days.length} choose={choose} />
            </div>
            {error && <Problem text={error} retry={reload} />}
            {!data && loading && <Loading />}
            {data && <AudienceReport key={platform || 'all'} platform={platform} days={days} data={data} />}
            {data && <p className="small muted">Обновление раз в час. Дни отсчитываются по UTC.</p>}
        </>
    )
}

export default function Statistics({ param }: PageProps) {
    const [period, choose] = useState(30)
    const current = pages.find((page) => page.key === param) || pages[0]
    const platform = networks.find((key) => key === current.key)
    const now = Date.now()
    const days = Array.from({ length: period }, (_, i) => isoDay(now - (period - i - 1) * 86400000))
    const title = platform ? 'Аудитория ' + platforms[platform].name : current.key ? current.name : 'Аудитория'
    return (
        <div className="stack st-page">
            <nav className="st-tabs" aria-label="Разделы статистики">
                {pages.map(({ key, name }) => (
                    <button
                        key={key}
                        aria-current={current.key === key ? 'page' : undefined}
                        onClick={() => go('statistics', key)}
                    >
                        {name}
                    </button>
                ))}
            </nav>
            <div className="st-heading">
                <h1 className="page-title">{title}</h1>
                <ChevronDown size={20} />
                <Select
                    aria-label="Раздел статистики"
                    value={current.key}
                    onChange={(key) => go('statistics', key)}
                >
                    {pages.map(({ key, name }) => (
                        <option key={key} value={key}>
                            {key === '' ? 'Вся аудитория' : name}
                        </option>
                    ))}
                </Select>
            </div>
            {(current.key === 'expenses' || current.key === 'activity') && (
                <div className="st-actions">
                    <Period value={period} choose={choose} />
                </div>
            )}
            {current.key === 'expenses' ? (
                <Expenses days={days} />
            ) : current.key === 'goals' ? (
                <Goals />
            ) : current.key === 'activity' ? (
                <ActivityReport days={days} />
            ) : (
                <AudienceTab platform={platform} days={days} choose={choose} />
            )}
            {(current.key === 'activity' || current.key === 'expenses') && (
                <p className="small muted">Дни отсчитываются по UTC.</p>
            )}
        </div>
    )
}
