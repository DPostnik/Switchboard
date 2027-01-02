// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { readFileSync } from 'node:fs'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteAssistantBriefing, RemoteAssistantBriefingNeedsYouItem, RemoteBacklogCard, RemoteChat, RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import { Engine } from '../sync/engine'
import { DirectActionsProvider, type DirectActionsClient } from './DirectActionsContext'
import { OverviewPage } from './OverviewPage'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-33333333333A'
const second = '44444444-4444-4444-8444-444444444444'
const runID = '55555555-5555-4555-8555-55555555555B'
const at = '2027-01-01T10:00:00Z'

type Need = RemoteAssistantBriefingNeedsYouItem
const need = (id: string, kind: string, priority: number, fields: Partial<Need> = {}): Need =>
  ({ id, dedupKey: id, kind, priority, projectID: project, projectName: 'Shop', title: id, summary: '', createdAt: at, updatedAt: at, canDirectApprove: false, actions: [], ...fields })
const done = (id: string, fields: object = {}) => ({ id, episodeKey: 'episode:' + id, sourceKind: 'x', projectID: project, projectName: 'Shop', title: id, timestamp: at, ...fields })
const shipped = (id: string, fields: object = {}) => ({ ...done(id), summary: 'Published', ...fields })
const decided = (id: string, fields: object = {}) => ({ ...done(id), action: 'a', canRedo: false, redoRequiresDirect: false, ...fields })
const runCard = (id: string, fields: Partial<RemoteBacklogCard>): RemoteBacklogCard => ({ id, category: 'merge', tag: 'Verified', title: id, chips: [], questions: [], digest: 'tree', actions: [], ...fields })

describe('the briefing of the assistant', () => {
  let root: Root, container: HTMLElement, engine: Engine, stored: Map<string, RemoteCommand>, style: HTMLStyleElement
  const confirm = vi.fn(async (action: string, target: string) => ({ token: 'token', expiresAt: at, action, target, title: 'Sure?', effect: 'Effect', details: [] }))
  const execute = vi.fn(async () => ({ ok: true, message: 'The Mac did it' }))
  const client = { confirmDangerousAction: confirm, executeDangerousAction: execute, listFolders: vi.fn() } as unknown as DirectActionsClient
  const setViewport = (width: number) => (window as unknown as { happyDOM: { setViewport(size: { width: number; height: number }): void } }).happyDOM.setViewport({ width, height: 800 })

  const render = (briefing: Partial<RemoteAssistantBriefing>, { projects = {}, chats = [], direct = true }: { projects?: Partial<RemoteProject>; chats?: RemoteChat[]; direct?: boolean } = {}) => act(async () => {
    const needs = briefing.trulyNeedsYou ?? []
    const assistantBriefing: RemoteAssistantBriefing = {
      generatedAt: at, windowDays: 7, shipped: [], decisionsMade: [], fixedInBackground: [], trulyNeedsYou: [], shadowReviewItems: [],
      needsYouCount: needs.length, needsYouByProject: { [project]: needs.length }, ...briefing,
    }
    const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project, second],
      snapshot: { version: 1, chats, remoteCapabilities: ['assistant_briefing_v1'], projects: [{ id: project, name: 'Shop', assistantBriefing, ...projects }, { id: second, name: 'Lab' }] } }
    const page = <OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map([[deviceID, null]]) }} device={device} onOpen={() => {}} />
    root.render(direct ? <DirectActionsProvider transport={client}>{page}</DirectActionsProvider> : page)
  })
  const block = (title: string) => [...container.querySelectorAll('.briefing-block')].find((item) => item.querySelector('h2')!.textContent === title)!
  const titles = (parent: ParentNode) => [...parent.querySelectorAll('.briefing-card h3')].map((item) => item.textContent)
  const openShipped = () => act(async () => container.querySelector<HTMLButtonElement>('.shipped-link')!.click())
  const back = () => act(async () => container.querySelector<HTMLButtonElement>('.overview-back')!.click())
  const card = (title: string) => container.querySelector<HTMLElement>(`.briefing-card[aria-label="${title}"]`)!
  const button = (parent: ParentNode, label: string) => [...parent.querySelectorAll('button')].find((item) => item.textContent === label)
  const click = (parent: ParentNode, label: string) => act(async () => button(parent, label)!.click())
  const sent = () => [...stored.values()].map((command) => [command.chat, command.project, JSON.parse(command.text) as Record<string, unknown>])
  const dialog = () => document.querySelector<HTMLElement>('[role="dialog"]')!

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    vi.clearAllMocks()
    localStorage.clear()
    setLanguage('en')
    setViewport(1440)
    style = document.head.appendChild(document.createElement('style'))
    // happy-dom never matches a media query with a comma.
    style.textContent = readFileSync('src/styles.css', 'utf8').replaceAll(', (pointer: coarse)', '')
    stored = new Map()
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
    Object.assign(engine.api, { submit: async (command: RemoteCommand) => { stored.set(command.id, command) }, command: async (id: string) => stored.get(id) ?? null })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); style.remove(); setLanguage('en'); setViewport(1024); vi.unstubAllGlobals() })

  it.each([
    ['en', ['Truly needs you', 'Decisions made', 'Fixed in background'], 'Last 7 days', 'Redo queued', 'Shipped'],
    ['ru', ['Нужно от тебя', 'Принятые решения', 'Исправлено в фоне'], 'Последние 7 дн.', 'Переделка в очереди', 'Вышло'],
  ] as const)('shows what waits first and then the blocks, with what was shipped on its own page, in %s', async (lang, heads, window, redo, shippedTitle) => {
    setLanguage(lang)
    await render({
      trulyNeedsYou: [need('n', 'of_tomorrow', 3)], shipped: [shipped('s', { shippedSHA: '0123456789abcdef', detail: 'What changed' })],
      decisionsMade: [decided('d', { rationale: 'Because', redoState: 'redo_queued', outcomeStatus: 'done' })], fixedInBackground: [done('f', { detail: 'Conflict' })],
    })
    expect([...container.querySelectorAll('.briefing-block h2')].map((item) => item.textContent)).toEqual(heads)
    expect(container.querySelector('.briefing-window')!.textContent).toContain(window)
    expect([...card('d').querySelectorAll('.item-chip, .item-detail')].map((item) => item.textContent)).toEqual([redo, 'Because'])
    expect(card('f').textContent).toContain('Conflict')
    expect(card('n').querySelector('.item-chip:not(.briefing-priority)')!.textContent).toBe(s('actionRequired'))
    expect(card('s')).toBeNull()
    expect(container.querySelector('.shipped-link')!.textContent).toBe(shippedTitle + '1')
    await openShipped()
    expect(container.querySelector('.toolbar-title')!.textContent).toBe(shippedTitle + ' · 1')
    expect(titles(container)).toEqual(['s'])
    expect([...card('s').querySelectorAll('.item-chip, .item-detail')].map((item) => item.textContent)).toEqual(['01234567', 'Published', 'What changed'])
    await render({})
    expect(container.querySelector('.overview-calm')!.textContent).toContain(s('categoryEmpty'))
    await back()
    expect(container.querySelector('.toolbar-title')!.textContent).toBe(s('overview'))
  })

  it('shows a calm page when nothing happened', async () => {
    await render({})
    expect(container.querySelector('.overview-calm')!.textContent).toContain(s('nothingNeedsYou'))
    expect(container.querySelector('.briefing-block, .briefing-window')).toBeNull()
  })

  it('orders by urgency and shows four cards until the user asks for more', async () => {
    await render({ trulyNeedsYou: [need('card', 'project_card', 5), need('chat', 'chat_approval', 4), need('plan', 'plan_gate', 3), need('yellow', 'yellow_branch_ready', 2), need('orphan', 'orphan_train', 1), need('app', 'watchdog', 0)] })
    const list = block('Truly needs you')
    expect(titles(list)).toEqual(['app', 'orphan', 'yellow', 'plan'])
    expect([...list.querySelectorAll('.briefing-priority')].map((item) => item.textContent)).toEqual(['P0', 'P1', 'P2', 'P3'])
    await click(list, 'Show 2 more')
    expect(titles(list)).toEqual(['app', 'orphan', 'yellow', 'plan', 'chat', 'card'])
    await click(list, 'Show less')
    expect(titles(list)).toHaveLength(4)
  })

  it('closes one entry by its own name and everything seen, in all projects or in one', async () => {
    const entries = { shipped: [shipped('s')], decisionsMade: [decided('d')], fixedInBackground: [done('f')] }
    await render(entries)
    await openShipped()
    await click(card('s'), 'Dismiss')
    await back()
    for (const id of ['d', 'f']) await click(card(id), 'Dismiss')
    await openShipped()
    await click(container, 'Clear seen')
    await back()
    await click(container, 'Clear seen in all blocks')
    const action = 'assistant_briefing_dismiss'
    expect(sent()).toEqual([
      ['assistant-dismiss:episode:s', project, { action, scope: 'item', episodeKey: 'episode:s' }], ['assistant-dismiss:d', project, { action, scope: 'decision', id: 'd' }],
      ['assistant-dismiss:episode:f', project, { action, scope: 'item', episodeKey: 'episode:f' }], ['assistant-dismiss:shipped', project, { action, scope: 'shipped', projectOnly: false }],
      ['assistant-dismiss:allViewed', project, { action, scope: 'allViewed', projectOnly: false }],
    ])
    stored.clear()
    act(() => root.unmount())
    root = createRoot(container)
    localStorage.setItem('switchboard.overviewProject', second)
    await render({ ...entries, decisionsMade: [decided('other', { projectID: second.toUpperCase() })] })
    expect(titles(container)).toEqual(['other'])
    await click(block('Decisions made'), 'Clear seen')
    expect(sent()).toEqual([['assistant-dismiss:decisionsMade', second, { action, scope: 'decisionsMade', projectOnly: true }]])
  })

  it('merges a yellow branch with the version on its card, and only when the Mac offers it', async () => {
    const yellow = need('yellow', 'yellow_branch_ready', 2, { runID, files: ['a.swift', 'b.swift'], actions: ['merge_branch', 'dismiss'] })
    await render({ trulyNeedsYou: [yellow] }, { projects: { backlogCards: [runCard('run-ready:' + runID, { actions: ['deliver'], diffURL: 'https://github.com/o/r/compare/b' })] } })
    expect([...card('yellow').querySelectorAll('.backlog-files li')].map((file) => file.textContent)).toEqual(['a.swift', 'b.swift'])
    expect(card('yellow').querySelector<HTMLAnchorElement>('.overview-link')!.href).toBe('https://github.com/o/r/compare/b')
    await click(card('yellow'), 'Merge Yellow Branch')
    expect(sent()).toEqual([['backlog-card:run-ready:' + runID, project, { action: 'backlog_action', card: 'run-ready:' + runID, cardAction: 'deliver', digest: 'tree' }]])
    await render({ trulyNeedsYou: [yellow] }, { projects: { backlogCards: [runCard('run-ready:' + runID, { actions: ['deliver'] })] } })
    expect(button(card('yellow'), 'Merge Yellow Branch')!.disabled).toBe(true)
    for (const backlogCards of [[], [runCard('run-ready:' + runID, { actions: [] })]]) {
      await render({ trulyNeedsYou: [yellow] }, { projects: { backlogCards } })
      expect(button(card('yellow'), 'Merge Yellow Branch')!.disabled).toBe(true)
      expect(card('yellow').textContent).toContain(s('briefingMergeUnavailable'))
    }
  })

  const direct = (title: string) => [...card(title).querySelectorAll<HTMLButtonElement>('.attention-card-actions > button')].map((item) => item.textContent + (item.classList.contains('primary') ? '*' : ''))
  const openMenu = (title: string) => act(async () => card(title).querySelector<HTMLButtonElement>('.action-overflow-trigger')!.click())
  const menu = () => [...document.querySelectorAll<HTMLButtonElement>('[role="menuitem"]')]
  const stopped = 'run-stopped:' + runID, ready = 'run-ready:' + runID
  const handoff = { runID, chatID: 'old-run' }
  const sentActions = () => sent().map(([, , text]) => { const { card, cardAction, digest } = text as Record<string, unknown>; return [card, cardAction, digest] })

  it.each<[string, string, string[], string, Partial<RemoteBacklogCard>, string[], string[]]>([
    ['a stopped run with code', 'quarantine', ['take_over', 'release_to_user', 'discard'], stopped, { actions: ['takeOver', 'releaseToUser'] },
      ['Take over*', 'Already handling', 'Review'], ['takeOver', 'releaseToUser']],
    ['a stopped run without code', 'quarantine', ['retry', 'discard'], stopped, { actions: ['retry'] }, ['Retry*', 'Review'], ['retry']],
    ['a run that changed protected files', 'quarantine', ['coordinator', 'release_to_user', 'discard'], stopped, { actions: ['coordinator'], secondaryActions: ['releaseToUser', 'discard'] },
      ['Run via Coordinator*', 'Already handling', 'Review'], ['coordinator', 'releaseToUser']],
    ['a yellow branch', 'yellow_branch_ready', ['merge_branch', 'take_over', 'discard'], ready, { actions: ['deliver'], secondaryActions: ['takeOver', 'releaseToUser', 'discard'] },
      ['Merge Yellow Branch*', 'Take over', 'Review'], ['deliver', 'takeOver']],
    ['a run that needs network and has code', 'needs_network', ['run_standard_role', 'take_over', 'discard'], stopped, { actions: ['takeOver', 'releaseToUser'] },
      ['Run with standard role*', 'Take over', 'Review'], ['', 'takeOver']],
    ['a run that needs network and has no code', 'needs_network', ['run_standard_role', 'discard'], stopped, { actions: ['retry'] }, ['Run with standard role*', 'Review'], []],
    ['an installed run that is not published', 'installed_unpublished', ['retry_publish', 'release_to_user', 'discard'], stopped, { actions: ['retryPublish'], secondaryActions: ['releaseToUser', 'discard'] },
      ['Retry publishing*', 'Already handling', 'Review'], ['retryPublish', 'releaseToUser']],
  ])('hands over %s from its card', async (_, kind, actions, id, fields, labels, commands) => {
    const show = (digest: string) => render({ trulyNeedsYou: [need('run', kind, 1, { ...handoff, actions })] }, { projects: { backlogCards: [runCard(id, { category: 'attention', secondaryActions: ['discard'], ...fields, digest })] } })
    await show('v0')
    expect(direct('run')).toEqual(labels)
    for (const [index, action] of commands.entries()) {
      if (!action) continue
      // Another version of the card: the answer to the last one no longer holds its buttons.
      stored.clear()
      act(() => root.unmount())
      root = createRoot(container)
      engine = new Engine({} as SupabaseClient, owner)
      Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
      Object.assign(engine.api, { submit: async (command: RemoteCommand) => { stored.set(command.id, command) }, command: async (command: string) => stored.get(command) ?? null })
      await show('v' + index)
      await click(card('run'), labels[index]!.replace('*', ''))
      expect(sentActions()).toEqual([[id, action, 'v' + index]])
    }
    await openMenu('run')
    expect(menu().map((item) => item.textContent)).toEqual(['Agent history', id === ready ? 'Discard branch' : 'Dismiss / Discard'])
  })

  const stoppedRun = (fields: Partial<RemoteBacklogCard> = {}) => ({ projects: { backlogCards: [runCard(stopped, { category: 'attention', actions: ['takeOver', 'releaseToUser'], secondaryActions: ['discard'], ...fields })] } })
  const quarantine = need('run', 'quarantine', 1, { ...handoff, actions: ['take_over', 'release_to_user', 'discard'] })

  it.each([['en', 'Take over', 'Already handling', 'Agent history'], ['ru', 'Взять в работу', 'Уже делаю сам', 'История агента']] as const)('asks before it discards a run, for the version on the card, in %s', async (lang, takeOver, release, history) => {
    setLanguage(lang)
    await render({ trulyNeedsYou: [quarantine] }, stoppedRun())
    expect(direct('run')).toEqual([takeOver + '*', release, s('briefingReview')])
    await openMenu('run')
    expect(menu()[0]!.textContent).toBe(history)
    await act(async () => menu()[1]!.click())
    expect(card('run').textContent).toContain(s('backlogDiscardConfirmMessage'))
    await click(card('run'), s('cancel'))
    expect(direct('run')).toHaveLength(3)
    await openMenu('run')
    await act(async () => menu()[1]!.click())
    await render({ trulyNeedsYou: [quarantine] }, stoppedRun({ digest: 'next' }))
    expect(card('run').querySelector('.item-confirm')).toBeNull()
    expect(sent()).toEqual([])
    await openMenu('run')
    await act(async () => menu()[1]!.click())
    await click(card('run'), s('backlogDiscardConfirmButton'))
    expect(sentActions()).toEqual([[stopped, 'discard', 'next']])
  })

  it('opens the old chat of a run from the menu and tells what the Mac does with the run', async () => {
    await render({ trulyNeedsYou: [quarantine] }, stoppedRun({ busy: true }))
    expect(button(card('run'), 'Take over')!.disabled).toBe(true)
    expect(card('run').textContent).toContain(s('backlogWorking'))
    await render({ trulyNeedsYou: [quarantine] }, stoppedRun({ error: 'No free slot' }))
    expect(button(card('run'), 'Take over')!.disabled).toBe(false)
    expect(card('run').querySelector('.attention-error')!.textContent).toBe('No free slot')
    await openMenu('run')
    await act(async () => menu()[0]!.click())
    expect([...stored.values()].map(({ kind, chat }) => [kind, chat])).toEqual([['restore', 'old-run']])
  })

  it.each<[string, Partial<Need>, string, string, string]>([
    ['needs_network', { runID, actions: ['run_standard_role'] }, 'Run with standard role', 'run_needs_network_standard', JSON.stringify({ project, value: runID })],
    ['orphan_train', { trainID: 'train-1', actions: ['cancel_orphan_train'] }, 'Cancel orphan train', 'cancel_orphan_train', JSON.stringify({ project, value: 'train-1' })],
    ['installed_unpublished', { confirmDigest: 'c1', actions: ['publish_unpublished'] }, 'Publish', 'confirm_manual_live', JSON.stringify({ confirmDigest: 'c1', kind: 'installed_unpublished' })],
    ['watchdog', { projectID: null, actions: ['clear_autonomy_pause'] }, 'Clear pause', 'clear_autonomy_pause', 'autonomy'],
  ])('asks the Mac before the action of %s', async (kind, fields, label, action, target) => {
    await render({ trulyNeedsYou: [need('it', kind, 1, fields)] })
    await click(card('it'), label)
    expect(confirm.mock.calls).toEqual([[action, target]])
    expect(execute).not.toHaveBeenCalled()
    // The matter is settled elsewhere meanwhile; the open dialog stays.
    await render({})
    await act(async () => document.querySelector<HTMLButtonElement>('.direct-confirm-button')!.click())
    expect(execute.mock.calls).toEqual([[action, target, 'token']])
    expect(container.textContent).toContain('The Mac did it')
    expect(sent()).toEqual([])

    await render({ trulyNeedsYou: [need('it', kind, 1, fields)] }, { direct: false })
    await click(card('it'), label)
    expect(document.body.textContent).toContain(s('directOnlyAction'))
  })

  it('archives the notes of the inbox one by one, with what the Mac knows of them', async () => {
    const event = { id: 'e1', kind: 'userDecision', tone: 'warning', title: 'Inbox', needsAttention: true, occurrences: 1, at, inboxNotes: [{ file: 'a.md', reason: 'unstructured', title: 'Idea', preview: 'Text' }] }
    await render({ trulyNeedsYou: [need('inbox', 'inbox_unstructured', 5, { projectID: null, files: ['a.md', 'b.md'], actions: ['archive_inbox_note', 'dismiss'] })] }, { projects: { autonomyEvents: [event] } })
    const rows = [...card('inbox').querySelectorAll('li')]
    expect(rows).toHaveLength(2)
    for (const text of ['Idea', s('inboxNoteUnstructured'), 'Text']) expect(rows[0]!.textContent).toContain(text)
    await click(rows[1]!, 'Archive')
    await click(card('inbox'), s('markResolved'))
    expect(sent()).toEqual([['inbox-note:b.md', project, { action: 'archive_inbox_note', file: 'b.md' }], ['autonomy-event:e1', project, { action: 'resolve_autonomy_event', eventID: 'e1' }]])
  })

  it.each([['en', 'Full plan', 'Approve plan', 'Dismiss'], ['ru', 'Полный план', 'Одобрить план', 'Скрыть']] as const)('shows the whole plan in one click and answers it in %s', async (lang, full, approve, dismiss) => {
    setLanguage(lang)
    const plan = need('plan', 'plan_gate', 3, {
      runID, digest: 'plan-v1', detail: 'Why this plan', files: ['a.swift', 'b.swift'], workerRoleID: 'developer', actions: ['approve_plan', 'dismiss_plan'],
      planSteps: [{ title: 'Split', instructions: 'Move the\ncode', files: ['a.swift'] }, { title: 'Test', instructions: 'Add <b>tests</b>', files: ['b.swift'] }],
    })
    await render({ trulyNeedsYou: [plan] })
    expect(card('plan').textContent).not.toContain('Move the')
    expect(button(card('plan'), full)!.getAttribute('aria-expanded')).toBe('false')
    await click(card('plan'), full)
    expect(card('plan').querySelector('.expand-details')!.getAttribute('aria-expanded')).toBe('true')
    expect([...card('plan').querySelectorAll('.briefing-plan-steps > li')].map((step) => step.textContent)).toEqual(['SplitMove the\ncodea.swift', 'TestAdd <b>tests</b>b.swift'])
    for (const text of ['Why this plan', `${s('briefingWorkerRole')}: developer`]) expect(card('plan').textContent).toContain(text)
    await click(card('plan'), approve)
    const command = (planAction: string) => ['assistant-plan:' + runID.toLowerCase(), project, { action: 'assistant_plan_action', runID, planAction, digest: 'plan-v1' }]
    expect(sent()).toEqual([command('approve')])
    await render({ trulyNeedsYou: [plan] })
    expect(button(card('plan'), dismiss)!.disabled).toBe(true)

    stored.clear()
    act(() => root.unmount())
    root = createRoot(container)
    await render({ trulyNeedsYou: [{ ...plan, runID: runID.replace(/^5/, '6') }] })
    await click(card('plan'), dismiss)
    expect(sent().map(([, , text]) => (text as { planAction: string }).planAction)).toEqual(['dismiss'])
  })

  it.each([['en', 'Expand full details', 'Review & decide'], ['ru', 'Подробнее', 'Ответить']] as const)('opens the source of a decision in place and its review in %s', async (lang, expand, review) => {
    setLanguage(lang)
    const fetched: unknown[][] = []
    Object.assign(engine, { fetchBacklogDetail: async (...call: unknown[]) => { fetched.push(call); return { project, item: 'key', sourceText: 'The whole task', predictedFiles: ['a.swift', 'b.swift'], protectedFiles: ['b.swift'] } } })
    const question = { question: 'A or B?', options: ['A', 'B'], recommended: 1 }
    const cards = [runCard('backlog:other', { category: 'decisions', title: 'Other' }), runCard('backlog:key', { category: 'decisions', title: 'Pick one', questions: [question], actions: ['approve'] })]
    await render({ trulyNeedsYou: [need('backlog:key', 'needs_decision', 3, { title: 'Pick one', itemKey: 'key', detail: 'Short', files: ['a.swift'], actions: ['decide_item'] })] }, { projects: { backlogCards: cards } })
    expect(fetched).toEqual([])
    await click(card('Pick one'), expand)
    expect(fetched).toEqual([[deviceID, project, 'key']])
    expect(card('Pick one').textContent).toContain('The whole task')
    expect([...card('Pick one').querySelectorAll('.backlog-files li')].map((file) => file.firstChild!.textContent)).toEqual(['a.swift', 'b.swift'])
    await click(card('Pick one'), review)
    expect(dialog().querySelector('.decision-title')!.textContent).toBe('Pick one')
    expect(dialog().textContent).toContain('A or B?')
  })

  const type = (input: HTMLInputElement, value: string) => act(async () => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, value)
    input.dispatchEvent(new Event('input', { bubbles: true }))
  })
  const decisionID = runID.replace(/^5/, '7'), digest = 'a'.repeat(64)
  const redoable = (fields: object = {}) => decided('d', { decisionID, canRedo: true, redoDigest: digest, ...fields })

  it.each([['en', 'Redo', 'Submit', 'Cancel'], ['ru', 'Переделать', 'Отправить', 'Отмена']] as const)('takes back an unpublished decision with a command in %s', async (lang, redo, submit, cancel) => {
    setLanguage(lang)
    await render({ decisionsMade: [redoable()] }, { direct: false })
    await click(card('d'), redo)
    expect(button(card('d'), submit)!.disabled).toBe(true)
    await click(card('d'), cancel)
    expect(card('d').querySelector('form')).toBeNull()
    await click(card('d'), redo)
    await type(card('d').querySelector('input')!, '  Use the other one ')
    await click(card('d'), submit)
    expect(sent()).toEqual([['assistant-redo:' + decisionID.toLowerCase(), project, { action: 'assistant_redo_decision', decisionID, input: 'Use the other one', digest }]])
    expect(card('d').querySelector('form')).toBeNull()
    expect(confirm).not.toHaveBeenCalled()
  })

  it('takes back a published decision only after a confirmation', async () => {
    execute.mockResolvedValueOnce({ ok: true, message: 'redo_queued' })
    await render({ decisionsMade: [redoable({ redoRequiresDirect: true })] })
    await click(card('d'), 'Redo')
    await type(card('d').querySelector('input')!, 'Revert')
    await click(card('d'), 'Submit')
    const target = `{"decisionID":"${decisionID}","expectedDigest":"${digest}","feedback":"Revert"}`
    expect(confirm.mock.calls).toEqual([['assistant_redo_decision', target]])
    const agree = document.querySelector<HTMLButtonElement>('.direct-confirm-button')!
    expect(agree.classList.contains('danger')).toBe(true)
    await act(async () => agree.click())
    expect(execute.mock.calls).toEqual([['assistant_redo_decision', target, 'token']])
    expect(container.querySelector('.assistant-briefing > .status-line')!.textContent).toBe('Redo queued')
    expect(sent()).toEqual([])
  })

  it('offers no redo that the Mac would refuse', async () => {
    await render({ decisionsMade: [redoable({ canRedo: false }), { ...redoable({ redoDigest: null }), id: 'e' }, { ...redoable({ decisionID: null }), id: 'f' }] })
    expect(button(container, 'Redo')).toBeUndefined()
  })

  it.each([
    ['en', 'autonomy-backlog-worker-offline', 'Worker without network'], ['ru', 'autonomy-backlog-worker-offline', 'Исполнитель без сети'],
    ['en', 'autonomy-backlog-worker', 'Standard worker, with network'], ['ru', 'autonomy-backlog-worker', 'Стандартный исполнитель, с сетью'], ['en', 'other', 'Worker role'],
  ] as const)('shows who will do the plan before it is opened: %s %s', async (lang, workerRoleID, label) => {
    setLanguage(lang)
    await render({ trulyNeedsYou: [need('plan', 'plan_gate', 3, { runID, digest: 'v', workerRoleID, actions: ['approve_plan'] })] })
    expect([...card('plan').querySelector('.briefing-role')!.children].map((item) => item.textContent)).toEqual([label, workerRoleID])
  })

  it('opens the chat of a matter and closes a failed one', async () => {
    const chat: RemoteChat = { id: 'c1', project, title: 'Build', running: false, messages: [], approvals: [], state: { section: 'waiting', reason: 'failed' } }
    await render({ trulyNeedsYou: [need('chat:c1', 'chat_question', 4, { chatID: 'c1' }), need('gone', 'rollback', 0, { chatID: 'archived' })] }, { chats: [chat] })
    await click(card('chat:c1'), 'Dismiss')
    await click(card('gone'), 'Open chat')
    expect([...stored.values()].map(({ kind, chat }) => [kind, chat])).toEqual([['control', 'chat-waiting:c1'], ['restore', 'archived']])
    await click(card('chat:c1'), 'Open chat')
    expect(container.querySelector('aside .toolbar-title')!.textContent).toBe('Build')
  })

  const guide = shipped('s', { recapBullets: ['One', 'Two', 'Three', 'Four'], hasVideoGuide: true, videoGuideID: 'guide 1' })
  const recap = () => [...card('s').querySelectorAll('.briefing-recap li')].map((item) => item.textContent)
  const signed = (sig: number) => `/api/v1/assistant/video-signed?id=guide&sig=${sig}`
  const stubFetch = (answer: () => Response) => {
    const fetched = vi.fn(async (_url: RequestInfo | URL) => answer())
    vi.stubGlobal('fetch', fetched)
    return fetched
  }

  it.each([['en', 'Watch the video guide', 'Hide the video guide'], ['ru', 'Смотреть видеогайд', 'Скрыть видеогайд']] as const)('recaps what was shipped and plays its video over Direct in %s', async (lang, watch, hide) => {
    setLanguage(lang)
    let links = 0
    const fetched = stubFetch(() => Response.json({ url: signed(++links), expiresAt: at }))
    await render({ shipped: [guide] })
    await openShipped()
    expect(recap()).toEqual(['One', 'Two', 'Three'])
    expect(card('s').querySelector('.briefing-video-hint, video')).toBeNull()
    expect(fetched).not.toHaveBeenCalled()
    await click(card('s'), watch)
    expect(fetched.mock.calls.map(([url]) => url)).toEqual(['/api/v1/assistant/video-guides/guide%201/token'])
    const video = card('s').querySelector('video')!
    expect([video.getAttribute('src'), video.getAttribute('preload'), video.controls, video.hasAttribute('playsinline')]).toEqual([signed(1), 'metadata', true, true])
    expect(getComputedStyle(video).maxWidth).toBe('100%')
    // The link expired: another attempt gets a new one.
    await act(async () => { video.dispatchEvent(new Event('error')) })
    expect(card('s').querySelector('[role="alert"]')!.textContent).toBe(s('videoFailed'))
    await click(card('s'), s('tryAgain'))
    expect(card('s').querySelector('video')!.getAttribute('src')).toBe(signed(2))
    await click(card('s'), hide)
    expect(card('s').querySelector('video')).toBeNull()
  })

  it.each([
    ['a refusal', () => Response.json({ errorCode: 'not_found' }, { status: 404 })],
    ['a link to another place', () => Response.json({ url: 'https://example.com/video.mp4', expiresAt: at })],
  ])('plays nothing after %s', async (_, answer) => {
    stubFetch(answer)
    await render({ shipped: [guide] })
    await openShipped()
    await click(card('s'), 'Watch the video guide')
    expect(card('s').querySelector('video')).toBeNull()
    expect(card('s').textContent).toContain(s('videoFailed'))
  })

  it.each([['en', 'The video guide is available only over Direct Tailscale.'], ['ru', 'Видеогайд доступен только через прямой Tailscale.']] as const)('shows the recap without the video on the cloud site in %s', async (lang, hint) => {
    setLanguage(lang)
    const fetched = stubFetch(() => Response.json({}))
    await render({ shipped: [guide] }, { direct: false })
    await openShipped()
    expect(recap()).toEqual(['One', 'Two', 'Three'])
    expect(card('s').querySelector('.briefing-video-hint')!.textContent).toBe(hint)
    expect(card('s').querySelector('video, .briefing-video')).toBeNull()
    expect(fetched).not.toHaveBeenCalled()
  })

  it('shows no recap or video that the Mac did not name', async () => {
    await render({ shipped: [shipped('s', { recapBullets: null, hasVideoGuide: true, videoGuideID: null })] })
    await openShipped()
    expect(card('s').querySelector('.briefing-recap, .briefing-video, .briefing-video-hint')).toBeNull()
  })

  it('links only to a safe page', async () => {
    const waiting = (url: string) => ({ projects: { waiting: [{ id: 'p1', kind: 'pullRequest', title: 'PR', url }] } })
    const alert = { trulyNeedsYou: [need('pull-request:P1', 'pr_alert', 5)] }
    await render(alert, waiting('https://github.com/o/r/pull/1'))
    expect(container.querySelector<HTMLAnchorElement>('.briefing-card a')!.href).toBe('https://github.com/o/r/pull/1')
    await render(alert, waiting('javascript:alert(1)'))
    expect(container.querySelector('.briefing-card a')).toBeNull()
  })

  it.each([['en', 390], ['ru', 390], ['en', 1440], ['ru', 1440]] as const)('fits the window in %s at %i px', async (lang, width) => {
    setLanguage(lang)
    setViewport(width)
    await render({ trulyNeedsYou: [need('VeryLongTitleWithoutSpaces'.repeat(12), 'plan_gate', 3, { chatID: 'c', runID, digest: 'd', workerRoleID: 'autonomy-backlog-worker-offline', actions: ['approve_plan', 'dismiss_plan'] })], shipped: [guide] })
    const grid = getComputedStyle(container.querySelector('.briefing-grid')!), item = getComputedStyle(container.querySelector('.briefing-card')!)
    expect(grid.gridTemplateColumns).toBe(width === 390 ? 'minmax(0, 1fr)' : 'repeat(2, minmax(0, 1fr))')
    expect([grid.minWidth, grid.maxWidth, item.minWidth, item.maxWidth, item.overflowWrap]).toEqual(['0', '100%', '0', '100%', 'anywhere'])
    expect(getComputedStyle(container.querySelector('.briefing-card .attention-card-actions')!).flexWrap).toBe('wrap')
    if (width !== 390) return
    const targets = [...container.querySelectorAll('.assistant-briefing button')]
    expect(targets.length).toBeGreaterThan(5)
    for (const target of targets) {
      const { minHeight, height } = getComputedStyle(target)
      expect(Math.max(parseFloat(minHeight) || 0, parseFloat(height) || 0), target.textContent ?? '').toBeGreaterThanOrEqual(40)
    }
  })
})
