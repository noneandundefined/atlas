import { useEffect, useState } from 'react'
import { Moon, Sun } from 'lucide-react'
import { syncTelegramTheme } from './telegram'
import './light.css'

const key = 'atlas.theme'
const root = document.documentElement

function applyTheme(light: boolean) {
    root.dataset.appearance = light ? 'light' : 'dark'
    const meta = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]')
    if (meta) meta.content = getComputedStyle(root).getPropertyValue('--bg').trim()
    syncTelegramTheme()
}

// Restore the palette before mounting the login page or the workspace.
try {
    if (localStorage.getItem(key) === 'light') applyTheme(true)
} catch {
    // Some WebViews have no persistent storage.
}

export function ThemeSwitch() {
    const [light, setLight] = useState(() => root.dataset.appearance === 'light')
    function select(next: boolean) {
        applyTheme(next)
        setLight(next)
    }

    useEffect(() => {
        function sync(event: StorageEvent) {
            if (event.key === key || event.key === null) select(event.newValue === 'light')
        }
        window.addEventListener('storage', sync)
        return () => window.removeEventListener('storage', sync)
    }, [])

    function toggle() {
        select(!light)
        try {
            localStorage.setItem(key, light ? 'dark' : 'light')
        } catch {
            // The selection still lasts for this tab.
        }
    }

    const Icon = light ? Moon : Sun
    return (
        <button
            type="button"
            className="theme-switch icon-btn"
            role="switch"
            aria-checked={light}
            aria-label="Светлая тема"
            title={light ? 'Включить тёмную тему' : 'Включить светлую тему'}
            onClick={toggle}
        >
            <Icon size={19} aria-hidden />
        </button>
    )
}
