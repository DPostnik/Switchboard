// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { PreviewEngine } from '../preview/PreviewEngine'
import type { RemoteCommand, RemoteProject } from '../protocol/types'
import { Engine, type EngineState } from '../sync/engine'
import type { ThemeController } from './theme'
import { reachabilityGrace } from './useReachability'
import { WorkspaceShell } from './Workspace'

const noop = () => {}
const theme: ThemeController = { preference: 'system', resolved: 'swiss-zinc', isDark: false, setPreference: noop }
let host: HTMLElement, root: Root, engine: PreviewEngine
const patch = (value: Partial<EngineState>) => act(() => (engine as unknown as { set(patch: Partial<EngineState>): void }).set(value))
const banners = () => [...host.querySelectorAll('.main > .banner')]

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

it('shows what the Mac reports and dismisses each notice with what the user saw', async () => {
  const sent: RemoteCommand[] = []
  engine.perform = async (make) => { const command = make('o'); sent.push(command); return command }
  const [device] = engine.getState().devices
  const [first, ...rest] = device!.snapshot.projects
  const project: RemoteProject = {
    ...first!, hostNotices: { error: 'Disk full', warning: 'Old CLI' },
    hostHealthAlert: { id: 'e1', crashCount: 4, threshold: 3, latestCrashAt: '2026-12-29T10:00:00Z', latestReportName: 'syspolicyd-1.ips', lastFixture: 'fake-git' },
  }
  patch({ devices: [{ ...device!, snapshot: { ...device!.snapshot, projects: [project, ...rest] } }] })
  expect(banners().map((item) => item.querySelector('strong')!.textContent)).toEqual([s('hostHealthTitle'), s('hostErrorTitle'), s('hostWarningTitle')])
  for (const text of ['4', 'syspolicyd-1.ips', 'fake-git']) expect(banners()[0]!.textContent).toContain(text)
  await act(async () => { for (const item of banners()) item.querySelector<HTMLButtonElement>('.banner-actions button')!.click() })
  expect(sent.map((command) => JSON.parse(command.text))).toEqual([
    { action: 'dismiss_host_health_alert', digest: 'e1' }, { action: 'dismiss_host_notice', input: 'error', digest: 'Disk full' }, { action: 'dismiss_host_notice', input: 'warning', digest: 'Old CLI' },
  ])
})

it('names the reason the Mac gave before it left', () => {
  const id = engine.getState().devices[0]!.id.toLowerCase()
  patch({ macs: new Map(), macOfflineReason: new Map([[id, 'sleep']]) })
  act(() => vi.advanceTimersByTime(reachabilityGrace))
  expect(banners()[0]!.textContent).toContain('The Mac is asleep')
})

it('keeps the reason until the Mac is back', () => {
  const device = '22222222-2222-4222-8222-222222222222'
  const real = new Engine({} as SupabaseClient, 'o')
  const inner = real as unknown as { receiveLive(payload: unknown): void; presenceChanged(macs: Map<string, null>): void; invalidated(payload: unknown): void }
  const reason = () => real.getState().macOfflineReason.get(device)
  const leave = () => inner.receiveLive({ kind: 'host_status', device, reason: 'shutdown', at: '' })
  inner.presenceChanged(new Map([[device, null]]))
  leave()
  inner.invalidated({ entity: 'device', device })
  inner.presenceChanged(new Map())
  expect(reason()).toBe('shutdown')
  inner.presenceChanged(new Map([[device, null]]))
  expect(reason()).toBeUndefined()
  // A connection that outlived the sleep: later news shows that the Mac is back.
  leave()
  vi.advanceTimersByTime(11_000)
  inner.invalidated({ entity: 'device', device })
  expect(reason()).toBeUndefined()
  real.stop()
})
