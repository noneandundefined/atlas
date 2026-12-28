import { expect, type Page } from '@playwright/test'
import { execFile } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const signerTimeout = process.platform === 'win32' ? 45000 : 20000

export async function fixture(request: object) {
    const name = process.env.ATLAS_TEST_PROJECT || ''
    if (!/^atlas-client-test-[a-z0-9]{6,20}$/.test(name)) throw new Error('Use an isolated Atlas test project')
    const args = ['docker', 'exec', '-i', name + '-signer-1', 'python3', '-B', '/e2e/sign.py']
    if (process.platform === 'win32') args.unshift('wsl.exe', '-d', 'Ubuntu', '--exec')
    // Keep Playwright responsive while Docker starts the signer through WSL.
    const output = await new Promise<string>((resolve, reject) => {
        const options = { timeout: signerTimeout, windowsHide: true }
        const child = execFile(args[0], args.slice(1), options, (error, stdout) => {
            if (error) reject(error)
            else resolve(stdout)
        })
        child.stdin?.on('error', reject).end(JSON.stringify(request))
    })
    return JSON.parse(output)
}
export async function connect(page: Page, mode: 'web' | 'mini', target = '', foreign = false) {
    const origin = new URL(
        process.env.ATLAS_CLIENT_PORT
            ? 'http://127.0.0.1:' + process.env.ATLAS_CLIENT_PORT
            : 'http://127.0.0.1:18276',
    ).origin
    const proof = mode === 'mini' ? await fixture({ kind: 'mini', target, foreign }) : {}
    const errors: string[] = []
    page.on('pageerror', (e) => {
        errors.push(e.message)
        console.error('Page exception', e.message)
    })
    await page.route('**/*', async (route) => {
        const url = new URL(route.request().url())
        if (url.origin === origin) {
            if (url.pathname === '/__test_login') {
                const { nonce } = route.request().postDataJSON()
                return route.fulfill({ json: await fixture({ kind: 'oidc', nonce, foreign }) })
            }
            return route.continue()
        }
        if (url.origin === 'https://telegram.org' && url.pathname.endsWith('/telegram-web-app.js')) {
            return route.fulfill({
                contentType: 'text/javascript',
                body: 'window.Telegram={WebApp:{ready(){},expand(){},...' + JSON.stringify(proof) + '}}',
            })
        }
        if (url.origin === 'https://oauth.telegram.org' && url.pathname.endsWith('/telegram-login.js')) {
            return route.fulfill({
                contentType: 'text/javascript',
                body: "window.Telegram={Login:{auth:(options,cb)=>fetch('/__test_login',{method:'POST',body:JSON.stringify(options)}).then(r=>r.json()).then(cb)}}",
            })
        }
        return route.abort()
    })
    await page.goto(mode === 'mini' ? '/#tgWebAppPlatform=web' : '/')
    if (mode === 'web') {
        await expect(page.getByRole('button', { name: 'Войти через Telegram' })).toBeEnabled()
        await expect(page.getByRole('img', { name: 'Atlas Investing' })).toBeVisible()
        await checkSphere(page)
        await screenshot(page, (page.viewportSize()?.width || 0) < 600 ? 'signin-mobile' : 'signin')
        await page.getByRole('button', { name: 'Войти через Telegram' }).click()
    }
    const result = foreign ? page.getByRole('alert') : page.locator('.top .demo')
    await expect(result).toBeVisible({ timeout: signerTimeout + 10000 })
    return errors
}
export async function checkSphere(page: Page) {
    // The circular clip excludes the border of the PNG. Measure the layout box.
    const sphere = page.locator('.atlas-sphere')
    await expect(sphere).toBeInViewport({ ratio: 1 })
    await sphere.locator('img').evaluate((img: HTMLImageElement) => img.decode())
}
export async function screenshot(page: Page, name: string) {
    await page.evaluate(() => document.fonts.ready)
    await page.screenshot({
        path: fileURLToPath(new URL('../artifacts/preview/client-02/' + name + '.png', import.meta.url)),
        animations: 'disabled',
    })
}
export const button = (p: Page, name: string) => p.getByRole('button', { name, exact: true })
export async function fits(p: Page) {
    await expect(p.getByText('Не удалось отобразить раздел.')).toHaveCount(0)
    const overflow = await p.evaluate(() =>
        Array.from(document.querySelectorAll('body,.section-main,.page,.chat,.top'))
            .filter((n) => n.scrollWidth > n.clientWidth + 2)
            .map((n) => n.className + ' ' + n.scrollWidth + '/' + n.clientWidth),
    )
    expect(overflow, p.url()).toEqual([])
}
