// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { validateCommand } from '../protocol/commands'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteHandoffPlan } from '../protocol/types'
import { Engine } from '../sync/engine'
import { HandoffCard } from './HandoffCard'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const planID = '55555555-5555-4555-8555-555555555555'
const digest = 'a'.repeat(64)

describe('A plan in the queue', () => {
  let container: HTMLElement
  let root: Root
  let engine: Engine
  let sent: RemoteCommand[]
  let opened: string[]
  const onOpen = (id: string) => { opened.push(id) }

  const plan = (patch: Partial<RemoteHandoffPlan> = {}): RemoteHandoffPlan => ({
    id: planID, title: 'Second plan', sourceChatID: 'chat-1', completedCount: 0, totalSteps: 1, planImmutableDigest: digest, autoAdvanceEnabled: true,
    steps: [{ id: 'step-1', position: 1, title: 'Step', targetProjectID: project, targetProjectName: 'switchboard', prompt: 'Do it', status: 'pending' }], ...patch,
  })
  const render = (value: RemoteHandoffPlan, chats: string[] = []) => act(async () => {
    const chat = (id: string): RemoteChat => ({ id, project, title: id, running: false, messages: [], approvals: [] })
    const source = { ...chat('chat-1'), handoffPlan: value }
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, projects: [{ id: project, name: 'switchboard' }], chats: [source, ...chats.map(chat)] },
    }
    root.render(<HandoffCard engine={engine} device={device} chat={source} plan={value} onOpen={onOpen} />)
  })
  const button = (label: StringKey) => [...container.querySelectorAll('button')].find((item) => item.textContent === s(label))
  const click = (label: StringKey) => act(async () => button(label)!.click())
  const report = (status: string) => Object.assign(engine, { state: { ...engine.getState(), commands: sent.map((command) => ({ ...command, status })) } })

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    sent = []
    opened = []
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { perform: async (make: (owner: string) => RemoteCommand) => { const command = make(owner); validateCommand(command); sent.push(command); return command } })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('returns to the queue after a transient pause', async () => {
    await render(plan({ queueState: 'predecessorFailed', pausedReason: 'queuedPredecessorFailed', pausedIsTransient: true }))
    await click('handoffPlanReturnToQueue')
    expect(sent[0]!.kind).toBe('queue')
    expect(JSON.parse(sent[0]!.text.slice('handoff-plan-auto:'.length))).toEqual({ planID, action: 'resume', planDigest: digest })
    await render(plan({ queueState: 'waiting', pausedReason: 'queuedWaiting' }))
    expect(button('handoffPlanReturnToQueue')).toBeUndefined()
  })

  it('starts now, once, and opens the chat that the Mac names when it is listed', async () => {
    const queued = plan({ queueState: 'waiting', pausedReason: 'queuedWaiting' })
    await render(queued)
    await click('handoffPlanLaunchNow')
    expect(sent.map(({ kind, text }) => [kind, text])).toEqual([['queue', 'handoff-plan-launch-queued:' + planID]])
    expect(button('handoffPlanLaunchNow')!.disabled).toBe(true)
    report('new-chat')
    await render(queued)
    expect(opened).toEqual([])
    await render(plan(), ['new-chat'])
    await render(plan(), ['new-chat'])
    expect(opened).toEqual(['new-chat'])
  })

  it('finds the new chat by the step when no answer arrives', async () => {
    await render(plan({ queueState: 'waiting' }))
    await click('handoffPlanLaunchNow')
    const { steps } = plan()
    await render(plan({ steps: [{ ...steps[0]!, status: 'running', chatID: 'step-chat' }] }), ['step-chat'])
    expect(opened).toEqual(['step-chat'])
  })

  it('says that the Mac refused and allows another try', async () => {
    const queued = plan({ queueState: 'waiting' })
    await render(queued)
    await click('handoffPlanLaunchNow')
    report('rejected')
    await render({ ...queued })
    expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('statusRejected'))
    expect(button('handoffPlanLaunchNow')!.disabled).toBe(false)
    expect(opened).toEqual([])
  })

  it('does not start a plan without the access it needs', async () => {
    await render(plan({ queueState: 'waiting', pausedReason: 'narrowAccessBlocked' }))
    expect(button('handoffPlanDequeue')).toBeDefined()
    expect(button('handoffPlanLaunchNow')).toBeUndefined()
  })

  it('hides the verify build switch of a plan', async () => {
    const [step] = plan().steps
    const value = plan({ autoAdvanceEnabled: false, steps: [1, 2].map((position) => ({ ...step!, id: 'step-' + position, position, supportsVerifyBuild: true, skipVerifyBuild: true })), totalSteps: 2 })
    await render(value)
    await act(async () => container.querySelector<HTMLButtonElement>('button')!.click())
    expect(document.body.textContent).toContain(step!.title)
    expect(document.body.textContent).not.toContain(s('skipVerifyBuild'))
    expect(document.body.textContent).not.toContain(s('skipVerifyBuildAll'))
  })

  it('has no queue row once it left the queue, also while it waits for quota', async () => {
    for (const pausedReason of ['queuedQuotaWait', 'queuedCapacityWait']) {
      await render(plan({ pausedReason, pausedIsTransient: true }))
      expect(container.querySelector('.handoff-queue-row')).toBeNull()
    }
  })
})
