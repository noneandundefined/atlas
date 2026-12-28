import { test, expect, type Page } from '@playwright/test'
import { button, connect, screenshot, fits, fixture } from './session'

async function codeLogin(page: Page) {
    const calls = {
        requests: 0,
        verifications: [] as { challenge: string; code: string }[],
        profiles: 0,
        external: 0,
    }
    await page.route(/^https:\/\//, (route) => {
        calls.external++
        return route.abort()
    })
    await page.route('**/api/v1/**', (route) => {
        const request = route.request()
        const path = new URL(request.url()).pathname.slice('/api/v1'.length)
        if (path.startsWith('/auth/')) {
            expect(request.method()).toBe('POST')
            expect(request.headers().authorization).toBeUndefined()
        }
        if (path === '/auth/challenge') return route.fulfill({ json: { method: 'telegram_code' } })
        if (path === '/auth/code/request') {
            expect(request.postDataJSON()).toEqual({})
            calls.requests++
            return route.fulfill({
                json: { challenge: String(calls.requests).padStart(64, '0'), expires_in: 300, retry_after: 60 },
            })
        }
        if (path === '/auth/code/verify') {
            const body = request.postDataJSON()
            calls.verifications.push(body)
            if (body.code !== '00123456')
                return route.fulfill({ status: 401, json: { error: 'invalid_login_code' } })
            return route.fulfill({ json: { token: 'test-token', mini: false } })
        }
        if (path === '/profile') {
            expect(request.headers().authorization).toBe('Bearer test-token')
            calls.profiles++
            return route.fulfill({ json: { nickname: 'Тест', mini: false, demo: false } })
        }
        if (path === '/ai/models')
            return route.fulfill({ json: { connected: false, models: [], assignments: {} } })
        if (path === '/chat' || path === '/notifications') return route.fulfill({ json: [] })
        return route.abort()
    })
    await page.goto('/')
    await expect(button(page, 'Получить код в Telegram')).toBeEnabled()
    expect(calls.requests).toBe(0)
    return calls
}

test('Код Telegram отправляется по запросу, сохраняет нули при вставке и создаёт сессию', async ({ page }) => {
    await page.setViewportSize({ width: 320, height: 640 })
    const calls = await codeLogin(page)
    await button(page, 'Получить код в Telegram').click()
    const input = page.getByLabel('Код от бота Atlas в Telegram')
    const submit = button(page, 'Войти')
    await expect(input).toBeFocused()
    await expect(input).toHaveAttribute('autocomplete', 'one-time-code')
    await expect(input).toHaveAttribute('inputmode', 'numeric')
    await expect(page.getByRole('button', { name: /Отправить снова через/ })).toBeDisabled()
    await input.fill('abc123')
    await expect(input).toHaveValue('123')
    await expect(submit).toBeDisabled()
    await input.fill('99999999')
    await submit.click()
    await expect(page.getByRole('alert')).toHaveText('Неверный код. Введите его ещё раз.')
    await expect(input).toHaveValue('')
    await expect(input).toBeFocused()
    await input.evaluate((field) => {
        const clipboardData = new DataTransfer()
        clipboardData.setData('text/plain', '00123456 — код входа в Atlas.\n\nДействует 5 минут.')
        field.dispatchEvent(new ClipboardEvent('paste', { clipboardData, bubbles: true, cancelable: true }))
    })
    await expect(input).toHaveValue('00123456')
    expect(calls.requests).toBe(1)
    expect(calls.verifications).toHaveLength(1)
    await fits(page)
    await input.press('Enter')
    await expect(page.locator('.workspace')).toBeVisible()
    expect(calls.verifications[1]).toEqual({ challenge: '1'.padStart(64, '0'), code: '00123456' })
    const saved = await page.evaluate(() => JSON.stringify([localStorage, sessionStorage, location.href]))
    expect(saved).not.toContain('00123456')
    expect(saved).not.toContain(calls.verifications[1].challenge)
    await page.reload()
    await expect(page.locator('.workspace')).toBeVisible()
    expect(calls.profiles).toBe(2)
    expect(calls.requests).toBe(1)
    expect(calls.external).toBe(0)
})

test('Код Telegram можно запросить повторно через минуту, через пять минут он истекает', async ({ page }) => {
    await page.clock.install()
    const calls = await codeLogin(page)
    const request = button(page, 'Получить код в Telegram')
    await request.click()
    const field = page.getByLabel('Код от бота Atlas в Telegram')
    await field.fill('12345678')
    await page.clock.fastForward(61000)
    expect(calls.requests).toBe(1)
    await button(page, 'Отправить снова').click()
    await expect(field).toHaveValue('')
    await expect(field).toBeFocused()
    await field.fill('99999999')
    await button(page, 'Войти').click()
    await expect(page.getByRole('alert')).toContainText('Неверный код')
    expect(calls.verifications[0].challenge).toBe('2'.padStart(64, '0'))
    await page.clock.fastForward(301000)
    await expect(field).toHaveCount(0)
    await expect(page.getByRole('alert')).toContainText('Код больше не действует')
    await expect(request).toBeEnabled()
    expect(calls.requests).toBe(2)
})

test('Код Telegram не отправляется автоматически после отказа сервера или исчерпания попыток', async ({
    page,
}) => {
    await page.clock.install()
    const calls = await codeLogin(page)
    const request = button(page, 'Получить код в Telegram')
    const alert = page.getByRole('alert')
    for (const [status, error, message] of [
        [429, 'code_rate_limit', 'до 6 кодов за 15 минут'],
        [503, 'dependency_failed', 'Сервис временно недоступен'],
    ] as const) {
        await page.route('**/api/v1/auth/code/request', (route) => route.fulfill({ status, json: { error } }), {
            times: 1,
        })
        await request.click()
        await expect(alert).toContainText(message)
    }
    await request.click()
    await page.route('**/api/v1/auth/code/verify', (route) =>
        route.fulfill({ status: 410, json: { error: 'code_expired' } }),
    )
    await page.getByLabel('Код от бота Atlas в Telegram').fill('00123456')
    await button(page, 'Войти').click()
    await expect(alert).toContainText('Код больше не действует')
    await expect(request).toBeDisabled()
    await page.clock.fastForward(61000)
    await expect(request).toBeEnabled()
    expect(calls.requests).toBe(1)
    await request.click()
    await expect(page.getByRole('textbox')).toBeVisible()
    await page.clock.fastForward(61000)
    await page.route('**/api/v1/auth/code/request', (route) =>
        route.fulfill({ status: 502, json: { error: 'code_delivery_failed' } }),
    )
    await button(page, 'Отправить снова').click()
    await expect(alert).toContainText('Не удалось подтвердить отправку')
    await expect(page.getByRole('textbox')).toHaveCount(0)
    await expect(request).toBeDisabled()
    await page.clock.fastForward(61000)
    await expect(request).toBeEnabled()
})

test('Обычный вход и Mini App запрашивают только свой SDK и поясняют сбой загрузки', async ({ page }) => {
    const scripts: string[] = []
    await page.route(/^https:\/\//, (route) => {
        scripts.push(new URL(route.request().url()).pathname)
        return route.abort()
    })
    await page.route('**/api/v1/auth/challenge', (route) =>
        route.fulfill({ json: { client_id: '123', nonce: 'test' } }),
    )
    await page.goto('/')
    await expect(page.getByRole('alert')).toContainText('Не удалось загрузить вход через Telegram')
    expect(scripts).toEqual(['/js/telegram-login.js'])
    await page.goto('/?tgWebAppPlatform=web')
    await expect(page.getByRole('alert')).toContainText('Не удалось загрузить Telegram Mini App')
    expect(scripts).toEqual(['/js/telegram-login.js', '/js/telegram-web-app.js'])
})

test('Отмена входа возвращает кнопку Telegram, ошибка не дублирует действие', async ({ page }) => {
    await page.setViewportSize({ width: 320, height: 640 })
    let challenges = 0
    await page.route('**/api/v1/auth/challenge', (route) => {
        challenges++
        if (challenges === 1) return route.fulfill({ status: 503, json: {} })
        return route.fulfill({ json: { client_id: '123', nonce: String(challenges) } })
    })
    await page.route('**/telegram-web-app.js*', (route) => route.abort())
    await page.route('**/telegram-login.js*', (route) =>
        route.fulfill({
            contentType: 'text/javascript',
            body: `window.Telegram = { Login: { auth(options, callback) {
                callback({ error: options.nonce === '2' ? 'popup_closed' : 'missing id_token' })
            } } }`,
        }),
    )
    await page.goto('/')
    const login = button(page, 'Войти через Telegram')
    const alert = page.getByRole('alert')
    await expect(alert).toHaveText('Сервис временно недоступен.')
    await expect(page.getByRole('button')).toHaveCount(1)
    await button(page, 'Попробовать снова').click()
    await login.click()
    await expect.poll(() => challenges).toBe(3)
    await expect(login).toBeEnabled()
    await expect(alert).toHaveCount(0)
    await expect(page.getByRole('button')).toHaveCount(1)
    await login.click()
    await expect(alert).toHaveText('Telegram не подтвердил вход.')
    await expect(page.getByRole('button')).toHaveCount(1)
    await expect(login).toBeEnabled()
    await fits(page)
})

test('Вход, навигация, управление сессией и отказ чужому ID', async ({ page, browser }) => {
    const faults = await connect(page, 'web')
    await expect(page.locator('.welcome h1')).toHaveText(/^Добр(ое утро|ый день|ый вечер|ой ночи)/)
    await screenshot(page, 'chat')
    await fits(page)
    await page.keyboard.press('Control+k')
    await page.getByLabel('Название раздела').fill('дневник')
    await page.keyboard.press('Enter')
    await expect(button(page, 'Новая запись')).toBeVisible()
    await page.reload()
    await expect(button(page, 'Новая запись')).toBeVisible()
    await page.goto('/#/settings')
    await page.getByLabel('Никнейм').fill('Атлас')
    await button(page, 'Сохранить профиль').click()
    await expect(page.locator('.account b')).toHaveText('Атлас')
    await page.reload()
    await expect(page.getByLabel('Никнейм')).toHaveValue('Атлас')
    await button(page, 'Выйти из Atlas').click()
    await button(page, 'Выйти').click()
    await expect(button(page, 'Войти через Telegram')).toBeVisible()
    await expect(page).toHaveTitle('Atlas Investing')
    expect(faults).toEqual([])
    const phone = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true })
    const errors = await connect(phone, 'mini', 'news_1')
    await expect(phone.getByRole('heading', { level: 1 })).toBeVisible()
    await expect(phone).toHaveURL(/#\/news\/1$/)
    await fits(phone)
    await screenshot(phone, 'deep-link')
    await phone.getByRole('link', { name: 'Чат', exact: true }).click()
    await expect(phone.getByLabel('Сообщение', { exact: true })).toBeVisible()
    await screenshot(phone, 'chat-mobile')
    await fits(phone)
    await button(phone, 'Уведомления').click()
    await phone.locator('.events button').first().click()
    await expect(phone.locator('dialog[open]')).toHaveCount(0)
    await expect.poll(async () => await phone.locator('.bell i').count()).toBe(0)
    await phone.reload()
    await expect(phone.locator('.workspace')).toBeVisible()
    const otherLaunch = await fixture({ kind: 'mini', foreign: true })
    await phone.route('**/telegram-web-app.js*', (route) =>
        route.fulfill({
            contentType: 'text/javascript',
            body: 'window.Telegram={WebApp:{ready(){},expand(){},...' + JSON.stringify(otherLaunch) + '}}',
        }),
    )
    await phone.reload()
    await expect(phone.getByRole('alert')).toBeVisible()
    await expect(phone.locator('.workspace')).toHaveCount(0)
    expect(errors).toEqual([])
    await phone.close()
    for (const kind of ['web', 'mini'] as const) {
        const stranger = await browser.newPage()
        await connect(stranger, kind, '', true)
        await expect(stranger.getByRole('alert')).toBeVisible()
        await expect(stranger.locator('.workspace')).toHaveCount(0)
        await stranger.close()
    }
})
