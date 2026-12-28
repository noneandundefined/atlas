import { useState, useEffect, useRef, type FormEvent, type ReactNode } from 'react'
import { CircleAlert } from 'lucide-react'
import { ApiError, errorText, post, type Profile } from './shared'
import { exchange, mini, prepareLogin, verifyCode } from './telegram'
import { ThemeSwitch } from './ThemeSwitch'
import { AtlasSphere, Loading } from './ui'

type Accept = (profile: Profile) => void
type Challenge = { method: 'telegram_code' } | { method?: 'oidc'; client_id: string; nonce: string }
type Delivery = { challenge: string; expires_in: number; retry_after: number }

function TelegramButton({
    children,
    disabled,
    onClick,
}: {
    children: ReactNode
    disabled: boolean
    onClick: () => void
}) {
    return (
        <button type="button" className="btn primary telegram" disabled={disabled} onClick={onClick}>
            <svg width="21" height="21" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                <path d="M21.8 3.1c.7-.2 1.2.3 1 1.5l-3.6 16c-.1.8-.9 1.1-1.6.7L10 15.7c-.8-.6-.7-1 .1-1.7L18 6.8c.3-.3.1-.5-.3-.3L7.2 13.2c-.9.6-1.7.7-2.7.4l-3.3-1.1c-.8-.3-.9-1 0-1.4z" />
            </svg>
            {children}
        </button>
    )
}

function Feedback({ text }: { text: string }) {
    return (
        <p className="sign-feedback" role="alert">
            <CircleAlert size={16} aria-hidden="true" />
            {text}
        </p>
    )
}

function countdown(seconds: number) {
    return Math.floor(seconds / 60) + ':' + String(seconds % 60).padStart(2, '0')
}

function CodeLogin({ accept }: { accept: Accept }) {
    const [ticket, setTicket] = useState<{ challenge: string; expiresAt: number }>()
    const [retryAt, setRetryAt] = useState(0)
    const [now, setNow] = useState(Date.now)
    const [code, setCode] = useState('')
    const [busy, setBusy] = useState<'sending' | 'verifying'>()
    const [failure, setFailure] = useState('')
    const field = useRef<HTMLInputElement>(null)
    const wait = Math.max(0, Math.ceil((retryAt - now) / 1000))
    const remaining = ticket ? Math.ceil((ticket.expiresAt - now) / 1000) : 0
    const ticking = !!ticket || wait > 0

    useEffect(() => {
        if (!ticking) return
        const update = () => setNow(Date.now())
        const timer = window.setInterval(update, 1000)
        document.addEventListener('visibilitychange', update)
        return () => {
            clearInterval(timer)
            document.removeEventListener('visibilitychange', update)
        }
    }, [ticking])

    useEffect(() => {
        if (ticket) field.current?.focus()
    }, [ticket])

    function expire() {
        setTicket(undefined)
        setCode('')
        setFailure(new ApiError(410, 'code_expired').message)
    }
    useEffect(() => {
        if (ticket && remaining <= 0 && !busy) expire()
    }, [ticket, remaining, busy])

    async function send() {
        if (busy || Date.now() < retryAt) return
        setBusy('sending')
        setFailure('')
        try {
            const delivery = await post<Delivery>('/auth/code/request')
            const sentAt = Date.now()
            setCode('')
            setNow(sentAt)
            setTicket({ challenge: delivery.challenge, expiresAt: sentAt + delivery.expires_in * 1000 })
            setRetryAt(sentAt + delivery.retry_after * 1000)
        } catch (e) {
            if (e instanceof ApiError && e.code === 'code_delivery_failed') {
                // The server replaces the previous challenge before contacting Telegram.
                const failedAt = Date.now()
                setTicket(undefined)
                setCode('')
                setNow(failedAt)
                setRetryAt(failedAt + 60000)
            }
            setFailure(errorText(e))
        } finally {
            setBusy(undefined)
        }
    }

    async function verify(event: FormEvent) {
        event.preventDefault()
        if (!ticket || busy || code.length !== 8) return
        if (Date.now() >= ticket.expiresAt) return expire()
        setBusy('verifying')
        setFailure('')
        try {
            accept(await verifyCode(ticket.challenge, code))
        } catch (e) {
            if (e instanceof ApiError && e.status === 410) return expire()
            if (e instanceof ApiError && e.code === 'invalid_login_code') setCode('')
            setFailure(errorText(e))
            field.current?.focus()
        } finally {
            setBusy(undefined)
        }
    }

    function edit(value: string) {
        setCode(value.replace(/\D/g, '').slice(0, 8))
        setFailure('')
    }

    if (!ticket) {
        return (
            <>
                <TelegramButton disabled={!!busy || wait > 0} onClick={send}>
                    {busy ? 'Отправляем код…' : 'Получить код в Telegram'}
                </TelegramButton>
                {failure && <Feedback text={failure} />}
                {wait > 0 && <span className="muted">Новый код через {countdown(wait)}</span>}
            </>
        )
    }

    return (
        <form className="code-login" onSubmit={verify}>
            <label htmlFor="login-code">Код от бота Atlas в Telegram</label>
            <input
                ref={field}
                id="login-code"
                type="text"
                inputMode="numeric"
                autoComplete="one-time-code"
                enterKeyHint="go"
                maxLength={8}
                pattern="[0-9]{8}"
                required
                placeholder="--------"
                aria-describedby="code-hint"
                readOnly={!!busy}
                value={code}
                onChange={(e) => edit(e.target.value)}
                onPaste={(e) => {
                    const text = e.clipboardData.getData('text').trim()
                    const digits = text.match(/^(\d{8})(?!\d)/)?.[1] || text.replace(/[\s-]/g, '')
                    if (digits.length >= 8) {
                        e.preventDefault()
                        if (/^\d{8}$/.test(digits) && !busy) edit(digits)
                    }
                }}
            />
            <div id="code-hint">
                {failure ? (
                    <Feedback text={failure} />
                ) : (
                    <span className="muted">
                        {remaining <= 60
                            ? 'Код истечёт через ' + countdown(Math.max(0, remaining))
                            : 'Код действует 5 минут'}
                    </span>
                )}
            </div>
            <button type="submit" className="btn primary telegram" disabled={!!busy || code.length !== 8}>
                {busy === 'verifying' ? 'Проверяем…' : 'Войти'}
            </button>
            <button type="button" className="sign-restart" disabled={!!busy || wait > 0} onClick={send}>
                {busy === 'sending'
                    ? 'Отправляем код…'
                    : wait > 0
                      ? 'Отправить снова через ' + countdown(wait)
                      : 'Отправить снова'}
            </button>
        </form>
    )
}

export function Login({ accept, problem, retry }: { accept: Accept; problem: string; retry: () => void }) {
    const [busy, setBusy] = useState(false)
    const [failure, setFailure] = useState<{ text: string; retry?: () => void }>()
    const [challenge, setChallenge] = useState<Challenge>()
    const [attempt, setAttempt] = useState(0)
    const message = problem || failure?.text
    const restart = problem ? retry : failure?.retry
    useEffect(() => {
        document.title = 'Atlas Investing'
    }, [])
    useEffect(() => {
        if (mini || problem) return
        let disposed = false
        let timer: number
        setChallenge(undefined)
        post<Challenge>('/auth/challenge')
            .then(async (c) => {
                if (!disposed && c.method !== 'telegram_code') await prepareLogin()
                if (!disposed) {
                    setChallenge(c)
                    if (c.method !== 'telegram_code')
                        timer = window.setTimeout(() => setAttempt((a) => a + 1), 240000)
                }
            })
            .catch((e) => {
                if (!disposed) setFailure({ text: errorText(e), retry })
            })
        return () => {
            disposed = true
            clearTimeout(timer)
        }
    }, [attempt, problem, retry])
    function login() {
        if (!challenge || challenge.method === 'telegram_code' || busy) return
        const sdk = window.Telegram?.Login
        if (!sdk) {
            setFailure({ text: 'Не удалось загрузить Telegram.', retry: () => location.reload() })
            return
        }
        setFailure(undefined)
        setBusy(true)
        const reset = (text?: string) => {
            setFailure(text ? { text } : undefined)
            setBusy(false)
            setAttempt((a) => a + 1)
        }
        try {
            sdk.auth(
                { client_id: Number(challenge.client_id), scope: ['profile'], lang: 'ru', nonce: challenge.nonce },
                async (result) => {
                    if (!result?.id_token) {
                        reset(result?.error === 'popup_closed' ? undefined : 'Telegram не подтвердил вход.')
                        return
                    }
                    try {
                        accept(await exchange('oidc', result.id_token))
                    } catch (e) {
                        reset(errorText(e))
                    }
                },
            )
        } catch {
            reset('Не удалось открыть Telegram. Разрешите всплывающие окна для Atlas.')
        }
    }
    function controls() {
        if (restart) {
            return (
                <>
                    <button className="btn primary telegram" onClick={restart}>
                        Попробовать снова
                    </button>
                    {message && <Feedback text={message} />}
                </>
            )
        }
        if (!challenge) return <Loading />
        if (challenge.method === 'telegram_code') return <CodeLogin accept={accept} />
        return (
            <>
                <TelegramButton disabled={busy} onClick={login}>
                    {busy ? 'Ожидаем Telegram…' : 'Войти через Telegram'}
                </TelegramButton>
                {message ? (
                    <Feedback text={message} />
                ) : busy ? (
                    <button className="sign-restart" onClick={() => location.reload()}>
                        Начать вход заново
                    </button>
                ) : null}
            </>
        )
    }

    return (
        <main className="sign-in">
            <ThemeSwitch />
            <div className="sign-content">
                <h1>
                    <AtlasSphere alt="Atlas Investing" />
                </h1>
                <div className="sign-copy">{controls()}</div>
            </div>
        </main>
    )
}
