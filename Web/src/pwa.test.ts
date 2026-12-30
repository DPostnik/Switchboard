import { existsSync, readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it, vi } from 'vitest'
import { parseHash } from './components/routing'
import { APP_NAME, WEB_SHORT_NAME, WEB_TITLE } from './identity'
import type { RemoteDevice } from './protocol/types'
import {
  attentionBadgeCount,
  createPwaUpdateController,
  dismissChatTurnNotifications,
  isStandaloneDisplay,
  registerServiceWorker,
  syncAppBadge,
  type ServiceWorkerContainerLike,
  type ServiceWorkerLike,
  type ServiceWorkerRegistrationLike,
} from './pwa'

const webRoot = resolve(__dirname, '..')
const publicDir = resolve(webRoot, 'public')

function makeDevice(id: string, chats: RemoteDevice['snapshot']['chats']): RemoteDevice {
  return {
    id,
    owner: 'owner-1',
    name: 'Mac',
    seen: '2026-12-16T12:00:00Z',
    projects: ['p1'],
    snapshot: { version: 1, projects: [{ id: 'p1', name: 'Demo', canUseWeb: true }], chats },
  }
}

describe('pwa', () => {
  it('ships a valid standalone manifest with existing icon assets and valid shortcuts', () => {
    const manifestPath = resolve(publicDir, 'manifest.webmanifest')
    const manifest = JSON.parse(readFileSync(manifestPath, 'utf8')) as {
      name: string
      short_name: string
      description: string
      start_url: string
      display: string
      icons: Array<{ src: string; sizes: string; type: string; purpose?: string }>
      shortcuts: Array<{ name: string; description: string; url: string; icons?: Array<{ src: string }> }>
    }

    expect(manifest.name).toBe(WEB_TITLE)
    expect(manifest.short_name).toBe(WEB_SHORT_NAME)
    expect(manifest.description).toBe(`Remote client for your ${APP_NAME} agent chats`)
    expect(manifest.shortcuts[0].description).toBe(`Start a new ${APP_NAME} chat`)
    expect(manifest.start_url).toBe('/')
    expect(manifest.display).toBe('standalone')
    expect(manifest.icons.length).toBeGreaterThanOrEqual(2)
    for (const icon of manifest.icons) {
      expect(icon.src.startsWith('/')).toBe(true)
      expect(existsSync(resolve(publicDir, icon.src.slice(1)))).toBe(true)
    }

    expect(manifest.shortcuts.map((item) => item.url)).toEqual(['/#/new', '/#/search'])
    expect(parseHash('/#/new'.slice(1))).toEqual({ kind: 'new' })
    expect(parseHash('/#/search'.slice(1))).toEqual({ kind: 'search' })
    for (const shortcut of manifest.shortcuts) {
      for (const icon of shortcut.icons ?? []) {
        expect(existsSync(resolve(publicDir, icon.src.slice(1)))).toBe(true)
      }
    }
  })

  it('links the manifest, apple-touch-icon, and ships sw.js and offline.html', () => {
    const html = readFileSync(resolve(webRoot, 'index.html'), 'utf8')
    expect(html).toContain('rel="manifest" href="/manifest.webmanifest"')
    expect(html).toContain('rel="apple-touch-icon" sizes="180x180" href="/apple-touch-icon.png"')
    expect(html).toContain('document.documentElement.style.backgroundColor')
    expect(existsSync(resolve(publicDir, 'apple-touch-icon.png'))).toBe(true)

    const sw = readFileSync(resolve(publicDir, 'sw.js'), 'utf8')
    expect(sw).toContain("'/offline.html'")
    expect(sw).toContain("event.request.mode !== 'navigate'")
    expect(sw).toContain('switchboard:skip-waiting')

    const offline = readFileSync(resolve(publicDir, 'offline.html'), 'utf8')
    expect(offline).toContain('switchboard.theme')
    expect(offline).toContain('switchboard.language')
    expect(offline).toContain("addEventListener('online'")
  })

  it('names the app in the static pages as app-identity.json does', () => {
    const html = readFileSync(resolve(webRoot, 'index.html'), 'utf8')
    expect(html).toContain(`<title>${WEB_TITLE}</title>`)
    expect(html).toContain(`<meta name="apple-mobile-web-app-title" content="${WEB_SHORT_NAME}" />`)

    const offline = readFileSync(resolve(publicDir, 'offline.html'), 'utf8')
    expect(offline).toContain(`<title>${WEB_TITLE}</title>`)
    expect(offline).toContain(`${APP_NAME} needs a connection to sync with your Mac.`)
    expect(offline).toContain(`'${APP_NAME} нужен интернет для связи с твоим Mac.`)

    const sw = readFileSync(resolve(publicDir, 'sw.js'), 'utf8')
    expect(sw).toContain(`<title>${WEB_TITLE}</title>`)
    expect(sw).toContain(`<h1>${APP_NAME}</h1>`)
    expect(sw).toContain(`payload.title.trim() ? payload.title : '${APP_NAME}'`)
  })

  it('answers a missing asset with a 404 and reloads the page once when one is missing', () => {
    const { rewrites } = JSON.parse(readFileSync(resolve(webRoot, 'vercel.json'), 'utf8')) as { rewrites: Array<{ source: string }> }
    const rewritten = (path: string) => rewrites.some(({ source }) => new RegExp(`^${source}$`).test(path))
    expect(['/', '/chat/1', '/assets'].map(rewritten)).toEqual([true, true, true])
    expect(rewritten('/assets/index-old.css')).toBe(false)

    const script = /<script id="asset-recovery">([\s\S]*?)<\/script>/.exec(readFileSync(resolve(webRoot, 'index.html'), 'utf8'))![1]!
    vi.useFakeTimers()
    const reload = vi.fn(), stored = new Map<string, string>(), page = { readyState: 'interactive' }
    let fail: (event: unknown) => void = () => {}
    new Function('window', 'location', 'sessionStorage', 'document', script)(
      { addEventListener: (_: string, listener: typeof fail) => { fail = listener } }, { origin: 'https://site', reload },
      { getItem: (key: string) => stored.get(key) ?? null, setItem: (key: string, value: string) => stored.set(key, value) }, page)
    const missing = { target: { href: 'https://site/assets/index-old.css' } }
    const after = (event: unknown) => { fail(event); vi.runAllTimers(); return reload.mock.calls.length }
    expect(after({ target: { src: 'https://other/assets/a.js' } })).toBe(0)
    expect(after({ target: {} })).toBe(0)
    expect(after(missing)).toBe(1)
    expect(after(missing)).toBe(1)
    stored.clear()
    page.readyState = 'complete'
    expect(after(missing)).toBe(1)
    vi.useRealTimers()
  })

  it('registers /sw.js immediately when loaded, defers on load, and ignores failures', async () => {
    const register = vi.fn().mockResolvedValue(undefined)
    registerServiceWorker({ register }, undefined, 'complete')
    expect(register).toHaveBeenCalledWith('/sw.js', { scope: '/' })

    const deferred = vi.fn().mockRejectedValue(new Error('blocked'))
    let onLoad: (() => void) | undefined
    const addEventListener = vi.fn((event: string, listener: EventListenerOrEventListenerObject) => {
      if (event === 'load' && typeof listener === 'function') onLoad = listener as () => void
    })
    registerServiceWorker(
      { register: deferred },
      { addEventListener: addEventListener as unknown as Window['addEventListener'] },
      'loading',
    )
    expect(deferred).not.toHaveBeenCalled()
    expect(onLoad).toBeTypeOf('function')
    onLoad?.()
    await Promise.resolve()
    expect(deferred).toHaveBeenCalledWith('/sw.js', { scope: '/' })

    expect(() => registerServiceWorker(undefined)).not.toThrow()
  })

  it('never registers a service worker in Direct mode', () => {
    const register = vi.fn().mockResolvedValue(undefined)
    const addEventListener = vi.fn()
    registerServiceWorker({ register }, undefined, 'complete', true)
    registerServiceWorker({ register }, { addEventListener }, 'loading', true)
    expect(register).not.toHaveBeenCalled()
    expect(addEventListener).not.toHaveBeenCalled()
  })

  it('detects standalone mode from navigator.standalone or display-mode media query', () => {
    expect(isStandaloneDisplay({ matchMedia: () => ({ matches: false }) }, { standalone: true })).toBe(true)
    expect(isStandaloneDisplay({ matchMedia: () => ({ matches: true }) }, { standalone: false })).toBe(true)
    expect(isStandaloneDisplay({ matchMedia: () => ({ matches: false }) }, { standalone: false })).toBe(false)
    expect(isStandaloneDisplay(undefined, undefined)).toBe(false)
  })

  it('counts all macOS and web chats waiting for approval or interaction across devices', () => {
    const devices = [
      makeDevice('mac-1', [
        { id: 'c1', project: 'p1', title: 'Approval', running: false, messages: [], approvals: [{ id: 'a1', details: 'run', canAllow: true }], web: true },
        { id: 'c2', project: 'p1', title: 'Question', running: false, messages: [], approvals: [], interactions: [{ id: 'i1', kind: 'questions', questions: [], canAnswer: true, canDecline: true }], web: true },
        { id: 'c3', project: 'p1', title: 'Idle', running: false, messages: [], approvals: [], web: true },
        { id: 'c4', project: 'p1', title: 'Desktop chat', running: false, messages: [], approvals: [{ id: 'a2', details: 'run', canAllow: true }], web: false },
      ]),
      makeDevice('mac-2', [
        { id: 'c5', project: 'p1', title: 'Both', running: false, messages: [], approvals: [{ id: 'a3', details: 'run', canAllow: true }], interactions: [{ id: 'i2', kind: 'questions', questions: [], canAnswer: true, canDecline: true }], web: true },
      ]),
    ]
    expect(attentionBadgeCount(devices)).toBe(4)
    expect(attentionBadgeCount([])).toBe(0)
  })

  it('syncs app badge count and clears on zero or invalid counts', async () => {
    const setAppBadge = vi.fn().mockResolvedValue(undefined)
    const clearAppBadge = vi.fn().mockResolvedValue(undefined)
    syncAppBadge(2.9, { setAppBadge, clearAppBadge })
    expect(setAppBadge).toHaveBeenCalledWith(2)

    syncAppBadge(0, { setAppBadge, clearAppBadge })
    syncAppBadge(-3, { setAppBadge, clearAppBadge })
    syncAppBadge(Number.NaN, { setAppBadge, clearAppBadge })
    expect(clearAppBadge).toHaveBeenCalledTimes(3)

    expect(() => syncAppBadge(1, undefined)).not.toThrow()
    expect(() => syncAppBadge(1, { setAppBadge: () => Promise.reject(new Error('nope')) })).not.toThrow()
  })

  it('tracks SW updates only when replacing an active controller and applies reload cleanly', () => {
    const reload = vi.fn()
    let clock = 100_000
    let fallbackTimer: (() => void) | undefined
    const controller = createPwaUpdateController({
      reload,
      now: () => clock,
      setTimer: (fn) => { fallbackTimer = fn; return 1 },
    })

    const onUpdate = vi.fn()
    controller.subscribe(onUpdate)

    // First install without an active controller does not show an update banner.
    const firstWorker: ServiceWorkerLike = { state: 'installed' }
    const firstReg: ServiceWorkerRegistrationLike = { installing: firstWorker }
    const firstContainer: ServiceWorkerContainerLike = { controller: null, register: vi.fn() }
    controller.attach(firstReg, firstContainer)
    expect(controller.getAvailable()).toBe(false)

    // Subsequent update while controlled marks update available and reloads on controllerchange.
    let updateFound: (() => void) | undefined
    let stateChange: (() => void) | undefined
    let controllerChange: (() => void) | undefined
    const postMessage = vi.fn()
    const update = vi.fn().mockResolvedValue(undefined)
    const nextWorker: ServiceWorkerLike = {
      state: 'installing',
      postMessage,
      addEventListener: (event, listener) => { if (event === 'statechange') stateChange = listener },
    }
    const reg: ServiceWorkerRegistrationLike = {
      waiting: null,
      installing: null,
      update,
      addEventListener: (event, listener) => { if (event === 'updatefound') updateFound = listener },
    }
    const sw: ServiceWorkerContainerLike = {
      controller: {},
      register: vi.fn(),
      addEventListener: (event, listener) => { if (event === 'controllerchange') controllerChange = listener },
    }

    controller.attach(reg, sw)
    expect(controller.getAvailable()).toBe(false)

    reg.installing = nextWorker
    updateFound?.()
    expect(controller.getAvailable()).toBe(false)

    nextWorker.state = 'installed'
    reg.waiting = nextWorker
    stateChange?.()
    expect(controller.getAvailable()).toBe(true)
    expect(onUpdate).toHaveBeenCalled()

    controller.dismiss()
    expect(controller.getAvailable()).toBe(false)

    // Throttled update checks skip calls inside the 60s window unless forced.
    controller.checkForUpdate()
    clock += 10_000
    controller.checkForUpdate()
    expect(update).toHaveBeenCalledTimes(1)
    controller.checkForUpdate(true)
    expect(update).toHaveBeenCalledTimes(2)

    controller.applyUpdate()
    expect(postMessage).toHaveBeenCalledWith({ type: 'switchboard:skip-waiting' })
    expect(reload).not.toHaveBeenCalled()
    controllerChange?.()
    fallbackTimer?.()
    expect(reload).toHaveBeenCalledTimes(1)
  })

  it('closes delivered turn notifications matching a chat tag when reading that chat', async () => {
    const closeFirst = vi.fn()
    const closeSecond = vi.fn()
    const getNotifications = vi.fn().mockResolvedValue([{ close: closeFirst }, { close: closeSecond }])
    await dismissChatTurnNotifications('chat-42', {
      getRegistration: vi.fn().mockResolvedValue({ getNotifications }),
    })
    expect(getNotifications).toHaveBeenCalledWith({ tag: 'turn:chat-42' })
    expect(closeFirst).toHaveBeenCalledTimes(1)
    expect(closeSecond).toHaveBeenCalledTimes(1)

    await expect(dismissChatTurnNotifications('chat-42', undefined)).resolves.toBeUndefined()
    await expect(dismissChatTurnNotifications('chat-42', {
      getRegistration: vi.fn().mockRejectedValue(new Error('unavailable')),
    })).resolves.toBeUndefined()
  })
})
