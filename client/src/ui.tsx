import { useState, useEffect, useLayoutEffect, useRef, type ReactNode, Component } from 'react'
import { CheckCircle2, CircleAlert, LoaderCircle, X } from 'lucide-react'
import { type Confirmation, type Toast, type Profile } from './shared'
import sphere from './atlas-sphere.png'

export function AtlasSphere({ alt = '' }: { alt?: string }) {
    return (
        <span className="atlas-sphere">
            <img src={sphere} alt={alt} width="645" height="644" fetchPriority="high" />
        </span>
    )
}

export function Loading() {
    return (
        <div className="empty row" role="status" aria-busy="true">
            <LoaderCircle className="spin" size={18} />
            Загрузка…
        </div>
    )
}
export function Problem({ text, retry }: { text: string; retry: () => void }) {
    return (
        <div className="error between" role="alert">
            <span>{text}</span>
            <button type="button" className="btn compact ghost" onClick={retry}>
                Повторить
            </button>
        </div>
    )
}
export function Avatar({ profile }: { profile: Profile }) {
    const [unavailable, fail] = useState('')
    const name = profile.nickname || profile.username || 'Atlas'
    return (
        <span className="avatar">
            {profile.avatar?.startsWith('https://') && unavailable !== profile.avatar ? (
                <img
                    referrerPolicy="no-referrer"
                    src={profile.avatar}
                    alt=""
                    onError={() => fail(profile.avatar)}
                />
            ) : (
                Array.from(name)[0].toUpperCase()
            )}
        </span>
    )
}
export function Modal({
    close,
    children,
    label,
    style = '',
}: {
    close: () => void
    children: ReactNode
    label: string
    style?: string
}) {
    const element = useRef<HTMLDialogElement>(null)
    // Close while the trigger is still in the document so focus returns to it.
    useLayoutEffect(() => {
        const dialog = element.current!
        dialog.showModal()
        return () => dialog.close()
    }, [])
    return (
        <dialog
            ref={element}
            className={'modal ' + style}
            aria-label={label}
            onCancel={(e) => {
                e.preventDefault()
                close()
            }}
            onClick={(e) => {
                if (e.target === e.currentTarget) close()
            }}
        >
            <div className="modal-body stack">
                <div className="between">
                    <h2>{label}</h2>
                    <button className="icon-btn" aria-label="Закрыть" onClick={close}>
                        <X size={20} />
                    </button>
                </div>
                {children}
            </div>
        </dialog>
    )
}
export function Overlays() {
    const [question, set] = useState<Confirmation>()
    const [notice, show] = useState<Toast>()
    useEffect(() => {
        let timer: number
        function notify(e: Event) {
            const notice = (e as CustomEvent<Toast>).detail
            show(notice)
            clearTimeout(timer)
            timer = window.setTimeout(() => show(undefined), notice.kind === 'error' ? 8000 : 3500)
        }
        function ask(e: Event) {
            set((older) => {
                older?.resolve(false)
                return (e as CustomEvent<Confirmation>).detail
            })
        }
        window.addEventListener('atlas-toast', notify)
        window.addEventListener('atlas-confirm', ask)
        return () => {
            clearTimeout(timer)
            window.removeEventListener('atlas-toast', notify)
            window.removeEventListener('atlas-confirm', ask)
        }
    }, [])
    function decide(value: boolean) {
        question?.resolve(value)
        set(undefined)
    }
    return (
        <>
            {notice && (
                <div className="toast row" role={notice.kind === 'error' ? 'alert' : 'status'}>
                    {notice.kind === 'error' ? (
                        <CircleAlert size={18} aria-hidden="true" />
                    ) : (
                        <CheckCircle2 size={18} aria-hidden="true" />
                    )}
                    <span>{notice.text}</span>
                    <button aria-label="Скрыть уведомление" className="icon-btn" onClick={() => show(undefined)}>
                        <X size={16} />
                    </button>
                </div>
            )}
            {question && (
                <Modal label={question.title} close={() => decide(false)}>
                    <p className="preserve">{question.description}</p>
                    <div className="row end">
                        <button className="btn" onClick={() => decide(false)}>
                            Назад
                        </button>
                        <button className="btn primary" onClick={() => decide(true)}>
                            {question.button}
                        </button>
                    </div>
                </Modal>
            )}
        </>
    )
}
export class Boundary extends Component<{ children: ReactNode }> {
    state = { failed: false }
    static getDerivedStateFromError() {
        return { failed: true }
    }
    render() {
        return this.state.failed ? (
            <Problem text="Не удалось отобразить раздел." retry={() => location.reload()} />
        ) : (
            this.props.children
        )
    }
}
