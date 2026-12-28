import { expect, test } from '@playwright/test'
import { button, fits, screenshot } from './session'

test('Прочитать все сохраняет новые события и не меняет счётчик при ошибке', async ({ page }) => {
    const time = '2026-03-20T14:00:00Z'
    const notice = (id: number, summary: string, read_at: string | null = null) => ({
        id,
        summary,
        read_at,
        kind: 'news',
        target: 'news_' + id,
        created_at: time,
    })
    let items = [notice(205, 'Отчёт за квартал', time), notice(204, 'Опубликован прогноз')]
    let unread = 157
    const writes: number[] = []
    await page.addInitScript(() => {
        sessionStorage.setItem('atlas.launch', 'web')
        sessionStorage.setItem('atlas.session.v1', 'offline-test')
    })
    await page.route('**/api/v1/**', async (route) => {
        const request = route.request()
        const url = new URL(request.url())
        const path = url.pathname.split('/api/v1/')[1]
        if (path === 'profile')
            return route.fulfill({ json: { id: '1', nickname: 'Тест', mini: false, demo: true } })
        if (path === 'chat') return route.fulfill({ json: [] })
        if (path === 'ai/models') return route.fulfill({ json: { connected: false, models: [], assignments: {} } })
        if (path === 'notifications') {
            expect(url.searchParams.get('summary')).toBe('1')
            return route.fulfill({ json: { items, unread_count: unread } })
        }
        if (path !== 'notifications/read-all') return route.abort()

        expect(request.method()).toBe('POST')
        const { through_id } = request.postDataJSON()
        writes.push(through_id)
        if (writes.length === 1) return route.fulfill({ status: 503, json: { error: 'dependency_failed' } })
        if (through_id === 205) items.unshift(notice(206, 'Новая отчётность'))
        items = items.map((item) => (item.id > through_id ? item : { ...item, read_at: time }))
        const updated = unread
        unread = items.filter((item) => !item.read_at).length
        return route.fulfill({ json: { updated } })
    })

    await page.goto('/#/chat')
    const bell = button(page, 'Уведомления')
    const dialog = page.getByRole('dialog', { name: 'Уведомления' })
    const read = button(page, 'Прочитать все')
    await expect(bell).toHaveAttribute('title', /157$/)
    await bell.click()
    await expect(read).toBeEnabled()
    await expect(dialog.getByRole('status')).toContainText('157')
    await expect(dialog.locator('.unread')).toHaveCount(1)
    await screenshot(page, 'notifications-read-all')
    await read.click()
    await expect(dialog.getByRole('alert')).toBeVisible()
    await expect(page.locator('.bell')).toHaveAttribute('title', /157$/)
    await expect(dialog.locator('.unread')).toHaveCount(1)

    await page.setViewportSize({ width: 360, height: 740 })
    await read.click()
    await expect(dialog.locator('.unread')).toHaveText(/Новая отчётность/)
    await expect(dialog.getByRole('alert')).toHaveCount(0)
    await expect(page.locator('.bell')).toHaveAttribute('title', / 1$/)
    await expect(read).toBeInViewport({ ratio: 1 })
    await fits(page)
    await screenshot(page, 'notifications-read-all-mobile')
    await read.click()
    await expect(dialog.getByRole('status')).toHaveText('Все прочитаны')
    await expect(dialog.locator('.unread')).toHaveCount(0)
    await expect(dialog.locator('.events button')).toHaveCount(3)
    await expect(read).toBeDisabled()
    await expect(page.locator('.bell i')).toHaveCount(0)
    await button(page, 'Закрыть').click()
    await bell.click()
    await expect(dialog.getByRole('status')).toHaveText('Все прочитаны')
    await dialog.getByText('Отчёт за квартал').click()
    await expect(page).toHaveURL(/#\/news\/205$/)
    expect(writes).toEqual([205, 205, 206])
})
