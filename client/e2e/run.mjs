// Start a disposable stack with no real accounts. Run after the release build.
import { spawnSync } from 'node:child_process'
import { randomBytes } from 'node:crypto'
import { createServer } from 'node:net'
import { fileURLToPath } from 'node:url'

const root = fileURLToPath(new URL('../..', import.meta.url))
const name = 'atlas-client-test-' + randomBytes(6).toString('hex')
const port = await new Promise((ok, fail) => {
    const probe = createServer().on('error', fail)
    probe.listen(0, '127.0.0.1', () => {
        const { port } = probe.address()
        probe.close(() => ok(String(port)))
    })
})
const argv = [
    'env',
    '-u',
    'ATLAS_DB_PASSWORD',
    '-u',
    'COMPOSE_PROFILES',
    'ATLAS_CLIENT_PORT=' + port,
    'ATLAS_SERVER_TARGET=server-runtime',
    'ATLAS_SERVER_TAG=' + name,
    'docker',
    'compose',
    '--env-file',
    '/dev/null',
    '-p',
    name,
    '-f',
    'server/compose.yaml',
    '-f',
    'client/compose.yaml',
    '-f',
    'server/tests/server.compose.yaml',
    '-f',
    'client/e2e/compose.yaml',
]
if (process.platform === 'win32') argv.unshift('wsl.exe', '-d', 'Ubuntu', '--exec')
function compose(...args) {
    const result = spawnSync(argv[0], [...argv.slice(1), ...args], {
        cwd: root,
        stdio: 'inherit',
        windowsHide: true,
    })
    if (result.status !== 0) throw new Error('docker compose ' + args[0] + ' failed')
}
try {
    compose('build', 'api', 'emulator')
    compose('up', '--no-build', '--wait', '--wait-timeout', '120', '-d')
    const cli = fileURLToPath(new URL('../node_modules/@playwright/test/cli.js', import.meta.url))
    const result = spawnSync(process.execPath, [cli, 'test'], {
        cwd: fileURLToPath(new URL('..', import.meta.url)),
        stdio: 'inherit',
        env: { ...process.env, ATLAS_TEST_PROJECT: name, ATLAS_CLIENT_PORT: port },
    })
    process.exitCode = result.status ?? 1
} finally {
    compose('down', '--volumes', '--remove-orphans')
}
