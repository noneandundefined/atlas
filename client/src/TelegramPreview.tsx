import { useState, type ReactNode } from 'react'
import { Moon, Send, Sun } from 'lucide-react'
import './telegram-preview.css'

const clock = new Intl.DateTimeFormat('ru-RU', { hour: '2-digit', minute: '2-digit' })

export function TelegramPreview({
    children,
    attachment,
    scheduled,
    published,
}: {
    children: ReactNode
    attachment?: ReactNode
    scheduled?: string | null
    published?: string
}) {
    const [dark, setDark] = useState(false)
    const [openedAt] = useState(() => new Date())
    const stamp = published || scheduled
    const time = stamp ? new Date(stamp) : openedAt
    const timeLabel = published ? 'Время публикации' : scheduled ? 'Запланированное время' : 'Время предпросмотра'
    const switchLabel = dark ? 'Светлая тема Telegram' : 'Тёмная тема Telegram'
    return (
        <div className="tg-preview" data-theme={dark ? 'dark' : 'light'}>
            <div className="tg-preview-bar">
                <span className="tg-platform">
                    <span>
                        <Send size={14} aria-hidden />
                    </span>
                    Telegram
                </span>
                <button
                    type="button"
                    className="icon-btn"
                    aria-label={switchLabel}
                    title={switchLabel}
                    onClick={() => setDark(!dark)}
                >
                    {dark ? <Sun size={17} /> : <Moon size={17} />}
                </button>
            </div>
            <div className="tg-wallpaper">
                <article className="tg-bubble" aria-label="Предпросмотр поста в Telegram">
                    {attachment}
                    <div className="tg-caption">
                        {children}
                        {Number.isFinite(time.getTime()) && (
                            <time
                                title={timeLabel}
                                aria-label={timeLabel + ' ' + clock.format(time)}
                                dateTime={time.toISOString()}
                            >
                                {clock.format(time)}
                            </time>
                        )}
                    </div>
                </article>
            </div>
        </div>
    )
}
