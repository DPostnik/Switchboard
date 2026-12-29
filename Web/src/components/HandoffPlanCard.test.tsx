// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import type { RemoteChat, RemoteDevice, RemoteHandoffPlan } from '../protocol/types'
import { Engine } from '../sync/engine'
import type { EngineLike } from './engineLike'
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
