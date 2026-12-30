// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act, useSyncExternalStore } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { RemoteError } from '../protocol/api'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteProject, RemoteRoutine, RemoteRoutineDetail } from '../protocol/types'
import { Engine } from '../sync/engine'
import { RoutinesPage } from './RoutinesPage'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const other = '44444444-4444-4444-8444-444444444444'
const job = (index: number) => `5b1f2c1e-0000-4000-8000-00000000000${index}`
const run = (index: number) => `6b1f2c1e-0000-4000-8000-00000000000${index}`

const routine = (index: number, fields: Partial<RemoteRoutine> = {}): RemoteRoutine =>
  ({ id: job(index), name: 'Routine ' + index, enabled: true, scheduleRule: 'FREQ=DAILY;BYHOUR=9;BYMINUTE=0', timeZone: 'UTC', ...fields })
const detailOf = (fields: Partial<RemoteRoutineDetail> = {}): RemoteRoutineDetail => ({ project, job: job(1), engineTitle: 'Claude Code', prompt: 'Find news', runs: [], totalRuns: 0, ...fields })

const setWidth = (width: number) => (window as unknown as { happyDOM: { setViewport(size: { width: number }): void } }).happyDOM.setViewport({ width })

describe('Routines page', () => {
  let stored: Map<string, RemoteCommand>, projects: RemoteProject[], chats: RemoteChat[], engine: Engine, root: Root, container: HTMLElement, routineID: string | undefined
  let submit: (command: RemoteCommand) => Promise<void>
  const onOpen = vi.fn()
  const load = vi.fn<Engine['loadRoutineDetail']>()

  function Page() {
    const state = useSyncExternalStore(engine.subscribe, engine.getState)
    return <RoutinesPage engine={engine} state={state} device={state.devices[0]} routineID={routineID} onOpen={onOpen} onShow={(id) => { routineID = id; render() }} />
  }
  const render = () => root.render(<Page />)
  const setMac = (online: boolean) => (engine as unknown as { set(patch: object): void }).set({ macs: online ? new Map([[deviceID, null]]) : new Map() })
  const synchronize = () => act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
  const show = async (id?: string) => { routineID = id; await synchronize(); await act(async () => { setMac(true); render() }) }
  const settle = async (status: string) => { for (const [id, command] of stored) stored.set(id, { ...command, status }); await synchronize() }
  const button = (label: string, scope: ParentNode = document) =>
    [...scope.querySelectorAll<HTMLButtonElement>('button')].find((item) => item.textContent?.trim() === label || item.getAttribute('aria-label') === label)
  const press = (label: string) => act(async () => button(label)!.click())
  const names = () => [...container.querySelectorAll('.routine-row-name')].map((item) => item.textContent)
  const sent = () => [...stored.values()].map((command) => [command.chat, JSON.parse(command.text)])

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setWidth(1440)
    setLanguage('en')
    vi.clearAllMocks()
    stored = new Map()
    chats = []
    projects = [{ id: project, name: 'One', scheduler: { ready: true }, routines: [routine(1), routine(2, { enabled: false })] }, { id: other, name: 'Two', routines: [routine(3)] }]
    submit = async (command) => { stored.set(command.id, command) }
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {}, loadRoutineDetail: load })
    Object.assign(engine.api, {
      checkRealtimeSchema: async () => {},
      devices: async (): Promise<RemoteDevice[]> => [{ id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: projects.map(({ id }) => id), snapshot: { version: 1, projects, chats } }],
      webChats: async () => ({}),
      commands: async () => [...stored.values()],
      command: async (id: string) => stored.get(id) ?? null,
      submit: (command: RemoteCommand) => submit(command),
    })
    load.mockResolvedValue(detailOf())
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('lists the routines of all projects and filters them', async () => {
    await show()
    expect(names()).toEqual(['Routine 1', 'Routine 3', 'Routine 2'])
    expect(container.querySelector('.routine-row')!.textContent).toContain('One · Daily at 09:00')
    expect(container.querySelector('input')).toBeNull()
    expect([...container.querySelectorAll('.segmented button')].map((item) => item.textContent)).toEqual(['All 3', 'Active 2', 'Paused 1'])
    await press('Paused 1')
    expect(names()).toEqual(['Routine 2'])
  })

  it('shows the list and one routine side by side, or in turn in a narrow window', async () => {
    await show()
    expect(container.querySelector('.routine-head h2')!.textContent).toBe('Routine 1')
    setWidth(390)
    await show()
    expect(container.querySelector('.routine-head')).toBeNull()
    await act(async () => container.querySelectorAll<HTMLButtonElement>('.routine-row')[1]!.click())
    expect(names()).toEqual([])
    expect(container.querySelector('.routine-head h2')!.textContent).toBe('Routine 3')
    await press(s('routinesBack'))
    expect(names()).toHaveLength(3)
  })

  it('shows the routines of an older Mac, which can only run them', async () => {
    projects = [{ id: project, name: 'One', overview: { routines: [{ id: job(1), name: 'Old', enabled: true }] } }]
    await show(job(1))
    expect(names()).toEqual(['Old'])
    expect(load).not.toHaveBeenCalled()
    expect(container.textContent).toContain(s('routinesUpdateMac'))
    expect(container.querySelector('[role="switch"]')).toBeNull()
    expect(button(s('routineDelete'))).toBeUndefined()
    await press(s('runNow'))
    expect(sent()).toEqual([['job:' + job(1), { action: 'run_job', job: job(1) }]])
  })

  it('never starts a run again after an uncertain send', async () => {
    let calls = 0
    submit = async () => { calls += 1; throw new RemoteError('uncertain', 500) }
    await show(job(1))
    await press(s('runNow'))
    expect(button(s('runNow'))!.disabled).toBe(true)
    expect(container.textContent).toContain(s('deliveryUnknown'))
    await press(s('runNow'))
    await synchronize()
    expect(calls).toBe(1)
    // The switch has its own receipt, so it still works.
    expect(container.querySelector<HTMLButtonElement>('[role="switch"]')!.disabled).toBe(false)
  })

  it('pauses, stops and says why a run cannot start', async () => {
    await show(job(1))
    await act(async () => container.querySelector<HTMLButtonElement>('[role="switch"]')!.click())
    expect(sent()).toEqual([['job-toggle:' + job(1), { action: 'toggle_job', job: job(1), enabled: false }]])
    stored.clear()

    projects[0]!.routines![0] = routine(1, { status: 'running', runID: run(1), blocker: 'running' })
    await show(job(1))
    expect(button(s('runNow'))!.title).toBe(s('routineRunning'))
    expect(button(s('routineDelete'))!.disabled).toBe(true)
    expect(container.querySelector<HTMLButtonElement>('[role="switch"]')!.disabled).toBe(true)
    await press(s('stop'))
    expect(sent()).toEqual([['job-stop:' + run(1), { action: 'stop_job_run', job: job(1), request: run(1) }]])
    await act(async () => setMac(false))
    expect(button(s('runNow'))!.title).toBe(s('macOffline'))
  })

  it('has no switch for a manual routine', async () => {
    projects[0]!.routines![0] = routine(1, { manual: true, scheduleRule: null })
    await show(job(1))
    expect(container.querySelector('[role="switch"]')).toBeNull()
    expect(container.querySelector('.routine-summary')!.textContent).toContain('Manual')
  })

  it('deletes only after a confirmation that names the routine', async () => {
    await show(job(1))
    await press(s('routineDelete'))
    const dialog = document.querySelector('[role="dialog"]')!
    expect(dialog.textContent).toContain('Routine 1')
    expect(stored.size).toBe(0)
    await act(async () => button(s('routineDeleteConfirm'), dialog)!.click())
    expect(sent()).toEqual([['job-delete:' + job(1), { action: 'delete_job', job: job(1) }]])
    projects[0]!.routines!.shift()
    await settle('submitted')
    expect(document.querySelector('[role="dialog"]')).toBeNull()
    expect(routineID).toBeUndefined()
    expect(names()).toEqual(['Routine 3', 'Routine 2'])
  })

  it('keeps the dialog open when the Mac refuses', async () => {
    await show(job(1))
    await press(s('routineDelete'))
    await press(s('routineDeleteConfirm'))
    await settle('rejected')
    expect(document.querySelector('[role="dialog"]')!.textContent).toContain(s('routineDeleteRejected'))
    expect(button(s('routineDeleteConfirm'))).toBeUndefined()
  })

  it('shows the settings, the instructions and the history', async () => {
    chats = [{ id: 'c-1', project, title: 'Chat', running: false, approvals: [], messages: [] }]
    load.mockResolvedValue(detailOf({
      model: 'opus', effort: 'high', roleTitle: 'Reader', roleAudit: true, hasPrecondition: true, preconditionCommand: './check', browserSessionImport: '*',
      keepsChatsFromAutoArchive: true, allowsRemoteConnectors: true, totalRuns: 9, hasMoreRuns: true,
      runs: [
        { id: run(1), status: 'failed', started: '2026-12-30T10:00:00Z', finished: '2026-12-30T10:01:05Z', output: 'No access' },
        { id: run(2), status: 'skipped', started: '2026-12-30T09:00:00Z', skippedCount: 6, skippedSince: '2026-12-29T09:00:00Z' },
        { id: run(3), status: 'completed', started: '2026-12-28T10:00:00Z', chat: 'c-1', output: 'Fine' },
        { id: run(4), status: 'uncertain', started: '2026-12-27T10:00:00Z', chat: 'c-2', canRestoreChat: true },
      ],
    }))
    await show(job(1))
    expect(load).toHaveBeenCalledWith(deviceID, project, job(1))
    const badges = [...container.querySelectorAll('.routine-badges li')]
    expect(badges.map((item) => item.textContent)).toEqual(expect.arrayContaining(['Reader · audit', 'Pre-run check', 'Sign-in: any site', 'Archive after reading', 'Connectors']))
    expect(container.querySelector('.routine-prompt pre')!.textContent).toBe('Find news')
    const [failed, skipped, completed, uncertain] = [...container.querySelectorAll('.routine-history li')]
    expect(failed!.textContent).toContain('1m 5s')
    expect(failed!.textContent).toContain(s('routineNoChat'))
    expect(failed!.querySelector('details')!.open).toBe(true)
    expect(skipped!.textContent).toContain('Checks: 6')
    expect(completed!.querySelector('details')!.open).toBe(false)
    expect(uncertain!.textContent).toContain(s('routineUncertain'))
    expect(container.textContent).toContain(s('routineOlderRuns'))

    await act(async () => button(s('openChat'), completed)!.click())
    expect(onOpen).toHaveBeenLastCalledWith('c-1')
    await act(async () => button(s('openChat'), uncertain)!.click())
    expect([...stored.values()].map(({ kind, chat }) => [kind, chat])).toEqual([['restore', 'c-2']])
    expect(onOpen).toHaveBeenCalledTimes(1)
    chats = [...chats, { ...chats[0]!, id: 'c-2' }]
    await settle('submitted')
    expect(onOpen).toHaveBeenLastCalledWith('c-2')
  })

  it('loads the detail again when the run changes, and after a failure on request', async () => {
    load.mockRejectedValueOnce(new Error('timeout'))
    await show(job(1))
    expect(container.textContent).toContain(s('routineDetailFailed'))
    await press(s('tryAgain'))
    expect(container.querySelector('.routine-prompt')).not.toBeNull()
    projects[0]!.routines![0] = routine(1, { status: 'completed', runID: run(1), at: '2026-12-30T10:00:00Z' })
    await show(job(1))
    expect(load).toHaveBeenCalledTimes(3)
  })

  it('checks the quota of a waiting run, or cancels the wait', async () => {
    const waiting = routine(1, { status: 'waitingForQuota', runID: run(1), blocker: 'quota', quotaNextCheckAt: '2026-12-30T10:00:00Z' })
    projects[0]!.routines![0] = waiting
    load.mockResolvedValue(detailOf({ runs: [{ id: run(1), status: 'waitingForQuota', started: '2026-12-30T09:00:00Z', coalescedOccurrences: 2 }], totalRuns: 1 }))
    await show(job(1))
    const card = container.querySelector('.routine-quota')!
    expect(card.textContent).toContain(s('routineQuotaUnknown'))
    expect(card.textContent).toContain('Later occurrences coalesced: 2')
    await press(s('routineQuotaCheck'))
    await press(s('routineQuotaCancel'))
    expect(sent()).toEqual([
      ['job-quota:' + run(1), { action: 'check_job_quota', job: job(1), request: run(1) }],
      ['job-stop:' + run(1), { action: 'stop_job_run', job: job(1), request: run(1) }],
    ])
    stored.clear()
    projects[0]!.routines![0] = { ...waiting, quotaChecking: true }
    await show(job(1))
    expect(button(s('routineQuotaChecking'))!.disabled).toBe(true)
  })

  it('explains in both languages why the scheduler does not work', async () => {
    for (const [errorKind, title] of [['lock_busy', 'schedulerLockTitle'], ['storage', 'schedulerStorageTitle'], ['stopping', 'schedulerStoppingTitle'], ['starting', 'schedulerStartingTitle'], ['new', 'routineScheduler']] as const) {
      projects[0]!.scheduler = { ready: false, errorKind, error: 'Disk full' }
      for (const language of ['ru', 'en'] as const) {
        setLanguage(language)
        await show(job(1))
        const banner = container.querySelector('.scheduler-banner')!.textContent!
        expect(banner).toContain(s(title))
        expect(banner.includes('Disk full')).toBe(errorKind !== 'lock_busy')
      }
      expect(button(s('runNow'))!.disabled).toBe(true)
    }
  })
})
