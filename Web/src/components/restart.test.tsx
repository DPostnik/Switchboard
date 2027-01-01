// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { APP_NAME } from '../identity'
import { PreviewEngine } from '../preview/PreviewEngine'
import type { MacRestart } from '../protocol/realtime'
import type { EngineState } from '../sync/engine'
import type { ThemeController } from './theme'
import { checkingDelay, reachabilityGrace, restartLimit } from './useReachability'
import { WorkspaceShell } from './Workspace'

const noop = () => {}
const theme: ThemeController = { preference: 'system', resolved: 'swiss-zinc', isDark: false, setPreference: noop }
const pending = 'Restart soon: waiting for chats to finish'
const restarting = `${APP_NAME} is restarting…`

let host: HTMLElement
let root: Root
let engine: PreviewEngine

const banners = () => [...host.querySelectorAll('.main > .banner')].map((element) => element.textContent)
const pendingBanner = () => host.querySelector('.attention-page > .overview-restart-banner')?.textContent ?? null
const patch = (value: Partial<EngineState>) => act(() => (engine as unknown as { set(patch: Partial<EngineState>): void }).set(value))
/** The Mac as Presence shows it: with its announced restart, or `away`. */
const mac = (value: MacRestart | null | 'away') =>
  patch({ macs: new Map(value === 'away' ? [] : [[engine.getState().devices[0].id.toLowerCase(), value]]) })
const wait = (time: number) => act(() => vi.advanceTimersByTime(time))

beforeEach(() => {
  ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  vi.useFakeTimers()
  localStorage.clear()
  setLanguage('en')
  host = document.body.appendChild(document.createElement('div'))
  root = createRoot(host)
  engine = new PreviewEngine()
  act(() => root.render(<WorkspaceShell engine={engine} lang="en" theme={theme} onToggleLanguage={noop} onSignOut={noop} />))
})
afterEach(() => {
  act(() => root.unmount())
  host.remove()
  vi.useRealTimers()
})

it('shows a pending restart, the restart while the Mac is away, and nothing once it is back', () => {
  expect(banners()).toEqual([])
  mac('pending')
  expect(banners()).toEqual([])
  expect(pendingBanner()).toBe(pending)
  mac('restarting')
  expect(banners()).toEqual([restarting])
  expect(pendingBanner()).toBeNull()
  mac('away')
  wait(reachabilityGrace * 2)
  expect(banners()).toEqual([restarting])
  mac(null)
  expect(banners()).toEqual([])
  // The next absence is not a restart any more.
  mac('away')
  expect(banners()).toEqual([])
})

it('drops the status of a cancelled request', () => {
  mac('pending')
  mac(null)
  expect(banners()).toEqual([])
  expect(pendingBanner()).toBeNull()
  mac('restarting')
  mac('pending')
  expect(banners()).toEqual([])
  expect(pendingBanner()).toBe(pending)
})

it('drops a pending restart when the Mac is lost, and reports the Mac instead', () => {
  mac('pending')
  mac('away')
  expect(banners()).toEqual([])
  expect(pendingBanner()).toBeNull()
  wait(reachabilityGrace)
  expect(banners()).toHaveLength(1)
  expect(banners()[0]).toContain('Cannot reach the Mac')
})

it('reports the Mac when it does not come back from the restart', () => {
  mac('restarting')
  mac('away')
  wait(restartLimit - 1)
  expect(banners()).toEqual([restarting])
  wait(1)
  expect(banners()).toHaveLength(1)
  expect(banners()[0]).toContain('Cannot reach the Mac')
})

it('forgets the restart when this client loses the server', () => {
  mac('pending')
  patch({ connection: 'offline' })
  expect(banners()).toEqual([])
  expect(pendingBanner()).toBeNull()
  mac('restarting')
  patch({ connection: 'connected' })
  mac('away')
  expect(banners()).toEqual([restarting])
  patch({ connection: 'retrying' })
  patch({ connection: 'connected' })
  expect(banners()).toEqual([])
})

const checking = 'Checking connection…'
const press = (label: string) => act(async () => [...host.querySelectorAll('button')].find((button) => button.textContent === label)!.click())

it('shows the check after a return before any alarm, and nothing when it is quick', () => {
  mac('away')
  patch({ checkingConnection: true, connection: 'connecting' })
  wait(checkingDelay - 1)
  expect(banners()).toEqual([])
  wait(1)
  expect(banners()).toEqual([checking])
  wait(reachabilityGrace * 2)
  expect(banners()).toEqual([checking])
  patch({ checkingConnection: false, connection: 'connected' })
  expect(banners()[0]).toContain('Cannot reach the Mac')
  // An alarm raised in the background gives way to the check at once.
  patch({ checkingConnection: true })
  expect(banners()).toEqual([checking])
  mac(null)
  expect(banners()).toEqual([])
})

it('keeps the restart in front of a check', () => {
  mac('restarting')
  mac('away')
  patch({ checkingConnection: true })
  wait(checkingDelay)
  expect(banners()).toEqual([restarting])
})

it('checks again on request and says how it ended, without guessing the cause', async () => {
  patch({ devices: engine.getState().devices.map((device) => ({ ...device, seen: new Date(Date.now() - 10 * 60_000).toISOString() })) })
  mac('away')
  wait(reachabilityGrace)
  expect(banners()[0]).toContain('10 min ago')
  expect(banners()[0]).not.toMatch(/asleep|sleep/)
  await press('Check again')
  expect(banners()).toEqual([checking])
  await act(() => vi.advanceTimersByTimeAsync(2000))
  expect(banners()[0]).toContain('Checked just now — the Mac is still not responding')
  await press('Check again')
  mac(null)
  await act(() => vi.advanceTimersByTimeAsync(2000))
  expect(banners()).toEqual(['Connection to the Mac restored'])
  patch({ checkResult: null })
  expect(banners()).toEqual([])
})
