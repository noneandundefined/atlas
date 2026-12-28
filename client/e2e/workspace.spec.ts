import { test, expect, type Page } from '@playwright/test'
import { button, connect, screenshot, fits, fixture } from './session'
import { checkMarket } from './market'
import { checkModelChoices } from './models'

async function configure(page: Page) {
    await page.goto('/#/settings/ai')
    const box = page.getByLabel('Ключ Tooken Club')
    await box.fill('deliberately-wrong-credential')
    await button(page, 'Подключить').click()
    await expect(page.getByRole('alert')).toContainText('Проверьте ключ')
    await box.fill('atlas-fixture-only')
    await button(page, 'Подключить').click()
    const model = page.getByRole('combobox', { name: 'Чат', exact: true })
    await expect(model).toBeVisible()
    await page.goto('/#/chat')
    const question = page.getByLabel('Сообщение', { exact: true })
    const picker = page.getByRole('combobox', { name: 'Модель чата' })
    await expect(picker).toBeVisible()
    await question.fill('Вопрос до выбора модели')
    await question.press('Enter')
    await expect(picker).toBeFocused()
    await expect(question).toHaveValue('Вопрос до выбора модели')
    await page.goto('/#/settings/ai')
    await model.click()
    await page.getByRole('listbox').locator('[data-value="deepseek-v4-pro"]').click()
    await expect(box).toHaveCount(0)
    await button(page, 'Заменить ключ').click()
    await expect(box).toHaveValue('')
    await box.fill('deliberately-wrong-credential')
    await button(page, 'Проверить и заменить').click()
    await expect(page.getByRole('alert')).toContainText('Проверьте ключ')
    await button(page, 'Отмена').click()
    await expect(box).toHaveCount(0)
    await expect(model).toHaveAttribute('value', 'deepseek-v4-pro')
    await checkModelChoices(page)
    await expect(page.locator('.toast')).toHaveCount(0)
    await screenshot(page, 'models')
    await button(page, 'Открыть чат').click()
}
test('Назначение модели, чат, сбой сети, записи и интеграции', async ({ page }) => {
    const faults = await connect(page, 'web')
    await configure(page)
    const input = page.getByLabel('Сообщение', { exact: true })
    const send = button(page, 'Отправить сообщение')
    await input.fill('Объясни дюрацию')
    // Simulate a lost HTTP response after PostgreSQL already accepted the operation.
    await page.route(
        '**/api/v1/chat/send',
        async (route) => {
            await route.fetch()
            await route.abort()
        },
        { times: 1 },
    )
    await send.click()
    await expect(page.getByRole('alert')).toContainText('Текст сохранён')
    await expect(input).toHaveValue('Объясни дюрацию')
    await send.click()
    await expect(page.getByText('Демо. Получено сообщение. Контекст: 0')).toBeVisible()
    await expect(page.locator('.turn')).toHaveCount(1)
    const stop = button(page, 'Остановить')
    await input.fill('stream-fixture')
    await send.click()
    await expect(send).toHaveCount(0)
    await expect(stop).toHaveText('')
    await expect(page.locator('.composer .send svg.lucide-square')).toBeVisible()
    await expect(page.locator('.turn').last().locator('.prose')).toHaveText('Демо.')
    await input.fill('Следующий вопрос')
    await input.press('Enter')
    await expect(page.locator('.turn')).toHaveCount(2)
    await expect(page.getByText('Демо. Получено сообщение. Контекст: 2')).toBeVisible()
    await expect(send).toBeEnabled()
    await expect(input).toHaveValue('Следующий вопрос')
    await input.fill('stream-fixture')
    await send.click()
    await expect(page.locator('.turn').last().locator('.prose')).toHaveText('Демо.')
    await stop.click()
    await expect(page.getByText('Остановлено')).toBeVisible()
    await expect(page.locator('.turn').last().locator('.prose')).toHaveText('Демо.')
    await expect(send).toBeVisible()
    await page.goto('/#/notes')
    await expect(button(page, 'Обновить записи')).toHaveCount(0)
    await expect(page.getByText('Записи хранятся на сервере и недоступны ИИ.')).toHaveCount(0)
    await button(page, 'Новая запись').click()
    await page.getByLabel('Заголовок', { exact: true }).fill('План дня')
    await page.getByLabel('Текст записи').fill('Личная запись')
    await button(page, 'Сохранить').click()
    await expect(button(page, 'Редактировать')).toBeVisible()
    await page.reload()
    await expect(page.locator('.journal-entry').first()).toContainText('План дня')
    await page.locator('.journal-entry').first().click()
    await button(page, 'Редактировать').click()
    await page.getByLabel('Текст записи').fill('Обновлено')
    await page.evaluate(() => window.dispatchEvent(new Event('online')))
    await expect(page.getByLabel('Текст записи')).toHaveValue('Обновлено')
    await button(page, 'Сохранить').click()
    await expect(page.locator('.journal-entry').first()).toContainText('Обновлено')
    await button(page, 'Удалить').click()
    await page.getByRole('dialog').getByRole('button', { name: 'Удалить' }).click()
    await expect(page.locator('.journal-entry')).toHaveCount(0)
    await page.goto('/#/settings/integrations')
    for (const name of ['GitHub', 'YouTube', 'Threads']) {
        const card = page.getByRole('article', { name })
        await card.getByRole('button', { name: 'Подключить' }).click()
        await card.getByLabel('Токен доступа ' + name).fill('atlas-fixture-only')
        await card.getByRole('button', { name: 'Проверить и сохранить' }).click()
        await expect(card).toContainText('Доступ есть')
        await card.getByRole('button', { name: 'Проверить', exact: true }).click()
        if (name === 'GitHub') {
            await card.getByRole('button', { name: 'Отключить' }).click()
            await page.getByRole('dialog').getByRole('button', { name: 'Отключить' }).click()
            await expect(card.getByRole('button', { name: 'Подключить', exact: true })).toBeVisible()
            await expect(card).not.toContainText('Доступ есть')
        }
    }
    await page.goto('/#/statistics')
    await expect(button(page, 'Обновить')).toHaveCount(0)
    await expect(page.getByRole('main')).toContainText('62')
    await screenshot(page, 'statistics')
    await button(page, 'Финансовые цели').click()
    await button(page, 'Добавить снимок').click()
    await page.getByLabel('Валюта', { exact: true }).fill('USDT')
    await page.getByLabel('Желаемый капитал').fill('1000')
    await page.getByLabel('Текущий капитал').fill('100,01')
    await page.getByLabel('Расходы на инфраструктуру').fill('1,25')
    await button(page, 'Сохранить снимок').click()
    await expect(page.getByRole('main')).toContainText('100,01')
    await fits(page)
    expect(faults).toEqual([])
})

test('Вложения чата передаются только при отправке, без потери файлов при повторе', async ({ page }) => {
    const errors = await connect(page, 'web')
    await page.goto('/#/chat')
    const input = page.getByLabel('Сообщение', { exact: true })
    const send = button(page, 'Отправить сообщение')
    const picker = page.locator('.composer input[type=file]')
    await expect(button(page, 'Прикрепить файлы')).toBeVisible()
    await expect(picker).toHaveAttribute('multiple', '')
    const doc = { name: 'План.md', mimeType: 'text/markdown', buffer: Buffer.from('ATLAS_FILE_CHECK_429') }
    let requests = 0
    page.on('request', (request) => {
        if (request.url().endsWith('/chat/send')) requests++
    })
    await picker.setInputFiles({ ...doc, name: 'План.exe' })
    await expect(page.getByRole('alert')).toContainText('не поддерживается')
    await picker.setInputFiles([doc, doc, doc, doc, doc])
    await expect(page.getByRole('alert')).toContainText('до 4 файлов')
    await picker.setInputFiles(doc)
    await expect(page.getByRole('alert')).toHaveCount(0)
    await expect(send).toBeEnabled()
    await button(page, 'Убрать План.md').click()
    await expect(send).toBeDisabled()
    const png = await page.locator('.composer').screenshot()
    await input.evaluate((element, base64) => {
        const files = new DataTransfer()
        const data = Uint8Array.from(atob(base64), (char) => char.charCodeAt(0))
        files.items.add(new File([data], 'Снимок.png', { type: 'image/png' }))
        element.dispatchEvent(new ClipboardEvent('paste', { clipboardData: files, bubbles: true }))
    }, png.toString('base64'))
    await button(page, 'Увеличить Снимок.png').click()
    await expect(page.getByRole('dialog').getByRole('img')).toBeVisible()
    await page.keyboard.press('Escape')
    await page.locator('.chat').evaluate((element, name) => {
        const files = new DataTransfer()
        files.items.add(new File(['ATLAS_FILE_CHECK_429'], name, { type: 'text/markdown' }))
        element.dispatchEvent(new DragEvent('drop', { dataTransfer: files, bubbles: true }))
    }, doc.name)
    const files = page.locator('.composer .chat-file')
    await expect(files).toHaveCount(2)
    await input.fill('Сравни скриншот с планом')
    await page.setViewportSize({ width: 390, height: 844 })
    await fits(page)
    const tray = page.locator('.composer .chat-files')
    await expect.poll(() => tray.evaluate((node) => node.scrollWidth - node.clientWidth)).toBe(0)
    await expect(button(page, 'Убрать План.md')).toBeInViewport({ ratio: 1 })
    await screenshot(page, 'chat-files-mobile')
    expect(requests).toBe(0)
    await page.route(
        '**/api/v1/chat/send',
        async (route) => {
            await route.fetch()
            await route.abort()
        },
        { times: 1 },
    )
    await send.click()
    await expect(page.getByRole('alert')).toContainText('Вложения остались')
    await expect(files).toHaveCount(2)
    await send.click()
    await expect(page.locator('.turn').last().locator('.prose')).toContainText(
        'Прочитан файл. Получено изображений: 1',
    )
    await expect(files).toHaveCount(0)
    expect(requests).toBe(2)
    await page.reload()
    await expect(page.locator('.turn .question .chat-file')).toHaveCount(2)
    await expect(page.getByText('Сравни скриншот с планом')).toHaveCount(1)
    await picker.setInputFiles(doc)
    await send.click()
    await expect(page.locator('.turn').last().locator('.prose')).toHaveText('Демо. Прочитан файл.')
    await expect(page.locator('.turn').last().locator('.chat-file')).toHaveCount(1)
    await fits(page)
    expect(errors).toEqual([])
})

test('Лента загружается порциями и сохраняет старые новости при обновлении', async ({ page }) => {
    const errors = await connect(page, 'web')
    let newest = 22
    let outage = true
    const cursors: number[] = []
    const article = (id: number) => ({
        id,
        title: 'Демо. Новость №' + id,
        summary: 'Демо. Новость №' + id,
        category: id % 4 === 0 ? 'rates' : 'markets',
        published_at: new Date(Date.UTC(2026, 3, 10, id)).toISOString(),
        checked_at: '2026-04-11T00:00:00Z',
        publisher: 'Тестовое издание',
        url: 'https://news.google.com/articles/demo-' + id,
        coverage: 3,
    })
    await page.route(/\/api\/v1\/news\?/, async (route) => {
        const params = new URL(route.request().url()).searchParams
        const before = Number(params.get('before'))
        if (before) cursors.push(before)
        if (before && outage) {
            outage = false
            return route.fulfill({ status: 503, json: { error: 'unavailable' } })
        }
        const rows = Array.from({ length: newest }, (_, i) => article(newest - i)).filter(
            (row) =>
                (!before || row.id < before) &&
                (!params.has('category') || row.category === params.get('category')) &&
                row.title.includes(params.get('q') || ''),
        )
        const items = rows.slice(0, Number(params.get('limit')))
        const next_before = items.length < rows.length ? items.at(-1)?.id : null
        await route.fulfill({ json: { items, next_before, enabled: true } })
    })
    await page.route('**/api/v1/news/item?id=4', (route) =>
        route.fulfill({
            json: {
                ...article(4),
                reactions: [
                    {
                        url: 'https://smart-lab.ru/blog/news/123.php#comments',
                        comments: 2,
                        excerpts: ['<b>Источник</b>'],
                    },
                    { url: 'https://news.ycombinator.com/item?id=4', points: 15 },
                    { url: 'javascript:void(0)', comments: 12, excerpts: ['Небезопасный источник'] },
                ],
            },
        }),
    )
    await page.goto('/#/news')
    const stories = page.locator('.pub-stories article')
    const more = button(page, 'Показать ещё')
    await expect(stories).toHaveCount(8)
    await expect(stories.first().getByRole('link')).toHaveText('Тестовое издание')
    await expect(stories.first().locator('.pub-summary')).toHaveCount(0)
    await more.scrollIntoViewIfNeeded()
    await expect(button(page, 'Повторить')).toBeVisible()
    await expect(stories).toHaveCount(8)
    await button(page, 'Повторить').click()
    await expect(stories).toHaveCount(16)
    newest++
    await page.evaluate(() => {
        window.dispatchEvent(new Event('pagehide'))
        window.dispatchEvent(new Event('pageshow'))
    })
    await expect(stories).toHaveCount(17)
    await expect(stories.first()).toContainText('Новость №23')
    await more.scrollIntoViewIfNeeded()
    await expect(stories).toHaveCount(23)
    await expect(more).toHaveCount(0)
    expect(cursors).toEqual([15, 15, 7])
    await page.getByRole('combobox', { name: 'Тема новости' }).click()
    await page.getByRole('option', { name: 'Ставки' }).click()
    await expect(stories).toHaveCount(5)
    await page.getByRole('searchbox', { name: 'Поиск по новостям' }).fill('№4')
    await expect(stories).toHaveCount(1)
    await stories.getByRole('button', { name: 'Демо. Новость №4' }).click()
    const discussion = page.getByRole('region', { name: 'Обсуждения новости' })
    await expect(discussion.getByRole('link')).toHaveCount(2)
    await expect(discussion).toContainText('2 комментария')
    await expect(discussion).toContainText('15 баллов')
    await expect(discussion.locator('blockquote')).toHaveText('<b>Источник</b>')
    await expect(discussion.locator('b')).toHaveCount(0)
    await page.setViewportSize({ width: 320, height: 680 })
    await fits(page)
    expect(errors).toEqual([])
})

function telegramPreview(page: Page) {
    const sample = page.locator('.pub-sample[data-channel="telegram"]:visible')
    const bubble = sample.locator('.tg-bubble')
    return { sample, bubble, caption: bubble.locator('.pub-telegram') }
}

async function checkPostAttachment(page: Page, type: 'document' | 'photo') {
    const { bubble, caption } = telegramPreview(page)
    await expect(bubble).toHaveCount(1)
    const media = bubble.locator(type === 'photo' ? '.tg-photo img' : 'a.tg-document')
    await expect(media).toBeVisible()
    await expect(page.locator('.tg-photo:visible, .tg-document:visible')).toHaveCount(1)
    await expect(caption).toBeVisible()
    await expect(caption.locator('blockquote strong')).toHaveText(['Срок.', 'Участники.'])
    await expect(caption.locator('u')).toHaveText('разные даты')
    await expect(caption).not.toContainText('https://')
    await expect(caption).toContainText(type === 'photo' ? 'Читать источник' : '📈 Подробный разбор')
    if (type === 'document') {
        await expect(media).toHaveAttribute('download', 'atlas-investing.txt')
        await expect(media).toHaveAttribute('href', /^blob:/)
        await expect(media).toContainText('atlas-investing.txt')
        await expect(media).toContainText(/\d\s*(Б|КБ|МБ|байт|KB|MB)/i)
        await expect(page.getByAltText('Иллюстрация к посту')).toHaveCount(0)
    } else {
        await expect(media).toHaveAttribute('alt', 'Иллюстрация к посту')
        await expect(page.getByAltText('Иллюстрация к посту').filter({ visible: true })).toHaveCount(1)
        await expect(bubble.locator('a').filter({ has: page.locator('img') })).toHaveAttribute('href', /^blob:/)
        await media.evaluate((img: HTMLImageElement) => img.decode())
    }
    const top = await media.boundingBox()
    const below = await caption.boundingBox()
    expect(top!.y + top!.height).toBeLessThanOrEqual(below!.y + 1)
}

test('Новость, файл, проверка и отправка на эмулятор, автоматизация', async ({ page }) => {
    const errors = await connect(page, 'web')
    await page.goto('/#/news')
    let requests = 0
    page.on('request', (request) => {
        if (request.url().endsWith('/posts/generate')) requests++
    })
    await button(page, 'Создать пост с ИИ').first().click()
    await expect(page.getByRole('heading', { name: 'Пост по новости' })).toBeVisible()
    const firstPost = page.locator('.pub-sample .tg-bubble .pub-telegram')
    await expect(firstPost.locator('blockquote strong')).toHaveCount(2)
    await expect(firstPost.locator('em')).toContainText('Новость уже вышла')
    await expect(firstPost).toContainText('Читать источник')
    await expect(firstPost).not.toContainText('https://')
    await screenshot(page, 'news-ai-preview')
    await button(page, 'Текст').click()
    const input = page.getByLabel('Текст поста', { exact: true })
    await expect(input).toHaveValue(/Что проверить в документе/)
    expect(requests).toBe(1)
    await page.goto('/#/news')
    await button(page, 'Создать пост с ИИ').first().click()
    await expect(firstPost.locator('blockquote strong')).toHaveCount(2)
    await button(page, 'Текст').click()
    expect(requests).toBe(1)
    const source = await input.inputValue()
    await page.getByText('Написать с ИИ', { exact: true }).click()
    await button(page, 'Подготовить текст').click()
    await expect(button(page, 'Применить вариант')).toBeVisible()
    await expect(input).toHaveValue(source)
    const variant = page.locator('.pub-writer .tg-bubble .pub-telegram')
    await expect(variant).toBeVisible()
    await expect(variant.locator('strong').first()).toHaveText('📌 Демо. Когда меняются условия?')
    await expect(variant.locator('em strong')).toHaveText('правила действуют с сегодняшнего дня')
    await expect(variant.locator('blockquote strong')).toHaveCount(2)
    await expect(variant.locator('u')).toHaveText('разные даты')
    await button(page, 'Отклонить').click()
    await expect(input).toHaveValue(source)
    await button(page, 'Подготовить текст').click()
    await button(page, 'Применить вариант').click()
    await page.getByRole('dialog').getByRole('button', { name: 'Применить', exact: true }).click()
    await page.getByText('Написать с ИИ', { exact: true }).click()
    const generated = await input.inputValue()
    expect(generated).not.toMatch(/<\/?(b|blockquote|i|u)>/)
    const edited = generated.replace('Значит ли это', '📅 Но значит ли это')
    await input.fill(edited)
    await button(page, 'Добавить ссылку').click()
    await page.getByLabel('Адрес источника 2').fill('https://example.org/atlas')
    await page.getByLabel('Текст ссылки 2').fill('📈 Подробный разбор')
    await button(page, 'Threads').click()
    await button(page, 'Предпросмотр').click()
    const { sample, bubble, caption: preview } = telegramPreview(page)
    const plain = page.locator('.pub-sample[data-channel="threads"] .pub-copy')
    await expect(bubble).toHaveCount(1)
    await expect(bubble.locator('.tg-photo, .tg-document')).toHaveCount(0)
    await expect(plain).toContainText('Когда меняются условия?')
    await expect(plain).toContainText('https://example.org/atlas')
    await expect(preview.getByRole('link', { name: '📈 Подробный разбор' })).toHaveAttribute(
        'href',
        'https://example.org/atlas',
    )
    await expect(preview).not.toContainText('https://')
    await expect(plain.locator('strong, em, u, blockquote')).toHaveCount(0)
    await expect(preview.locator('blockquote strong')).toHaveText(['Срок.', 'Участники.'])
    const colors = () =>
        bubble.evaluate((element) => {
            const style = getComputedStyle(element)
            return [style.backgroundColor, style.color]
        })
    const light = await colors()
    const theme = (name: string) => sample.getByRole('button', { name, exact: true })
    await theme('Тёмная тема Telegram').click()
    await expect(theme('Светлая тема Telegram')).toBeVisible()
    await expect.poll(colors).not.toEqual(light)
    await expect(preview.locator('u')).toHaveText('разные даты')
    await theme('Светлая тема Telegram').click()
    await expect.poll(colors).toEqual(light)
    await button(page, 'Текст').click()
    await button(page, 'Threads').click()
    await button(page, 'Сохранить черновик').click()
    await expect(page).toHaveURL(/#\/editor\/\d+$/)
    await page.reload()
    await expect(input).toHaveValue(edited)
    await button(page, 'Предпросмотр').click()
    await expect(preview.locator('em strong')).toHaveText('правила действуют с сегодняшнего дня')
    await expect(preview.locator('blockquote')).toContainText('Кого оно касается.')
    await expect(preview.locator('u')).toHaveText('разные даты')
    await expect(preview).toContainText('Источник 1')
    await expect(preview).toContainText('📈 Подробный разбор')
    await expect(preview.locator('a')).toHaveAttribute('href', 'https://example.org/atlas')
    await expect(preview).not.toContainText('https://')
    await preview.scrollIntoViewIfNeeded()
    await screenshot(page, 'telegram-post')
    await page.setViewportSize({ width: 375, height: 812 })
    await fits(page)
    await preview.scrollIntoViewIfNeeded()
    await screenshot(page, 'telegram-post-mobile')
    await page.setViewportSize({ width: 1440, height: 940 })
    await button(page, 'Текст').click()
    await page.getByLabel('Логотип Atlas').check()
    await button(page, 'Создать обложку').click()
    const picture = page.getByAltText('Иллюстрация к посту')
    await expect(picture).toBeVisible()
    await expect.poll(() => picture.evaluate((image: HTMLImageElement) => image.naturalWidth)).toBe(384)
    await button(page, 'Удалить вложение').click()
    await button(page, 'Убрать').click()
    await button(page, 'Создать файл').click()
    await expect(page.getByRole('link', { name: 'Скачать' })).toBeVisible()
    await screenshot(page, 'editor')
    await button(page, 'Предпросмотр').click()
    await checkPostAttachment(page, 'document')
    await page.setViewportSize({ width: 390, height: 844 })
    await fits(page)
    await expect(page.locator('.toast')).toHaveCount(0)
    await bubble.scrollIntoViewIfNeeded()
    await screenshot(page, 'telegram-document-mobile')
    await page.setViewportSize({ width: 1440, height: 940 })
    await button(page, 'Отправить на проверку').click()
    await expect(button(page, 'Одобрить и опубликовать')).toBeVisible()
    await checkPostAttachment(page, 'document')
    await expect(preview.locator('blockquote strong')).toHaveCount(2)
    await button(page, 'Одобрить и опубликовать').click()
    await button(page, 'Подтвердить').click()
    await expect(page.locator('.pub-delivery')).toContainText('Опубликовано', { timeout: 26000 })
    await page.reload()
    await checkPostAttachment(page, 'document')
    await expect(preview.locator('a')).toHaveAttribute('href', 'https://example.org/atlas')
    await page.goto('/#/automations')
    const prompt = page.getByRole('textbox', { name: 'Промпт' })
    const saveRule = button(page, 'Сохранить правило')
    await prompt.fill('я'.repeat(2001))
    await expect(saveRule).toBeDisabled()
    await expect(page.getByText('Сократите промпт до 2 000 символов.')).toBeVisible()
    const instruction = 'Начни с вопроса инвестора.\nОбъясни, что изменилось и почему это важно.'
    await prompt.fill(instruction)
    await expect(saveRule).toBeEnabled()
    await expect(page.getByRole('checkbox', { name: /Опубликовать через 48/ })).toHaveCount(0)
    await screenshot(page, 'rule-prompt')
    await saveRule.click()
    await expect(page.locator('.pub-saved-prompt')).toBeVisible()
    await page.reload()
    await page.locator('.pub-saved-prompt summary').click()
    await expect(page.locator('.pub-saved-prompt p')).toHaveText(instruction)
    await button(page, 'Включить').first().click()
    await page.getByRole('dialog').getByRole('button', { name: 'Включить' }).click()
    await button(page, 'Приостановить').first().click()
    await expect(button(page, 'Включить').first()).toBeVisible()
    expect(errors).toEqual([])
})

test('Оформленная подпись к обложке сохраняется после проверки и отправки на эмулятор', async ({ page }) => {
    const errors = await connect(page, 'web')
    await page.goto('/#/news')
    await page.route(
        '**/api/v1/posts/generate',
        (route) => route.fulfill({ status: 502, json: { error: 'post_incomplete' } }),
        { times: 1 },
    )
    await button(page, 'Создать пост с ИИ').first().click()
    await expect(page.getByRole('alert')).toContainText('только заголовок')
    await expect(button(page, 'Сохранить черновик')).toHaveCount(0)
    await expect(button(page, 'Попробовать ещё раз')).toBeVisible()
    await page.reload()
    await button(page, 'Создать пост с ИИ').click()
    await expect(page.locator('.pub-sample .tg-bubble blockquote')).toBeVisible()
    await button(page, 'Сохранить черновик').click()
    await button(page, 'Создать обложку').click()
    await expect(page.getByAltText('Иллюстрация к посту')).toBeVisible()
    await button(page, 'Отправить на проверку').click()
    const { bubble, caption } = telegramPreview(page)
    await checkPostAttachment(page, 'photo')
    await expect(caption.locator('blockquote strong')).toHaveCount(2)
    await expect(page.locator('.toast')).toHaveCount(0)
    await bubble.scrollIntoViewIfNeeded()
    await screenshot(page, 'telegram-photo')
    await page.setViewportSize({ width: 390, height: 1040 })
    await fits(page)
    await bubble.scrollIntoViewIfNeeded()
    await screenshot(page, 'telegram-photo-mobile')
    await page.setViewportSize({ width: 1440, height: 940 })
    await button(page, 'Одобрить и опубликовать').click()
    await button(page, 'Подтвердить').click()
    await expect(page.locator('.pub-delivery')).toContainText('Опубликовано', { timeout: 26000 })
    await checkPostAttachment(page, 'photo')
    await expect(caption.locator('u')).toHaveText('разные даты')
    expect(errors).toEqual([])
})

test('Рынок, автоподбор маржи и отдельное подтверждение заявки на сайте', async ({ page, browser }) => {
    const faults = await connect(page, 'web')
    const phone = await browser.newPage({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true })
    const phoneErrors = await connect(phone, 'mini')
    const walt = await fixture({ kind: 'walt' })
    expect(walt.executions).toBe(0)
    await checkMarket(page, phone)
    await expect(phone.locator('.toast')).toHaveCount(0)
    await screenshot(phone, 'order')
    await fits(phone)
    await page.goto('/#/trades')
    await expect(page.getByRole('button', { name: 'Терминал', exact: true })).toBeVisible()
    await expect(page.locator('.mk-stats')).toBeVisible()
    await screenshot(page, 'trades')
    expect([...faults, ...phoneErrors]).toEqual([])
    await phone.close()
})

test('Курс и Studio, получение документов и воспроизведение', async ({ page }) => {
    const faults = await connect(page, 'mini')
    await page.goto('/#/courses')
    await button(page, 'Запустить').click()
    await page.locator('.au-lesson').first().click({ timeout: 30000 })
    for (const [label, ext] of [
        ['Скачать PDF', '.pdf'],
        ['Скачать Word', '.docx'],
    ]) {
        const event = page.waitForEvent('download')
        await button(page, label).click()
        const file = await event
        expect(file.suggestedFilename()).toContain(ext)
        expect(await file.failure()).toBeNull()
    }
    await screenshot(page, 'lesson')
    await button(page, 'В конструктор').click()
    await expect(page.getByText('Уроки публикуются вручную в Telegram.')).toBeVisible()
    await expect(page.getByLabel('Автовыпуск через 48 ч после проверки источника')).toHaveCount(0)
    await page.goto('/#/courses')
    await button(page, 'Остановить').click()
    await page.getByRole('dialog').getByRole('button', { name: 'Остановить' }).click()
    await expect(button(page, 'Запустить')).toBeVisible()
    await page.goto('/#/studio')
    await button(page, 'Новый ролик').click()
    const create = button(page, 'Создать ролик')
    const idea = 'Два приятеля в лифте сравнивают портфели'
    const input = page.getByLabel('Тема ролика')
    await input.fill(idea)
    await expect(page.getByText('Не выбрана модель')).toBeVisible()
    await expect(create).toBeDisabled()
    await button(page, 'Настройки моделей').click()
    await expect(button(page, 'Видео')).toHaveAttribute('aria-pressed', 'true')
    const model = 'muse-video-2.0-720p'
    const muse = button(page, 'Muse Video 2.0')
    const assign = page.waitForResponse('**/api/v1/ai/assign')
    await muse.click()
    expect((await assign).request().postDataJSON()).toEqual({ task: 'video', model })
    await expect(muse).toHaveAttribute('aria-pressed', 'true')
    await button(page, 'Вернуться к ролику').click()
    await expect(input).toHaveValue(idea)
    await expect(page.locator('.au-models')).toContainText('Muse Video 2.0')
    await expect(button(page, '16 с')).toHaveAttribute('aria-pressed', 'true')
    await page.getByRole('combobox', { name: 'Визуальный стиль' }).click()
    await page.getByRole('option', { name: 'Мини-сюжет с героями' }).click()
    await button(page, 'Новость').click()
    await expect(page.getByLabel('Идея для съёмки')).toBeVisible()
    await expect(button(page, 'Озвучка')).toBeVisible()
    await expect(button(page, '20 с')).toBeVisible()
    await button(page, 'Моя идея').click()
    await page.setViewportSize({ width: 390, height: 844 })
    await fits(page)
    await screenshot(page, 'studio-model-mobile')
    await page.setViewportSize({ width: 1440, height: 940 })
    await screenshot(page, 'studio-model')
    const created = page.waitForResponse('**/api/v1/studio/create')
    await create.click()
    const response = await created
    expect(response.ok()).toBe(true)
    expect(response.request().postDataJSON()).toMatchObject({
        kind: 'idea',
        idea,
        style: 'story',
        audio: 'music',
        seconds: 16,
        video_model: model,
    })
    await expect(button(page, 'Скачать MP4')).toBeVisible({ timeout: 150000 })
    await expect(page.locator('.au-heading [title="' + model + '"]')).toContainText('Muse Video 2.0')
    const video = page.locator('video')
    await expect(video).toBeVisible()
    await video.evaluate(async (el: HTMLVideoElement) => {
        el.muted = true
        await el.play()
    })
    await expect.poll(() => video.evaluate((el: HTMLVideoElement) => el.currentTime)).toBeGreaterThan(2.2)
    await video.evaluate((el: HTMLVideoElement) => el.pause())
    await screenshot(page, 'studio')
    await button(page, 'Отменить').click()
    await button(page, 'Отменить ролик').click()
    await expect(button(page, 'Скачать MP4')).toHaveCount(0)
    expect(faults).toEqual([])
})
