// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteHandoffPlan, RemoteHandoffProposal } from '../protocol/types'
import { Engine } from '../sync/engine'
import type { EngineLike } from './engineLike'
import { HandoffCard, HandoffLinks } from './HandoffCard'
import { HandoffPlanCard } from './HandoffPlanCard'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const projectID = '33333333-3333-4333-8333-333333333333'

function makeChat(plan: RemoteHandoffPlan): RemoteChat {
  return {
    id: 'chat-plan-1',
    project: projectID,
    title: 'Plan host chat',
    running: false,
    messages: [],
    approvals: [],
    handoffPlan: plan,
  }
}

function makeDevice(chat: RemoteChat): RemoteDevice {
  return {
    id: deviceID,
    owner,
    name: 'Mac Studio',
    seen: new Date().toISOString(),
    revision: 1,
    projects: [projectID],
    snapshot: { version: 1, projects: [{ id: projectID, name: 'switchboard' }], chats: [chat] },
  }
}

function makePlan(): RemoteHandoffPlan {
  return {
    id: 'plan-1',
    title: 'Ship expandable plan view',
    sourceChatID: 'chat-plan-1',
    documentPath: 'docs/plan.md',
    completedCount: 1,
    totalSteps: 3,
    planImmutableDigest: 'digest-1',
    steps: [
      {
        id: 'step-1',
        position: 1,
        title: 'Audit snapshot payload',
        targetProjectID: projectID,
        targetProjectName: 'switchboard',
        prompt: 'Verify all handoff plan step fields are present in the snapshot.',
        acceptanceCriteria: 'Every step carries prompt, acceptanceCriteria, and worktree flag.',
        status: 'completed',
        result: 'done',
        summary: 'All fields are already present in RemoteHandoffPlanStep.',
        commitSHA: 'abc1234',
        effectiveRoleName: 'Developer',
      },
      {
        id: 'step-2',
        position: 2,
        title: 'Implement expandable step cards',
        targetProjectID: projectID,
        targetProjectName: 'switchboard',
        prompt: 'Add per-step disclosure toggles and Expand all / Collapse all controls.',
        acceptanceCriteria: 'Desktop and mobile users can read prompts and acceptance criteria.',
        useWorktree: true,
        status: 'running',
        effectiveRoleName: 'Developer',
      },
      {
        id: 'step-3',
        position: 3,
        title: 'Verify tests and build',
        targetProjectID: projectID,
        targetProjectName: 'switchboard',
        prompt: 'Run vitest and vite build.',
        useWorktree: false,
        status: 'pending',
        effectiveRoleName: 'Reviewer',
      },
    ],
  }
}

describe('HandoffPlanCard expandable step details', () => {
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

  it('shows the active step title in the pill and expands/collapses step prompts and acceptance criteria', () => {
    const plan = makePlan()
    const chat = makeChat(plan)
    const device = makeDevice(chat)
    const engine: EngineLike = new Engine({} as SupabaseClient, owner)

    act(() => {
      root.render(<HandoffPlanCard engine={engine} device={device} chat={chat} plan={plan} />)
    })

    // Compact pill previews the currently running step.
    expect(container.querySelector('.handoff-plan-current-step')?.textContent).toBe('Implement expandable step cards')

    // Open the Steps sheet.
    act(() => {
      container.querySelector<HTMLButtonElement>('button[aria-haspopup="dialog"]')!.click()
    })

    const stepNodes = [...document.querySelectorAll('.handoff-plan-step')]
    expect(stepNodes).toHaveLength(3)
    expect(stepNodes[1]?.classList.contains('current')).toBe(true)
    expect(stepNodes[1]?.textContent).toContain('worktree')
    expect(stepNodes[1]?.textContent).toContain('Developer')

    // Details are collapsed by default.
    expect(document.querySelectorAll('.handoff-plan-step-details')).toHaveLength(0)

    // Toggle step 2 open.
    const toggles = [...document.querySelectorAll<HTMLButtonElement>('.handoff-plan-step-toggle')]
    expect(toggles).toHaveLength(3)
    expect(toggles[1]?.getAttribute('aria-expanded')).toBe('false')

    act(() => { toggles[1]!.click() })

    expect(toggles[1]?.getAttribute('aria-expanded')).toBe('true')
    expect(document.querySelectorAll('.handoff-plan-step-details')).toHaveLength(1)
    expect(document.querySelector('.handoff-plan-step-prompt')?.textContent).toContain('Add per-step disclosure toggles')
    expect(document.querySelector('.handoff-plan-step-criteria')?.textContent).toContain('Desktop and mobile users')

    // Expand all expands every step with details, then switches label to Collapse all.
    const expandAllBtn = document.querySelector<HTMLButtonElement>('.handoff-plan-expand-all')!
    expect(expandAllBtn.textContent).toBe('Expand all')
    act(() => { expandAllBtn.click() })

    expect(document.querySelectorAll('.handoff-plan-step-details')).toHaveLength(3)
    expect(expandAllBtn.textContent).toBe('Collapse all')
    expect(document.body.textContent).toContain('Run vitest and vite build.')

    // Collapse all closes every expanded step.
    act(() => { expandAllBtn.click() })
    expect(document.querySelectorAll('.handoff-plan-step-details')).toHaveLength(0)
    expect(expandAllBtn.textContent).toBe('Expand all')
  })

  it('localizes headings and expand controls in Russian and skips toggle when a step has no details', () => {
    setLanguage('ru')
    const plan: RemoteHandoffPlan = {
      id: 'plan-ru',
      title: 'План проверки',
      sourceChatID: 'chat-plan-1',
      completedCount: 0,
      totalSteps: 2,
      planImmutableDigest: 'digest-ru',
      steps: [
        {
          id: 'step-empty',
          position: 1,
          title: 'Пустой шаг',
          targetProjectID: projectID,
          targetProjectName: 'switchboard',
          prompt: '   ',
          status: 'pending',
        },
        {
          id: 'step-detail',
          position: 2,
          title: 'Шаг с промптом',
          targetProjectID: projectID,
          targetProjectName: 'switchboard',
          prompt: 'Сделай проверку',
          acceptanceCriteria: 'Все тесты зелёные',
          status: 'pending',
        },
      ],
    }
    const chat = makeChat(plan)
    const device = makeDevice(chat)
    const engine: EngineLike = new Engine({} as SupabaseClient, owner)

    act(() => {
      root.render(<HandoffPlanCard engine={engine} device={device} chat={chat} plan={plan} lang="ru" />)
    })

    act(() => {
      container.querySelector<HTMLButtonElement>('button[aria-haspopup="dialog"]')!.click()
    })

    expect(document.querySelector('.handoff-plan-steps-title')?.textContent).toContain('Шаги плана')
    expect(document.querySelector('.handoff-plan-steps-title')?.textContent).toContain('0 из 2 готово')
    expect(document.querySelectorAll('.handoff-plan-step-toggle')).toHaveLength(1)

    const expandAllBtn = document.querySelector<HTMLButtonElement>('.handoff-plan-expand-all')!
    expect(expandAllBtn.textContent).toBe('Раскрыть все')
    act(() => { expandAllBtn.click() })

    expect(expandAllBtn.textContent).toBe('Свернуть все')
    expect(document.body.textContent).toContain('Промпт')
    expect(document.body.textContent).toContain('Сделай проверку')
    expect(document.body.textContent).toContain('Критерии приёмки')
    expect(document.body.textContent).toContain('Все тесты зелёные')
  })
})

describe('the shared handoff card', () => {
  const [planID, uncertainID, dismissedID, pendingID, skippedID] = [1, 2, 3, 4, 5].map((n) => `aaaaaaaa-0000-4000-8000-00000000000${n}`) as [string, string, string, string, string]
  let container: HTMLElement, root: Root, sent: RemoteCommand[], engine: Engine, opened: string[]
  const onOpen = (id: string) => { opened.push(id) }
  const step = (id: string, position: number, fields: Partial<RemoteHandoffPlan['steps'][number]> = {}) =>
    ({ id, position, title: `Step ${position}`, targetProjectID: projectID, targetProjectName: 'switchboard', prompt: 'Do it', status: 'pending', ...fields })
  const plan = (fields: Partial<RemoteHandoffPlan> = {}): RemoteHandoffPlan => ({
    id: planID, title: 'Plan', sourceChatID: 'chat-plan-1', completedCount: 0, totalSteps: 4, planImmutableDigest: 'd',
    steps: [step(uncertainID, 1, { status: 'uncertain', chatID: 'step-chat' }), step(dismissedID, 2, { status: 'staged', isDismissed: true }), step(pendingID, 3), step(skippedID, 4, { status: 'skipped' })], ...fields,
  })
  const proposal = (fields: Partial<RemoteHandoffProposal> = {}): RemoteHandoffProposal =>
    ({ id: 'h-1', targetProjectID: projectID, targetProjectName: 'switchboard', title: 'Next', prompt: 'Go on', createdAt: '2026-12-30T10:00:00Z', ...fields })
  const button = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label)
  const click = (label: string) => act(async () => button(label)!.click())
  const renderPlan = (value: RemoteHandoffPlan, compact = false) => act(async () => {
    const chat = makeChat(value)
    root.render(<HandoffPlanCard engine={engine} device={makeDevice(chat)} chat={chat} plan={value} compact={compact} onOpen={onOpen} />)
  })
  const renderProposal = (value: RemoteHandoffProposal, others: RemoteChat[] = [], compact = false) => act(async () => {
    const chat: RemoteChat = { ...makeChat(plan()), handoffPlan: null, handoffs: [value] }
    const device = makeDevice(chat)
    root.render(<HandoffCard engine={engine} device={{ ...device, snapshot: { ...device.snapshot, chats: [chat, ...others] } }} chat={chat} proposal={value} compact={compact} onOpen={onOpen} />)
  })

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    sent = []
    opened = []
    engine = new Engine({} as SupabaseClient, owner)
    // Commands are recorded and settle at once, so the next click is not blocked.
    Object.assign(engine, { perform: async (make: () => RemoteCommand) => { const command = make(); sent.push(command); return command } })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); document.body.innerHTML = '' })

  it('launches from the collapsed row and opens the created chat once', async () => {
    const hidden = proposal({ hidden: true })
    await renderProposal(hidden)
    await act(async () => container.querySelector<HTMLButtonElement>('.handoff-chip .handoff-chip-launch')!.click())
    expect(sent.map(({ text }) => text.startsWith('handoff-launch:'))).toEqual([true])
    expect(opened).toEqual([])
    const created: RemoteChat = { ...makeChat(plan()), id: 'created', handoffPlan: null, handoffProposalID: 'h-1' }
    await renderProposal(hidden, [created])
    await renderProposal(hidden, [{ ...created, title: 'Renamed' }])
    expect(opened).toEqual(['created'])
  })

  it('does not open a chat that another device launched', async () => {
    await renderProposal(proposal(), [{ ...makeChat(plan()), id: 'created', handoffProposalID: 'h-1' }])
    expect(opened).toEqual([])
  })

  it('shows what the previous step left beside the countdown of a proposal and of a plan', async () => {
    const fireAt = new Date(Date.now() + 60_000).toISOString()
    await renderProposal(proposal({ planID, stepID: pendingID, countdownSeconds: 60, countdownFireAt: fireAt, previousStepSummary: 'Parser is ready', previousStepNotes: 'Use the new API' }))
    const report = () => container.querySelector('.dock-pill > .handoff-step-report')?.textContent
    expect(container.querySelector('.handoff-countdown-badge')).not.toBeNull()
    expect(report()).toContain('Parser is ready')
    expect(report()).toContain('Use the new API')

    await renderPlan(plan({ countdown: { planID, nextStepID: pendingID, nextStepPosition: 3, totalSteps: 4, nextStepTitle: 'Step 3', targetProjectName: 'switchboard', remainingSeconds: 60, fireAt, summary: 'Tests pass', nextStepNotes: 'Mind the cache' } as RemoteHandoffPlan['countdown'] }))
    expect(report()).toContain('Tests pass')
    await click(s('progressSteps'))
    expect(document.querySelector('.handoff-countdown-banner')?.textContent).toContain('Mind the cache')
  })

  it('opens, repairs, restores, skips and returns steps', async () => {
    await renderPlan(plan())
    expect(container.querySelector('.handoff-plan-pill.warn')?.textContent).toContain('Step 1')
    await click(s('progressSteps'))
    for (const label of ['handoffPlanStepReset', 'handoffPlanStepRestore', 'handoffPlanStepSkip', 'handoffPlanStepUnskip'] as const) await click(s(label))
    expect(sent.map(({ text }) => JSON.parse(text.slice('handoff-plan-step-action:'.length)) as unknown)).toEqual([
      { planID, stepID: uncertainID, action: 'reset_uncertain' }, { planID, stepID: dismissedID, action: 'restore_dismissed' },
      { planID, stepID: pendingID, action: 'skip' }, { planID, stepID: skippedID, action: 'unskip' },
    ])
    await click(s('openChat'))
    expect(opened).toEqual(['step-chat'])
  })

  it('names the plan a queued plan waits for and takes it out of the queue', async () => {
    await renderPlan(plan({ queueState: 'waiting', pausedReason: 'queuedWaiting', queuedAfterPlanTitle: 'First plan' }))
    const row = container.querySelector('.handoff-queue-row')!
    expect(row.textContent).toContain('First plan')
    expect(row.textContent).toContain(s('handoffPlanPauseQueuedWaiting'))
    await click(s('handoffPlanDequeue'))
    expect(sent.map(({ text }) => text)).toEqual(['handoff-plan-dequeue:' + planID])
  })

  it('closes a plan only when the Mac allows it', async () => {
    await renderPlan(plan(), true)
    expect(button(s('handoffPlanClose'))).toBeUndefined()
    await renderPlan(plan({ canClose: true, closed: true }), true)
    expect(button(s('handoffPlanClose'))).toBeUndefined()
    await renderPlan(plan({ canClose: true }), true)
    await click(s('handoffPlanClose'))
    expect(sent.map(({ text }) => text)).toEqual(['handoff-plan-close:' + planID])
  })

  it('names the plan branch in both languages until the plan is closed', async () => {
    const pill = () => [...container.querySelectorAll<HTMLElement>('.handoff-plan-pill')].find((item) => item.title === 'switchboard/plan-x')
    const onBranch = { deliveryPolicy: 'plan_branch', planBranch: 'switchboard/plan-x' }
    await renderPlan(plan(onBranch))
    expect(pill()?.textContent).toBe('Plan branch')
    setLanguage('ru')
    await renderPlan(plan(onBranch))
    expect(pill()?.textContent).toBe('Ветка плана')
    for (const fields of [{ closed: true }, { cancelled: true }, { deliveryPolicy: 'per_step' }]) {
      await renderPlan(plan({ ...onBranch, ...fields }))
      expect(pill()).toBeUndefined()
    }
  })

  it('switches the plan branch only when the Mac allows it', async () => {
    const toggle = () => [...document.querySelectorAll('label')].find((item) => item.textContent === s('handoffPlanBranch'))?.querySelector('input')
    await renderPlan(plan({ deliveryPolicy: 'per_step', canToggleDeliveryPolicy: true }))
    await click(s('progressSteps'))
    expect(toggle()?.checked).toBe(false)
    await act(async () => toggle()!.click())
    await renderPlan(plan({ deliveryPolicy: 'plan_branch', canToggleDeliveryPolicy: true }))
    expect(toggle()?.checked).toBe(true)
    await act(async () => toggle()!.click())
    expect(sent.map(({ text }) => JSON.parse(text.slice('handoff-plan-delivery-policy:'.length)) as unknown)).toEqual([
      { planID, deliveryPolicy: 'plan_branch' }, { planID, deliveryPolicy: 'per_step' },
    ])
    for (const fields of [{ canToggleDeliveryPolicy: false }, { canToggleDeliveryPolicy: undefined }, { closed: true }, { cancelled: true }, { finished: true }]) {
      await renderPlan(plan({ deliveryPolicy: 'plan_branch', canToggleDeliveryPolicy: true, ...fields }))
      expect(toggle()).toBeUndefined()
    }
  })

  it('links to the source chat and lists the chats started from this one', async () => {
    await renderProposal(proposal({ sourceChatID: 'source', sourceChatTitle: 'Where it began' }), [], true)
    await act(async () => container.querySelector<HTMLButtonElement>('.handoff-link')!.click())
    await act(async () => root.render(<HandoffLinks parentID="parent" parentTitle="Parent" items={[{ id: 'k1', title: 'First' }, { id: 'k2', title: 'Second' }]} onOpen={onOpen} />))
    expect(container.querySelector('.handoff-children')).toBeNull()
    await click('Handoffs (2)')
    await click('Second')
    expect(opened).toEqual(['source', 'k2'])
    expect(container.querySelector('.handoff-children')).toBeNull()
  })
})
