import {
    Children,
    isValidElement,
    useId,
    useLayoutEffect,
    useRef,
    useState,
    type ComponentProps,
    type KeyboardEvent,
    type ReactNode,
} from 'react'
import { createPortal } from 'react-dom'
import { Check, ChevronDown } from 'lucide-react'
import './select.css'

type Props = {
    'aria-label': string
    value: string | number
    onChange: (value: string) => void
    children: ReactNode
    className?: string
    disabled?: boolean
    required?: boolean
}

function choices(children: ReactNode) {
    return Children.toArray(children).flatMap((node) => {
        if (!isValidElement<ComponentProps<'option'>>(node) || node.type !== 'option') return []
        const { children, value, disabled, hidden } = node.props
        const label = Children.toArray(children).join('')
        return [{ label, value: String(value ?? label), disabled, hidden }]
    })
}

function positionList(button: HTMLButtonElement, list: HTMLDivElement) {
    const box = button.getBoundingClientRect()
    const view = window.visualViewport
    const left = (view?.offsetLeft ?? 0) + 8
    const right = left + (view?.width ?? document.documentElement.clientWidth) - 16
    const top = (view?.offsetTop ?? 0) + 8
    const bottom = top + (view?.height ?? window.innerHeight) - 16
    const width = Math.min(Math.max(190, box.width), Math.max(0, right - left))
    list.style.width = width + 'px'
    list.style.left = Math.max(left, Math.min(box.left, right - width)) + 'px'
    const below = bottom - box.bottom - 5
    const above = box.top - top - 5
    const upward = below < Math.min(list.scrollHeight + 2, 320) && above > below
    list.style.maxHeight = Math.max(0, Math.min(320, upward ? above : below)) + 'px'
    list.style.top = (upward ? box.top - 5 - list.offsetHeight : box.bottom + 5) + 'px'
}

export function Select({
    value,
    onChange,
    children,
    className = '',
    disabled,
    required,
    'aria-label': label,
}: Props) {
    const id = useId()
    const trigger = useRef<HTMLButtonElement>(null)
    const list = useRef<HTMLDivElement>(null)
    const prefix = useRef({ text: '', time: 0 })
    const [cursor, setCursor] = useState<number | null>(null)
    const options = choices(children)
    const current = options.find((item) => item.value === String(value))
    const visible = options.filter((item) => !item.hidden)
    const enabled = visible.filter((item) => !item.disabled)
    const selected = current ? enabled.indexOf(current) : -1
    const open = cursor !== null && !disabled && enabled.length > 0
    const active = enabled[Math.min(cursor ?? 0, enabled.length - 1)]

    useLayoutEffect(() => {
        if (!open) {
            setCursor(null)
            prefix.current.text = ''
            return
        }
        const button = trigger.current!
        const popup = list.current!
        // A modal dialog makes elements outside its subtree inert. Use the top
        // layer inside the same dialog, with fixed positioning for older WebViews.
        if (typeof popup.showPopover === 'function' && !popup.matches(':popover-open')) popup.showPopover()
        function position() {
            const rect = button.getBoundingClientRect()
            if (!rect.width || rect.bottom < 0 || rect.top > window.innerHeight || button.matches(':disabled'))
                setCursor(null)
            else positionList(button, popup)
        }
        function outside(e: Event) {
            if (!button.contains(e.target as Node) && !popup.contains(e.target as Node)) setCursor(null)
        }
        position()
        const observer = new ResizeObserver(position)
        observer.observe(button)
        document.addEventListener('pointerdown', outside, true)
        document.addEventListener('focusin', outside, true)
        document.addEventListener('scroll', position, true)
        window.addEventListener('resize', position)
        window.visualViewport?.addEventListener('resize', position)
        window.visualViewport?.addEventListener('scroll', position)
        return () => {
            observer.disconnect()
            document.removeEventListener('pointerdown', outside, true)
            document.removeEventListener('focusin', outside, true)
            document.removeEventListener('scroll', position, true)
            window.removeEventListener('resize', position)
            window.visualViewport?.removeEventListener('resize', position)
            window.visualViewport?.removeEventListener('scroll', position)
        }
    }, [open, visible.length])

    useLayoutEffect(() => {
        if (!open || !list.current) return
        const popup = list.current
        const row = popup.querySelector<HTMLElement>('[data-active]')
        if (!row) return
        if (row.offsetTop < popup.scrollTop) popup.scrollTop = row.offsetTop
        else if (row.offsetTop + row.offsetHeight > popup.scrollTop + popup.clientHeight)
            popup.scrollTop = row.offsetTop + row.offsetHeight - popup.clientHeight
    }, [open, active?.value])

    function choose(option: (typeof visible)[number]) {
        if (option.disabled || trigger.current?.matches(':disabled')) return
        setCursor(null)
        trigger.current?.focus({ preventScroll: true })
        if (current !== option) onChange(option.value)
    }

    function keyboard(e: KeyboardEvent<HTMLButtonElement>) {
        if (e.key === 'Tab') {
            setCursor(null)
            return
        }
        const last = enabled.length - 1
        if (last < 0 || e.metaKey || e.ctrlKey || e.nativeEvent.isComposing) return
        const start = Math.max(0, selected)
        if (e.key === 'Escape' && open) setCursor(null)
        else if (e.key === 'Enter' || e.key === ' ') {
            if (open) choose(active)
            else setCursor(start)
        } else if (e.key === 'Home') setCursor(0)
        else if (e.key === 'End') setCursor(last)
        else if (e.key === 'ArrowDown') setCursor(cursor === null ? start : Math.min(cursor + 1, last))
        else if (e.key === 'ArrowUp') setCursor(cursor === null ? start : Math.max(cursor - 1, 0))
        else if (e.key.length === 1 && !e.altKey) {
            const time = performance.now()
            const key = e.key.toLowerCase()
            const prev = prefix.current
            const text = time - prev.time > 650 || prev.text === key ? key : prev.text + key
            prefix.current = { time, text }
            const offset = (cursor ?? start) + (text.length === 1 ? 1 : 0)
            for (let i = 0; i <= last; i++) {
                const index = (i + offset) % enabled.length
                if (enabled[index].label.toLowerCase().startsWith(text)) {
                    setCursor(index)
                    break
                }
            }
        } else return
        e.preventDefault()
        e.stopPropagation()
    }

    return (
        <>
            <button
                type="button"
                role="combobox"
                ref={trigger}
                value={value}
                className={'atlas-select ' + className}
                aria-label={label}
                aria-required={required}
                aria-expanded={open}
                aria-controls={open ? id : undefined}
                aria-activedescendant={open ? id + '-' + visible.indexOf(active) : undefined}
                disabled={disabled || !enabled.length}
                onKeyDown={keyboard}
                onClick={(event) => {
                    event.currentTarget.focus({ preventScroll: true })
                    setCursor(open ? null : Math.max(0, selected))
                }}
            >
                <span>{current?.label}</span>
                <ChevronDown size={16} aria-hidden="true" />
            </button>
            {open &&
                createPortal(
                    <div
                        id={id}
                        popover="manual"
                        ref={list}
                        role="listbox"
                        aria-label={label}
                        className="atlas-options"
                        onMouseDown={(e) => {
                            if (e.target !== e.currentTarget) e.preventDefault()
                        }}
                    >
                        {visible.map((item, index) => (
                            <div
                                key={item.value}
                                id={id + '-' + index}
                                role="option"
                                aria-disabled={item.disabled}
                                aria-selected={item === current}
                                data-value={item.value}
                                data-active={item === active || undefined}
                                onPointerMove={(e) => {
                                    if (e.pointerType === 'mouse' && item !== active && !item.disabled)
                                        setCursor(enabled.indexOf(item))
                                }}
                                onClick={() => choose(item)}
                            >
                                <span>{item.label}</span>
                                {item === current && <Check size={16} aria-hidden="true" />}
                            </div>
                        ))}
                    </div>,
                    trigger.current?.closest('dialog') ?? document.body,
                )}
        </>
    )
}
