// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { PreviewEngine } from '../preview/PreviewEngine'
import { confirmManualLiveTarget, DirectActionFailure } from '../protocol/directTransport'
import type { RemoteCommand, RemoteProject, RemoteReadyPoolSummary } from '../protocol/types'
import { Engine, type EngineState } from '../sync/engine'
import { DirectActionsProvider, type DirectActionsClient } from './DirectActionsContext'
import { overviewHostIndicator, resetPoolFeedbackForTests } from './HostBanners'
import type { ThemeController } from './theme'
import { reachabilityGrace } from './useReachability'
import { WorkspaceShell } from './Workspace'

const noop = () => {}
const theme: ThemeController = { preference: 'system', resolved: 'swiss-zinc', isDark: false, setPreference: noop }
let host: HTMLElement, root: Root, engine: PreviewEngine
const patch = (value: Partial<EngineState>) => act(() => (engine as unknown as { set(patch: Partial<EngineState>): void }).set(value))
const banners = () => [...host.querySelectorAll('.main > .banner')]
const overviewKey = 'switchboard.overviewProject'
const alertsToggle = () => host.querySelector<HTMLButtonElement>('.attention-page .host-alerts-toggle')
const alerts = () => [...host.querySelectorAll('.host-alerts-body > .banner')]
const go = (hash: string) => act(() => { location.hash = hash; window.dispatchEvent(new Event('hashchange')) })
const patchProjects = (change: (project: RemoteProject, index: number) => RemoteProject) => {
  const [device] = engine.getState().devices
  patch({ devices: [{ ...device!, snapshot: { ...device!.snapshot, projects: device!.snapshot.projects.map(change) } }] })
}
const remount = () => {
  act(() => root.unmount())
  root = createRoot(host)
  act(() => root.render(<WorkspaceShell engine={engine} lang="en" theme={theme} onToggleLanguage={noop} onSignOut={noop} />))
}

beforeEach(() => {
  ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  vi.useFakeTimers()
  localStorage.clear()
  resetPoolFeedbackForTests()
  history.replaceState(null, '', '/')
  setLanguage('en')
  host = document.body.appendChild(document.createElement('div'))
  root = createRoot(host)
  engine = new PreviewEngine()
  act(() => root.render(<WorkspaceShell engine={engine} lang="en" theme={theme} onToggleLanguage={noop} onSignOut={noop} />))
})
afterEach(() => {
  act(() => root.unmount())
  host.remove()
  resetPoolFeedbackForTests()
  history.replaceState(null, '', '/')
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
  expect(alertsToggle()!.getAttribute('aria-expanded')).toBe('false')
  expect(alertsToggle()!.textContent).toBe(`Host notifications · 3${s('hostHealthTitle')}`)
  expect(alerts()).toEqual([])
  act(() => alertsToggle()!.click())
  expect(alertsToggle()!.getAttribute('aria-expanded')).toBe('true')
  expect(localStorage.getItem('switchboard.hostAlertsOpen')).toBe('true')
  expect(banners()).toEqual([])
  expect(alerts().every((item) => item.getAttribute('role') === 'status')).toBe(true)
  expect(alerts().map((item) => item.querySelector('strong')!.textContent)).toEqual([s('hostHealthTitle'), s('hostErrorTitle'), s('hostWarningTitle')])
  for (const text of ['4', 'syspolicyd-1.ips', 'fake-git']) expect(alerts()[0]!.textContent).toContain(text)
  await act(async () => { for (const item of alerts()) item.querySelector<HTMLButtonElement>('.banner-actions button')!.click() })
  expect(sent.map((command) => JSON.parse(command.text))).toEqual([
    { action: 'dismiss_host_health_alert', digest: 'e1' }, { action: 'dismiss_host_notice', input: 'error', digest: 'Disk full' }, { action: 'dismiss_host_notice', input: 'warning', digest: 'Old CLI' },
  ])
})

it('shows a cloud backup that waits for the user', () => {
  const show = (value: Partial<NonNullable<RemoteProject['backupStatus']>>) => {
    const [device] = engine.getState().devices
    const projects = device!.snapshot.projects.map((project) => (project.backupStatus ? { ...project, backupStatus: { ...project.backupStatus, ...value } } : project))
    patch({ devices: [{ ...device!, snapshot: { ...device!.snapshot, projects } }] })
  }
  const banner = () => host.querySelector('.backup-banner')
  for (const [lastErrorCode, text] of [['auth_required', 'backupCodeAuth'], ['quota_exceeded', 'backupCodeQuota'], ['rclone_not_installed', 'backupCodeRclone']] as const) {
    show({ remoteEnabled: true, lastErrorCode })
    if (!banner()) act(() => alertsToggle()!.click())
    expect(banner()!.textContent).toContain(s(text))
  }
  show({ lastErrorCode: 'network' })
  expect(banner()).toBeNull()
  show({ remoteEnabled: false, lastErrorCode: 'auth_required' })
  expect(banner()).toBeNull()
})

describe('outside Overview', () => {
  const pool = { phaseCode: 'failed', readyCount: 1, canFlush: false }
  const trouble = (owner = 0) => patchProjects((project, index) => (index === owner ? { ...project, hostNotices: { error: 'Disk full' }, readyPool: pool } : project))

  it('shows nothing of the host, the pool or a pending restart', () => {
    localStorage.setItem('switchboard.hostAlertsOpen', 'true')
    remount()
    trouble()
    const device = engine.getState().devices[0]!
    patch({ macs: new Map([[device.id.toLowerCase(), 'pending']]) })
    const all = '.host-alerts-fold, .host-banner, .pool-banner, .pool-other-project, .overview-restart-banner'
    expect(host.querySelectorAll(all)).toHaveLength(4)
    const chat = device.snapshot.chats.find((value) => !value.coordinator && !value.restartWaiting && value.state?.reason !== 'restart')!
    for (const hash of ['#/chat/' + encodeURIComponent(chat.id), '#/settings', '#/archive']) {
      go(hash)
      expect(host.querySelector('.attention-page')).toBeNull()
      expect(host.querySelectorAll(all)).toHaveLength(0)
      expect(banners()).toEqual([])
      expect(host.querySelector('.main')!.textContent).not.toContain(s('appRestartPending'))
    }
  })

  it('keeps the alerts on the page of any project, and opens the project of the pool in one click', () => {
    const visible = engine.getState().devices[0]!.snapshot.projects.filter((project) => !project.hidden)
    localStorage.setItem(overviewKey, visible[1]!.id)
    remount()
    trouble(engine.getState().devices[0]!.snapshot.projects.indexOf(visible[0]!))
    expect(alertsToggle()).not.toBeNull()
    expect(host.querySelector('.pool-banner')).toBeNull()
    const link = () => host.querySelector<HTMLButtonElement>('.pool-other-project')
    expect(link()!.textContent).toBe(`${visible[0]!.name} · ${s('poolFailed')}`)
    act(() => link()!.click())
    expect(link()).toBeNull()
    expect(host.querySelector('.attention-page > .pool-banner')).not.toBeNull()
    expect(localStorage.getItem(overviewKey)).toBe(visible[0]!.id)
  })

  it('hides the routine steps of a pool on the page of another project', () => {
    const visible = engine.getState().devices[0]!.snapshot.projects.filter((project) => !project.hidden)
    localStorage.setItem(overviewKey, visible[1]!.id)
    remount()
    patchProjects((project) => (project.id === visible[0]!.id ? { ...project, readyPool: { phaseCode: 'building', readyCount: 1, canFlush: false } } : project))
    expect(host.querySelector('.pool-banner, .pool-other-project')).toBeNull()
  })
})

it('rates what the Mac reports for the dot of Overview', () => {
  const [device] = engine.getState().devices
  const tone = (value: Partial<RemoteProject>) =>
    overviewHostIndicator({ ...device!, snapshot: { ...device!.snapshot, projects: [{ id: 'p', name: 'p', ...value }] } })?.tone ?? null
  const pool = (value: Partial<RemoteReadyPoolSummary>) => tone({ readyPool: { phaseCode: 'idle', readyCount: 0, canFlush: false, ...value } })
  const backup = device!.snapshot.projects.find((project) => project.backupStatus)!.backupStatus!
  expect(overviewHostIndicator(undefined)).toBeNull()
  expect(tone({ hostNotices: { warning: 'w' } })).toBe('attention')
  expect(tone({ hostNotices: { warning: 'w', error: 'e' } })).toBe('bad')
  expect(tone({ backupStatus: { ...backup, remoteEnabled: true, lastErrorCode: 'auth_required' } })).toBe('bad')
  expect(tone({ backupStatus: { ...backup, remoteEnabled: true, lastErrorCode: 'network' } })).toBeNull()
  for (const phaseCode of ['failed', 'reverted']) expect(pool({ phaseCode })).toBe('bad')
  expect(pool({ unpublishedCount: 1 })).toBe('bad')
  expect(pool({ readyCount: 1, canFlush: true })).toBe('attention')
  expect(pool({ phaseCode: 'staged_awaiting_restart', canFlush: true })).toBe('attention')
  for (const phaseCode of ['idle', 'building', 'integrating', 'soak', 'waiting_for_queue', 'staged_awaiting_restart']) expect(pool({ phaseCode, readyCount: 1 })).toBeNull()
})

describe('release pool', () => {
  const digest = 'a'.repeat(64)
  const showPool = (value: Partial<RemoteReadyPoolSummary>) => {
    const [device] = engine.getState().devices
    const [first, ...rest] = device!.snapshot.projects
    const readyPool = { phaseCode: 'idle', readyCount: 0, canFlush: false, ...value }
    patch({ devices: [{ ...device!, snapshot: { ...device!.snapshot, projects: [{ ...first!, readyPool }, ...rest] } }] })
  }
  const banner = () => host.querySelector('.attention-page > .pool-banner')
  const button = () => banner()!.querySelector<HTMLButtonElement>('.banner-actions button')
  const dialog = () => document.querySelector('[role="dialog"]')
  const confirm = () => dialog()!.querySelector<HTMLButtonElement>('.button.primary')!

  it('stays while something waits or a step is under way, in both languages', () => {
    showPool({})
    expect(banner()).toBeNull()
    const phases = { building: 'poolBuilding', waiting_for_queue: 'poolWaiting', integrating: 'poolIntegrating', staged_awaiting_restart: 'poolStaged', soak: 'poolSoak',
      reverted: 'poolReverted', failed: 'poolFailed', from_a_newer_mac: 'poolUnknown' } as const
    for (const language of ['en', 'ru'] as const) {
      setLanguage(language)
      for (const [phaseCode, key] of Object.entries(phases)) {
        showPool({ phaseCode })
        expect(banner()!.querySelector('strong')!.textContent).toBe(s(key))
        expect(button()).toBeNull()
      }
      showPool({ readyCount: 2, poolDigest: digest, canFlush: true })
      expect(button()!.textContent).toBe(language === 'en' ? 'Build batch (2)' : 'Собрать пачку (2)')
    }
    setLanguage('en')
    showPool({ phaseCode: 'failed', errorCode: 'reverted_tests_failed', blockingChatTitle: 'Busy chat' })
    expect(banner()!.textContent).toContain('The tests failed')
    expect(banner()!.textContent).toContain('Busy chat')
    showPool({ phaseCode: 'failed', errorCode: 'new_code' })
    expect(banner()!.textContent).toContain('Code: new_code')
    showPool({ phaseCode: 'failed', errorCode: 'slot_displaced' })
    expect(banner()!.textContent).toContain(s('poolErrorSlot'))
    showPool({ phaseCode: 'failed', errorCode: 'slot_displaced_exhausted' })
    expect(banner()!.textContent).toContain(s('poolErrorSlotExhausted'))
  })

  it('asks before the restart and sends the pool that the user saw once', async () => {
    const sent: RemoteCommand[] = []
    engine.perform = async (make) => {
      const command = { ...make('o'), status: 'pending' as const }
      sent.push(command)
      const { commands, own } = engine.getState()
      patch({ commands: [command, ...commands], own: new Set([...own, command.id]) })
      return command
    }
    showPool({ readyCount: 2, poolDigest: digest, canFlush: true })
    act(() => button()!.click())
    expect(sent).toEqual([])
    expect(dialog()!.textContent).toContain(s('poolConfirmText'))
    await act(async () => confirm().click())
    expect(sent.map((command) => JSON.parse(command.text))).toEqual([{ action: 'flush_verification_pool', digest }])
    expect(dialog()).toBeNull()
    expect(button()!.disabled).toBe(true)
    expect(button()!.querySelector('.spinner')).not.toBeNull()
    expect(button()!.textContent).toBe('Building batch…')
  })

  it('still tells about a refused batch after a visit to a chat', async () => {
    engine.perform = async (make) => {
      const command = { ...make('o'), status: 'rejected' as const }
      const { commands, own } = engine.getState()
      patch({ commands: [command, ...commands], own: new Set([...own, command.id]) })
      return command
    }
    showPool({ readyCount: 2, poolDigest: digest, canFlush: true })
    act(() => button()!.click())
    await act(async () => confirm().click())
    showPool({ readyCount: 3, poolDigest: 'b'.repeat(64), canFlush: true })
    expect(banner()!.textContent).toContain(s('poolChanged'))
    go('#/settings')
    expect(banner()).toBeNull()
    go('#/overview')
    expect(banner()!.textContent).toContain(s('poolChanged'))
  })

  it('does not confirm a pool that changed, and waits while the Mac cannot take it', () => {
    showPool({ readyCount: 2, poolDigest: digest, canFlush: true })
    act(() => button()!.click())
    showPool({ readyCount: 3, poolDigest: 'b'.repeat(64), canFlush: true })
    expect(confirm().disabled).toBe(true)
    expect(dialog()!.textContent).toContain(s('poolChanged'))
    showPool({ readyCount: 1, phaseCode: 'building', poolDigest: digest, canFlush: false })
    expect(button()).toBeNull()
    showPool({ phaseCode: 'staged_awaiting_restart', poolDigest: digest, canFlush: true })
    expect(button()!.textContent).toBe(s('poolRestartNow'))
    patch({ macs: new Map() })
    expect(button()!.disabled).toBe(true)
    expect(button()!.title).toBe(s('macOffline'))
    expect(banner()!.textContent).toContain(s('macOffline'))
  })

  it('closes a failure with what the user saw, beside the build of what waits', async () => {
    const sent: RemoteCommand[] = []
    engine.perform = async (make) => { const command = make('o'); sent.push(command); return command }
    const close = () => banner()!.querySelector<HTMLButtonElement>('.banner-actions .icon-button')
    showPool({ phaseCode: 'failed', errorCode: 'tests_failed' })
    expect(close()).toBeNull()
    showPool({ phaseCode: 'failed', errorCode: 'tests_failed', failureID: 'f1' })
    expect(close()!.getAttribute('aria-label')).toBe('Dismiss')
    expect(close()!.title).toBe('Dismiss')
    setLanguage('ru')
    showPool({ phaseCode: 'failed', errorCode: 'tests_failed', failureID: 'f1' })
    expect(close()!.getAttribute('aria-label')).toBe('Скрыть')
    expect(close()!.title).toBe('Скрыть')
    setLanguage('en')
    showPool({ phaseCode: 'failed', errorCode: 'tests_failed', failureID: 'f1' })
    await act(async () => close()!.click())
    expect(sent.map((command) => JSON.parse(command.text))).toEqual([{ action: 'dismiss_pool_failure', digest: 'f1' }])
    showPool({ phaseCode: 'failed', failureID: 'f1', readyCount: 1, poolDigest: digest, canFlush: true })
    expect(button()!.textContent).toBe('Build batch (1)')
    expect(close()).not.toBeNull()
  })

  it('leaves a pending restart to the restart banner, but still shows trouble', () => {
    const id = engine.getState().devices[0]!.id.toLowerCase()
    const waiting = { phaseCode: 'waiting_for_queue', errorCode: 'restart_pending', readyCount: 1, poolDigest: digest }
    showPool(waiting)
    expect(banner()!.querySelector('strong')!.textContent).toBe(s('poolWaiting'))
    expect(banner()!.textContent).toContain(s('poolErrorRestartPending'))
    expect(button()).toBeNull()
    patch({ macs: new Map([[id, 'pending']]) })
    expect(host.textContent).toContain(s('appRestartPending'))
    for (const pool of [waiting, { readyCount: 1, poolDigest: digest }, { phaseCode: 'staged_awaiting_restart', poolDigest: digest }]) {
      showPool(pool)
      expect(banner()).toBeNull()
    }
    for (const phaseCode of ['failed', 'reverted']) {
      showPool({ phaseCode })
      expect(banner()).not.toBeNull()
    }
  })

  it('explains a busy queue without a button', () => {
    showPool({ phaseCode: 'waiting_for_queue', errorCode: 'verification_queue_busy', readyCount: 1, poolDigest: digest })
    expect(banner()!.querySelector('strong')!.textContent).toBe(s('poolWaiting'))
    expect(banner()!.textContent).toContain(s('poolErrorQueue'))
    expect(button()).toBeNull()
  })

  it('never calls a pool ready that cannot be released', () => {
    showPool({ readyCount: 1, poolDigest: digest })
    expect(banner()!.querySelector('strong')!.textContent).toBe('Queued in batch: 1')
    expect(banner()!.textContent).toContain(s('poolFlushUnavailable'))
    expect(button()).toBeNull()
    showPool({ readyCount: 1, poolDigest: digest, errorCode: 'autonomy_paused' })
    expect(banner()!.textContent).toContain(s('poolErrorAutonomyPaused'))
    expect(banner()!.textContent).not.toContain(s('poolFlushUnavailable'))
    showPool({ readyCount: 1, poolDigest: digest, canFlush: true })
    expect(banner()!.querySelector('strong')!.textContent).toBe('Ready to release: 1')
    expect(button()!.textContent).toBe('Build batch (1)')
    expect(button()!.disabled).toBe(false)
  })

  const failedPublication = { phaseCode: 'failed', errorCode: 'not_published', unpublishedCount: 1, unpublishedConfirmDigest: 'left-1' }
  const installed = { unpublishedCount: 2, unpublishedConfirmDigest: 'left-2' }

  it.each([['a failed publication', failedPublication], ['installed changes', installed]])(
    'only says on the cloud site where %s can be published', (_, pool) => {
      const perform = vi.spyOn(engine, 'perform')
      for (const [language, hint] of [['en', 'over Direct Tailscale'], ['ru', 'через прямое подключение Tailscale']] as const) {
        setLanguage(language)
        showPool(pool)
        expect(banner()!.textContent).toContain(s('poolManualLiveDirectHint'))
        expect(banner()!.textContent).toContain(hint)
        expect(button()).toBeNull()
      }
      expect(perform).not.toHaveBeenCalled()
    })

  it('names installed changes that nothing else waits with, also during a restart', () => {
    for (const [language, title] of [['en', 'Changes installed but not published (2)'], ['ru', 'Изменения установлены, но не опубликованы (2)']] as const) {
      setLanguage(language)
      showPool(installed)
      expect(banner()!.querySelector('strong')!.textContent).toBe(title)
      expect(banner()!.classList.contains('problem')).toBe(true)
    }
    showPool({ phaseCode: 'failed', errorCode: 'not_published' })
    expect(banner()!.textContent).toContain(s('poolErrorNotPublished'))
    patch({ macs: new Map([[engine.getState().devices[0]!.id.toLowerCase(), 'pending']]) })
    for (const pool of [installed, { ...installed, phaseCode: 'waiting_for_queue', errorCode: 'restart_pending' }, { ...installed, phaseCode: 'staged_awaiting_restart' }]) {
      showPool(pool)
      expect(banner()).not.toBeNull()
    }
  })

  describe('over Direct', () => {
    const confirmAction = vi.fn<DirectActionsClient['confirmDangerousAction']>()
    const executeAction = vi.fn<DirectActionsClient['executeDangerousAction']>()
    const press = (target: HTMLButtonElement) => act(async () => target.click())
    beforeEach(() => {
      confirmAction.mockReset().mockImplementation(async (action, target) => ({ token: 'token', expiresAt: '', action, target, title: 'Mac title', effect: 'Mac effect', details: ['Mac detail'] }))
      executeAction.mockReset().mockResolvedValue({ ok: true, message: 'Accepted by the Mac.' })
      const client: DirectActionsClient = { listFolders: vi.fn(), confirmDangerousAction: confirmAction, executeDangerousAction: executeAction }
      act(() => root.render(
        <DirectActionsProvider transport={client}><WorkspaceShell engine={engine} lang="en" theme={theme} onToggleLanguage={noop} onSignOut={noop} /></DirectActionsProvider>,
      ))
    })

    it.each([
      ['left-1', failedPublication, 'Publish'],
      ['left-2', installed, 'Publish (2)'],
    ] as const)('confirms %s once with what the user saw', async (confirmDigest, pool, label) => {
      const perform = vi.spyOn(engine, 'perform')
      const target = confirmManualLiveTarget(confirmDigest)
      showPool(pool)
      expect(button()!.textContent).toBe(label)
      expect(banner()!.textContent).not.toContain(s('poolManualLiveDirectHint'))
      await press(button()!)
      expect(confirmAction.mock.calls).toEqual([['confirm_manual_live', target]])
      for (const part of ['Mac title', 'Mac effect', 'Mac detail']) expect(dialog()!.textContent).toContain(part)
      expect(executeAction).not.toHaveBeenCalled()
      await press(confirm())
      expect(executeAction.mock.calls).toEqual([['confirm_manual_live', target, 'token']])
      expect(dialog()).toBeNull()
      expect(banner()!.textContent).toContain('Accepted by the Mac.')
      expect(perform).not.toHaveBeenCalled()
    })

    it('keeps the answer after the changes went back to the batch, until something new is offered', async () => {
      const message = 'Another build runs already. Returned to the batch: 1'
      executeAction.mockResolvedValue({ ok: true, message })
      showPool(failedPublication)
      await press(button()!)
      await press(confirm())
      showPool({ readyCount: 1, poolDigest: digest, canFlush: true })
      expect(banner()!.textContent).toContain(message)
      expect(button()!.textContent).toBe('Build batch (1)')
      showPool(installed)
      expect(banner()!.textContent).not.toContain(message)
    })

    it('keeps the answer after a visit to a chat, but not for a new offer', async () => {
      showPool(failedPublication)
      await press(button()!)
      await press(confirm())
      go('#/settings')
      expect(banner()).toBeNull()
      go('#/overview')
      expect(banner()!.textContent).toContain('Accepted by the Mac.')
      go('#/settings')
      showPool(installed)
      go('#/overview')
      expect(banner()!.textContent).not.toContain('Accepted by the Mac.')
    })

    it('does not call changes published whose publication failed', async () => {
      showPool(installed)
      await press(button()!)
      await press(confirm())
      showPool({ ...installed, phaseCode: 'failed', errorCode: 'not_published' })
      expect(banner()!.textContent).toContain(s('poolErrorNotPublished'))
      expect(banner()!.textContent).not.toContain('Accepted by the Mac.')
    })

    it('waits while the Mac is offline', () => {
      for (const pool of [failedPublication, installed]) {
        showPool(pool)
        patch({ macs: new Map() })
        expect(button()!.disabled).toBe(true)
        expect(button()!.title).toBe(s('macOffline'))
        expect(banner()!.textContent).toContain(s('macOffline'))
      }
    })

    it('offers nothing for an older Mac that sends no digest', () => {
      showPool({ unpublishedCount: 1 })
      expect(button()).toBeNull()
    })

    it('shows a refusal of changes that are different now and does not repeat it', async () => {
      executeAction.mockRejectedValue(new DirectActionFailure(409, 'stale_confirm_digest'))
      showPool(installed)
      await press(button()!)
      await press(confirm())
      expect(dialog()!.querySelector('[role="alert"]')!.textContent).toBe(s('directConfirmStale'))
      expect(dialog()!.querySelector('.button.primary')).toBeNull()
      expect(executeAction).toHaveBeenCalledOnce()
    })
  })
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
