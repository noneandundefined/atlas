import { defineConfig } from '@playwright/test'

export default defineConfig({
    testDir: 'e2e',
    timeout: 240000,
    expect: { timeout: 12000 },
    workers: 1,
    reporter: 'list',
    use: {
        baseURL: 'http://127.0.0.1:' + (process.env.ATLAS_CLIENT_PORT || '18276'),
        browserName: 'chromium',
        channel: process.platform === 'win32' ? 'msedge' : 'chrome',
        viewport: { width: 1440, height: 940 },
        locale: 'ru-RU',
        reducedMotion: 'reduce',
        serviceWorkers: 'block',
        actionTimeout: 14000,
        trace: 'off',
    },
})
