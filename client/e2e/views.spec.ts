import { test, expect } from '@playwright/test'
import { button, connect, screenshot, fits } from './session'

test('Все разделы на телефоне, планшете и ноутбуке', async ({ page }) => {
    const faults = await connect(page, 'mini')
    for (const [width, height] of [
        [320, 660],
        [768, 1024],
        [1024, 768],
        [1440, 940],
    ]) {
        await page.setViewportSize({ width, height })
        if (width < 820) {
            await button(page, 'Ещё').click()
            await expect(page.getByRole('dialog').getByRole('link')).toHaveCount(12)
            await page.getByRole('dialog').getByRole('link', { name: 'Курсы', exact: true }).click()
        } else {
            await button(page, 'Свернуть меню').click()
            await button(page, 'Развернуть меню').click()
        }
        for (const key of [
            'chat',
            'trades',
            'signals',
            'favorites',
            'news',
            'editor/new',
            'studio/new',
            'courses',
            'automations',
            'statistics',
            'statistics/goals',
            'statistics/activity',
            'statistics/expenses',
            'notes',
            'settings/ai',
            'settings/integrations',
            'settings/system',
        ]) {
            await page.goto('/#/' + key)
            await expect(page.locator('main .page > :not(.empty), main .compose').first()).toBeVisible()
            await expect(page.locator('main [aria-busy="true"]')).toHaveCount(0)
            await page.evaluate(
                () =>
                    new Promise<void>((resolve) =>
                        requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
                    ),
            )
            await fits(page)
            if (
                width === 320 &&
                ['chat', 'trades', 'settings/integrations', 'studio/new', 'editor/new', 'statistics'].includes(key)
            ) {
                await screenshot(page, key.replace('/', '-') + '-narrow')
            }
        }
    }
    expect(faults).toEqual([])
})
