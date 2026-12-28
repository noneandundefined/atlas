import { expect, test, type Page } from '@playwright/test'

async function returnToTab(page: Page) {
    await page.evaluate(() => {
        Object.defineProperty(document, 'hidden', { value: true, configurable: true })
        document.dispatchEvent(new Event('visibilitychange'))
        Reflect.deleteProperty(document, 'hidden')
        document.dispatchEvent(new Event('visibilitychange'))
        window.dispatchEvent(new Event('focus'))
        window.dispatchEvent(new Event('online'))
    })
}

test('Возврат во вкладку перечитывает данные без повтора команд и потери ввода', async ({ page }) => {
    let connected = false
    let reads = 0
    let name = 'Первый текст'
    const writes: string[] = []
    await page.addInitScript(() => {
        sessionStorage.setItem('atlas.launch', 'web')
        sessionStorage.setItem('atlas.session.v1', 'offline-test')
    })
    await page.route('**/api/v1/**', async (route) => {
        const path = new URL(route.request().url()).pathname.split('/api/v1/')[1]
        if (route.request().method() === 'POST') writes.push(path)
        if (path === 'profile') return route.fulfill({ json: { nickname: 'Тест', mini: false, demo: true } })
        if (path === 'notifications') return route.fulfill({ json: [] })
        if (path === 'ai/models') {
            reads++
            return route.fulfill({
                json: {
                    connected,
                    models: connected ? [{ model: 'text-a', capability: 'text', verified: true }] : [],
                    assignments: connected ? { chat: 'text-a' } : {},
                },
            })
        }
        if (path === 'ai/refresh') return route.fulfill({ status: 502, json: { error: 'catalog_unavailable' } })
        if (path === 'notes') {
            return route.fulfill({
                json: [
                    {
                        id: 1,
                        kind: 'diary',
                        title: 'План',
                        body: name,
                        version: 1,
                        created_at: '2025-01-01T10:00:00Z',
                        updated_at: '2025-01-01T10:00:00Z',
                    },
                ],
            })
        }
        return route.abort()
    })

    await page.goto('/#/settings/ai')
    await expect(page.getByLabel('Ключ Tooken Club')).toBeVisible()
    expect(writes).toEqual([])
    const before = reads
    connected = true
    await returnToTab(page)
    const chat = page.getByRole('combobox', { name: 'Чат', exact: true })
    await expect(chat).toHaveAttribute('value', 'text-a')
    await expect.poll(() => writes.length).toBe(1)
    expect(reads).toBe(before + 1)
    const search = page.getByRole('searchbox', { name: 'Найти модель' })
    await search.fill('text')
    await returnToTab(page)
    await expect.poll(() => reads).toBe(before + 2)
    await expect(search).toHaveValue('text')
    await expect(chat).toHaveAttribute('value', 'text-a')
    await expect(page.getByRole('button', { name: /^Обновить/ })).toHaveCount(0)
    await page.goto('/#/notes')
    const note = page.locator('.journal-entry').first()
    await expect(note).toContainText(name)
    name = 'Другой текст'
    await returnToTab(page)
    await expect(note).toContainText(name)
    await note.click()
    await page.getByRole('button', { name: 'Редактировать' }).click()
    const editor = page.getByLabel('Текст записи')
    await editor.fill('Несохранённая правка')
    await returnToTab(page)
    await expect(editor).toHaveValue('Несохранённая правка')
    expect(writes).toEqual(['ai/refresh'])
})
