// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteWorkDetail } from '../protocol/types'
import { Engine } from '../sync/engine'
import { ChatWorkBar } from './ChatWorkBar'
import type { EngineLike } from './engineLike'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'

function makeDevice(chat: RemoteChat): RemoteDevice {
  return {
    id: deviceID,
    owner,
    name: 'Mac Studio',
    seen: new Date().toISOString(),
    revision: 1,
    projects: [project],
    snapshot: { version: 1, projects: [{ id: project, name: 'switchboard' }], chats: [chat] },
  }
}

describe('ChatWorkBar', () => {
  let container: HTMLElement
  let root: Root

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })

  afterEach(() => {
    act(() => root.unmount())
    container.remove()
    document.body.innerHTML = ''
  })

  it('shows sub-agent and background task summary, chat-ready pill, and loads on-demand details', async () => {
    const fetchWorkDetail = vi.fn(async (_device: string, _chat: string, target: string): Promise<RemoteWorkDetail> => (
      target === 'subagent'
        ? { prompt: 'Check CSS tokens', steps: [{ id: 's1', kind: 'tool', title: 'Read styles.css', status: 'completed' }], report: 'All good.' }
        : { command: 'npm test', output: 'PASS 12 tests\n', outputTotalBytes: 14, outputTruncated: false }
    ))
    const chat: RemoteChat = {
      id: 'chat-1',
      project,
      title: 'Work',
      running: false,
      messages: [],
      approvals: [],
      subagents: [
        { id: 'sub-1', title: 'CSS audit', type: 'research', status: 'completed', startedAt: '2026-12-29T10:00:00Z', endedAt: '2026-12-29T10:01:00Z', toolUses: 3 },
      ],
      backgroundTasks: [
        { id: 'task-1', kind: 'shell', title: 'Vitest runner', command: 'npm test', status: 'running', startedAt: '2026-12-29T10:00:30Z', activity: 'Running tests', hasOutput: true },
      ],
    }
    const device = makeDevice(chat)
    const baseEngine = new Engine({} as SupabaseClient, owner)
    const engine: EngineLike = Object.assign(baseEngine, { fetchWorkDetail })
    const state = { ...baseEngine.getState(), macs: new Map([[deviceID, null]]) }

    await act(async () => {
      root.render(<ChatWorkBar engine={engine} state={state} device={device} chat={chat} />)
    })

    expect(container.textContent).toContain('Sub-agents: 1 done')
    expect(container.textContent).toContain('Background tasks: 1 running')
    expect(container.textContent).toContain(s('workChatReady'))

    // Open inspector sheet: running task is selected by default and fetches output on demand.
    const showButton = container.querySelector<HTMLButtonElement>('.work-bar-show')!
    await act(async () => { showButton.click() })

    expect(fetchWorkDetail).toHaveBeenCalledWith(deviceID, 'chat-1', 'task', 'task-1')
    expect(document.body.textContent).toContain('PASS 12 tests')

    // Switch to sub-agent: loads its transcript and report on demand.
    const options = [...document.body.querySelectorAll<HTMLButtonElement>('[role="option"]')]
    const subOption = options.find((el) => el.textContent?.includes('CSS audit'))!
    await act(async () => { subOption.click() })

    expect(fetchWorkDetail).toHaveBeenCalledWith(deviceID, 'chat-1', 'subagent', 'sub-1')
    expect(document.body.textContent).toContain('Read styles.css')
    expect(document.body.textContent).toContain('All good.')
  })

  it('shows compact state and offline notice when the Mac is offline', async () => {
    const fetchWorkDetail = vi.fn()
    const chat: RemoteChat = {
      id: 'chat-2',
      project,
      title: 'Offline work',
      running: true,
      messages: [],
      approvals: [],
      subagents: [
        { id: 'sub-1', title: 'Long audit', status: 'running', stalled: true, startedAt: '2026-12-29T10:00:00Z', activity: 'Waiting for tool' },
      ],
    }
    const device = makeDevice(chat)
    const baseEngine = new Engine({} as SupabaseClient, owner)
    const engine: EngineLike = Object.assign(baseEngine, { fetchWorkDetail })
    const state = { ...baseEngine.getState(), macs: new Map() }

    await act(async () => {
      root.render(<ChatWorkBar engine={engine} state={state} device={device} chat={chat} />)
    })

    expect(container.textContent).toContain('1 running 1 not responding')
    const showButton = container.querySelector<HTMLButtonElement>('.work-bar-show')!
    await act(async () => { showButton.click() })

    expect(fetchWorkDetail).not.toHaveBeenCalled()
    expect(document.body.textContent).toContain(s('workOfflineDetail'))
    expect(document.body.textContent).toContain(s('workStalledBanner'))
  })

  it('shows a coding worker with its details, and stops it and the background tasks', async () => {
    const fetchWorkDetail = vi.fn(async (): Promise<RemoteWorkDetail> => ({
      prompt: 'Whole goal', steps: [{ id: 's1', kind: 'tool', title: 'Edit a.ts', status: 'completed' }], changedFiles: [' M a.ts'], diffStat: 'a.ts | 2 +-',
    }))
    const task = { kind: 'shell', status: 'running', startedAt: '2026-12-29T10:00:00Z' }
    const chat: RemoteChat = {
      id: 'chat-3', project, title: 'Workers', running: true, messages: [], approvals: [],
      codingWorkers: [
        { id: 'w2', goal: 'Implement', model: 'Opus', effort: 'high', status: 'running', currentTurn: 3, maxTurns: 45, activity: 'Edit a.ts', startedAt: '2026-12-29T10:00:00Z' },
        { id: 'w1', goal: 'Earlier', model: 'Opus', effort: 'high', status: 'max_turns', currentTurn: 45, maxTurns: 45, startedAt: '2026-12-29T09:00:00Z', finishedAt: '2026-12-29T09:30:00Z', error: 'Out of turns', verificationStatus: 'not_run' },
      ],
      backgroundTasks: [{ ...task, id: 't1', title: 'One' }, { ...task, id: 't2', title: 'Two' }],
    }
    const baseEngine = new Engine({} as SupabaseClient, owner)
    const sent: unknown[] = []
    const engine: EngineLike = Object.assign(baseEngine, {
      fetchWorkDetail, perform: async (make: (owner: string) => RemoteCommand) => { const command = make(owner); sent.push([command.chat, JSON.parse(command.text)]); return command },
    })
    const state = { ...baseEngine.getState(), macs: new Map([[deviceID, null]]) }
    await act(async () => root.render(<ChatWorkBar engine={engine} state={state} device={makeDevice(chat)} chat={chat} />))
    expect(container.textContent).toContain('Coding workers: Opus, step 3/45 1 stopped')
    await act(async () => container.querySelector<HTMLButtonElement>('.work-bar-show')!.click())
    expect(fetchWorkDetail).toHaveBeenCalledWith(deviceID, 'chat-3', 'coding_worker', 'w2')
    const detail = () => document.querySelector('.work-detail')!
    for (const text of ['Opus · high', 'Edit a.ts', 'M a.ts', 'a.ts | 2 +-', 'Whole goal']) expect(detail().textContent).toContain(text)
    const press = (scope: Element, label: string) => act(async () => [...scope.querySelectorAll('button')].find((item) => item.textContent === label)!.click())
    const select = (index: number) => act(async () => document.querySelectorAll<HTMLButtonElement>('.work-item')[index]!.click())
    await press(detail(), s('workStop'))
    await press(document.querySelector('.work-list')!, s('workStopAll'))
    await select(2)
    await press(detail(), s('workStop'))
    expect(sent).toEqual([
      ['stop-coding-worker:chat-3', { action: 'stop_coding_worker', chat: 'chat-3' }],
      ['stop-task:chat-3', { action: 'stop_background_task', chat: 'chat-3' }],
      ['stop-task:chat-3', { action: 'stop_background_task', chat: 'chat-3', input: 't1' }],
    ])
    await select(1)
    for (const text of [s('workerMaxTurns'), 'Out of turns', s('workerVerifyNotRun')]) expect(detail().textContent).toContain(text)
    expect(detail().querySelector('.work-stop')).toBeNull()
  })
})
