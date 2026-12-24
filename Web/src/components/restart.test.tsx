// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { PreviewEngine } from '../preview/PreviewEngine'
import type { MacRestart } from '../protocol/realtime'
import type { EngineState } from '../sync/engine'
import type { ThemeController } from './theme'
import { reachabilityGrace, restartLimit } from './useReachability'
import { WorkspaceShell } from './Workspace'

const noop = () => {}
const theme: ThemeController = { preference: 'system', resolved: 'swiss-zinc', isDark: false, setPreference: noop }
const pending = 'Restart soon: waiting for chats to finish'
const restarting = 'Switchboard is restarting…'

let host: HTMLElement
let root: Root
let engine: PreviewEngine

const banners = () => [...host.querySelectorAll('.main > .banner')].map((element) => element.textContent)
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
  expect(banners()).toEqual([pending])
  mac('restarting')
  expect(banners()).toEqual([restarting])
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
  mac('restarting')
  mac('pending')
  expect(banners()).toEqual([pending])
})

it('drops a pending restart when the Mac is lost, and reports the Mac instead', () => {
  mac('pending')
  mac('away')
  expect(banners()).toEqual([])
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
  mac('restarting')
  patch({ connection: 'connected' })
  mac('away')
  expect(banners()).toEqual([restarting])
  patch({ connection: 'retrying' })
  patch({ connection: 'connected' })
  expect(banners()).toEqual([])
})
