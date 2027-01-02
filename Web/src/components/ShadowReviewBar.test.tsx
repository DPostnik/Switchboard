// @vitest-environment happy-dom
import { readFileSync } from 'node:fs'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { validateCommand } from '../protocol/commands'
import type { RemoteAssistantBriefing, RemoteAssistantBriefingDecisionItem, RemoteAssistantStatus, RemoteCommand, RemoteDevice } from '../protocol/types'
import { AssistantBriefing, type BriefingHost } from './AssistantBriefing'
import { DirectActionsProvider, type DirectActionsClient } from './DirectActionsContext'
import type { Progress } from './OverviewCards'

const owner = '11111111-1111-4111-8111-111111111111', deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-33333333333A', decisionID = '55555555-5555-4555-8555-55555555555B'
const at = '2027-01-01T10:00:00Z'
const modeChat = 'assistant-mode:' + project.toLowerCase()

const statusOf = (patch: Partial<RemoteAssistantStatus> = {}): RemoteAssistantStatus => ({
  mode: 'shadow', enabledProjectIDs: [project], shadowExtended: false, shadowDaysRemaining: 5, rampRaised: false, shadowEvaluatedCount: 3, shadowTotalCount: 9, shadowRecommendedTarget: 15,
  evalsPassed: false, canEnableEarlyLive: false, openRunsCount: 0, waitingUserPlansCount: 0, activeRedoCount: 0,
  budget: { investigationsLastHour: 1, investigationsPerHour: 6, investigationsToday: 7, investigationsPerDay: 40, reversibleDecisionsToday: 1, reversibleDecisionsPerDay: 3, nonUrgentFixesToday: 2, nonUrgentFixesPerDay: 4, urgentFixesToday: 0, urgentFixesPerDay: 2 },
  ...patch,
})
const item = (id: string, patch: Partial<RemoteAssistantBriefingDecisionItem> = {}): RemoteAssistantBriefingDecisionItem => ({
  id, decisionID, episodeKey: id, sourceKind: 'assistant_shadow', projectID: project, projectName: 'Shop', action: 'dispatch_bounded_fix', title: id, rationale: 'Because it failed',
  canRedo: false, redoRequiresDirect: false, timestamp: at, ...patch,
})

describe('the bar of the assistant', () => {
  let root: Root, container: HTMLElement, style: HTMLStyleElement, sent: RemoteCommand[], progress: Record<string, Progress>, submitted: Set<string>
  const confirm = vi.fn(async (action: string, target: string) => ({ token: 'token', expiresAt: at, action, target, title: 'Sure?', effect: 'Effect' }))
  const execute = vi.fn(async () => ({ ok: true }))
  const client = { confirmDangerousAction: confirm, executeDangerousAction: execute, listFolders: vi.fn() } as unknown as DirectActionsClient
  const setViewport = (width: number) => (window as unknown as { happyDOM: { setViewport(size: { width: number; height: number }): void } }).happyDOM.setViewport({ width, height: 800 })

  const render = (status: RemoteAssistantStatus | null, items: RemoteAssistantBriefingDecisionItem[] = [], { online = true, direct = true } = {}) => act(async () => {
    const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project], snapshot: { version: 1, chats: [], projects: [{ id: project, name: 'Shop' }] } }
    const briefing: RemoteAssistantBriefing = { generatedAt: at, windowDays: 7, shipped: [], decisionsMade: [], fixedInBackground: [], trulyNeedsYou: [], shadowReviewItems: items, needsYouCount: 0, needsYouByProject: {} }
    const host = {
      device, online, now: Date.parse(at), projectID: undefined, progressOf: (chat: string) => progress[chat] ?? 'idle', isSubmitted: (chat: string) => submitted.has(chat), isBlocked: () => false, delivery: () => null,
      perform: (make: (base: { owner: string; device: string; project: string }) => RemoteCommand, projectID: string) => {
        const command = make({ owner, device: deviceID, project: projectID })
        validateCommand(command)
        sent.push(command)
      },
    } as unknown as BriefingHost
    const page = <AssistantBriefing briefing={briefing} status={status} host={host} />
    root.render(direct ? <DirectActionsProvider transport={client}>{page}</DirectActionsProvider> : page)
  })
  const bar = () => container.querySelector<HTMLElement>('.shadow-review')!
  const labels = (parent: ParentNode = bar()) => [...parent.querySelectorAll('button')].map((button) => button.textContent)
  const button = (label: string) => [...bar().querySelectorAll('button')].find((value) => value.textContent === label)!
  const click = (label: string) => act(async () => button(label).click())
  const texts = () => sent.map((command) => [command.chat, JSON.parse(command.text)])

  beforeEach(() => {
    Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true })
    vi.clearAllMocks()
    setLanguage('en')
    setViewport(1440)
    sent = []; progress = {}; submitted = new Set()
    style = document.head.appendChild(document.createElement('style'))
    // happy-dom never matches a media query with a comma.
    style.textContent = readFileSync('src/styles.css', 'utf8').replaceAll(', (pointer: coarse)', '')
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); style.remove(); setLanguage('en'); setViewport(1024) })

  it.each([
    ['en', 'Shadow: 3/15 rated · 5 d left', 'Investigations: 1/6 /h, 7/40 /d', ['Expand', 'Turn off']],
    ['ru', 'Shadow: 3/15 оценено · осталось 5 дн.', 'Проверки: 1/6 в час, 7/40 в день', ['Развернуть', 'Выключить']],
  ] as const)('shows the shadow period on one line, first on the page, in %s', async (lang, text, budget, buttons) => {
    setLanguage(lang)
    await render(statusOf())
    expect(container.querySelector('.assistant-briefing')!.firstElementChild).toBe(bar())
    expect([...bar().querySelector('.shadow-review-status')!.children].map((value) => value.textContent)).toEqual([text, budget])
    expect(labels()).toEqual(buttons)
  })

  it('is absent without the state of the assistant', async () => {
    await render(null)
    expect(bar()).toBeNull()
  })

  it('turns the assistant off in one click, over the cloud too', async () => {
    await render(statusOf(), [], { direct: false })
    await click('Turn off')
    await render(statusOf({ mode: 'live' }), [], { direct: false })
    await click('Turn off assistant')
    expect(texts()).toEqual([[modeChat, { action: 'set_assistant_mode', mode: 'off' }], [modeChat, { action: 'set_assistant_mode', mode: 'off' }]])
    expect(document.querySelector('[role="dialog"]')).toBeNull()
  })

  it('tells how turning off goes and lets the user do it again later', async () => {
    progress[modeChat] = 'busy'
    await render(statusOf())
    expect(button('Turn off').disabled).toBe(true)
    submitted.add(modeChat)
    await render(statusOf())
    expect(button('Turn off').disabled).toBe(false)
    submitted.clear()
    progress[modeChat] = 'failed'
    await render(statusOf())
    expect(button('Turn off').disabled).toBe(false)
    expect(bar().textContent).toContain(s('briefingActionFailed'))
    await render(statusOf(), [], { online: false })
    expect(button('Turn off').disabled).toBe(true)
  })

  const early = 'Enable Live now (ramp 3/4)'
  it.each<[string, Partial<RemoteAssistantStatus>, string[], string, string]>([
    ['shadow, judged', { shadowEvaluatedCount: 15, canEnableEarlyLive: true }, ['Expand', 'Enable Live', 'Turn off'], 'Enable Live', '{"mode":"live"}'],
    ['shadow, early', { canEnableEarlyLive: true }, ['Expand', early, 'Turn off'], early, '{"earlyLive":true,"mode":"live"}'],
    ['off', { mode: 'off' }, ['Start Shadow'], 'Start Shadow', '{"mode":"shadow"}'],
    ['off, early', { mode: 'off', canEnableEarlyLive: true }, ['Start Shadow', early], early, '{"earlyLive":true,"mode":"live"}'],
    ['off, judged', { mode: 'off', shadowEvaluatedCount: 16 }, ['Start Shadow', 'Enable Live'], 'Enable Live', '{"mode":"live"}'],
  ])('raises the mode only after a confirmation: %s', async (_, patch, shown, label, target) => {
    await render(statusOf(patch))
    expect(labels()).toEqual(shown)
    await click(label)
    expect(confirm.mock.calls).toEqual([['set_assistant_mode', target]])
    await act(async () => document.querySelector<HTMLButtonElement>('.direct-confirm-button')!.click())
    expect(execute.mock.calls).toEqual([['set_assistant_mode', target, 'token']])
    expect(sent).toEqual([])

    await render(statusOf(patch), [], { direct: false })
    await click(label)
    expect(document.body.textContent).toContain(s('directOnlyAction'))
  })

  it.each([['en', false, 'ramp 3/4'], ['ru', true, 'лимиты подняты']] as const)('shows the limits of the live mode in %s', async (lang, rampRaised, ramp) => {
    setLanguage(lang)
    await render(statusOf({ mode: 'live', rampRaised, canEnableEarlyLive: true, shadowEvaluatedCount: 20 }))
    for (const text of ['Live', '1/3', '2/4', ramp]) expect(bar().textContent).toContain(text)
    expect(labels()).toEqual([s('assistantTurnOff')])
  })

  it.each([['en', 'Expand', 'Why', ['Correct', 'Wrong', 'Needs plan']], ['ru', 'Развернуть', 'Почему', ['Верно', 'Неверно', 'Нужен план']]] as const)('judges a decision in one click in %s', async (lang, expand, why, rates) => {
    setLanguage(lang)
    await render(statusOf(), [item('Fix the build', { userFeedback: 'rejected' })])
    await click(expand)
    const row = bar().querySelector('li')!
    for (const text of ['Fix the build', 'Shop', s('assistantActionFix')]) expect(row.textContent).toContain(text)
    expect([...row.querySelectorAll('[aria-pressed]')].map((value) => [value.textContent, value.getAttribute('aria-pressed')])).toEqual(rates.map((rate, index) => [rate, String(index === 1)]))
    expect(row.textContent).not.toContain('Because it failed')
    await click(why)
    expect(row.textContent).toContain('Because it failed')
    await click(rates[0])
    await act(async () => {
      const input = row.querySelector('input')!
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, ' Too early ')
      input.dispatchEvent(new Event('input', { bubbles: true }))
    })
    await click(rates[1])
    await click(rates[2])
    const command = (input: string, rest = {}) => ['assistant-decision:' + decisionID.toLowerCase(), { action: 'assistant_decision_feedback', decisionID, input, ...rest }]
    expect(texts()).toEqual([command('approved'), command('rejected', { overrideReason: 'Too early' }), command('needs_plan', { overrideReason: 'Too early' })])
  })

  it('opens a long list in parts and says when there is nothing to judge', async () => {
    await render(statusOf(), Array.from({ length: 10 }, (_, index) => item('i' + index)))
    await click('Expand')
    expect(bar().querySelectorAll('li')).toHaveLength(8)
    await click('Show 2 more')
    expect(bar().querySelectorAll('li')).toHaveLength(10)
    await render(statusOf())
    expect(bar().textContent).toContain(s('shadowNothingToRate'))
  })

  it.each([['en', 390], ['ru', 390], ['en', 1440], ['ru', 1440]] as const)('fits the window in %s at %i px', async (lang, width) => {
    setLanguage(lang)
    setViewport(width)
    await render(statusOf({ canEnableEarlyLive: true }), [item('VeryLongTitleWithoutSpaces'.repeat(12))])
    await click(s('shadowExpand'))
    const box = getComputedStyle(bar())
    expect([box.minWidth, box.maxWidth, box.overflowWrap]).toEqual(['0', '100%', 'anywhere'])
    for (const row of bar().querySelectorAll('.shadow-review-bar, .attention-card-actions')) expect(getComputedStyle(row).flexWrap).toBe('wrap')
    if (width !== 390) return
    const targets = [...bar().querySelectorAll('button, input')]
    expect(targets).toHaveLength(8)
    for (const target of targets) expect(parseFloat(getComputedStyle(target).minHeight), target.textContent ?? '').toBeGreaterThanOrEqual(40)
  })
})
