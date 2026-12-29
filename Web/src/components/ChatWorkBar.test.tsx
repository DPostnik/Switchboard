// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteChat, RemoteDevice, RemoteWorkDetail } from '../protocol/types'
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
    const fetchWorkDetail = vi.fn(async (_device: string, _chat: string, target: 'subagent' | 'task'): Promise<RemoteWorkDetail> => (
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
})
