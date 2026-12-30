// @vitest-environment happy-dom
import { execFileSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { computeWebSourceHash } from '../webBuildInfo'
import App from './App'
import {
  clearDirectCredentials, connectDirectEvents, detectDirectEnvironment, DIRECT_META_NAME, DIRECT_ORIGIN_TOKEN_HEADER, DIRECT_ORIGIN_TOKEN_KEY,
  DIRECT_PROTOCOL_VERSION, DIRECT_SESSION_ID_KEY, fetchDirectBootstrap, formatPairingCode, isDirectMode, isValidPairingCode, normalizePairingCode,
  pairDirectBrowser, probeDevDirectEnvironment, readDirectCredentials, storeDirectCredentials, unpairDirectSession,
} from './direct'
import { FakeSocket, helloAck, stubDirectPage } from './directFixtures'
import { setLanguage } from './i18n'
import { s } from './i18n/strings'
import { detectInitialPushStatus } from './protocol/webPush'
import { registerServiceWorker } from './pwa'

const supabase = vi.hoisted(() => ({ getSupabaseClient: vi.fn(() => null) }))
// The build without `VITE_SUPABASE_*`.
vi.mock('./supabase', () => ({ configProblem: 'missing', getSupabaseClient: supabase.getSupabaseClient }))

const repoRoot = resolve(__dirname, '../..')
const environmentId = '22222222-2222-4222-8222-222222222222'
const pairAnswer = { environmentId, protocolVersion: 1, sessionId: 'S-1', originToken: 'token-1' }
const bootstrapAnswer = { environmentId, protocolVersion: 1, webBuildId: 'abcdef0123456789', directOwner: 'direct:' + environmentId, bridgeState: 'bridge_offline' }

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })
const answering = (answer: () => Response) => vi.fn<typeof fetch>(async () => answer())
const offline = vi.fn<typeof fetch>(async () => { throw new TypeError('offline') })

const addMeta = (content = environmentId) => stubDirectPage(content)

const ack = helloAck(environmentId)

beforeEach(() => {
  localStorage.clear()
  setLanguage('en')
  FakeSocket.all = []
  supabase.getSupabaseClient.mockClear()
})
afterEach(() => {
  document.head.querySelectorAll(`meta[name="${DIRECT_META_NAME}"]`).forEach((node) => node.remove())
  vi.unstubAllGlobals()
  vi.useRealTimers()
})

describe('Direct mode detection', () => {
  it('reads the environment id from the tag', () => {
    expect(detectDirectEnvironment()).toBeNull()
    addMeta('  ')
    expect(isDirectMode()).toBe(false)
    document.head.querySelector('meta')!.remove()
    addMeta(' env-1 ')
    expect(detectDirectEnvironment()).toBe('env-1')
    expect(isDirectMode()).toBe(true)
  })

  it('uses the names of the Mac server', () => {
    const swift = readFileSync(join(repoRoot, 'Sources/SwitchboardShared/DirectRemoteProtocol.swift'), 'utf8')
    expect(swift).toContain(`protocolVersion = ${DIRECT_PROTOCOL_VERSION}\n`)
    expect(swift).toContain(`directMetaName = "${DIRECT_META_NAME}"`)
    expect(swift).toContain(`originTokenHeader = "${DIRECT_ORIGIN_TOKEN_HEADER}"`)
  })

  it('accepts only a JSON environment from the dev probe', async () => {
    const environment = { environmentId, protocolVersion: 1 }
    expect(await probeDevDirectEnvironment(answering(() => json(environment)))).toEqual(environment)
    expect(await probeDevDirectEnvironment(answering(() => new Response(JSON.stringify(environment), { headers: { 'Content-Type': 'text/html' } })))).toBeNull()
    expect(await probeDevDirectEnvironment(answering(() => json({ environmentId })))).toBeNull()
    expect(await probeDevDirectEnvironment(answering(() => json(environment, 500)))).toBeNull()
    expect(await probeDevDirectEnvironment(offline)).toBeNull()
  })

  it('turns the service worker and Web Push off', () => {
    vi.stubGlobal('PushManager', class {})
    vi.stubGlobal('Notification', { permission: 'default' })
    vi.stubGlobal('navigator', { userAgent: 'test', serviceWorker: {} })
    const register = vi.fn().mockResolvedValue(undefined)
    expect(detectInitialPushStatus()).toBe('off')
    addMeta()
    expect(detectInitialPushStatus()).toBe('unsupported_direct')
    registerServiceWorker({ register }, undefined, 'complete')
    expect(register).not.toHaveBeenCalled()
  })
})

describe('Direct pairing and requests', () => {
  it('normalizes, formats and validates Crockford codes', () => {
    expect(normalizePairingCode(' abcd-ilo9 ')).toBe('ABCD1109')
    expect(['', 'abcd', 'abcde', 'abcd-ilo9x'].map(formatPairingCode)).toEqual(['', 'ABCD', 'ABCD-E', 'ABCD-1109'])
    expect(['abcd ilo9', 'ABCD-EFG', 'ABCD-EFGHJ', 'ABCD-EFGU', 'ABCD-EFG!'].map(isValidPairingCode)).toEqual([true, false, false, false, false])
  })

  it('stores the credentials of a successful pairing only', async () => {
    expect(await pairDirectBrowser('ABCD-EFGH', '', answering(() => json({ errorCode: 'unauthorized' }, 401)))).toEqual({ status: 'invalid_code' })
    expect(await pairDirectBrowser('ABCD-EFGH', '', answering(() => json({ errorCode: 'internal_error' }, 500)))).toEqual({ status: 'error' })
    expect(await pairDirectBrowser('ABCD-EFGH', '', offline)).toEqual({ status: 'error' })
    expect(await pairDirectBrowser('ABCD-EFGH', '', answering(() => json({ ...pairAnswer, protocolVersion: 2 })))).toEqual({ status: 'protocol_mismatch', serverVersion: 2 })
    expect(readDirectCredentials()).toBeNull()

    const ok = answering(() => json(pairAnswer))
    expect(await pairDirectBrowser('abcd-efgh', 'Safari', ok)).toEqual({ status: 'ok' })
    const [path, init] = ok.mock.calls[0]!
    expect(path).toBe('/api/v1/pair')
    expect(init).toMatchObject({ method: 'POST', credentials: 'same-origin' })
    expect(JSON.parse(String(init!.body))).toEqual({ code: 'ABCDEFGH', kind: 'web', deviceName: 'Safari' })
    expect([localStorage.getItem(DIRECT_SESSION_ID_KEY), localStorage.getItem(DIRECT_ORIGIN_TOKEN_KEY)]).toEqual(['S-1', 'token-1'])
  })

  it('bootstraps with the origin token and forgets it on 401 only', async () => {
    const ok = answering(() => json(bootstrapAnswer))
    expect(await fetchDirectBootstrap(ok)).toEqual({ status: 'unauthenticated' })
    expect(ok).not.toHaveBeenCalled()

    storeDirectCredentials('S-1', 'token-1')
    expect(await fetchDirectBootstrap(ok)).toEqual({ status: 'ok', bootstrap: { environmentId, webBuildId: 'abcdef0123456789', bridgeState: 'bridge_offline' } })
    const bridge = { id: 'B-1', deviceName: 'MacBook', isLinked: false }
    expect(await fetchDirectBootstrap(answering(() => json({ ...bootstrapAnswer, bridgeState: 'bridge_update_required', versionStatus: 'bridge_too_old', bridges: [bridge, { id: 4 }] }))))
      .toMatchObject({ status: 'ok', bootstrap: { bridgeState: 'bridge_update_required', versionStatus: 'bridge_too_old', bridges: [bridge] } })
    const init = ok.mock.calls[0]![1]!
    expect(new Headers(init.headers).get(DIRECT_ORIGIN_TOKEN_HEADER)).toBe('token-1')
    expect(init.credentials).toBe('same-origin')
    expect(await fetchDirectBootstrap(answering(() => json({ protocolVersion: 2 })))).toEqual({ status: 'protocol_mismatch', serverVersion: 2 })
    expect(await fetchDirectBootstrap(offline)).toEqual({ status: 'error' })
    expect(readDirectCredentials()).not.toBeNull()
    expect(await fetchDirectBootstrap(answering(() => json({}, 401)))).toEqual({ status: 'unauthenticated' })
    expect(readDirectCredentials()).toBeNull()
  })

  it('unpairs here even when the Mac does not answer', async () => {
    storeDirectCredentials('S-1', 'token-1')
    offline.mockClear()
    await unpairDirectSession('S-1', offline)
    expect(offline.mock.calls[0]![0]).toBe('/api/v1/sessions/S-1')
    expect(offline.mock.calls[0]![1]!.method).toBe('DELETE')
    expect(readDirectCredentials()).toBeNull()
  })

  it('keeps a newer pairing when an older one ends', () => {
    storeDirectCredentials('S-2', 'token-2')
    clearDirectCredentials('token-1')
    expect(readDirectCredentials()).toEqual({ sessionId: 'S-2', originToken: 'token-2' })
  })
})

describe('Direct events', () => {
  const connect = () => {
    const onStatus = vi.fn(), onRevoked = vi.fn()
    storeDirectCredentials('S-1', 'token-1')
    return { onStatus, onRevoked, connection: connectDirectEvents({ originToken: 'token-1', onStatus, onRevoked, wsFactory: (url) => new FakeSocket(url) }) }
  }

  it('says hello, reconnects with a growing delay and stops on close()', () => {
    vi.useFakeTimers()
    const { onStatus, connection } = connect()
    expect(new URL(FakeSocket.last.url).pathname).toBe('/api/v1/events')
    expect(FakeSocket.last.url).toMatch(/^wss?:/)
    FakeSocket.last.open()
    expect(FakeSocket.last.sent.map((text) => JSON.parse(text) as unknown)).toEqual([{ type: 'hello', originToken: 'token-1' }])
    FakeSocket.last.receive('not json')
    expect(onStatus.mock.calls).toEqual([['connecting']])
    FakeSocket.last.receive(ack)
    expect(onStatus).toHaveBeenLastCalledWith('connected')

    FakeSocket.last.end(1012)
    expect(onStatus).toHaveBeenLastCalledWith('reconnecting')
    vi.advanceTimersByTime(1000)
    expect(FakeSocket.all).toHaveLength(2)
    FakeSocket.last.end(1006)
    vi.advanceTimersByTime(1999)
    expect(FakeSocket.all).toHaveLength(2)
    vi.advanceTimersByTime(1)
    expect(FakeSocket.all).toHaveLength(3)

    FakeSocket.last.end(1006)
    connection.close()
    vi.advanceTimersByTime(60_000)
    expect(FakeSocket.all).toHaveLength(3)
    expect(readDirectCredentials()).not.toBeNull()
  })

  it('clears the credentials on 4001 and does not reconnect', () => {
    vi.useFakeTimers()
    const { onRevoked } = connect()
    FakeSocket.last.open()
    FakeSocket.last.end(4001)
    expect(onRevoked).toHaveBeenCalledOnce()
    expect(readDirectCredentials()).toBeNull()
    vi.advanceTimersByTime(60_000)
    expect(FakeSocket.all).toHaveLength(1)
  })
})

describe('App in Direct mode without VITE_SUPABASE_*', () => {
  let container: HTMLElement, root: Root
  let answers: Record<string, () => Response>
  const text = () => container.textContent ?? ''
  const mount = () => act(async () => root.render(<App />))
  const press = (label: string) => act(async () => [...container.querySelectorAll('button')].find((button) => button.textContent === label)!.click())
  /** Signs the socket in and lets the first synchronization finish. */
  const connect = () => act(async () => {
    FakeSocket.last.open()
    FakeSocket.last.receive(ack)
    await vi.waitFor(() => expect(vi.mocked(fetch).mock.calls.map(([path]) => path)).toContain('/api/v1/chats/activity'))
    await new Promise((resolve) => setTimeout(resolve, 20))
  })
  const pair = async (code: string) => {
    await act(async () => {
      const field = container.querySelector<HTMLInputElement>('input[name="pair-code"]')!
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(field, code)
      field.dispatchEvent(new Event('input', { bubbles: true }))
    })
    await act(async () => { container.querySelector('form')!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true })) })
  }

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    addMeta()
    window.location.hash = ''
    const device = {
      id: environmentId, owner: 'direct:' + environmentId, name: 'Mac Studio', seen: '2026-12-30T10:00:00Z', revision: 5, projects: [],
      snapshot: { version: 1, projects: [], chats: [] },
    }
    answers = {
      '/api/v1/snapshot': () => json({ device, projects: {}, chats: {} }), '/api/v1/commands': () => json([]), '/api/v1/chats/activity': () => json({}),
      '/api/v1/pair': () => json(pairAnswer), '/api/v1/bootstrap': () => json(bootstrapAnswer), '/api/v1/sessions/S-1': () => new Response(null, { status: 204 }),
    }
    vi.stubGlobal('fetch', vi.fn(async (path: string) => answers[path]!()))
    vi.stubGlobal('WebSocket', FakeSocket)
    container = document.createElement('div')
    document.body.append(container)
    root = createRoot(container)
  })
  afterEach(async () => {
    await act(async () => root.unmount())
    container.remove()
  })

  it('shows the pair screen in the first frame, without Supabase or a request', () => {
    act(() => root.render(<App />))
    expect(text()).toContain(s('directPairTitle'))
    expect(text()).not.toContain(s('configMissing'))
    expect(fetch).not.toHaveBeenCalled()
    expect(supabase.getSupabaseClient).not.toHaveBeenCalled()
  })

  it('still reports the missing configuration on the cloud site', async () => {
    document.head.querySelector(`meta[name="${DIRECT_META_NAME}"]`)!.remove()
    await mount()
    expect(text()).toContain(s('configMissing'))
    expect(supabase.getSupabaseClient).toHaveBeenCalled()
  })

  it('pairs, connects and returns to pairing after a revocation', async () => {
    window.location.hash = '#/pair'
    await mount()
    await pair('abcdefgh')
    expect(readDirectCredentials()?.originToken).toBe('token-1')
    expect(window.location.hash).toBe('')
    expect(text()).not.toContain(s('directPairTitle'))
    await connect()
    expect(text()).toContain('Mac Studio')

    await act(async () => { FakeSocket.last.end(4001) })
    expect(text()).toContain(s('directPairTitle'))
    expect(readDirectCredentials()).toBeNull()
    expect(supabase.getSupabaseClient).not.toHaveBeenCalled()
  })

  it('explains a refused code and a lost connection, in both languages', async () => {
    await mount()
    await pair('ABCD')
    expect(text()).toContain(s('directPairInvalid'))
    expect(fetch).not.toHaveBeenCalled()
    answers['/api/v1/pair'] = () => json({ errorCode: 'unauthorized' }, 401)
    await pair('ABCDEFGH')
    expect(text()).toContain(s('directPairInvalid'))
    answers['/api/v1/pair'] = () => { throw new TypeError('offline') }
    await pair('ABCDEFGH')
    expect(text()).toContain(s('directUnreachable'))
    await press(s('languageToggle'))
    expect(text()).toContain('Mac не ответил')
    expect(container.querySelector<HTMLInputElement>('input[name="pair-code"]')!.value).toBe('ABCD-EFGH')
    expect(readDirectCredentials()).toBeNull()
  })

  it('blocks on another protocol version and reloads only on request', async () => {
    const reload = vi.spyOn(window.location, 'reload').mockImplementation(() => {})
    storeDirectCredentials('S-1', 'token-1')
    answers['/api/v1/bootstrap'] = () => json({ ...bootstrapAnswer, protocolVersion: 7 })
    await mount()
    expect(text()).toContain(s('directMismatchTitle'))
    expect(text()).toContain(s('directServerVersion') + '7')
    expect(FakeSocket.all).toHaveLength(0)
    expect(reload).not.toHaveBeenCalled()
    await press(s('updateReload'))
    expect(reload).toHaveBeenCalledOnce()
    reload.mockRestore()
  })

  it('returns to pairing when a refused reconnect hides a revocation', async () => {
    storeDirectCredentials('S-1', 'token-1')
    await mount()
    answers['/api/v1/bootstrap'] = () => json({ errorCode: 'unauthorized' }, 401)
    await act(async () => { FakeSocket.last.end(1006) })
    expect(text()).toContain(s('directPairTitle'))
  })

  it('shows a restart at once, and offers a reload in both languages when the Mac returns with a new build', async () => {
    const reload = vi.spyOn(window.location, 'reload').mockImplementation(() => {})
    storeDirectCredentials('S-1', 'token-1')
    await mount()
    await connect()
    expect(text()).not.toContain(s('appRestarting'))
    await act(async () => { FakeSocket.last.end(1012) })
    expect(text()).toContain(s('appRestarting'))
    expect(text()).not.toContain(s('updateAvailableTitle'))

    answers['/api/v1/bootstrap'] = () => json({ ...bootstrapAnswer, webBuildId: 'new-build' })
    await act(() => vi.waitFor(() => expect(FakeSocket.all).toHaveLength(2), { timeout: 3000 }))
    await connect()
    expect(text()).not.toContain(s('appRestarting'))
    expect(text()).toContain('The Mac now serves a new build')
    await act(async () => { window.location.hash = '#/settings'; window.dispatchEvent(new Event('hashchange')) })
    await press('Русский')
    expect(text()).toContain('Mac уже отдаёт новую сборку')
    await press(s('updateReload'))
    expect(reload).toHaveBeenCalledOnce()
    expect(supabase.getSupabaseClient).not.toHaveBeenCalled()
    reload.mockRestore()
  })

  it('offers a retry while the Mac is unreachable, and signs out', async () => {
    storeDirectCredentials('S-1', 'token-1')
    answers['/api/v1/bootstrap'] = () => json({ errorCode: 'internal_error' }, 500)
    await mount()
    expect(text()).toContain(s('directUnreachable'))
    answers['/api/v1/bootstrap'] = () => json(bootstrapAnswer)
    await press(s('retryQueue'))
    expect(text()).toContain(s('waitingForData'))

    localStorage.setItem('switchboard.newChatDrafts', '{"a":"b"}')
    await act(async () => { window.location.hash = '#/settings'; window.dispatchEvent(new Event('hashchange')) })
    expect(text()).toContain(s('signOutHint'))
    expect(text()).toContain('a new code from the Mac')
    expect(text()).not.toContain(s('settingsNotifications'))
    await press(s('signOut'))
    await act(() => vi.waitFor(() => expect(text()).toContain(s('directPairTitle'))))
    expect(localStorage.getItem('switchboard.newChatDrafts')).toBeNull()
    expect(vi.mocked(fetch)).toHaveBeenCalledWith('/api/v1/sessions/S-1', expect.objectContaining({ method: 'DELETE' }))
    expect(readDirectCredentials()).toBeNull()
    expect(FakeSocket.last.closed).toBe(true)
  })
})

describe('computeWebSourceHash', () => {
  /** Runs `source_hash()` as `scripts/build-app.sh` defines it. */
  const buildScriptHash = (root: string) => {
    const definition = /^def source_hash\(\):\n(?:(?: .*)?\n)+/m.exec(readFileSync(join(repoRoot, 'scripts/build-app.sh'), 'utf8'))![0]
    const program = `import hashlib\nfrom pathlib import Path\nweb = Path('Web')\n${definition}\nprint(source_hash())\n`
    return execFileSync('python3', ['-B', '-c', program], { cwd: root, encoding: 'utf8' }).trim()
  }

  it('matches scripts/build-app.sh for this repository', () => {
    expect(computeWebSourceHash(repoRoot)).toBe(buildScriptHash(repoRoot))
  })

  it('matches it for names that sort differently as text, and skips other files', () => {
    const root = mkdtempSync(join(tmpdir(), 'web-source-hash-'))
    try {
      const write = (path: string, body = path) => {
        mkdirSync(join(root, path, '..'), { recursive: true })
        writeFileSync(join(root, path), body)
      }
      for (const path of ['index.html', 'package.json', 'package-lock.json', 'tsconfig.json', 'tsconfig.node.json', 'vite.config.ts',
        'public/.well-known/a', 'public/я.txt', 'public/\u{1F600}.txt', 'public/\uFF5E.txt', 'src/a.ts', 'src/B.ts', 'src/a/b.ts', 'src/a-b.ts']) write('Web/' + path)
      const hash = computeWebSourceHash(root)
      expect(hash).toMatch(/^[0-9a-f]{64}$/)
      expect(hash).toBe(buildScriptHash(root))

      for (const path of ['.DS_Store', 'src/a/.DS_Store', 'webBuildInfo.ts', 'dist/index.html', 'tsconfig.tsbuildinfo']) write('Web/' + path)
      expect(computeWebSourceHash(root)).toBe(hash)
      write('Web/src/a.ts', 'changed')
      expect(computeWebSourceHash(root)).not.toBe(hash)
      expect(computeWebSourceHash(root)).toBe(buildScriptHash(root))
    } finally {
      rmSync(root, { recursive: true, force: true })
    }
  })
})
