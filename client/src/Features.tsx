import { useState, type ReactNode } from 'react'
import { Bell, ChartCandlestick, ChevronDown, ChevronRight, Newspaper, Send } from 'lucide-react'
import { ApiError, confirmAction, errorText, go, post, toast, useData } from './shared'
import { Loading, Problem } from './ui'
import './features.css'

type Toggle = 'news' | 'notifications' | 'publishing' | 'trading'
export type Features = Record<Toggle, boolean> & {
    automatic: boolean
    channel_id: string | null
}

type Channel = { channel_id: string; title: string; username: string | null }

const channelErrors: Record<string, string> = {
    invalid_channel: 'Укажите @имя, ссылку t.me на канал или запись либо числовой ID канала.',
    channel_inaccessible: 'Канал не найден. Проверьте ссылку и добавьте бота в администраторы.',
    channel_required: 'Нужен канал Telegram. Группы и личные чаты не подходят.',
    channel_forbidden: 'Назначьте бота администратором канала с правом «Публикация сообщений».',
    telegram_unavailable: 'Не удалось проверить канал в Telegram. Попробуйте позже.',
    channel_changed: 'Канал изменился. Проверьте его ещё раз перед подключением.',
}

export function FeatureSwitch({
    label,
    checked,
    busy,
    onChange,
}: {
    label: string
    checked: boolean
    busy: boolean
    onChange: () => void
}) {
    return (
        <button
            type="button"
            className="feature-switch"
            role="switch"
            aria-label={label}
            aria-checked={checked}
            disabled={busy}
            onClick={onChange}
        >
            <span />
        </button>
    )
}

const controls = [
    ['news', 'Сбор новостей', Newspaper],
    ['notifications', 'Уведомления в Telegram', Bell],
    ['publishing', 'Публикации', Send],
    ['trading', 'Сделки через Walt', ChartCandlestick],
] as const

function Details({ label, children }: { label: string; children: ReactNode }) {
    return (
        <details className="feature-details">
            <summary>
                {label}
                <ChevronDown size={15} />
            </summary>
            {children}
        </details>
    )
}

function FeatureList({ data, reload, loading }: { data: Features; reload: () => void; loading: boolean }) {
    const [channel, setChannel] = useState('')
    const [channelError, setChannelError] = useState('')
    const [saving, setSaving] = useState(false)
    const [problem, setProblem] = useState('')
    const busy = saving || loading
    const descriptions = {
        news: '',
        notifications: 'Только в личном чате с ботом.',
        publishing: data.automatic
            ? 'Для отдельных материалов можно включить автопубликацию через 48 часов.'
            : data.publishing
              ? 'Каждый пост и ролик выходит только после вашего одобрения.'
              : 'Материалы остаются в черновиках.',
        trading: !data.trading
            ? 'Только чтение рыночных данных.'
            : 'Каждую заявку нужно подтвердить. Маржа рассчитывается по свободному балансу Walt, стоп и цель — в отношении 1 к 3.',
    }

    async function save(change: Partial<Record<Toggle, boolean>>) {
        if (busy) return
        setProblem('')
        setSaving(true)
        try {
            await post('/settings/update', change)
            reload()
        } catch (e) {
            setProblem(errorText(e))
        } finally {
            setSaving(false)
        }
    }

    async function toggle(key: Toggle) {
        if (
            key === 'publishing' &&
            data.publishing &&
            !(await confirmAction(
                'Выключить публикации?',
                'Отложенные посты вернутся в черновики. Для одобренных роликов понадобится повторное подтверждение.',
                'Выключить',
            ))
        )
            return
        if (
            key === 'trading' &&
            data.trading &&
            !(await confirmAction(
                'Выключить сделки?',
                'Atlas закроет торговое подключение и отменит ещё не отправленные заявки. Открытые позиции сохранятся. Дождитесь сверки отправленных заявок, иначе новые сделки останутся заблокированы.',
                'Выключить',
            ))
        )
            return
        await save({ [key]: !data[key] })
    }

    async function changeChannel(remove: boolean) {
        const source = channel.trim() || data.channel_id
        if (busy || !source) return
        setSaving(true)
        setChannelError('')
        try {
            const target = remove ? null : await post<Channel>('/settings/channel/check', { channel: source })
            if (target && target.channel_id === data.channel_id) {
                toast('Бот может публиковать в канале «' + target.title + '».')
                return
            }
            const identity = target
                ? '«' +
                  target.title +
                  '»' +
                  (target.username ? ' @' + target.username : '') +
                  ' - ID ' +
                  target.channel_id +
                  '. '
                : ''
            const effect = data.channel_id
                ? 'Посты для прежнего канала вернутся в черновики. Автовыпуск отключится.'
                : 'Бот проверил право на публикацию. Проверка не отправляет сообщений.'
            if (
                !(await confirmAction(
                    remove ? 'Отвязать канал?' : data.channel_id ? 'Сменить канал?' : 'Подключить канал?',
                    identity + effect,
                    remove ? 'Отвязать' : 'Подключить',
                ))
            )
                return

            await post('/settings/update', {
                channel_id: target?.channel_id ?? null,
                previous_channel_id: data.channel_id,
                channel: target ? source : undefined,
            })
            setChannel('')
            reload()
            toast(target ? 'Канал подключён' : 'Канал отвязан')
        } catch (e) {
            if (e instanceof ApiError && e.code === 'channel_changed') reload()
            setChannelError(e instanceof ApiError ? channelErrors[e.code] || errorText(e) : errorText(e))
        } finally {
            setSaving(false)
        }
    }

    return (
        <section className="panel feature-list" aria-label="Функции Atlas">
            {controls.map(([key, title, Icon]) => (
                <div className="feature-row" key={key}>
                    <Icon size={19} aria-hidden />
                    <div className="feature-content">
                        <h2>{title}</h2>
                        {descriptions[key] && <p className="muted">{descriptions[key]}</p>}
                        {key === 'publishing' && (
                            <>
                                {data.automatic && (
                                    <button
                                        className="btn compact"
                                        disabled={busy}
                                        onClick={() => save({ publishing: true })}
                                    >
                                        Только с подтверждением
                                    </button>
                                )}
                                <Details
                                    label={
                                        data.channel_id
                                            ? 'Канал Telegram (' + data.channel_id + ')'
                                            : 'Указать канал Telegram'
                                    }
                                >
                                    <p className="small muted">
                                        Дайте боту право «Публикация сообщений» в настройках администраторов. Для
                                        закрытого канала подойдёт ссылка на запись.
                                    </p>
                                    <form
                                        onSubmit={(event) => {
                                            event.preventDefault()
                                            void changeChannel(false)
                                        }}
                                    >
                                        <label className="field">
                                            Ссылка, @имя или ID канала
                                            <input
                                                value={channel}
                                                maxLength={512}
                                                autoComplete="off"
                                                autoCapitalize="none"
                                                spellCheck={false}
                                                disabled={saving}
                                                placeholder={data.channel_id ?? '@channel или t.me/channel'}
                                                onChange={(e) => {
                                                    setChannel(e.target.value)
                                                    setChannelError('')
                                                }}
                                            />
                                        </label>
                                        <button
                                            className="btn compact"
                                            disabled={busy || (!channel.trim() && !data.channel_id)}
                                        >
                                            Проверить канал
                                        </button>
                                        {data.channel_id && (
                                            <button
                                                type="button"
                                                className="btn compact ghost"
                                                disabled={busy}
                                                onClick={() => void changeChannel(true)}
                                            >
                                                Отвязать
                                            </button>
                                        )}
                                    </form>
                                    {channelError && (
                                        <p role="alert" className="error">
                                            {channelError}
                                        </p>
                                    )}
                                </Details>
                            </>
                        )}
                        {key === 'trading' && data.trading && (
                            <button className="btn compact ghost" onClick={() => go('trades')}>
                                Перейти к сделкам <ChevronRight size={15} aria-hidden />
                            </button>
                        )}
                    </div>
                    <FeatureSwitch label={title} checked={data[key]} busy={busy} onChange={() => toggle(key)} />
                </div>
            ))}
            {problem && (
                <p className="error" role="alert">
                    {problem}
                </p>
            )}
        </section>
    )
}

export function FeatureSettings() {
    const state = useData<Features>('/settings')
    if (state.error) return <Problem text={state.error} retry={state.reload} />
    if (!state.data) return <Loading />
    return <FeatureList data={state.data} reload={state.reload} loading={state.loading} />
}
