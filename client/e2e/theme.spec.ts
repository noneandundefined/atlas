import { expect, test, type Locator } from '@playwright/test'
import { button, fits, screenshot } from './session'

async function readable(locator: Locator) {
    await expect(locator).toBeVisible()
    const ratio = await locator.evaluate((node) => {
        function luminance(css: string) {
            const [r, g, b] = css
                .match(/\d+/g)!
                .slice(0, 3)
                .map((part) => {
                    const v = Number(part) / 255
                    return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4
                })
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        let surface = node
        while (getComputedStyle(surface).backgroundColor === 'rgba(0, 0, 0, 0)' && surface.parentElement)
            surface = surface.parentElement
        const ink = luminance(getComputedStyle(node).color)
        const paper = luminance(getComputedStyle(surface).backgroundColor)
        return (Math.max(ink, paper) + 0.05) / (Math.min(ink, paper) + 0.05)
    })
    expect(ratio, locator.toString()).toBeGreaterThanOrEqual(4.5)
}

test('Светлая тема сохраняется между входом и рабочим столом, предпросмотр Telegram независим', async ({
    page,
}) => {
    const api: Record<string, unknown> = {
        '/auth/challenge': { method: 'telegram_code' },
        '/auth/code/request': { challenge: 'a'.repeat(64), expires_in: 300, retry_after: 60 },
        '/auth/code/verify': { token: 'fixture', mini: false },
        '/profile': { nickname: 'Артём', id: 10001, mini: false, demo: true },
        '/ai/models': { connected: false, models: [], assignments: {} },
        '/notifications': [],
        '/chat': [],
        '/settings': { publishing: false },
        '/posts': { items: [] },
    }
    await page.route('**/api/v1/**', (route) => {
        const path = new URL(route.request().url()).pathname.slice('/api/v1'.length)
        return path in api ? route.fulfill({ json: api[path] }) : route.abort()
    })
    await page.goto('/')
    const theme = page.getByRole('switch', { name: 'Светлая тема' })
    const root = page.locator('html')
    await expect(theme).not.toBeChecked()
    await expect(root).toHaveCSS('color-scheme', 'dark')
    await theme.click()
    await expect(root).toHaveCSS('color-scheme', 'light')
    const login = button(page, 'Получить код в Telegram')
    await readable(login)
    await screenshot(page, 'light-login')
    await login.click()
    await page.getByLabel('Код от бота Atlas в Telegram').fill('00123456')
    await button(page, 'Войти').click()
    await expect(page.locator('.composer')).toBeVisible()
    await expect(theme).toBeChecked()
    await page.reload()
    await expect(page.locator('.composer')).toHaveCSS('background-color', 'rgb(255, 255, 255)')
    await expect(theme).toBeChecked()
    await readable(page.locator('.sidebar nav a[aria-current]'))
    await readable(page.locator('.sidebar .eyebrow').first())
    await screenshot(page, 'light-chat')
    await button(page, 'Найти раздел').click()
    await readable(page.getByRole('option', { selected: true }))
    await page.keyboard.press('Escape')
    await page.goto('/#/settings/profile')
    await readable(page.getByLabel('Никнейм'))
    await screenshot(page, 'light-desktop')
    for (const width of [320, 390]) {
        await page.setViewportSize({ width, height: 844 })
        await fits(page)
        await expect(theme).toBeInViewport({ ratio: 1 })
    }
    await screenshot(page, 'light-mobile')
    await page.goto('/#/editor/new')
    await page.getByLabel('Текст поста', { exact: true }).fill('Проверка оформления')
    await button(page, 'Предпросмотр').click()
    await button(page, 'Тёмная тема Telegram').click()
    await expect(theme).toBeChecked()
    await expect(root).toHaveCSS('color-scheme', 'light')
    await button(page, 'Светлая тема Telegram').click()
    await theme.press('Space')
    await expect(root).toHaveCSS('color-scheme', 'dark')
    await expect(button(page, 'Тёмная тема Telegram')).toBeVisible()
    await fits(page)
})

test('Оформление Mini App переключается без доступа к локальному хранилищу', async ({ page }) => {
    await page.addInitScript(() => {
        Object.defineProperty(window, 'localStorage', {
            get() {
                throw new DOMException('Unavailable', 'SecurityError')
            },
        })
    })
    await page.route('https://telegram.org/js/telegram-web-app.js*', (route) =>
        route.fulfill({
            contentType: 'text/javascript',
            body: `window.Telegram = { WebApp: {
                initData: 'fixture', ready(){}, expand(){}, isVersionAtLeast(){return true},
                setHeaderColor(color){ document.body.dataset.header = color },
                setBackgroundColor(color){ document.body.dataset.background = color }
            } }`,
        }),
    )
    await page.route('**/api/v1/**', (route) => {
        const path = new URL(route.request().url()).pathname
        if (path.endsWith('/auth/mini')) return route.fulfill({ json: { token: 'fixture', mini: true } })
        if (path.endsWith('/profile')) return route.fulfill({ json: { id: 10001, mini: true, demo: true } })
        if (path.endsWith('/ai/models'))
            return route.fulfill({ json: { connected: false, models: [], assignments: {} } })
        return route.fulfill({ json: [] })
    })
    await page.setViewportSize({ width: 360, height: 760 })
    await page.goto('/#tgWebAppPlatform=web')
    const body = page.locator('body')
    await expect(body).toHaveAttribute('data-header', '#101010')
    await page.getByRole('switch', { name: 'Светлая тема' }).click()
    await expect(body).toHaveAttribute('data-header', '#f6f7f8')
    await expect(body).toHaveAttribute('data-background', '#f6f7f8')
    await expect(page.locator('meta[name=theme-color]')).toHaveAttribute('content', '#f6f7f8')
    await fits(page)
})
