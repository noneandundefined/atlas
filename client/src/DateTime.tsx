import { useId } from 'react'
import { CalendarDays } from 'lucide-react'
import './date-time.css'

const schedule = new Intl.DateTimeFormat('ru-RU', {
    day: 'numeric',
    month: 'short',
    year: 'numeric',
    hour: '2-digit',
    minute: '2-digit',
    timeZoneName: 'shortOffset',
})

export function scheduledLabel(value?: string | null) {
    return value && Number.isFinite(Date.parse(value)) ? schedule.format(new Date(value)) : '—'
}

function localMinute(date: Date) {
    const local = new Date(date.getTime() - date.getTimezoneOffset() * 60000)
    return local.toISOString().slice(0, 16)
}

export function futureTime(value: string) {
    const date = new Date(value)
    // A daylight-saving gap can silently move a local time forward by an hour.
    return date.getTime() > Date.now() && localMinute(date) === value ? date : null
}

type Props = {
    label: string
    value: string
    onChange: (value: string) => void
    disabled?: boolean
}

export function DateTime({ label, value, onChange, disabled }: Props) {
    const id = useId()
    const selected = futureTime(value)
    const invalid = !!value && !selected
    const offset = schedule.formatToParts(selected ?? new Date()).find((part) => part.type === 'timeZoneName')
    return (
        <label className="field atlas-date">
            <span className="between">
                {label}
                <span className="small muted" id={id}>
                    {offset?.value}
                </span>
            </span>
            <span className="atlas-date-field">
                <input
                    type="datetime-local"
                    aria-label={label}
                    aria-invalid={invalid}
                    aria-describedby={invalid ? id + ' ' + id + '-error' : id}
                    min={localMinute(new Date(Date.now() + 60000))}
                    value={value}
                    disabled={disabled}
                    onChange={(event) => onChange(event.target.value)}
                />
                <CalendarDays size={17} aria-hidden="true" />
            </span>
            {invalid && (
                <span id={id + '-error'} className="negative small" role="status">
                    {Date.parse(value) > Date.now()
                        ? 'Этого времени нет в вашем часовом поясе.'
                        : 'Выберите время в будущем.'}
                </span>
            )}
        </label>
    )
}
