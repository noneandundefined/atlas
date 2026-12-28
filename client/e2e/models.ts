import { expect, type Page } from '@playwright/test'
import type { Catalog } from '../src/shared'
import { button, fits, screenshot } from './session'

export async function checkModelChoices(page: Page) {
    await expect(button(page, 'Обновить модели')).toHaveCount(0)
    const syncs: string[] = []
    page.on('request', (request) => {
        if (request.url().endsWith('/api/v1/ai/refresh')) syncs.push(request.method())
    })
    // Simulate a connected installation whose last catalog synchronization has expired.
    await page.evaluate(() => localStorage.removeItem('atlas.sync.catalog'))
    const refreshed = page.waitForResponse('**/api/v1/ai/refresh')
    await page.reload()
    const response = await refreshed
    expect(response.request().postDataJSON()).toEqual({})
    expect(response.ok()).toBe(true)
    const { models }: Catalog = await response.json()
    const text = page.getByRole('combobox', { name: 'Чат', exact: true })
    const studio = page.getByRole('combobox', { name: 'Сценарии Studio', exact: true })
    const search = page.getByRole('searchbox', { name: 'Найти модель' })
    const image = models.find((item) => item.capability === 'image')
    if (!image) throw new Error('В тестовом каталоге нет модели для изображений')
    const video = 'seedance-2-mini-480p'
    const audio = 'kokoro-82m'
    const model = (id: string) => button(page, models.find((item) => item.model === id)?.display_name || id)

    async function category(label: string) {
        const tab = page.getByRole('group', { name: 'Тип модели' }).getByRole('button', { name: label })
        await tab.click()
        await expect(tab).toHaveAttribute('aria-pressed', 'true')
    }

    async function assign(task: string, id: string | null) {
        const request = page.waitForResponse('**/api/v1/ai/assign')
        await (id ? model(id) : button(page, 'Сбросить выбор')).click()
        const response = await request
        expect(response.request().postDataJSON()).toEqual({ task, model: id })
        expect(response.ok()).toBe(true)
        if (id) await expect(model(id)).toHaveAttribute('aria-pressed', 'true')
    }

    await expect(text).toHaveAttribute('value', 'deepseek-v4-pro')
    for (const [label, capability] of [
        ['Видео', 'video'],
        ['Аудио', 'audio'],
    ]) {
        const available = models.filter((item) => item.capability === capability)
        expect(available.length).toBeGreaterThanOrEqual(6)
        await expect(button(page, label).locator('span')).toHaveText(String(available.length))
    }
    for (const select of [text, studio]) {
        await select.click()
        const options = page.getByRole('listbox')
        await expect(options.locator('[data-value="qwen3.8-flash"]')).toBeVisible()
        for (const id of [image.model, video, audio, 'unverified-model']) {
            await expect(options.locator('[data-value="' + id + '"]')).toHaveCount(0)
        }
        if (select === text) await select.press('Escape')
        else await options.locator('[data-value="qwen3.8-flash"]').click()
    }
    await expect(studio).toHaveAttribute('value', 'qwen3.8-flash')

    await category('Изображения')
    await expect(model(video)).toHaveCount(0)
    await assign('image', image.model)
    await category('Видео')
    await expect(model(audio)).toHaveCount(0)
    await expect(model('veo-3.1-lite-720p')).toBeVisible()
    await search.fill('nonexistent-model')
    await expect(button(page, 'Очистить поиск')).toBeVisible()
    await button(page, 'Очистить поиск').click()
    await expect(search).toHaveValue('')
    await search.fill('SEEDANCE')
    await expect(model('veo-3.1-lite-720p')).toHaveCount(0)
    await assign('video', video)
    await search.clear()
    await screenshot(page, 'models-video')

    await page.setViewportSize({ width: 320, height: 680 })
    await category('Аудио')
    await expect(model(video)).toHaveCount(0)
    await assign('audio', 'grok-tts')
    await assign('audio', audio)
    await expect(model('grok-tts')).toHaveAttribute('aria-pressed', 'false')
    await fits(page)
    await screenshot(page, 'models-audio-narrow')
    await page.setViewportSize({ width: 1440, height: 940 })

    await category('Текст')
    const applying = page.waitForResponse('**/api/v1/ai/assign')
    await button(page, 'Применить модель чата ко всем текстам').click()
    expect((await applying).request().postDataJSON()).toEqual({ task: 'text', model: 'deepseek-v4-pro' })
    await expect(studio).toHaveAttribute('value', 'deepseek-v4-pro')
    await expect(page.getByRole('combobox', { name: 'Курсы', exact: true })).toHaveAttribute(
        'value',
        'deepseek-v4-pro',
    )
    const stored = page.waitForResponse('**/api/v1/ai/models')
    await page.reload()
    const { assignments } = await (await stored).json()
    expect(assignments).toMatchObject({
        chat: 'deepseek-v4-pro',
        analysis: 'deepseek-v4-pro',
        signal: 'deepseek-v4-pro',
        post: 'deepseek-v4-pro',
        news: 'deepseek-v4-pro',
        course: 'deepseek-v4-pro',
        studio: 'deepseek-v4-pro',
        image: image.model,
        video,
        audio,
    })
    await expect(text).toHaveAttribute('value', 'deepseek-v4-pro')
    expect(syncs).toEqual(['POST'])
    await category('Изображения')
    await expect(model(image.model)).toHaveAttribute('aria-pressed', 'true')
    for (const [tab, task, id] of [
        ['Видео', 'video', video],
        ['Аудио', 'audio', audio],
    ]) {
        await category(tab)
        await expect(model(id)).toHaveAttribute('aria-pressed', 'true')
        await assign(task, null)
        await expect(model(id)).toHaveAttribute('aria-pressed', 'false')
    }
    await category('Текст')
    await expect(text).toHaveAttribute('value', 'deepseek-v4-pro')
}
