import {
    memo,
    useCallback,
    useMemo,
    useState,
    useRef,
    useEffect,
    useLayoutEffect,
    type Dispatch,
    type SetStateAction,
} from 'react'
import {
    ArrowUp,
    ChevronDown,
    Copy,
    ArrowRight,
    PencilLine,
    Newspaper,
    ChartNoAxesCombined,
    Clapperboard,
    PenLine,
    Square,
    LoaderCircle,
    Settings2,
    Check,
    Paperclip,
} from 'lucide-react'
import Markdown from 'react-markdown'
import remarkGfm from 'remark-gfm'
import { ApiError, type Catalog, date, errorText, go, modelName, post, size, toast, uid, useData } from './shared'
import { AtlasSphere, Loading, Problem } from './ui'
import { Select } from './Select'
import {
    type ChatFile,
    ChatFiles,
    encodeFiles,
    fileAccept,
    fileProblem,
    maxFiles,
    validateFiles,
} from './ChatFiles'

type Message = {
    id: number
    request_id: string
    message: string
    attachments?: ChatFile[]
    attachment_error?: string | null
    reply: string | null
    created_at: string
    status: 'queued' | 'running' | 'succeeded' | 'failed' | 'unknown' | 'cancelled'
}
const actions = [
    { icon: ChartNoAxesCombined, label: 'Контракты', page: 'favorites', param: '' },
    { icon: Newspaper, label: 'Новости', page: 'news', param: '' },
    { icon: PenLine, label: 'Новый пост', page: 'editor', param: 'new' },
    { icon: Clapperboard, label: 'Новый ролик', page: 'studio', param: 'new' },
]
function isActive(m: Message) {
    return m.status === 'queued' || m.status === 'running'
}
const status = {
    queued: 'В очереди',
    running: 'Готовлю ответ',
    failed: 'Не удалось получить ответ от модели.',
    unknown: 'Ответ не получен. Провайдер мог списать средства за запрос.',
    cancelled: 'Остановлено',
    succeeded: '',
}

function Model({
    catalog,
    reload,
    busy,
    setBusy,
    locked,
}: {
    catalog?: Catalog
    reload: () => void
    busy: boolean
    setBusy: (value: boolean) => void
    locked: boolean
}) {
    const value = catalog?.assignments.chat
    const options = catalog?.models.filter((m) => m.capability === 'text') || []
    const selected = options.find((m) => m.model === value)
    if (!catalog) return <span className="muted small">Загрузка моделей…</span>
    if (!catalog.connected || !options.length)
        return (
            <button type="button" className="model" onClick={() => go('settings', 'ai')}>
                <Settings2 size={16} />
                {catalog.connected ? 'Настроить модель' : 'Подключить Tooken Club'}
                <ArrowRight size={15} />
            </button>
        )
    async function assign(model: string) {
        if (!model || busy || locked) return
        setBusy(true)
        try {
            await post('/ai/assign', { task: 'chat', model })
            reload()
        } catch (e) {
            toast(errorText(e), 'error')
        } finally {
            setBusy(false)
        }
    }
    return (
        <label className="model">
            <Settings2 size={16} />
            <span>{busy ? 'Сохранение…' : selected ? modelName(selected) : 'Выбрать модель'}</span>
            <ChevronDown size={15} />
            <Select
                aria-label="Модель чата"
                value={value || ''}
                disabled={busy || locked}
                onChange={(id) => void assign(id)}
            >
                {!value && (
                    <option value="" disabled>
                        Выбрать модель
                    </option>
                )}
                {options.map((m) => (
                    <option key={m.model} value={m.model}>
                        {modelName(m)}
                    </option>
                ))}
            </Select>
        </label>
    )
}

const Reply = memo(function Reply({ item, onEdit }: { item: Message; onEdit: (item: Message) => void }) {
    const [copied, mark] = useState(false)
    const copy = async () => {
        try {
            await navigator.clipboard.writeText(item.reply!)
            mark(true)
            setTimeout(() => mark(false), 1800)
        } catch {
            toast('Выделите текст, чтобы скопировать ответ.', 'error')
        }
    }
    return (
        <article className="turn">
            <div className="question">
                <ChatFiles files={item.attachments} />
                {item.message && <div>{item.message}</div>}
            </div>
            <div className="assistant">
                <img src="/atlas.svg" alt="" width="24" />
                <div>
                    <div className="row">
                        <strong>Atlas</strong>
                        <time className="muted small">{date(item.created_at)}</time>
                    </div>
                    {item.reply && (
                        <div className="prose">
                            <Markdown
                                remarkPlugins={[remarkGfm]}
                                skipHtml
                                components={{
                                    a: ({ href, children }) =>
                                        href?.startsWith('https://') ? (
                                            <a href={href} target="_blank" rel="noopener noreferrer">
                                                {children}
                                            </a>
                                        ) : (
                                            <>{children}</>
                                        ),
                                    img: ({ alt }) => <span>{alt}</span>,
                                }}
                            >
                                {item.reply}
                            </Markdown>
                            {!isActive(item) && (
                                <button className="icon-btn" aria-label="Скопировать ответ" onClick={copy}>
                                    {copied ? <Check size={16} /> : <Copy size={16} />}
                                </button>
                            )}
                        </div>
                    )}
                    {item.status !== 'succeeded' && !(isActive(item) && item.reply) && (
                        <div className="row muted" role="status">
                            {isActive(item) && <span className="thinking" />}
                            {item.status === 'failed' && item.reply
                                ? 'Ответ прерван. Показана полученная часть.'
                                : fileProblem(item.attachment_error, item.attachments) || status[item.status]}
                            {!isActive(item) && (
                                <button className="btn compact ghost" onClick={() => onEdit(item)}>
                                    <PencilLine size={14} />
                                    {item.attachments?.length ? 'Исправить сообщение' : 'Изменить вопрос'}
                                </button>
                            )}
                        </div>
                    )}
                </div>
            </div>
        </article>
    )
})

type Fragment = Pick<Message, 'status' | 'attachment_error'> & { delta: string; offset: number }
type ChatRow = Message & { offset?: number }

function useChatHistory() {
    const history = useData<Message[]>('/chat', 30000)
    const [latest, setLatest] = useState<ChatRow>()
    const rows = useMemo<ChatRow[]>(() => {
        const messages = history.data || []
        if (!latest) return messages
        const saved = messages.find((row) => row.request_id === latest.request_id)
        if (!saved) return [...messages, latest]
        if (!isActive(saved)) return messages
        return messages.map((row) => (row === saved ? latest : row))
    }, [history.data, latest])
    const pending = rows.find(isActive)
    // The cursor counts Unicode code points, not UTF-16 code units.
    const offset = useMemo(() => pending?.offset ?? Array.from(pending?.reply || '').length, [pending])
    const stream = useData<Fragment>(
        pending ? `/chat/stream?request_id=${encodeURIComponent(pending.request_id)}&offset=${offset}` : null,
        180,
    )
    useEffect(() => {
        const part = stream.data
        if (!pending || !part || (!part.delta && pending.status === part.status)) return
        const reply = (pending.reply || '') + part.delta
        const item = {
            ...pending,
            reply,
            status: part.status,
            offset: part.offset,
            attachment_error: part.attachment_error,
        }
        setLatest(item)
        if (!isActive(item)) history.reload()
    }, [stream.data, pending, history.reload])
    return { history, stream, rows, pending, setLatest }
}

export type ChatDraft = { text: string; key: string; files?: File[] }

function greeting(name?: string) {
    const hour = new Date().getHours()
    const text = hour < 5 ? 'Доброй ночи' : hour < 12 ? 'Доброе утро' : hour < 18 ? 'Добрый день' : 'Добрый вечер'
    const title = name?.trim()
    if (!title || title.length > 24 || title === 'Владелец') return text
    return text + ', ' + title
}

export function Chat({
    draft,
    update,
    nickname,
}: {
    draft: ChatDraft
    update: Dispatch<SetStateAction<ChatDraft>>
    nickname?: string
}) {
    const { history, stream, rows, pending, setLatest } = useChatHistory()
    const catalog = useData<Catalog>('/ai/models', 60000)
    const [assigning, setAssigning] = useState(false)
    const [sending, setSending] = useState(false)
    const [stopping, setStopping] = useState(false)
    const [failure, setFailure] = useState('')
    const [dragging, setDragging] = useState(false)
    const [fileError, setFileError] = useState('')
    const picker = useRef<HTMLInputElement>(null)
    const lastUpload = useRef<ChatDraft | null>(null)
    const files = draft.files || []
    const input = useRef<HTMLTextAreaElement>(null)
    const scroll = useRef<HTMLDivElement>(null)
    const stick = useRef(true)
    const ready = !!catalog.data?.connected && !!catalog.data.assignments.chat
    useLayoutEffect(() => {
        if (stick.current && scroll.current) scroll.current.scrollTop = scroll.current.scrollHeight
    }, [rows, files.length, failure, fileError])
    // Keep the last reply visible as the composer gains rows or the keyboard opens.
    const hasHistory = rows.length > 0
    useLayoutEffect(() => {
        const view = scroll.current
        if (!view) return
        const observer = new ResizeObserver(() => {
            if (stick.current) view.scrollTop = view.scrollHeight
        })
        observer.observe(view)
        return () => observer.disconnect()
    }, [hasHistory])
    useEffect(() => {
        if (
            lastUpload.current &&
            rows.some((r) => r.request_id === lastUpload.current?.key && r.status === 'succeeded')
        )
            lastUpload.current = null
    }, [rows])
    useLayoutEffect(() => {
        if (input.current) {
            input.current.style.height = 'auto'
            input.current.style.height = input.current.scrollHeight + 'px'
        }
    }, [draft.text, !!history.data, rows.length === 0])
    const tooBig = size(draft.text) > 16384
    const cannotSend =
        sending ||
        assigning ||
        tooBig ||
        !!fileError ||
        (!draft.text.trim() && !files.length) ||
        (!!files.length && (catalog.loading || !!catalog.error))
    function edit(text: string, nextFiles = files) {
        update({ key: uid(), text, files: nextFiles })
        setFailure('')
    }
    function changeFiles(next: File[]) {
        if (sending) return
        const problem = validateFiles(next)
        setFileError(problem || '')
        if (!problem) edit(draft.text, next)
        input.current?.focus()
    }
    function addFiles(selected: FileList) {
        if (selected.length) changeFiles([...files, ...selected])
    }
    const editQuestion = useCallback(
        (item: Message) => {
            if (sending) return
            // Only the most recent failed upload may still be available in this tab.
            const previous = lastUpload.current?.key === item.request_id ? lastUpload.current.files : undefined
            if (input.current?.value || files.length) {
                toast('Сначала отправьте или уберите текущий черновик.', 'error')
                return
            }
            update({ key: uid(), text: item.message, files: previous })
            setFailure('')
            setFileError('')
            input.current?.focus()
            if (item.attachments?.length && !previous?.length) picker.current?.click()
        },
        [sending, files.length, update],
    )
    async function submit() {
        const message = draft.text.trim()
        if (pending || cannotSend || !catalog.data) return
        if (!ready) {
            if (catalog.data.connected && catalog.data.models.some((m) => m.capability === 'text')) {
                input.current?.form?.querySelector<HTMLButtonElement>('[role="combobox"]')?.focus()
                return
            }
            go('settings', 'ai')
            return
        }
        setSending(true)
        setFailure('')
        try {
            const attachments = files.length ? await encodeFiles(files) : undefined
            const item = await post<Message>('/chat/send', { request_id: draft.key, message, attachments })
            stick.current = true
            lastUpload.current = files.length ? draft : null
            setLatest(item)
            const next = { key: uid(), text: '' }
            update((current) => (current.key === draft.key ? next : current))
            if (!isActive(item)) history.reload()
        } catch (e) {
            setFailure((e instanceof ApiError && fileProblem(e.code)) || errorText(e))
        } finally {
            setSending(false)
            if (!matchMedia('(pointer:coarse)').matches) input.current?.focus()
        }
    }
    async function stop(item: Message) {
        if (stopping) return
        setStopping(true)
        try {
            setLatest(await post<Message>('/chat/cancel', { request_id: item.request_id }))
        } catch (e) {
            toast(errorText(e), 'error')
        } finally {
            setStopping(false)
            history.reload()
        }
    }
    if (!history.data) return history.error ? <Problem text={history.error} retry={history.reload} /> : <Loading />
    const first = rows.length === 0
    return (
        <section
            className={'chat ' + (first ? 'fresh' : '')}
            onPaste={(e) => {
                if (!e.clipboardData.files.length) return
                e.preventDefault()
                addFiles(e.clipboardData.files)
            }}
            onDragOver={(e) => {
                if (!e.dataTransfer.types.includes('Files')) return
                e.preventDefault()
                e.dataTransfer.dropEffect = sending ? 'none' : 'copy'
                setDragging(!sending)
            }}
            onDragLeave={(e) => {
                if (!(e.relatedTarget instanceof Node && e.currentTarget.contains(e.relatedTarget)))
                    setDragging(false)
            }}
            onDrop={(e) => {
                setDragging(false)
                if (!e.dataTransfer.types.includes('Files')) return
                e.preventDefault()
                addFiles(e.dataTransfer.files)
            }}
        >
            {dragging && (
                <div className="chat-file-drop">
                    <Paperclip size={22} />
                    Прикрепить к сообщению
                </div>
            )}
            {first ? (
                <div className="welcome chat-width">
                    <AtlasSphere />
                    <h1>{greeting(nickname)}</h1>
                </div>
            ) : (
                <div
                    className="history"
                    ref={scroll}
                    onScroll={(e) => {
                        const view = e.currentTarget
                        stick.current = view.scrollHeight - view.clientHeight - view.scrollTop < 100
                    }}
                >
                    <div className="chat-width">
                        {rows.map((item) => (
                            <Reply key={item.id} item={item} onEdit={editQuestion} />
                        ))}
                    </div>
                </div>
            )}
            <div className="chat-width compose">
                {history.error && <Problem text={history.error} retry={history.reload} />}
                {stream.error && <Problem text={stream.error} retry={stream.reload} />}
                {catalog.error && <Problem text={catalog.error} retry={catalog.reload} />}
                {failure && (
                    <div role="alert" className="error">
                        {failure}{' '}
                        {files.length ? 'Вложения остались в черновике.' : 'Текст сохранён в поле ввода.'}
                    </div>
                )}
                {fileError && (
                    <div className="error between" role="alert">
                        <span>{fileError}</span>
                        <button className="btn compact ghost" type="button" onClick={() => setFileError('')}>
                            Понятно
                        </button>
                    </div>
                )}
                <form
                    className="composer"
                    onSubmit={(e) => {
                        e.preventDefault()
                        void submit()
                    }}
                >
                    <input
                        hidden
                        type="file"
                        aria-label="Вложения к сообщению"
                        ref={picker}
                        multiple
                        accept={fileAccept}
                        disabled={sending}
                        onChange={(e) => {
                            if (e.target.files) addFiles(e.target.files)
                            e.target.value = ''
                        }}
                    />
                    {files.length > 0 && (
                        <div className="chat-file-draft">
                            <ChatFiles
                                files={files}
                                disabled={sending}
                                remove={(index) => changeFiles(files.filter((_, i) => i !== index))}
                            />
                            <div className="small muted" role="status" id="chat-files-notice">
                                Вложения получит выбранная модель.
                            </div>
                        </div>
                    )}
                    <textarea
                        value={draft.text}
                        readOnly={sending}
                        onChange={(e) => edit(e.target.value)}
                        aria-label="Сообщение"
                        ref={input}
                        placeholder="Сообщение для Atlas"
                        rows={1}
                        onKeyDown={(e) => {
                            if (
                                e.key === 'Enter' &&
                                !e.shiftKey &&
                                !e.nativeEvent.isComposing &&
                                !matchMedia('(pointer:coarse)').matches
                            ) {
                                e.preventDefault()
                                void submit()
                            }
                        }}
                    />
                    <div className="between">
                        <div className="chat-input-tools">
                            <button
                                type="button"
                                className="icon-btn"
                                aria-label="Прикрепить файлы"
                                title="Прикрепить до 4 файлов общим размером до 6 МБ"
                                disabled={sending || files.length >= maxFiles}
                                onClick={() => picker.current?.click()}
                            >
                                <Paperclip size={19} aria-hidden />
                            </button>
                            {(!catalog.error || catalog.data) && (
                                <Model
                                    catalog={catalog.data}
                                    reload={catalog.reload}
                                    busy={assigning}
                                    setBusy={setAssigning}
                                    locked={sending || !!pending?.attachments?.length}
                                />
                            )}
                        </div>
                        {pending ? (
                            <button
                                type="button"
                                className="send"
                                disabled={stopping}
                                aria-label="Остановить"
                                title="Остановить"
                                onClick={() => void stop(pending)}
                            >
                                <Square size={16} fill="currentColor" aria-hidden="true" />
                            </button>
                        ) : (
                            ready && (
                                <button
                                    type="submit"
                                    className="send"
                                    disabled={cannotSend}
                                    aria-label="Отправить сообщение"
                                    aria-describedby={files.length ? 'chat-files-notice' : undefined}
                                    title="Отправить сообщение"
                                >
                                    {sending ? (
                                        <LoaderCircle size={19} className="spin" />
                                    ) : (
                                        <ArrowUp size={23} strokeWidth={2.25} />
                                    )}
                                </button>
                            )
                        )}
                    </div>
                    {tooBig && (
                        <span role="alert" className="negative">
                            Сократите сообщение до 16 КБ или отправьте его по частям.
                        </span>
                    )}
                </form>
                {first && (
                    <div className="quick">
                        {actions.map(({ icon: Icon, label, page, param }) => (
                            <button key={page} onClick={() => go(page, param)}>
                                <Icon size={16} />
                                {label}
                            </button>
                        ))}
                    </div>
                )}
            </div>
        </section>
    )
}
