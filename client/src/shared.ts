import { useCallback, useEffect, useRef, useState } from 'react'

export interface Profile {
    id: string
    nickname: string
    username: string
    description: string
    avatar: string
    mini: boolean
    demo: boolean
}
export type PageProps = { page: string; param: string; profile: Profile }
export type ModelCategory = 'text' | 'image' | 'video' | 'audio'
export type CatalogModel = {
    model: string
    display_name: string | null
    capability: ModelCategory | 'unknown'
    verified: boolean
}
export function modelName(item: CatalogModel) {
    return item.display_name || item.model
}
export type Catalog = {
    connected: boolean
    models: CatalogModel[]
    assignments: Record<string, string>
}
export const textTasks = {
    chat: 'Чат',
    analysis: 'Аналитика',
    signal: 'Сигналы',
    news: 'Новости',
    post: 'Тексты постов',
    studio: 'Сценарии Studio',
    course: 'Курсы',
}
export const tasks: Record<string, string> = {
    ...textTasks,
    image: 'Иллюстрации',
    video: 'Генерация видео',
    audio: 'Озвучка',
}
export const uid = () => crypto.randomUUID()
export const size = (text: string) => new TextEncoder().encode(text).length
export function date(value?: string | null) {
    if (!value || !Number.isFinite(Date.parse(value))) return '—'
    return new Date(value).toLocaleString('ru-RU', {
        day: 'numeric',
        month: 'short',
        hour: '2-digit',
        minute: '2-digit',
    })
}
export function go(page: string, param: string | number = '') {
    location.hash = '#/' + page + (param ? '/' + param : '')
}
export type Toast = { text: string; kind: 'error' | 'ok' }
export function toast(text: string, kind: Toast['kind'] = 'ok') {
    window.dispatchEvent(new CustomEvent('atlas-toast', { detail: { text, kind } }))
}
export type Confirmation = { title: string; description: string; button: string; resolve: (ok: boolean) => void }
export function confirmAction(title: string, description: string, button = 'Подтвердить') {
    return new Promise<boolean>((resolve) => {
        window.dispatchEvent(new CustomEvent('atlas-confirm', { detail: { title, description, button, resolve } }))
    })
}
const messages: Record<string, string> = {
    owner_only: 'Войти может только владелец Atlas.',
    session_required: 'Сессия истекла. Войдите снова.',
    invalid_telegram_login: 'Telegram не подтвердил вход. Повторите попытку.',
    invalid_login_code: 'Неверный код. Введите его ещё раз.',
    code_expired: 'Код больше не действует. Запросите новый.',
    code_rate_limit: 'Попробуйте позже. Можно запросить один код в минуту и до 6 кодов за 15 минут.',
    code_delivery_failed: 'Не удалось подтвердить отправку. Проверьте, доступен ли бот Atlas в Telegram.',
    dependency_failed: 'Сервис временно недоступен. Попробуйте позже.',
    chat_unavailable: 'Проверьте назначение модели чата или дождитесь освобождения очереди.',
    cannot_cancel: 'Ответ уже обработан.',
    note_changed: 'Запись изменилась в другой вкладке. Скопируйте свой текст и откройте её заново.',
    invalid_profile: 'Проверьте длину полей и HTTPS-адрес фотографии.',
    access_check_failed: 'Сервис не подтвердил доступ. Проверьте права и срок действия токена.',
    catalog_unavailable: 'Не удалось получить модели Tooken Club. Проверьте ключ и доступность сервиса.',
    provider_disconnected: 'Подключите Tooken Club, чтобы обновить список моделей.',
    invalid_credential: 'Проверьте ключ. Он должен содержать минимум 16 символов без пробелов.',
    capability_unavailable: 'Модель не поддерживает эту задачу.',
    refresh_limited: 'Обновление доступно раз в 30 секунд.',
    stale_version: 'Версия устарела. Проверьте изменения перед повторной отправкой.',
    trading_disabled: 'На сервере отключена торговля.',
    request_conflict: 'Этот запрос уже обработан с другими параметрами.',
    review_required: 'Требуется заново проверить актуальную версию.',
    publishing_disabled: 'Публикации отключены на сервере.',
    timeout: 'Сервер не ответил вовремя. Проверьте результат перед повтором.',
    network: 'Нет связи с Atlas. Проверьте подключение и повторите попытку.',
}
export class ApiError extends Error {
    constructor(
        public status: number,
        public code: string,
    ) {
        super(
            messages[code] ||
                (
                    {
                        400: 'Проверьте введённые данные.',
                        401: 'Не удалось подтвердить вход.',
                        403: 'Операция запрещена.',
                        404: 'Запись не найдена.',
                        409: 'Состояние изменилось. Проверьте текущую версию.',
                        413: 'Слишком большой объём данных.',
                        422: 'Операция недоступна с текущими настройками.',
                        429: 'Слишком много запросов. Повторите чуть позже.',
                        502: 'Внешний сервис недоступен.',
                        503: 'Сервис временно недоступен.',
                    } as Record<number, string>
                )[status] ||
                'Не удалось получить ответ сервера.',
        )
    }
}
export function errorText(e: unknown) {
    if (e instanceof TypeError || (e instanceof DOMException && e.name === 'AbortError')) return messages.network
    return e instanceof Error ? e.message : 'Не удалось выполнить действие.'
}

// Access tokens survive reloads in this tab only. Never put credentials into URLs.
let bearer = ''
const sessionKey = 'atlas.session.v1'
export function session(token: string) {
    bearer = token
    if (!token) window.dispatchEvent(new Event('atlas-forget'))
    try {
        if (token) sessionStorage.setItem(sessionKey, token)
        else {
            sessionStorage.removeItem(sessionKey)
            sessionStorage.removeItem('atlas.launch')
        }
    } catch {
        /* Restricted WebViews still support an in-memory session. */
    }
}
export function restore() {
    try {
        bearer = sessionStorage.getItem(sessionKey) || ''
    } catch {
        bearer = ''
    }
    return !!bearer
}

async function request(path: string, body?: unknown, signal?: AbortSignal, binary = false) {
    const local = new AbortController()
    const cancel = () => local.abort()
    const timeout = setTimeout(cancel, body === undefined && !binary ? 20000 : 115000)
    if (signal?.aborted) cancel()
    signal?.addEventListener('abort', cancel, { once: true })
    // Login attempts are independent of any previous session in this tab.
    const token = path.startsWith('/auth/') && path !== '/auth/logout' ? '' : bearer
    const headers: Record<string, string> = {}
    if (token) headers.Authorization = 'Bearer ' + token
    if (body !== undefined) headers['Content-Type'] = 'application/json'
    try {
        const res = await fetch('/api/v1' + path, {
            headers,
            signal: local.signal,
            method: body === undefined ? 'GET' : 'POST',
            body: body === undefined ? undefined : JSON.stringify(body),
            redirect: 'error',
            credentials: 'omit',
            cache: 'no-store',
            mode: 'same-origin',
        })
        if (!res.ok) {
            const problem = await res.json().catch(() => ({}))
            if (res.status === 401 && token && token === bearer) {
                session('')
                window.dispatchEvent(new Event('atlas-expired'))
            }
            throw new ApiError(res.status, problem?.error || 'http_error')
        }
        return binary ? await res.blob() : await res.json()
    } catch (e) {
        if (e instanceof ApiError || signal?.aborted) throw e
        throw new ApiError(0, local.signal.aborted ? 'timeout' : 'network')
    } finally {
        clearTimeout(timeout)
        signal?.removeEventListener('abort', cancel)
    }
}
export const get = <T>(path: string, signal?: AbortSignal): Promise<T> => request(path, undefined, signal)
export async function post<T>(path: string, body: unknown = {}): Promise<T> {
    const result = await request(path, body)
    if (path === '/ai/connect') stamp('catalog')
    if (body && typeof body === 'object') {
        if (
            (path === '/integrations/connect' &&
                'service' in body &&
                (body.service === 'youtube' || body.service === 'threads')) ||
            (path === '/settings/update' && 'channel_id' in body && body.channel_id)
        )
            stamp('audienceChanged')
    }
    return result
}
export const file = (path: string, signal?: AbortSignal): Promise<Blob> => request(path, undefined, signal, true)
export async function download(path: string, filename: string) {
    const blob = await file(path)
    const link = document.createElement('a')
    link.href = URL.createObjectURL(blob)
    link.download = filename
    document.body.append(link)
    link.click()
    link.remove()
    setTimeout(() => URL.revokeObjectURL(link.href), 60000)
}

// Keep only timestamps across tabs. Catalog entries, credentials and assignments stay on the server.
const timestamps = { catalog: 0, audience: 0, audienceChanged: 0 }
type Stamp = keyof typeof timestamps
function stamp(key: Stamp) {
    timestamps[key] = Date.now()
    try {
        localStorage.setItem('atlas.sync.' + key, String(timestamps[key]))
    } catch {
        /* Storage may be disabled in Telegram's webview. */
    }
}
function lastSync(key: Stamp) {
    try {
        return Number(localStorage.getItem('atlas.sync.' + key)) || timestamps[key]
    } catch {
        return timestamps[key]
    }
}

// These two endpoints contact external services. Never use them as the UI polling loop.
export function useServiceSync(service: 'catalog' | 'audience', snapshot: unknown, reload: () => void) {
    useEffect(() => {
        if (!snapshot || document.hidden || !navigator.onLine) return
        const previous = lastSync(service)
        const elapsed = Date.now() - previous
        if (service === 'audience' && lastSync('audienceChanged') <= previous) return
        if (elapsed >= 0 && elapsed < (service === 'catalog' ? 1800000 : 30000)) return
        // Claim the interval before the request. A failed POST isn't retried by a focus event.
        stamp(service)
        let current = true
        void post(service === 'catalog' ? '/ai/refresh' : '/statistics/refresh')
            .then(() => {
                if (current) reload()
            })
            .catch((e) => {
                if (!current) return
                if (e instanceof ApiError && e.code === 'provider_disconnected') reload()
                else toast(errorText(e), 'error')
            })
        return () => {
            current = false
        }
    }, [service, snapshot, reload])
}

// A tab can receive pageshow, visibilitychange and focus for one return.
export function onReturn(resume: () => void, pause: () => void) {
    let last = -Infinity
    function check(event: Event) {
        if (document.hidden || !navigator.onLine || event.type === 'pagehide') {
            pause()
            last = -Infinity
        } else if (performance.now() - last > 300) {
            last = performance.now()
            resume()
        }
    }
    const events = ['focus', 'online', 'offline', 'pagehide', 'pageshow']
    for (const name of events) window.addEventListener(name, check)
    document.addEventListener('visibilitychange', check)
    return () => {
        for (const name of events) window.removeEventListener(name, check)
        document.removeEventListener('visibilitychange', check)
    }
}

export function useData<T>(path: string | null, intervalMs = 0, refreshOnReturn = true) {
    const [state, set] = useState<{ path: string | null; data?: T; loading: boolean; error: string }>({
        path: null,
        loading: false,
        error: '',
    })
    const read = useRef(() => {})
    const reload = useCallback(() => read.current(), [])
    useEffect(() => {
        if (!path) {
            read.current = () => {}
            set({ path: null, loading: false, error: '' })
            return
        }
        let timer: number | undefined
        const controller = new AbortController()
        let fetching = false
        let pending = false
        let failures = 0
        const pause = () => window.clearTimeout(timer)
        const fetchNext = async (explicit = false) => {
            window.clearTimeout(timer)
            if (controller.signal.aborted) return
            if (fetching || document.hidden) {
                // A mutation may have finished during a read. Discard its stale response
                // and allow at most one follow-up GET, even after several reloads.
                if (explicit) pending = true
                return
            }
            fetching = true
            pending = false
            if (explicit)
                set((prev) =>
                    prev.path === path ? { ...prev, loading: true } : { path, loading: true, error: '' },
                )
            let delay = intervalMs
            try {
                const data = await get<T>(path, controller.signal)
                if (!controller.signal.aborted && !pending) {
                    set({ path, data, error: '', loading: false })
                    failures = 0
                }
            } catch (e) {
                if (controller.signal.aborted || pending) return
                set((prev) => ({ ...prev, loading: false, error: errorText(e) }))
                if (e instanceof ApiError && (e.status === 0 || e.status >= 500 || e.status === 429)) {
                    delay = Math.min(30000, 2000 * 2 ** failures++)
                } else delay = 0
            } finally {
                fetching = false
                if (!controller.signal.aborted && !document.hidden && navigator.onLine) {
                    if (pending) void fetchNext(true)
                    else if (delay > 0) timer = window.setTimeout(fetchNext, delay)
                }
            }
        }
        function resume() {
            if (refreshOnReturn || pending || failures || intervalMs) void fetchNext(pending)
        }
        read.current = () => void fetchNext(true)
        void fetchNext(true)
        const unsubscribe = onReturn(resume, pause)
        return () => {
            read.current = () => {}
            controller.abort()
            pause()
            unsubscribe()
        }
    }, [path, intervalMs, refreshOnReturn])
    const same = path === state.path
    return {
        data: same ? state.data : undefined,
        error: same ? state.error : '',
        loading: same ? state.loading : !!path,
        reload,
    }
}
