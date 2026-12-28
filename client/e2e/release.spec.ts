import { test, expect } from '@playwright/test'
import { button, connect, fits, screenshot } from './session'

test('Планирование, отмена и раздельные квитанции Telegram и Threads', async ({ page }) => {
    const errors = await connect(page, 'web')
    for (const scheduled of [true, false]) {
        await page.goto('/#/editor/new')
        await page.getByLabel('Текст поста', { exact: true }).fill('Сценарий проверки двух площадок')
        await button(page, 'Threads').click()
        await page.getByLabel('Короткий вариант для Threads').fill('Короткая версия')
        await button(page, 'Сохранить черновик').click()
        await button(page, 'Отправить на проверку').click()
        await expect(page.locator('.pub-sample')).toHaveCount(2)
        await expect(page.locator('.pub-sample').last()).toContainText('Короткая версия')
        const telegram = page.locator('.pub-sample[data-channel="telegram"] .tg-bubble')
        await expect(telegram.locator('.pub-telegram')).toHaveText('Сценарий проверки двух площадок')
        await expect(page.locator('.pub-sample[data-channel="threads"] .tg-bubble')).toHaveCount(0)
        if (scheduled) {
            const stamp = new Date(Date.now() + 2 * 86400000).toISOString().slice(0, 16)
            const dateTime = page.getByLabel('Отложить публикацию', { exact: true })
            await dateTime.fill('2000-01-01T10:00')
            await expect(dateTime).toHaveAttribute('aria-invalid', 'true')
            await expect(button(page, 'Запланировать')).toBeDisabled()
            await dateTime.fill(stamp)
            await button(page, 'Запланировать').click()
            await button(page, 'Подтвердить').click()
            await expect(page.locator('.pub-layout')).toContainText('Запланировано')
            await expect(telegram).toBeVisible()
            await button(page, 'Отменить выпуск').click()
            await page.getByRole('dialog').getByRole('button', { name: 'Отменить выпуск' }).click()
            await expect(page.locator('.pub-layout')).toContainText('Отменено')
            await expect(page.locator('.pub-delivery')).toHaveCount(0)
        } else {
            await button(page, 'Одобрить и опубликовать').click()
            await button(page, 'Подтвердить').click()
            const receipts = page.locator('.pub-delivery')
            await expect(receipts).toHaveCount(2, { timeout: 25000 })
            await expect(receipts.filter({ hasText: 'Опубликовано' })).toHaveCount(2, { timeout: 30000 })
            await expect(receipts.filter({ hasText: 'ID -' })).toHaveCount(2)
            await expect(telegram.locator('.pub-telegram')).toHaveText('Сценарий проверки двух площадок')
            await screenshot(page, 'release')
        }
        await fits(page)
    }
    expect(errors).toEqual([])
})
