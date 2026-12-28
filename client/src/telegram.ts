import { post, session, restore, get, type Profile, ApiError } from './shared'
type TelegramApp = {
    initData: string
    ready(): void
    expand(): void
    isVersionAtLeast?(version: string): boolean
    setHeaderColor?(color: string): void
    setBackgroundColor?(color: string): void
    BackButton?: { show(): void; hide(): void; onClick(cb: () => void): void; offClick(cb: () => void): void }
}
declare global {
    interface Window {
        Telegram?: {
            WebApp?: TelegramApp
            Login?: {
                auth(
                    options: { client_id: number; scope: string[]; lang: string; nonce: string },
                    callback: (r: { id_token?: string; error?: string }) => void,
                ): void
            }
        }
    }
}

function loadScript(src: string, message: string) {
    return new Promise<void>((resolve, reject) => {
        const script = document.createElement('script')
        script.src = src
        const failed = () => {
            clearTimeout(timer)
            script.remove()
            reject(new Error(message))
        }
        const timer = window.setTimeout(failed, 15000)
        script.onerror = failed
        script.onload = () => {
            clearTimeout(timer)
            resolve()
        }
        document.head.append(script)
    })
}

export async function prepareLogin() {
    if (window.Telegram?.Login?.auth) return
    const message = 'Не удалось загрузить вход через Telegram. Проверьте подключение.'
    await loadScript('https://oauth.telegram.org/js/telegram-login.js?6', message)
    if (!window.Telegram?.Login?.auth) throw new Error(message)
}

export let mini: TelegramApp | undefined
async function prepareTelegram(previous: string) {
    if (mini) return
    if (!window.Telegram?.WebApp?.initData) {
        const launching = [location.hash, location.search].some((part) =>
            /[#?&]tgWebApp(Data|Version|Platform|StartParam)=/.test(part),
        )
        if (!launching && (!previous || previous === 'web')) return
        await loadScript(
            'https://telegram.org/js/telegram-web-app.js?65',
            'Не удалось загрузить Telegram Mini App. Проверьте подключение.',
        )
    }
    if (!window.Telegram?.WebApp?.initData) throw new Error('Откройте Mini App заново из Telegram.')
    mini = window.Telegram.WebApp
    mini.ready()
    mini.expand()
    syncTelegramTheme()
}
export function syncTelegramTheme() {
    const color = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]')?.content
    if (mini?.isVersionAtLeast?.('6.9') && color) {
        mini.setHeaderColor?.(color)
        mini.setBackgroundColor?.(color)
    }
}
export function target(value: string) {
    if (value === 'courses') return 'courses'
    const match = /^(news|signal|trade|studio|course|post|delivery|blocked)_(\d{1,18})(?:_\d+)?$/.exec(value)
    if (!match) return ''
    const routes: Record<string, string> = {
        news: 'news',
        signal: 'signals',
        trade: 'trades',
        studio: 'studio',
        course: 'courses',
        post: 'editor',
        blocked: 'editor',
        delivery: 'editor',
    }
    return routes[match[1]] + '/' + match[2]
}

// Parameters select a view only. Nothing here authorizes an operation.
function launch() {
    const query = new URLSearchParams(location.search)
    const destination = target(
        new URLSearchParams(mini?.initData).get('start_param') ||
            query.get('tgWebAppStartParam') ||
            query.get('startapp') ||
            '',
    )
    if (!location.hash.startsWith('#/') || query.has('startapp') || query.has('tgWebAppStartParam')) {
        history.replaceState(null, '', location.pathname + '#/' + (destination || 'chat'))
    }
}

type Session = { token: string; mini: boolean; expires_at: string }
// A Telegram WebView may be reused across launches. Never apply the previous
// launch's session to another signed payload, even in the same tab.
async function launchId() {
    if (!mini) return 'web'
    const bytes = new TextEncoder().encode(mini.initData)
    const digest = await crypto.subtle.digest('SHA-256', bytes)
    return Array.from(new Uint8Array(digest), (n) => n.toString(16).padStart(2, '0')).join('')
}
export async function exchange(method: 'mini' | 'oidc', proof: string) {
    const result = await post<Session>(
        '/auth/' + method,
        method === 'mini' ? { initData: proof } : { id_token: proof },
    )
    return startSession(result)
}
export async function verifyCode(challenge: string, code: string) {
    return startSession(await post<Session>('/auth/code/verify', { challenge, code }))
}
async function startSession(result: Session) {
    const id = await launchId()
    try {
        sessionStorage.setItem('atlas.launch', id)
    } catch {
        /* Memory-only mode. */
    }
    session(result.token)
    return get<Profile>('/profile')
}
export async function boot() {
    let previous = ''
    try {
        previous = sessionStorage.getItem('atlas.launch') || ''
    } catch {
        /* No saved launch. */
    }
    await prepareTelegram(previous)
    launch()
    const saved = restore()
    if (saved && previous !== (await launchId())) session('')
    else if (saved) {
        try {
            const me = await get<Profile>('/profile')
            if (me.mini === !!mini) return me
        } catch (e) {
            if (!(e instanceof ApiError && e.status === 401)) throw e
        }
        session('')
    }
    if (mini) return exchange('mini', mini.initData)
    return null
}
