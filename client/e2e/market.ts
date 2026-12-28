import { expect, type Page } from '@playwright/test'
import { fits, screenshot } from './session'

export async function checkMarket(browser: Page, mini: Page) {
    const worker = { timeout: 35000 }
    const web = browser.getByRole('main')
    const app = mini.getByRole('main')

    await browser.goto('/#/trades')
    await expect(browser.getByText('Демо', { exact: true })).toBeVisible()
    await expect(web.getByRole('button', { name: 'С торговлей', exact: true })).toBeVisible()
    await web.getByRole('button', { name: 'Только чтение', exact: true }).click()
    await web.getByRole('button', { name: 'Подключить торговлю', exact: true }).click(worker)
    await browser
        .getByRole('dialog', { name: 'Запросить торговый доступ?' })
        .getByRole('button', { name: 'Запросить доступ', exact: true })
        .click()
    await expect(web.getByRole('button', { name: 'Терминал', exact: true })).toBeVisible(worker)
    await expect(web.getByRole('button', { name: /^Обновить/ })).toHaveCount(0)

    await browser.goto('/#/favorites')
    const favorite = web.getByRole('button', { name: 'Добавить в избранное ETH-USDC' })
    await expect(favorite).toBeVisible(worker)
    await expect(web.getByRole('button', { name: /^Обновить/ })).toHaveCount(0)
    const search = web.getByRole('searchbox', { name: 'Поиск контракта по тикеру' })
    await search.fill('missing-ticker')
    await expect(web.getByRole('heading', { name: 'Контракт не найден' })).toBeVisible()
    await web.getByRole('button', { name: 'Сбросить поиск' }).click()
    await expect(search).toHaveValue('')
    await favorite.click()
    await expect(web.getByRole('button', { name: 'Удалить из избранного ETH-USDC' })).toBeVisible()
    await web.getByRole('button', { name: /^Избранные/ }).click()
    await expect(web.getByRole('button', { name: 'Открыть AVAX-USDC' })).toHaveCount(0)
    await fits(browser)
    await screenshot(browser, 'market-favorites')
    await web.getByRole('button', { name: 'Открыть ETH-USDC' }).click()
    await expect(web.getByRole('button', { name: /^Обновить/ })).toHaveCount(0)
    const check = web.getByRole('button', { name: 'Проверить сигнал' })
    await check.click()
    await expect(web.getByRole('heading', { name: 'Торговая идея' })).toBeVisible(worker)
    await expect(web.getByRole('slider', { name: 'Часовые свечи ETH-USDC' })).toBeVisible()
    await expect(web.locator('.mk-pivot')).toContainText('USDC')
    await web.getByText('Проверки сигнала', { exact: true }).click()
    const details = web.locator('.mk-check-details dl')
    await expect(details).toContainText(/Пробой уровня|Пробой с поглощением|Повторный тест уровня/)
    await expect(details).toContainText('Структура рынка')
    await expect(details).toContainText('Тело свечи')
    await expect(details).toContainText('EMA 12')
    await fits(browser)
    await screenshot(browser, 'signal-checks')
    const analysis = browser.waitForResponse('**/api/v1/market/analyze')
    await web.getByRole('button', { name: 'Анализировать' }).click()
    await expect(web.getByRole('heading', { name: 'Анализ', exact: true })).toBeVisible(worker)
    const report = await (await analysis).json()
    expect(report.decision.version).toBe(2)
    expect(report.decision.setup.level).toBeGreaterThan(0)

    // Missing volume must not count as confirmation. No rejected setup may link to publication.
    await browser.route(
        '**/api/v1/market/signal',
        (route) =>
            route.fulfill({
                json: {
                    ...report,
                    summary: 'Пробой уже был в течение трёх предыдущих свечей.',
                    commentary: undefined,
                    decision: {
                        ...report.decision,
                        status: 'no_signal',
                        reason: 'repeated_breakout',
                        levels: undefined,
                        setup: { ...report.decision.setup, pattern: 'none', fresh: false, volume_bps: null },
                    },
                },
            }),
        { times: 1 },
    )
    await check.click()
    await expect(web.getByRole('heading', { name: 'Нет сигнала' })).toBeVisible()
    await expect(web.getByText('Пробой уже был в течение трёх предыдущих свечей.')).toBeVisible()
    await web.getByText('Проверки сигнала', { exact: true }).click()
    await expect(details.getByText('Да', { exact: true })).toBeVisible()
    await expect(details.getByText('Нет данных', { exact: true })).toBeVisible()
    await expect(web.locator('.mk-levels')).toHaveCount(0)
    await expect(web.getByRole('button', { name: 'В конструктор' })).toHaveCount(0)

    // A failed background scan must clear the old idea. A manual retry should stop
    // waiting as soon as the next completed scan reports unavailable candles.
    const assetPath = '**/api/v1/market/asset*'
    await browser.route(assetPath, async (route) => {
        const response = await route.fetch()
        const data = await response.json()
        await route.fulfill({
            json: { ...data, scanned_at: new Date().toISOString(), error: 'candles_unavailable', analysis: null },
        })
    })
    await check.click()
    await expect(web.getByText('Не удалось получить свечи Walt.')).toBeVisible()
    await expect(web.getByText(/График обновлён/)).toHaveCount(0)
    await expect(web.getByRole('heading', { name: 'Торговая идея' })).toHaveCount(0)
    await expect(web.locator('.mk-levels')).toHaveCount(0)
    await browser.route('**/api/v1/market/signal', (route) => route.fulfill({ json: { status: 'queued' } }), {
        times: 1,
    })
    await check.click()
    await expect(check).toBeDisabled()
    await expect(check).toBeEnabled({ timeout: 8000 })
    await expect(web.getByText(/Проверка ещё идёт/)).toHaveCount(0)
    await browser.unroute(assetPath)

    await web.getByRole('button', { name: 'Терминал', exact: true }).click()
    await web.getByRole('button', { name: 'Сменить контракт' }).click()
    await expect(web.getByRole('heading', { name: 'Терминал' })).toBeVisible()
    await web.getByRole('button', { name: 'Терминал ETH-USDC' }).click()
    await expect(web.getByRole('button', { name: 'Лонг', pressed: true })).toBeVisible()
    await expect(web.getByLabel('Сумма, USDT')).toHaveCount(0)
    await expect(web.getByText('1:3', { exact: true })).toBeVisible()
    await screenshot(browser, 'trade-auto')
    await web.getByRole('button', { name: 'Предпросмотр заявки' }).click()
    await expect(browser).toHaveURL(/#\/trades\/\d+$/)
    await expect(web.getByRole('heading', { name: 'Проверка заявки' })).toBeVisible(worker)
    const summary = /Walt long ETH-USDC [0-9.]+ USDT 1x at 3000 USDC, TP [0-9.]+, SL [0-9.]+/
    await expect(web.getByText(summary)).toBeVisible()
    await expect(web.getByText('Доступно в Walt')).toBeVisible()
    await expect(web.getByText('1:3', { exact: true }).filter({ visible: true })).toBeVisible()
    await screenshot(browser, 'trade-review')
    await mini.goto('/' + new URL(browser.url()).hash)
    await expect(app.getByText('Демонстрация - тестовый счёт')).toBeVisible()
    await expect(mini.getByRole('button', { name: 'Назад - Сделки' })).toBeVisible()
    await expect(app.getByRole('button', { name: 'Все сделки' })).toBeHidden()
    await expect(app.getByText(summary, { exact: true })).toBeVisible()
    await expect(app.getByRole('button', { name: 'Подтвердить заявку' })).toBeVisible()
    const confirm = web.getByRole('button', { name: 'Подтвердить заявку' })
    await confirm.click()
    const dialog = browser.getByRole('dialog', { name: 'Подтвердить заявку?' })
    await expect(dialog).toContainText('Тестовый счёт. ETH-USDC')
    await expect(dialog).toContainText(/USDT - 1×. Цена 3000, TP [0-9.]+, SL [0-9.]+ USDC/)
    await expect(web.getByText('Исполнена', { exact: true })).toHaveCount(0)
    await dialog.getByRole('button', { name: 'Подтвердить и отправить' }).click()
    await expect(app.getByText('Исполнена', { exact: true })).toBeVisible(worker)
    await expect(confirm).toHaveCount(0)
    await expect(app.getByText(/ID Walt - /)).toBeVisible()
    await expect(app.getByText('TP, USDC', { exact: true })).toBeVisible()
    await expect(app.getByText('SL, USDC', { exact: true })).toBeVisible()
    await fits(mini)

    // Old reports must remain readable without inventing evidence for the new strategy.
    const archive = {
        id: '902',
        symbol: report.symbol,
        expired: true,
        created_at: '2025-01-01T10:00:00Z',
        expires_at: '2025-01-01T11:00:00Z',
        data: {
            ...report,
            summary: 'Архивная идея',
            commentary: undefined,
            decision: { ...report.decision, version: 1, setup: undefined },
        },
    }
    await browser.route('**/api/v1/market/signals*', (route) => route.fulfill({ json: { items: [archive] } }))
    await browser.goto('/#/signals')
    await expect(web.getByRole('button', { name: /^Активные/ })).toHaveAttribute('aria-pressed', 'true')
    await expect(web.getByText('Архивная идея')).toHaveCount(0)
    await web.getByRole('button', { name: 'Архив' }).click()
    await web.getByRole('button', { name: 'Подробнее о сигнале ETH-USDC' }).click()
    await expect(web.getByText('Сигнал больше не активен')).toBeVisible()
    await expect(web.getByText('Индикаторы', { exact: true })).toBeVisible()
    await expect(web.getByText('Проверки сигнала')).toHaveCount(0)
    await expect(web.locator('.mk-pivot')).toHaveCount(0)
    await expect(web.getByRole('button', { name: 'В конструктор' })).toHaveCount(0)
    await fits(browser)
}
