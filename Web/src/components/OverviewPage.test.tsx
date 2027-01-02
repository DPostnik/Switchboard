// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { readFileSync } from 'node:fs'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteBacklogCard, RemoteBacklogItem, RemoteChat, RemoteCommand, RemoteDevice, RemoteHandoffPlan, RemoteOverviewCard, RemoteOverviewCardBody, RemoteProject, RemoteVerificationTrain } from '../protocol/types'
import { chatReferenceLink } from '../protocol/links'
import { creationKey } from '../protocol/receipts'
import { Engine } from '../sync/engine'
import { ChatView } from './ChatView'
import { armDelay } from './DecisionsModal'
import { backlogReasonText, trainStateText } from './OverviewCards'
import { formatHostLoadText, OverviewPage } from './OverviewPage'
import { readNewChatDraft, writeNewChatDraft } from './storage'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const [d1, d2] = ['1'.repeat(64), '2'.repeat(64)]

/** Opens the page of one tile of the Overview in `container`. */
const openTile = (container: HTMLElement, category: string) => act(async () => container.querySelector<HTMLButtonElement>(`:is(.overview-tile, .overview-page-link).tone-${category}`)!.click())
const tileCount = (container: HTMLElement, category: string) => container.querySelector(`.overview-tile.tone-${category} .overview-tile-count, .overview-page-link.tone-${category} .attention-count`)?.textContent

describe('actions of a project card', () => {
  let stored: Map<string, RemoteCommand>, card: RemoteOverviewCard, engine: Engine, root: Root, container: HTMLElement

  const render = () => act(async () => {
    const state = { ...engine.getState(), macs: new Map([[deviceID, null]]) }
    root.render(<OverviewPage engine={engine} state={state} device={state.devices[0]} onOpen={() => {}} />)
  })
  const refresh = async (status?: string) => {
    if (status) for (const [id, command] of stored) if (command.status === 'pending') stored.set(id, { ...command, status })
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await render()
  }
  const press = async (label: string) => {
    await act(async () => [...container.querySelectorAll('button')].find((button) => button.textContent === label)!.click())
    await render()
  }
  const field = () => container.querySelector('textarea')
  const type = (text: string) => act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field(), text)
    field()!.dispatchEvent(new Event('input', { bubbles: true }))
  })
  const digests = () => [...stored.values()].map((command) => (JSON.parse(command.text) as { digest: string }).digest)

  beforeEach(async () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    stored = new Map()
    card = { id: 'R-1', kind: 'reply', title: 'Reply', digest: d1, actions: [{ id: 'send', label: 'Reply now', input: { type: 'text', required: true } }] }
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
    Object.assign(engine.api, {
      checkRealtimeSchema: async () => {},
      devices: async (): Promise<RemoteDevice[]> => [{ id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
        snapshot: { version: 1, projects: [{ id: project, name: 'p', overview: { cards: [card], routines: [] } }], chats: [] } }],
      webChats: async () => ({}),
      commands: async () => [...stored.values()],
      command: async (id: string) => stored.get(id) ?? null,
      submit: async (command: RemoteCommand) => { stored.set(command.id, command) },
    })
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
    await refresh()
    await openTile(container, 'questions')
    await press('Reply now')
    await type('My answer')
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('keeps the refusal and the typed text when the card changes, and retries with the new version', async () => {
    await press('Reply now')
    expect(digests()).toEqual([d1])
    expect(field()?.value).toBe('My answer')
    expect(container.textContent).toContain(s('cardSending'))

    card = { ...card, digest: d2 }
    await refresh()
    expect(container.textContent).toContain(s('cardSending'))
    await refresh('rejected')
    expect(container.textContent).toContain(s('cardRefused'))
    expect(field()?.value).toBe('My answer')

    await press('Reply now')
    expect(digests()).toEqual([d1, d2])
    await refresh('submitted')
    expect(field()).toBeNull()
    expect(container.textContent).not.toContain(s('cardRefused'))
  })

  it('sends the version the user opened when the card changed before the first try', async () => {
    card = { ...card, digest: d2 }
    await refresh()
    await press('Reply now')
    expect(digests()).toEqual([d1])
  })

  it('closes the form when the card gets a running action', async () => {
    await press('Reply now')
    card = { ...card, run: { id: 'run', state: 'running', label: 'Reply now' } }
    await refresh()
    card = { ...card, run: null }
    await refresh('submitted')
    expect(field()).toBeNull()
  })
})

describe('autonomy events', () => {
  let root: Root, container: HTMLElement
  const other = '44444444-4444-4444-8444-444444444444'
  const at = '2026-12-27T10:00:00Z'
  const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project, other], snapshot: { version: 1, chats: [
    { id: 'listed', project, title: 'Listed chat', running: false, messages: [], approvals: [] }], projects: [
    { id: project, name: 'First', waiting: [{ id: 'e1', kind: 'autonomyEvent', title: 'Plan stopped', detail: 'The step failed.', state: 'critical', chat: 'listed' }],
      autonomyEvents: [{ id: 'e1', kind: 'userDecision', tone: 'critical', title: 'Plan stopped', chatID: 'listed', needsAttention: true, occurrences: 3, at },
        { id: 'e3', kind: 'queueBlocked', tone: 'warning', title: 'Settled', chatID: 'listed', needsAttention: true, resolved: true, occurrences: 3, at: '2026-12-27T11:00:00Z' }] },
    { id: other, name: 'Second', autonomyEvents: [{ id: 'e2', kind: 'digest', tone: 'success', title: 'Work finished', chatID: 'gone', needsAttention: false, occurrences: 3, at }] },
  ] } }
  const opened: string[] = []
  const cards = () => [...container.querySelectorAll('.item-card')]

  beforeEach(async () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    opened.length = 0
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
    const engine = new Engine({} as SupabaseClient, owner)
    await act(async () => root.render(<OverviewPage engine={engine} state={engine.getState()} device={device} onOpen={(chat) => opened.push(chat)} />))
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('counts an open event among what needs attention and opens its chat beside the page', async () => {
    expect(tileCount(container, 'attention')).toBe('1')
    await openTile(container, 'attention')
    expect(cards()).toHaveLength(1)
    expect(cards()[0]!.textContent).toContain('Plan stopped')
    expect(cards()[0]!.textContent).toContain('The step failed.')
    expect(cards()[0]!.querySelector('.item-chip')?.textContent).toBe(s('autonomyToneCritical'))
    await act(async () => cards()[0]!.querySelector('button')!.click())
    const aside = container.querySelector('aside.overview-coordinator')!
    expect(aside.querySelector('.toolbar-title')?.textContent).toBe('Listed chat')
    expect(cards()).toHaveLength(1)
    await act(async () => [...aside.querySelectorAll('button')].find((button) => button.textContent === s('expandChat'))!.click())
    expect(opened).toEqual(['listed'])
    await act(async () => aside.querySelector<HTMLButtonElement>('.overview-back')!.click())
    expect(container.querySelector('aside .toolbar-title')?.textContent).toBe(s('coordinator'))
  })

  it('shows the settled events of the selected project and no button for a chat that cannot open', async () => {
    await openTile(container, 'done')
    // The finished chat has no date here, so it comes last; the open event and the settled trouble are not finished work.
    expect(cards().map((card) => card.getAttribute('aria-label'))).toEqual(['Work finished', 'Listed chat'])
    expect(cards()[0]!.textContent).toContain('seen 3 times')
    expect(cards()[0]!.querySelector('button:not(.copy-chat-link)')).toBeNull()
    await act(async () => container.querySelector<HTMLButtonElement>('.overview-back')!.click())
    await act(async () => container.querySelector<HTMLButtonElement>('.toolbar .select-trigger')!.click())
    await act(async () => [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')].find((item) => item.textContent === 'Second')!.click())
    await openTile(container, 'done')
    expect(cards().map((card) => card.getAttribute('aria-label'))).toEqual(['Work finished'])
  })
})

describe('auto-ready section and wakeupAudit chat links', () => {
  let root: Root, container: HTMLElement, stored: Map<string, RemoteCommand>, opened: string[]
  const at = '2026-12-27T11:00:00Z'
  const cards = () => [...container.querySelectorAll('.item-card')]

  const mountWith = async (device: RemoteDevice) => {
    const engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
    Object.assign(engine.api, {
      checkRealtimeSchema: async () => {},
      devices: async () => [device],
      webChats: async () => ({}),
      commands: async () => [...stored.values()],
      command: async (id: string) => stored.get(id) ?? null,
      submit: async (command: RemoteCommand) => { stored.set(command.id, command) },
    })
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    const state = { ...engine.getState(), macs: new Map([[deviceID, null]]) }
    await act(async () => root.render(<OverviewPage engine={engine} state={state} device={device} onOpen={(chat) => opened.push(chat)} />))
  }

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    stored = new Map()
    opened = []
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('hides Auto-ready when empty, cancels an item in 1 click, and opens a linked wakeupAudit chat without listing it in chat sections', async () => {
    const emptyDevice: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, chats: [], projects: [{ id: project, name: 'Shop' }] },
    }
    await mountWith(emptyDevice)
    expect(container.querySelector('.overview-tile, .overview-page-link')).toBeNull()

    const populatedDevice: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: '', revision: 2, projects: [project],
      snapshot: {
        version: 1,
        chats: [
          { id: 'audit-1', project, title: 'Wakeup audit', running: false, wakeupAudit: true, messages: [], approvals: [] },
        ],
        projects: [{
          id: project, name: 'Shop',
          autoReadyItems: [{ id: 'item-key-1', title: 'Tidy button padding', summary: 'Adjust 2 files', state: 'running', canCancel: true, at }],
          autonomyEvents: [{ id: 'ev-1', kind: 'digest', tone: 'info', title: 'Wakeup checked', chatID: 'audit-1', canRestoreChat: true, needsAttention: false, occurrences: 1, at }],
        }],
      },
    }
    await mountWith(populatedDevice)

    // The audit chat is no card of its own, yet it opens from its autonomy event.
    expect([tileCount(container, 'done'), tileCount(container, 'working')]).toEqual(['1', '1'])
    await openTile(container, 'done')
    await act(async () => cards()[0]!.querySelector('button')!.click())
    expect(container.querySelector('aside .toolbar-title')?.textContent).toBe('Wakeup audit')

    // The auto-ready card submits cancel_auto_ready on 1-click Cancel.
    await act(async () => container.querySelector<HTMLButtonElement>('.overview-back')!.click())
    await openTile(container, 'working')
    const autoCard = cards()[0]!
    expect(autoCard.textContent).toContain('Tidy button padding')
    expect(autoCard.textContent).toContain(s('autoReadyRunning'))
    const cancelBtn = [...autoCard.querySelectorAll<HTMLButtonElement>('button')].find((b) => b.textContent === s('autoReadyCancel'))!
    await act(async () => cancelBtn.click())
    const sent = [...stored.values()]
    expect(sent).toHaveLength(1)
    expect(sent[0]!.kind).toBe('control')
    expect(sent[0]!.chat).toBe('auto-ready:item-key-1')
    expect(JSON.parse(sent[0]!.text)).toEqual({ action: 'cancel_auto_ready', itemKey: 'item-key-1' })
  })

  it('lists the operational events of a cached snapshot neither as done nor as something to decide', async () => {
    const event = (id: string, kind: string) => ({ id, kind, tone: 'warning', title: id, needsAttention: true, occurrences: 1, at })
    const events = [event('stopped', 'queueBlocked'), event('failed', 'routineFailed'), event('breaker', 'breakerOpened'), event('asked', 'userDecision')]
    await mountWith({ id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project], snapshot: { version: 1, chats: [], projects: [{
      id: project, name: 'Shop', autonomyEvents: events, waiting: events.map(({ id, title }) => ({ id, kind: 'autonomyEvent', title, state: 'warning' })),
    }] } })
    expect([tileCount(container, 'attention'), tileCount(container, 'done')]).toEqual(['1', undefined])
    await openTile(container, 'attention')
    expect(cards()).toHaveLength(1)
    expect(cards()[0]!.textContent).toContain('asked')
  })

  it('names what a release asks for and keeps the tone for other kinds', async () => {
    const event = (id: string, kind: string) => ({ id, kind, tone: 'warning', title: id, needsAttention: true, occurrences: 1, at })
    const events = [event('look', 'manualLiveRequired'), event('failed', 'batchFailure'), event('asked', 'userDecision'), event('later', 'kindOfTomorrow')]
    const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project], snapshot: { version: 1, chats: [], projects: [{
      id: project, name: 'Shop', autonomyEvents: [...events, { ...event('old', 'batchFailure'), needsAttention: false, resolved: true }], waiting: events.map(({ id, title }) => ({ id, kind: 'autonomyEvent', title, state: 'warning' })),
    }] } }
    const chips = () => cards().map((card) => card.querySelector('.item-chip')?.textContent)
    await mountWith(device)
    expect([tileCount(container, 'attention'), tileCount(container, 'done')]).toEqual(['4', undefined])
    await openTile(container, 'attention')
    expect(chips()).toEqual(['Check required', 'Release failed', 'Warning', 'Warning'])
    await act(async () => setLanguage('ru'))
    await mountWith(device)
    expect(chips()).toEqual(['Нужна проверка', 'Сбой выпуска', 'Внимание', 'Внимание'])
  })

  it('dismisses deliverables one by one or all at once instead of offering their chat', async () => {
    const event = (id: string, kind = 'deliverables') => ({ id, kind, tone: 'success', title: id, chatID: 'gone', canRestoreChat: true, needsAttention: false, occurrences: 1, at })
    const deviceWith = (...events: ReturnType<typeof event>[]): RemoteDevice => ({
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, chats: [], projects: [{ id: project, name: 'Shop', autonomyEvents: events }] },
    })
    const labels = () => [...container.querySelectorAll('.attention-page button:not(.copy-chat-link)')].map((button) => button.textContent)
    const click = (label: string) => act(async () => [...container.querySelectorAll('button')].find((button) => button.textContent === label)!.click())
    const sent = () => [...stored.values()].map((command) => [command.kind, command.chat, JSON.parse(command.text)])

    await mountWith(deviceWith(event('d-1'), event('other', 'digest')))
    await openTile(container, 'done')
    expect(labels()).toEqual([s('dismiss'), s('openChat')])
    await click(s('dismiss'))
    expect(sent()).toEqual([['control', 'autonomy-event:d-1', { action: 'dismiss_autonomy_event', eventID: 'd-1' }]])

    stored.clear()
    await mountWith(deviceWith(event('d-2'), event('d-3')))
    expect(labels()).toEqual([s('deliverablesClearAll'), s('dismiss'), s('dismiss')])
    await click(s('deliverablesClearAll'))
    expect(sent()).toEqual([['control', 'autonomy-event:all-deliverables', { action: 'dismiss_autonomy_event', eventID: 'all-deliverables' }]])
  })
})

describe('decisions and the coordinator', () => {
  let root: Root, container: HTMLElement, engine: Engine, stored: Map<string, RemoteCommand>
  const setViewport = (width: number) => (window as unknown as { happyDOM: { setViewport(size: { width: number; height: number }): void } }).happyDOM.setViewport({ width, height: 800 })
  const coordinator: RemoteChat = { id: 'coordinator', project, title: 'Overview Coordinator', coordinator: true, running: false, messages: [], approvals: [], state: { section: 'done' } }
  const failed = (id: string, title: string): RemoteChat => ({ id, project, title, running: false, messages: [], approvals: [], state: { section: 'waiting', reason: 'failed' } })
  const deviceWith = (chats: RemoteChat[]): RemoteDevice => ({ id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
    snapshot: { version: 1, chats, projects: [{ id: project, name: 'Shop', waiting: [{ id: 'n', kind: 'notice', title: 'Only a notice' }] }] } })
  const render = (chats: RemoteChat[]) => act(async () => {
    root.render(<OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map([[deviceID, null]]) }} device={deviceWith(chats)} onOpen={() => {}} />)
  })
  const button = (scope: ParentNode, label: string) => [...scope.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label)!
  const dialog = () => document.querySelector<HTMLElement>('[role="dialog"]')!
  const typeInto = (field: HTMLTextAreaElement, text: string) => act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field, text)
    field.dispatchEvent(new Event('input', { bubbles: true }))
  })

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    setViewport(1280)
    stored = new Map()
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
    Object.assign(engine.api, { submit: async (command: RemoteCommand) => { stored.set(command.id, command) }, command: async (id: string) => stored.get(id) ?? null })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setViewport(1024); vi.useRealTimers() })

  it('shows one decision at a time, skips, and moves on when a decision is resolved elsewhere', async () => {
    vi.useFakeTimers()
    const [a, b, c] = [failed('a', 'First'), failed('b', 'Second'), failed('c', 'Third')]
    const rest = Array.from({ length: 5 }, (_, index) => failed(`r${index}`, `Rest ${index}`))
    await render([a, b, c, ...rest])
    expect(tileCount(container, 'attention')).toBe('8')
    await openTile(container, 'attention')
    expect(container.querySelector('.item-card')).toBeNull()
    await act(async () => button(container, s('reviewStart')).click())
    const title = () => dialog().querySelector('.decision-title')?.textContent
    expect([title(), dialog().getAttribute('aria-label')]).toEqual(['First', 'Needs attention: 1 of 8'])

    await act(async () => vi.advanceTimersByTime(armDelay))
    expect(dialog().querySelector('.decision-actions')!.hasAttribute('inert')).toBe(false)
    await render([b, c, ...rest])
    expect([title(), dialog().getAttribute('aria-label')]).toEqual(['Second', 'Needs attention: 2 of 8'])
    // A tap meant for the first decision must not reach the second.
    expect(dialog().querySelector('.decision-actions')!.hasAttribute('inert')).toBe(true)

    await act(async () => button(dialog(), s('skip')).click())
    expect(title()).toBe('Third')
    const press = (key: string, target: EventTarget = document.body) => act(async () => { target.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true })) })
    await press('ArrowLeft')
    expect(title()).toBe('Second')
    await press('ArrowRight', dialog().appendChild(document.createElement('textarea')))
    expect(title()).toBe('Second')
    for (let step = 0; step < 7; step += 1) await press('ArrowRight')
    expect(dialog().textContent).toContain('Still waiting: 7')
  })

  it('discusses a decision in a new chat of its project, with the source of the task and the unsent text of the user', async () => {
    const discussed: string[] = [], fetched: string[] = []
    const detail = { project, item: 'one', sourceText: 'The whole task', section: 'Later', file: 'docs/backlog.md', predictedFiles: ['a.swift', 'b.swift'], protectedFiles: ['b.swift'] }
    Object.assign(engine, { fetchBacklogDetail: async (_: string, __: string, item: string) => { fetched.push(item); return detail } })
    const base = deviceWith([coordinator])
    const device: RemoteDevice = { ...base, snapshot: { ...base.snapshot, projects: [{ id: project, name: 'Shop', canUseWeb: true, backlogCards: [decision('one', { detail: 'Short text' })] }] } }
    writeNewChatDraft(creationKey(deviceID, project), 'My unsent text')
    await act(async () => root.render(
      <OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map([[deviceID, null]]) }} device={device} onOpen={() => {}} onNewChat={(id) => discussed.push(id)} />))
    await openTile(container, 'decisions')
    expect(fetched).toEqual([])
    await act(async () => button(container, s('answerCard')).click())
    expect(fetched).toEqual(['one'])
    const source = dialog().querySelector('.backlog-source')!
    expect(source.textContent).toContain('The whole task')
    expect(source.textContent).toContain('docs/backlog.md · Later')
    expect([...source.querySelectorAll('li')].map((item) => [item.firstChild?.textContent, item.classList.contains('protected')])).toEqual([['a.swift', false], ['b.swift', true]])

    await act(async () => button(dialog(), s('discussInNewChat')).click())
    expect(document.querySelector('[role="dialog"]')).toBeNull()
    expect(discussed).toEqual([project])
    const draft = readNewChatDraft(creationKey(deviceID, project))
    for (const part of ['My unsent text', 'one', 'Shop', 'Short text', 'The whole task', 'a.swift']) expect(draft).toContain(part)
    expect(stored.size).toBe(0)
  })

  it.each(['en', 'ru'] as const)('opens a decision without questions to read its whole text before an answer in %s', async (lang) => {
    setLanguage(lang)
    Object.assign(engine, { fetchBacklogDetail: async (_: string, __: string, item: string) => ({ project, item, sourceText: `The whole task ${item}` }) })
    const plain = { questions: [], batch: null, actions: ['approve', 'postpone', 'close'] }
    await renderBacklog(decision('one', plain), decision('two', { ...plain, detail: 'Short text' }), decision('asks'))
    await openTile(container, 'decisions')
    const cards = [...container.querySelectorAll('.item-card')]
    const label = lang === 'ru' ? 'Читать полностью' : 'Read in full'
    expect(cards.map((card) => [...card.querySelectorAll('button')].filter((value) => value.textContent === label).length)).toEqual([1, 1, 0])
    await act(async () => button(cards[1]!, label).click())
    expect(dialog().querySelector('.decision-title')!.textContent).toBe('two')
    expect(dialog().querySelector('.decision-detail')!.textContent).toBe('Short text')
    expect(dialog().querySelector('.backlog-source')!.textContent).toContain('The whole task two')
    for (const action of ['backlogApprove', 'backlogPostpone', 'backlogClose'] as const) expect(button(dialog(), s(action)).disabled).toBe(false)
    expect(dialog().textContent).not.toContain(label)
    expect(controls()).toEqual([])
  })

  it('says when the source of a decision cannot be loaded and hides a failure', async () => {
    Object.assign(engine, { fetchBacklogDetail: async () => { throw new Error('mac_offline') } })
    await renderBacklog(decision('one'), decision('incident:1', { category: 'attention', questions: [], batch: null, actions: ['dismiss'] }))
    await openTile(container, 'decisions')
    await act(async () => button(container, s('answerCard')).click())
    expect(dialog().textContent).toContain(s('backlogSourceFailed'))
    await act(async () => button(dialog(), s('close')).click())
    await act(async () => container.querySelector<HTMLButtonElement>('.overview-back')!.click())
    await openTile(container, 'attention')
    await act(async () => button(container, 'Hide').click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'incident:1', cardAction: 'dismiss', digest: 'v1' }])
  })

  it('puts the coordinator beside Overview on a wide window and behind a switch on a narrow one', async () => {
    await render([coordinator])
    expect(container.querySelector('aside.overview-coordinator')!.textContent).toContain('Overview Coordinator')
    await act(async () => button(container.querySelector('aside')!, s('hidePanel')).click())
    expect(container.querySelector('aside.overview-coordinator')).toBeNull()
    act(() => root.unmount())
    root = createRoot(container)
    await render([coordinator])
    expect(container.querySelector('aside.overview-coordinator')).toBeNull()
    await act(async () => button(container.querySelector('.toolbar')!, s('coordinator')).click())
    expect(container.querySelector('aside.overview-coordinator')).not.toBeNull()

    act(() => root.unmount())
    root = createRoot(container)
    setViewport(390)
    await render([coordinator])
    expect(container.querySelector('.overview-coordinator')).toBeNull()
    await typeInto(container.querySelector<HTMLTextAreaElement>('.overview-ask textarea')!, 'What is next?')
    await act(async () => button(container.querySelector('.overview-ask')!, s('send')).click())
    expect([...stored.values()].map((command) => command.chat)).toEqual(['coordinator'])
    expect(container.querySelector('.overview-coordinator .chat')).not.toBeNull()
    expect(container.querySelector('.attention-page')).toBeNull()
  })

  it('shows a hint when there is no coordinator chat', async () => {
    await render([])
    expect(container.querySelector('.overview-coordinator')!.textContent).toContain(s('coordinatorMissing'))
  })

  const decision = (id: string, extra: Partial<RemoteBacklogCard> = {}): RemoteBacklogCard => ({
    id, category: 'decisions', tag: 'Needs a decision', title: id, chips: [], digest: 'v1', actions: ['approve', 'postpone'], batch: true,
    questions: [{ question: 'Which way?', options: ['A', 'B'], recommended: 1 }], ...extra,
  })
  const renderBacklog = (...backlogCards: RemoteBacklogCard[]) => act(async () => {
    const device: RemoteDevice = { ...deviceWith([coordinator]), snapshot: { version: 1, chats: [coordinator], projects: [{ id: project, name: 'Shop', backlogCards }] } }
    root.render(<OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map([[deviceID, null]]), commands: [...stored.values()] }} device={device} onOpen={() => {}} />)
  })
  const controls = () => [...stored.values()].map((command) => JSON.parse(command.text) as Record<string, unknown>)

  it('answers a backlog decision with the chosen option, the version on screen and the own words', async () => {
    vi.useFakeTimers()
    await renderBacklog(decision('one'))
    await openTile(container, 'decisions')
    expect(container.querySelector('.item-recommendation')?.textContent).toContain('B')
    await act(async () => button(container, s('answerCard')).click())
    const radios = () => [...dialog().querySelectorAll<HTMLInputElement>('input[type="radio"]')]
    expect(radios().map((radio) => radio.checked)).toEqual([false, true])
    const enter = () => act(async () => { document.body.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true })) })
    await enter()
    expect(controls()).toEqual([])
    await act(async () => vi.advanceTimersByTime(armDelay))
    await act(async () => radios()[0]!.click())
    await typeInto(dialog().querySelector('.decision-actions textarea')!, 'and C')
    await enter()
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'one', cardAction: 'approve', digest: 'v1', answers: [0], input: 'and C' }])
    // A new version of the card is a new question, with nothing kept from the old one.
    await renderBacklog(decision('one', { digest: 'v2' }))
    expect(radios().map((radio) => radio.checked)).toEqual([false, true])
    expect(button(dialog(), s('backlogApprove')).disabled).toBe(false)
  })

  it('names the button after an answer that settles the item, and closes an item without an answer', async () => {
    const questions = [{ question: 'What now?', options: ['Do it', 'Close as duplicate', 'Defer', 'Waiting external'], recommended: 0, outcomes: ['ready', 'close', 'defer', 'waiting'] }]
    await renderBacklog(decision('one', { questions, actions: ['approve', 'postpone', 'close'] }))
    await openTile(container, 'decisions')
    await act(async () => button(container, s('answerCard')).click())
    const main = () => dialog().querySelector<HTMLButtonElement>('[data-answer]')!
    const pick = (index: number) => act(async () => dialog().querySelectorAll<HTMLInputElement>('input[type="radio"]')[index]!.click())
    expect(main().textContent).toBe(s('backlogApprove'))
    for (const [index, label] of [[1, 'backlogClose'], [2, 'backlogPostpone'], [3, 'backlogWaitingExternal']] as const) {
      await pick(index)
      expect(main().textContent).toBe(s(label))
    }
    await pick(0)
    await act(async () => button(dialog(), s('backlogClose')).click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'one', cardAction: 'close', digest: 'v1' }])
  })

  it('offers to groom an item again when its files could not be read', async () => {
    await renderBacklog(decision('one', { questions: [], batch: null, actions: ['approve', 'regroom', 'postpone', 'close'], reasonCode: 'needs_code_context_missing_files' }))
    await openTile(container, 'decisions')
    expect(container.querySelector('.backlog-reason')?.textContent).toBe(s('backlogReasonMissingFiles'))
    for (const key of ['backlogApprove', 'backlogPostpone', 'backlogClose'] as const) expect(button(container, s(key)).disabled).toBe(false)
    await act(async () => button(container, s('backlogRegroom')).click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'one', cardAction: 'regroom', digest: 'v1' }])
  })

  it('dismisses an incident card, with or without a plan to resume', async () => {
    const incident = decision('incident:1', { questions: [], batch: null, digest: 'detected', actions: ['resume', 'dismiss'] })
    await renderBacklog(incident)
    await openTile(container, 'decisions')
    expect(button(container, s('backlogResume')).classList.contains('primary')).toBe(true)
    await renderBacklog({ ...incident, actions: ['dismiss'] })
    const dismiss = button(container, s('backlogDismiss'))
    expect(dismiss.classList.contains('primary')).toBe(false)
    await act(async () => dismiss.click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'incident:1', cardAction: 'dismiss', digest: 'detected' }])
  })

  it('shows the texts of the Mac in the language of the page and marks a warning', async () => {
    await renderBacklog(decision('branch', { category: 'merge', tag: 'Не проверено', warns: true, detail: 'Сам', questions: [], chips: ['b'], texts: { en: { tag: 'Unverified', detail: 'Yourself' } } }))
    await openTile(container, 'merge')
    expect(container.querySelector('.item-chip.warning')?.textContent).toBe('Unverified')
    const text = container.querySelector('.item-card')!.textContent
    expect(text).toContain('Yourself')
    expect(text).toContain('branch')
    expect(text).not.toContain('Сам')
  })

  it('accepts together only what is safe to, and offers no merge of a branch', async () => {
    const plain = { questions: [], batch: null }
    await renderBacklog(decision('a'), decision('b'), ...Array.from({ length: 6 }, (_, index) => decision(`p${index}`, plain)))
    await openTile(container, 'decisions')
    await act(async () => button(container, 'Accept 2').click())
    expect(controls().map(({ card, answers }) => [card, answers])).toEqual([['a', [1]], ['b', [1]]])

    stored.clear()
    act(() => root.unmount())
    root = createRoot(container)
    await renderBacklog(decision('branch', { ...plain, category: 'merge', actions: ['deliver', 'retryPublish'], confirmation: { title: 'Merge it?', message: 'Pushes nothing.', button: 'Merge branch' } }))
    await openTile(container, 'merge')
    expect(container.querySelector('.item-card')!.textContent).toContain('branch')
    expect(container.querySelectorAll('.item-card button')).toHaveLength(0)
  })

  const longPath = 'Sources/AppUI/' + 'VeryLongPathWithoutSpaces'.repeat(12) + '.swift'
  const yellowFiles = [longPath, 'b.swift', 'c.swift', 'd.swift', 'e.swift', 'f.swift']
  const run = (id: string, extra: Partial<RemoteBacklogCard>): RemoteBacklogCard => decision(id, { questions: [], batch: null, actions: [], ...extra })

  it.each([['en', 390], ['ru', 390], ['en', 1440], ['ru', 1440]] as const)('shows a yellow branch with its reason, files and diff in %s at %i px', async (lang, width) => {
    const style = document.head.appendChild(document.createElement('style'))
    style.textContent = readFileSync('src/styles.css', 'utf8')
    setLanguage(lang)
    setViewport(width)
    const yellow = run('run-ready:y', { category: 'merge', tag: 'Verified', actions: ['deliver'], reasonCode: 'yellowProtectedPaths', matchedFiles: yellowFiles, diffURL: 'https://github.com/o/r/compare/main...b' })
    await renderBacklog(yellow, run('run-ready:bad', { category: 'merge', matchedFiles: ['x'], diffURL: 'javascript:alert(1)' }))
    await openTile(container, 'merge')
    const files = (parent: Element) => [...parent.querySelectorAll('.backlog-files li')].map((item) => item.textContent)
    const cards = [...container.querySelectorAll('.item-card')]
    expect(files(cards[0]!)).toEqual([...yellowFiles.slice(0, 4), '+2'])
    expect(files(cards[1]!)).toEqual(['x'])
    expect(cards[1]!.querySelector('a')).toBeNull()
    const list = cards[0]!.querySelector('.backlog-files')!
    expect(getComputedStyle(list.querySelector('li')!).overflowWrap).toBe('anywhere')
    expect([getComputedStyle(list).maxWidth, getComputedStyle(list).minWidth]).toEqual(['100%', '0'])

    // The review lists every file.
    await act(async () => button(cards[0]!, '+2').click())
    expect(files(dialog())).toEqual(yellowFiles)
    expect(dialog().textContent).toContain(lang === 'ru' ? 'только после твоего решения' : 'only after your decision')
    const link = dialog().querySelector<HTMLAnchorElement>('.overview-link')!
    expect([link.href, link.textContent]).toEqual([yellow.diffURL, `${lang === 'ru' ? 'Посмотреть diff' : 'View diff'} · github.com`])
    style.remove()
  })

  it.each([
    ['en', 'Run via Coordinator', ['The task changes protected files', 'The agent changed protected files', 'The accepted branch conflicts with the new base branch']],
    ['ru', 'Запустить через координатора', ['Задача меняет защищённые файлы', 'Агент изменил защищённые файлы', 'Принятая ветка конфликтует с новой основной веткой']],
  ] as const)('hands a calm stopped card to the coordinator in one click in %s', async (lang, label, reasons) => {
    setLanguage(lang)
    setViewport(390)
    const codes = ['protectedPathsPredicted', 'protectedPathViolation', 'rebaseConflict']
    await renderBacklog(...codes.map((reasonCode) => run(`run-stopped:${reasonCode}`, { category: 'attention', digest: reasonCode, actions: ['coordinator'], secondaryActions: ['discard'], reasonCode, matchedFiles: ['Package.swift'] })))
    await openTile(container, 'attention')
    const cards = [...container.querySelectorAll('.item-card')]
    expect(cards.map((card) => card.querySelector('.backlog-reason')?.textContent)).toEqual(reasons)
    expect(container.querySelector('.item-chip.warning, .attention-error')).toBeNull()
    for (const [index, card] of cards.entries()) {
      stored.clear()
      await act(async () => button(card, label).click())
      expect(controls()).toEqual([{ action: 'backlog_action', card: `run-stopped:${codes[index]}`, cardAction: 'coordinator', digest: codes[index] }])
    }
  })

  it.each([['en', 390], ['ru', 390], ['en', 1440], ['ru', 1440]] as const)('marks a repair of the app and keeps its card in shape in %s at %i px', async (lang, width) => {
    const style = document.head.appendChild(document.createElement('style'))
    style.textContent = readFileSync('src/styles.css', 'utf8')
    setLanguage(lang)
    setViewport(width)
    const badge = lang === 'ru' ? 'Самолечение' : 'Self-healing', repair = { sourceCode: 'self_healing', warns: true, chips: ['switchboard/' + 'x'.repeat(200)] }
    await renderBacklog(
      run('run-ready:y', { ...repair, category: 'merge', actions: ['deliver'], reasonCode: 'yellowProtectedPaths', matchedFiles: ['b.swift'] }),
      run('run-ready:plain', { category: 'merge', actions: ['deliver'], sourceCode: 'from_a_newer_mac' }),
      run('run-stopped:r', { ...repair, category: 'attention', actions: ['coordinator'], secondaryActions: ['discard'], reasonCode: 'protectedPathViolation', matchedFiles: ['AGENTS.md'] }),
    )
    for (const category of ['merge', 'attention'] as const) {
      stored.clear()
      await openTile(container, category)
      const cards = [...container.querySelectorAll('.item-card')], chip = cards[0]!.querySelector('.item-chips > .self-healing')!
      expect(cards.map((card) => card.querySelector('.self-healing')?.textContent)).toEqual(category === 'merge' ? [badge, undefined] : [badge])
      expect(chip.classList.contains('warning')).toBe(true)
      // The row wraps and no chip is wider than the card, so a long branch name pushes nothing out.
      expect(getComputedStyle(chip.parentElement!).flexWrap).toBe('wrap')
      for (const one of chip.parentElement!.children) expect([getComputedStyle(one).maxWidth, getComputedStyle(one).minWidth, getComputedStyle(one).overflowWrap]).toEqual(['100%', '0', 'anywhere'])
      if (category === 'attention') {
        await act(async () => button(cards[0]!, s('backlogCoordinator')).click())
        expect(controls()).toEqual([{ action: 'backlog_action', card: 'run-stopped:r', cardAction: 'coordinator', digest: 'v1' }])
      }
      act(() => root.unmount())
      root = createRoot(container)
      await renderBacklog(run('run-stopped:r', { ...repair, category: 'attention', actions: ['coordinator'], reasonCode: 'protectedPathViolation' }))
    }
    style.remove()
  })

  it('gives finished and stuck tasks to one agent, of all projects or of one, and opens its chat', async () => {
    const other = '44444444-4444-4444-8444-44444444444A'
    const triage = (id: string): RemoteChat => ({ id, project: other, title: 'Sort out', running: false, messages: [], approvals: [], state: { section: 'done' } })
    const cards = [run('run-ready:1', { category: 'merge', actions: ['deliver'], secondaryActions: ['discard'] }), run('run-unpushed:1', { category: 'merge', actions: ['retryPublish'] })]
    const show = (autonomy: RemoteProject['autonomy'], chats: RemoteChat[] = []) => act(async () => {
      const device: RemoteDevice = { ...deviceWith([coordinator]), snapshot: { version: 1, chats: [coordinator, ...chats], projects: [
        { id: project, name: 'Shop', autonomy, backlogCards: cards }, { id: other, name: 'Wiki', backlogCards: [run('run-stopped:2', { category: 'attention' }), run('run-active:3', { category: 'working' })] },
      ] } }
      root.render(<OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map([[deviceID, null]]), commands: [...stored.values()] }} device={device} onOpen={() => {}} />)
    })
    const autonomy = { enabled: true, breakerOpen: false, watchdogStatus: 'current', watchdogCanInstall: false }
    const bar = () => container.querySelector('.autonomy-handoff')
    // An older Mac does not know the command.
    await show(undefined)
    await openTile(container, 'merge')
    expect(bar()).toBeNull()
    await show(autonomy)
    expect(bar()!.textContent).toContain('Finished and stuck tasks: 3')
    await act(async () => button(bar()!, s('autonomyHandOff')).click())
    const [command] = [...stored.values()]
    expect([command!.chat, JSON.parse(command!.text)]).toEqual(['autonomy-handoff:all', { action: 'hand_off_autonomous_tasks', scope: 'all' }])
    await show(autonomy)
    expect(button(bar()!, s('autonomyHandOff')).disabled).toBe(true)

    // The page opens the new chat as soon as the Mac lists it.
    const created = 'web:' + command!.id
    stored.set(command!.id, { ...command!, status: 'submitted' })
    await show({ ...autonomy, triageChats: { all: created } }, [triage(created)])
    expect(container.querySelector('aside .toolbar-title')?.textContent).toBe('Sort out')
    expect(button(bar()!, s('openChat'))).toBeDefined()
    // Other tasks came: they can be given away again.
    await show(autonomy, [triage(created)])
    expect(button(bar()!, s('autonomyHandOff')).disabled).toBe(false)

    // The page of one project; the Mac spells its ID in upper case.
    act(() => root.unmount())
    root = createRoot(container)
    stored.clear()
    localStorage.setItem('switchboard.overviewProject', other)
    await show({ ...autonomy, triageChats: { [other]: 'gone' } })
    expect(bar()!.textContent).toContain('Finished and stuck tasks: 1')
    await act(async () => button(bar()!, s('autonomyHandOff')).click())
    const [own] = [...stored.values()]
    expect([own!.project, own!.chat]).toEqual([other, 'autonomy-handoff:' + other.toLowerCase()])
    stored.set(own!.id, { ...own!, status: 'rejected' })
    await show(autonomy)
    expect(container.textContent).toContain(s('autonomyHandOffFailed'))
    await show({ ...autonomy, triageChats: { [other]: 'kept' } }, [triage('kept')])
    await act(async () => button(bar()!, s('openChat')).click())
    expect(container.querySelector('aside .toolbar-title')?.textContent).toBe('Sort out')
  })

  it('words a wait for yellow branches and falls back for a code it does not know', async () => {
    await renderBacklog(run('run-active:w', { category: 'working', reasonCode: 'yellowBranchesWaitForUser' }), run('run-active:n', { category: 'working' }))
    await openTile(container, 'working')
    expect([...container.querySelectorAll('.item-card')].map((card) => card.querySelector('.attention-card-meta')?.textContent)).toEqual(['Decide on the finished branches first', undefined])
    for (const [index, lang] of (['ru', 'en'] as const).entries()) {
      setLanguage(lang)
      for (const code of ['from_a_newer_mac', 'constructor', 'toString', '__proto__']) expect(backlogReasonText(code)).toBe(['Другая причина, смотри описание', 'Another reason, see the description'][index])
      for (const code of ['', null, undefined]) expect(backlogReasonText(code)).toBeNull()
    }
  })

  it('shows autonomous run blocker banners, plain-language statuses, 1 primary action + Open chat, and secondary actions in an overflow menu without batch merge', async () => {
    const plain = { questions: [], batch: null }
    const runChat: RemoteChat = { id: 'run-chat-1', project, title: 'Fix tests chat', running: false, messages: [], approvals: [], state: { section: 'done' } }
    const blockedBanner: RemoteBacklogCard = {
      id: `run-blocked:${project}`, category: 'attention', tag: 'Autonomy', warns: true,
      title: 'New backlog tasks do not start', detail: 'Too many finished and stopped branches wait.\nThe checks fail on the base branch itself.',
      chips: [], digest: '', actions: [], ...plain,
    }
    const watchdogNotice: RemoteBacklogCard = {
      id: `run-notice:${project}`, category: 'attention', tag: 'Autonomy', warns: true,
      title: 'Finished branches wait for you', detail: 'The Watchdog is not installed, so finished branches wait for you.',
      chips: [], digest: '', actions: [], ...plain,
    }
    const quarantinedRun: RemoteBacklogCard = {
      id: 'run-stopped:r-1', category: 'attention', tag: 'Stopped', title: 'Fix protected check',
      detail: 'The agent changed protected files.\nThese changes cannot be published automatically.',
      chips: ['Code in checkout', 'switchboard/fix-protected'], digest: 'quarantined:protectedPathViolation',
      actions: ['retry'], secondaryActions: ['discard'], chatID: runChat.id, ...plain,
    }
    const fixableRun: RemoteBacklogCard = {
      id: 'run-stopped:r-2', category: 'attention', tag: 'Stopped', title: 'Repair failing tests',
      detail: 'The checks failed.\nError: UnitTests failed.',
      chips: ['Code in checkout', 'switchboard/repair-tests'], digest: 'quarantined:testsFailed',
      actions: ['fixMerge'], secondaryActions: ['discard'], chatID: runChat.id, ...plain,
    }
    const activeRun: RemoteBacklogCard = {
      id: 'run-active:a-1', category: 'working', tag: 'Checking', title: 'Refine mobile drawer',
      detail: 'Code is written. Running build and tests.',
      chips: ['switchboard/mobile-drawer', 'Publishes by itself'], digest: 'verifying',
      actions: [], secondaryActions: ['stop'], chatID: runChat.id, ...plain,
    }
    const readyA: RemoteBacklogCard = {
      id: 'run-ready:m-1', category: 'merge', tag: 'Verified', title: 'Auto branch A',
      detail: 'Code is written and verified. This branch merges and publishes automatically.',
      chips: ['Publishes by itself', 'switchboard/a'], digest: 'tree-a',
      actions: ['deliver'], secondaryActions: ['discard'],
      confirmation: { title: 'Build and publish?', message: 'Publishes to main.', button: 'Build and publish' }, ...plain,
    }
    const readyB: RemoteBacklogCard = { ...readyA, id: 'run-ready:m-2', title: 'Auto branch B', digest: 'tree-b' }

    await act(async () => {
      const device: RemoteDevice = {
        ...deviceWith([coordinator, runChat]),
        snapshot: { version: 1, chats: [coordinator, runChat], projects: [{ id: project, name: 'Shop', backlogCards: [blockedBanner, watchdogNotice, quarantinedRun, fixableRun, activeRun, readyA, readyB] }] },
      }
      root.render(<OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map([[deviceID, null]]), commands: [...stored.values()] }} device={device} onOpen={() => {}} />)
    })

    // Overview home shows the blocker & Watchdog fallback banners immediately.
    const homeBanners = container.querySelectorAll('.autonomy-banner')
    expect(homeBanners).toHaveLength(2)
    expect(container.textContent).toContain('New backlog tasks do not start')
    expect(container.textContent).toContain('Too many finished and stopped branches wait.')
    expect(container.textContent).toContain('The Watchdog is not installed')

    // Needs attention shows banners above cards, 1 primary action + Open chat + overflow menu (`…`).
    await openTile(container, 'attention')
    expect(container.querySelectorAll('.autonomy-banner')).toHaveLength(2)
    const attentionCards = [...container.querySelectorAll('.item-card')]
    expect(attentionCards).toHaveLength(2)
    expect(attentionCards[0]!.textContent).toContain('The agent changed protected files.')
    expect(attentionCards[0]!.textContent).toContain('Code in checkout')
    expect([...attentionCards[0]!.querySelectorAll('.attention-card-actions > button')].map((b) => b.textContent)).toEqual([s('backlogRetry'), s('openChat')])
    expect([...attentionCards[1]!.querySelectorAll('.attention-card-actions > button')].map((b) => b.textContent)).toEqual([s('backlogFixMerge'), s('openChat')])

    // Triggering primary action sends fixMerge.
    await act(async () => button(attentionCards[1]!, s('backlogFixMerge')).click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'run-stopped:r-2', cardAction: 'fixMerge', digest: 'quarantined:testsFailed' }])

    // Triggering Discard from the `…` overflow menu asks for confirmation first, then sends discard.
    stored.clear()
    await act(async () => button(attentionCards[0]!, s('moreActions')).click())
    const menuItem = [...document.querySelectorAll<HTMLButtonElement>('[role="menuitem"]')].find((el) => el.textContent === s('backlogDiscard'))!
    expect(menuItem).toBeDefined()
    await act(async () => menuItem.click())
    expect(controls()).toEqual([])
    expect(attentionCards[0]!.textContent).toContain(s('backlogDiscardConfirmMessage'))
    await act(async () => button(attentionCards[0]!, s('backlogDiscardConfirmButton')).click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'run-stopped:r-1', cardAction: 'discard', digest: 'quarantined:protectedPathViolation' }])

    // In progress shows the blocker banner, plain-language active run, Open chat, and Stop inside `…` menu.
    stored.clear()
    await act(async () => container.querySelector<HTMLButtonElement>('.overview-back')!.click())
    await openTile(container, 'working')
    expect(container.querySelectorAll('.autonomy-banner')).toHaveLength(1)
    const activeCard = container.querySelector('.item-card')!
    expect(activeCard.textContent).toContain('Code is written. Running build and tests.')
    await act(async () => button(activeCard, s('moreActions')).click())
    const stopItem = [...document.querySelectorAll<HTMLButtonElement>('[role="menuitem"]')].find((el) => el.textContent === s('backlogStop'))!
    await act(async () => stopItem.click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'run-active:a-1', cardAction: 'stop', digest: 'verifying' }])

    // Branches to merge shows Watchdog notice banner and NO batch-merge button.
    await act(async () => container.querySelector<HTMLButtonElement>('.overview-back')!.click())
    await openTile(container, 'merge')
    expect(container.querySelectorAll('.autonomy-banner')).toHaveLength(1)
    expect(container.querySelector('.overview-batch')).toBeNull()
    expect(container.textContent).not.toContain('Deliver all')
  })

  it('keeps Dismiss / Discard usable after fixMerge is submitted without changing card digest', async () => {
    const plain = { chips: [], questions: [] }
    const quarantined: RemoteBacklogCard = {
      id: 'run-stopped:r-takeover', category: 'attention', tag: 'Stopped', title: 'Archived quarantined run',
      detail: 'You took over the work in this checkout.', digest: 'quarantined:userTookOver',
      actions: ['fixMerge'], secondaryActions: ['discard'], chatID: 'archived-chat', canRestoreChat: true, ...plain,
    }
    const device: RemoteDevice = {
      ...deviceWith([coordinator]),
      revision: 1,
      snapshot: { version: 1, chats: [coordinator], projects: [{ id: project, name: 'Shop', backlogCards: [quarantined] }] },
    }
    const renderWith = (nextDevice = device) => act(async () => {
      root.render(<OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map([[deviceID, null]]), commands: [...stored.values()] }} device={nextDevice} onOpen={() => {}} />)
    })

    await renderWith()
    await openTile(container, 'attention')
    const card = () => container.querySelector('.item-card')!

    // Submit fixMerge; the card keeps the same digest (`quarantined:userTookOver`).
    await act(async () => button(card(), s('backlogFixMerge')).click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'run-stopped:r-takeover', cardAction: 'fixMerge', digest: 'quarantined:userTookOver' }])
    // Mark the command as submitted on the Mac and re-render with the same digest.
    for (const [id, cmd] of stored) stored.set(id, { ...cmd, status: 'submitted' })
    await renderWith()

    // Overflow menu (`…`) must remain enabled so the user can still Dismiss / Discard the card.
    stored.clear()
    const moreBtn = button(card(), s('moreActions'))
    expect(moreBtn.disabled).toBe(false)
    await act(async () => moreBtn.click())
    const discardItem = [...document.querySelectorAll<HTMLButtonElement>('[role="menuitem"]')].find((el) => el.textContent === s('backlogDiscard'))!
    expect(discardItem).toBeDefined()
    await act(async () => discardItem.click())
    await act(async () => button(card(), s('backlogDiscardConfirmButton')).click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'run-stopped:r-takeover', cardAction: 'discard', digest: 'quarantined:userTookOver' }])
  })
})

describe('verification trains', () => {
  let root: Root, container: HTMLElement
  const render = (train: RemoteVerificationTrain | null, name = 'Shop') => act(async () => {
    const engine = new Engine({} as SupabaseClient, owner)
    const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, chats: [], projects: [{ id: project, name, verificationTrain: train }] } }
    root.render(<OverviewPage engine={engine} state={engine.getState()} device={device} onOpen={() => {}} />)
  })
  const row = () => container.querySelector('.verification-train-strip > .verification-train-row')
  const chips = () => [...row()!.querySelectorAll('.item-chip')].map((chip) => chip.textContent)

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  it.each([
    ['en', 'Batch: 4 tasks', 'Finding the failing task', 'Failing: 1', 'Previous build restored', 'The current HEAD fails its own checks', 'The base branch fails its checks'],
    ['ru', 'Пачка: 4 задачи', 'Поиск задачи с ошибкой', 'С ошибкой: 1', 'Возвращена прежняя сборка', 'Текущий HEAD не проходит собственные проверки', 'Основная ветка не проходит проверку'],
  ] as const)('shows the batch and its phase in %s', async (lang, batch, isolating, culprits, reverted, head, baseBroken) => {
    setLanguage(lang)
    await render(null)
    expect(container.querySelector('.verification-train-strip')).toBeNull()

    await render({ id: 't', state: 'isolating', taskCount: 4, culpritCount: 1, conflictCount: 0 })
    expect(row()!.querySelector('strong')!.textContent).toBe(batch)
    expect(row()!.textContent).toContain('Shop')
    expect(chips()).toEqual([isolating, culprits])

    await render({ id: 't', state: 'reverted', taskCount: 4 })
    expect(chips()).toEqual([reverted])
    expect(row()!.querySelector('.item-chip.warning')).not.toBeNull()

    await render({ id: 'base-broken', state: 'base_broken', taskCount: 0, baseBroken: true })
    expect(row()!.querySelector('strong')!.textContent).toBe(head)
    expect(chips()).toEqual([baseBroken])

    await render({ id: 't', state: 'from_a_newer_mac', taskCount: 4 })
    expect(chips()).toEqual([s('trainStateUnknown')])
  })

  it('words every known state in both languages and falls back for an unknown one', () => {
    const expected = {
      batch_conflict: ['Не сочетается с пачкой, вернётся в очередь', 'Conflicts with the batch, returns to the queue'],
      base_broken: ['Основная ветка не проходит проверку', 'The base branch fails its checks'],
      reverted: ['Возвращена прежняя сборка', 'Previous build restored'],
      stale: ['Устарело, нужна новая заявка', 'Out of date, submit it again'],
      legacy_build_running: ['Ожидает окончания другой сборки', 'Waiting for another build to end'],
    }
    for (const [index, lang] of (['ru', 'en'] as const).entries()) {
      setLanguage(lang)
      for (const [state, texts] of Object.entries(expected)) expect(trainStateText(state)).toBe(texts[index])
      for (const state of ['from_a_newer_mac', 'constructor', '', null, undefined]) expect(trainStateText(state)).toBe(['Неизвестная фаза', 'Unknown phase'][index])
    }
  })

  it.each([['en', 'Batch: 10 tasks'], ['ru', 'Пачка: 10 задач']] as const)('keeps a 10-task train with long texts in one wrapping row in %s', async (lang, batch) => {
    setLanguage(lang)
    const name = 'very-long-project-name-'.repeat(8), detail = 'Sources/AppUI/VeryLongPathWithoutSpaces'.repeat(6)
    await render({ id: 't', state: 'awaiting_restart', taskCount: 10, culpritCount: 2, conflictCount: 3, baseBroken: true, detail }, name)
    expect(container.querySelectorAll('.verification-train-row')).toHaveLength(1)
    expect(row()!.querySelector('strong')!.textContent).toBe(batch)
    expect(row()!.querySelector('.verification-train-project')!.textContent).toBe(name)
    expect(row()!.querySelector('.item-detail')!.textContent).toBe(detail)
    expect(chips()).toEqual([s('trainStateAwaitingRestart'), s('verificationBaseBroken'), `${s('trainCulprits')}: 2`, `${s('trainConflicts')}: 3`])
  })
})

describe('a new coordinator conversation', () => {
  let root: Root, container: HTMLElement, engine: Engine, stored: Map<string, RemoteCommand>, chats: RemoteChat[], online: boolean, opened: string[], home: Partial<RemoteProject>
  const setViewport = (width: number) => (window as unknown as { happyDOM: { setViewport(size: { width: number; height: number }): void } }).happyDOM.setViewport({ width, height: 800 })
  const chat = (id: string, title: string, extra: Partial<RemoteChat> = {}): RemoteChat => ({ id, project, title, coordinator: true, running: false, messages: [], approvals: [], state: { section: 'done' }, ...extra })
  const render = (chatID?: string) => act(async () => {
    const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, chats, projects: [{ id: project, name: 'Shop', canStartCoordinator: true, ...home }] } }
    const state = { ...engine.getState(), macs: new Map(online ? [[deviceID, null]] : []), commands: [...stored.values()] }
    root.render(chatID
      ? <ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={(id) => opened.push(id)} />
      : <OverviewPage engine={engine} state={state} device={device} onOpen={(id) => opened.push(id)} />)
  })
  const settle = (status: string) => stored.forEach((command, id) => stored.set(id, { ...command, status }))
  const button = (label: string) => [...container.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label)
  const click = (label: string) => act(async () => button(label)!.click())
  const field = () => container.querySelector<HTMLTextAreaElement>(`textarea[aria-label="${s('firstMessage')}"]`)
  const type = (text: string) => act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field(), text)
    field()!.dispatchEvent(new Event('input', { bubbles: true }))
  })
  const payloads = () => [...stored.values()].map((command) => [command.kind, command.chat, JSON.parse(command.text)])

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    setViewport(1280)
    stored = new Map()
    chats = []
    online = true
    opened = []
    home = {}
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
    Object.assign(engine.api, { submit: async (command: RemoteCommand) => { stored.set(command.id, command) }, command: async (id: string) => stored.get(id) ?? null })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setViewport(1024) })

  it('starts the first conversation once and shows its chat when the Mac publishes it', async () => {
    online = false
    await render()
    await type('What is next?')
    expect(container.textContent).toContain(s('coordinatorStartOffline'))
    expect(button(s('send'))!.disabled).toBe(true)
    online = true
    await render()
    expect(document.activeElement).not.toBe(field())
    await act(async () => { const send = button(s('send'))!; send.click(); send.click() })
    await render()
    expect(payloads()).toEqual([['control', 'coordinator:new', { action: 'start_coordinator', input: 'What is next?' }]])
    expect(container.querySelector('.bubble')?.textContent).toBe('What is next?')
    expect(container.textContent).toContain(s('chatStarting'))
    expect(field()).toBeNull()

    // A page opened again follows the start that is on its way.
    act(() => root.unmount())
    root = createRoot(container)
    await render()
    expect(container.textContent).toContain(s('chatStarting'))
    settle('submitted')
    await render()
    expect(field()).toBeNull()
    chats = [chat('web:' + [...stored.keys()][0], 'First talk')]
    await render()
    expect(container.querySelector('aside .toolbar-title')?.textContent).toBe('First talk')
    await click(s('newConversation'))
    expect(field()!.value).toBe('')
  })

  it('starts with the agent of the user, or with the one the coordinator has', async () => {
    home = { coordinatorAgent: 'claude', coordinatorAgents: ['claude'] }
    await render()
    expect(button(`${s('coordinatorAgent')}: Claude`)).toBeUndefined()
    home = { coordinatorAgent: 'antigravity', coordinatorAgents: ['claude', 'antigravity', 'codex'] }
    await render()
    await click(`${s('coordinatorAgent')}: Antigravity`)
    await act(async () => [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')].find((item) => item.textContent === 'Codex')!.click())
    await type('Hello')
    await click(s('send'))
    expect(payloads()).toEqual([['control', 'coordinator:new', { action: 'start_coordinator', input: 'Hello', agent: 'codex' }]])
  })

  it('replaces a conversation, keeps the text after a refusal and tries again', async () => {
    chats = [chat('old', 'Old talk', { running: true })]
    await render()
    expect(button(s('newConversation'))!.disabled).toBe(true)
    chats = [chat('old', 'Old talk')]
    await render()
    await click(s('newConversation'))
    expect(stored.size).toBe(0)
    await click(s('cancel'))
    expect(container.querySelector('aside .toolbar-title')?.textContent).toBe('Old talk')
    await click(s('newConversation'))
    await type('Start fresh')
    await click(s('send'))
    settle('rejected')
    await render()
    expect(container.textContent).toContain(s('coordinatorStartFailed'))
    expect(field()!.value).toBe('Start fresh')

    await click(s('send'))
    await render()
    expect(payloads()).toEqual(Array(2).fill(['control', 'coordinator:new', { action: 'start_coordinator', input: 'Start fresh', chat: 'old' }]))
    // The old chat leaves the list before the new one is on it.
    chats = []
    await render()
    expect(container.textContent).toContain(s('chatStarting'))
    chats = [chat('web:' + [...stored.keys()].at(-1), 'New talk')]
    await render()
    expect(container.querySelector('aside .toolbar-title')?.textContent).toBe('New talk')
    expect(field()).toBeNull()
  })

  it('starts from the page toolbar on a phone', async () => {
    setViewport(390)
    chats = [chat('old', 'Old talk')]
    await render()
    await act(async () => [...container.querySelectorAll<HTMLButtonElement>('.overview-tabs button')].at(-1)!.click())
    await act(async () => container.querySelector<HTMLButtonElement>(`.overview-content > .toolbar [aria-label="${s('newConversation')}"]`)!.click())
    expect(field()).not.toBeNull()
    await act(async () => [...container.querySelectorAll<HTMLButtonElement>('.overview-content > .toolbar button')].find((item) => item.textContent === s('cancel'))!.click())
    expect(field()).toBeNull()
  })

  it('opens the new chat from the full-screen chat', async () => {
    chats = [chat('old', 'Old talk')]
    await render('old')
    await click(s('newConversation'))
    await type('From the chat')
    await click(s('send'))
    chats = []
    await render('old')
    expect(container.textContent).toContain(s('chatStarting'))
    const created = 'web:' + [...stored.keys()][0]
    chats = [chat(created, 'New talk')]
    await render('old')
    expect(opened).toEqual([created])
  })
})

describe('waiting-for-reply chat cards and Decisions modal', () => {
  let root: Root, container: HTMLElement
  let stored: Map<string, RemoteCommand>, engine: Engine, chats: RemoteChat[]

  const render = () => act(async () => {
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, projects: [{ id: project, name: 'super-wiki' }], chats },
    }
    const state = { ...engine.getState(), macs: new Map([[deviceID, null]]), devices: [device], commands: [...stored.values()] }
    root.render(<OverviewPage engine={engine} state={state} device={device} onOpen={() => {}} />)
  })

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    stored = new Map()
    chats = [{
      id: 'reply-chat', project, title: 'Диагностика зависания Mac Studio', running: false, messages: [], approvals: [],
      state: {
        section: 'waiting', reason: 'reply', summary: 'Vague summary',
        question: {
          text: 'Add the 4 backlog items?',
          context: 'Items: A, B, C, and D.',
          options: ['Add all 4', 'Skip for now'],
          checkedAt: '2026-12-28T10:00:00Z',
        },
      },
    }]
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
    Object.assign(engine.api, {
      checkRealtimeSchema: async () => {},
      commands: async () => [...stored.values()],
      command: async (id: string) => stored.get(id) ?? null,
      submit: async (command: RemoteCommand) => { stored.set(command.id, command) },
    })
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); vi.useRealTimers() })

  it('shows concrete question, quick-reply options, and Dismiss in Decisions modal', async () => {
    vi.useFakeTimers()
    await render()
    await openTile(container, 'questions')
    expect(container.textContent).toContain('Add the 4 backlog items?')
    const answerBtn = [...container.querySelectorAll('button')].find((b) => b.textContent === s('answerCard'))!
    await act(async () => answerBtn.click())
    await act(async () => { vi.advanceTimersByTime(armDelay + 50) })

    const modal = container.querySelector('.decision')!
    expect(modal.textContent).toContain('Add the 4 backlog items?')
    expect(modal.textContent).toContain('Items: A, B, C, and D.')
    const optionBtn = [...modal.querySelectorAll('button')].find((b) => b.textContent === 'Add all 4')!
    const dismissBtn = [...modal.querySelectorAll('button')].find((b) => b.textContent === s('dismiss'))!
    expect(optionBtn).toBeTruthy()
    expect(dismissBtn).toBeTruthy()

    await act(async () => optionBtn.click())
    await act(async () => dismissBtn.click())
    const cmds = [...stored.values()].map((c) => [c.kind, c.chat, JSON.parse(c.text)])
    expect(cmds).toEqual([
      ['control', 'chat-answer:reply-chat', { action: 'answer_chat_question', chat: 'reply-chat', input: 'Add all 4', digest: '2026-12-28T10:00:00Z' }],
      ['control', 'chat-waiting:reply-chat', { action: 'dismiss_chat_waiting', chat: 'reply-chat', resolved: true }],
    ])
  })
})

describe('projects, plans and texts on the page', () => {
  const second = '44444444-4444-4444-8444-444444444444', planID = 'aaaaaaaa-0000-4000-8000-000000000001'
  let root: Root, container: HTMLElement, engine: Engine, sent: RemoteCommand[]
  const plan = (fields: Partial<RemoteHandoffPlan> = {}): RemoteHandoffPlan => ({
    id: planID, title: 'Big plan', sourceChatID: 'busy', completedCount: 1, totalSteps: 3, planImmutableDigest: 'd', canClose: true,
    steps: [{ id: 'aaaaaaaa-0000-4000-8000-000000000002', position: 2, title: 'Second step', targetProjectID: project, targetProjectName: 'First', prompt: '', status: 'running', chatID: 'busy' }], ...fields,
  })
  const busy = (id: string, owner: string): RemoteChat => ({ id, project: owner, title: id, running: true, messages: [], approvals: [], state: { section: 'progress' } })
  const render = (projects: Partial<RemoteProject>[], chats: RemoteChat[] = []) => act(async () => {
    const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project, second],
      snapshot: { version: 1, chats, projects: projects.map((value, index) => ({ id: [project, second][index]!, name: ['First', 'Second'][index]!, ...value })) } }
    root.render(<OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map([[deviceID, null]]) }} device={device} onOpen={() => {}} />)
  })
  const button = (label: string, scope: ParentNode = document) => [...scope.querySelectorAll('button')].find((item) => item.textContent === label)
  const settle = () => act(async () => { await new Promise((resolve) => setTimeout(resolve, 0)) })
  const select = async (name: string) => {
    await act(async () => container.querySelector<HTMLButtonElement>('.toolbar .select-trigger')!.click())
    await act(async () => [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')].find((item) => item.textContent === name)!.click())
  }

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    sent = []
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { perform: async (make: () => RemoteCommand) => { const command = make(); sent.push(command); return command } })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); vi.restoreAllMocks() })

  it('groups the running work by project and shows the progress of each plan once', async () => {
    await render([{ activePlans: [plan()] }, {}], [{ ...busy('busy', project), handoffPlan: plan() }, busy('other', second)])
    await openTile(container, 'working')
    const groups = [...container.querySelectorAll('.overview-group')]
    expect(groups.map((group) => [group.querySelector('h2')?.textContent, group.querySelector('.attention-count')?.textContent, [...group.querySelectorAll('.plan-chip')].map((chip) => chip.textContent)]))
      .toEqual([['First', '1', ['Plan 1/3']], ['Second', '1', []]])
  })

  it('lists the active plans of the selected project and closes one', async () => {
    await render([{ activePlans: [plan()] }, {}])
    // A plan that runs by itself needs nobody on the home page.
    expect(container.querySelector('.overview-plan')).toBeNull()
    await select('First')
    expect(container.querySelector('.overview-plan')?.textContent).toContain('Big plan')
    await act(async () => button(s('handoffPlanClose'), container)!.click())
    expect(sent.map(({ project: owner, chat, text }) => [owner, chat, text])).toEqual([[project, 'busy', 'handoff-plan-close:' + planID]])
    await select('Second')
    expect(container.querySelector('.overview-plan')).toBeNull()
  })

  it('shows a queued plan on the home page', async () => {
    await render([{ activePlans: [plan({ queueState: 'waiting', queuedAfterPlanTitle: 'Earlier plan' })] }])
    expect(container.querySelector('.overview-plan .handoff-queue-row')?.textContent).toContain('Earlier plan')
  })

  it('resolves an autonomy event', async () => {
    await render([{ waiting: [{ id: 'e1', kind: 'autonomyEvent', title: 'Plan stopped' }] }])
    await openTile(container, 'attention')
    await act(async () => button('Resolved', container)!.click())
    expect(sent.map(({ chat, text }) => [chat, JSON.parse(text)])).toEqual([['autonomy-event:e1', { action: 'resolve_autonomy_event', eventID: 'e1' }]])
  })

  it('shows the notes of the backlog inbox and archives one', async () => {
    await render([{
      waiting: [{ id: 'e1', kind: 'autonomyEvent', title: 'Notes need you' }],
      autonomyEvents: [{ id: 'e1', kind: 'userDecision', tone: 'warning', title: 'Notes need you', needsAttention: true, occurrences: 1, at: '2026-12-31T10:00:00Z', inboxNotes: [
        { file: 'a.md', reason: 'target_already_closed', title: 'Old task', preview: 'Update the old task' },
        { file: 'b.md', reason: 'new_code', detail: 'A later reason' },
      ] }],
    }])
    await openTile(container, 'attention')
    const notes = [...container.querySelectorAll('.item-card li')]
    expect(notes).toHaveLength(2)
    for (const text of ['Old task', s('inboxNoteClosedTarget'), 'Update the old task']) expect(notes[0]!.textContent).toContain(text)
    for (const text of ['b.md', 'A later reason']) expect(notes[1]!.textContent).toContain(text)
    await act(async () => button('Archive', notes[1])!.click())
    expect(sent.map(({ project: owner, chat, kind, text }) => [owner, chat, kind, JSON.parse(text)]))
      .toEqual([[project, 'inbox-note:b.md', 'control', { action: 'archive_inbox_note', file: 'b.md' }]])
  })

  it('lists what was resolved lately, newest first, and copies the link of its chat', async () => {
    const writeText = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue()
    await render([{ recentDone: [{ id: 'r1', title: 'Older', at: '2026-12-29T10:00:00Z' }] }, { recentDone: [{ id: 'r2', chatID: 'gone', title: 'Newer', at: '2026-12-30T10:00:00Z' }] }])
    expect(tileCount(container, 'done')).toBe('2')
    await openTile(container, 'done')
    const cards = [...container.querySelectorAll('.item-card')]
    expect(cards.map((card) => card.getAttribute('aria-label'))).toEqual(['Newer', 'Older'])
    expect(cards.map((card) => [button(s('openChat'), card) !== undefined, card.querySelector('.copy-chat-link') !== null])).toEqual([[true, true], [false, false]])
    await act(async () => cards[0]!.querySelector<HTMLButtonElement>('.copy-chat-link')!.click())
    expect(writeText).toHaveBeenCalledWith(chatReferenceLink('gone'))
  })

  describe('the text of a project card', () => {
    const card = (fields: Partial<RemoteOverviewCard> = {}): RemoteOverviewCard => ({ id: 'M-1', kind: 'reply', title: 'Letter', digest: d1, actions: [{ id: 'send', label: 'Send it', usesBody: true }, { id: 'sync', label: 'Sync it', usesBody: true, blocker: 'mac' }], ...fields })
    const show = async (value: RemoteOverviewCard, answer?: Partial<RemoteOverviewCardBody>) => {
      const fetchOverviewCardBody = vi.fn(async (_: string, owner: string, id: string, digest: string) => ({ project: owner, card: id, digest, ...answer }))
      Object.assign(engine, { fetchOverviewCardBody })
      await render([{ overview: { cards: [value], routines: [] } }])
      await openTile(container, 'questions')
      await settle()
      return fetchOverviewCardBody
    }
    const loadedFlags = () => sent.map(({ text }) => (JSON.parse(text) as { bodyLoaded?: boolean }).bodyLoaded)

    it('is there at once, with no button to show it', async () => {
      const fetch = await show(card({ body: 'The whole letter' }))
      expect(container.querySelector('.overview-card-body')?.textContent).toBe('The whole letter')
      expect(fetch).not.toHaveBeenCalled()
      await act(async () => button('Send it', container)!.click())
      expect(loadedFlags()).toEqual([undefined])
    })

    it('comes from the Mac and unlocks the actions that needed it, but not those of the Mac', async () => {
      const fetch = await show(card({ bodyOnMac: true }), { body: 'From the Mac' })
      expect(fetch).toHaveBeenCalledExactlyOnceWith(deviceID, project, 'M-1', d1)
      expect(container.querySelector('.overview-card-body')?.textContent).toBe('From the Mac')
      expect(button('Sync it', container)?.disabled ?? true).toBe(true)
      await act(async () => button('Send it', container)!.click())
      expect(loadedFlags()).toEqual([true])
    })

    it.each([['is cut', { body: 'Only a part', truncated: true }], ['is missing', {}], ['is of another version', { body: 'Old', digest: d2 }]])('keeps the actions locked when it %s', async (_, answer) => {
      await show(card({ bodyOnMac: true }), answer)
      expect(button('Send it', container)?.disabled ?? true).toBe(true)
      expect(container.textContent).toContain(s('truncated' in answer ? 'cardBodyCut' : 'openOnMac'))
    })
  })
})

describe('structured backlog item cards on Overview', () => {
  let root: Root, container: HTMLElement
  const other = '44444444-4444-4444-8444-444444444444'
  const engine = { owner, isBlocked: () => false, perform: async () => null } as unknown as Engine

  const render = (device: RemoteDevice) => act(async () => {
    const state = { devices: [device], commands: [], inFlight: new Set<string>(), macs: new Map([[deviceID, null]]), hostLoad: new Map(), readCompletions: {} } as unknown as ReturnType<Engine['getState']>
    root.render(<OverviewPage engine={engine} state={state} device={device} onOpen={() => {}} />)
  })

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('displays structured backlog cards with status, project/section, effort, details, and status filters without inflating neededFromYou', async () => {
    const itemsA: RemoteBacklogItem[] = [
      { id: 'b1', title: 'Add Overview backlog cards', details: 'Render open backlog items from snapshot.', section: 'Web UI', source: 'hub', readiness: 'ready', effort: 'medium' },
      { id: 'b2', title: 'Clarify archive retention', details: 'Decide retention window.', section: 'Switchboard', source: 'local', readiness: 'needs_decision', effort: 'light', pendingClose: true },
    ]
    const itemsB: RemoteBacklogItem[] = [
      { id: 'b3', title: 'Sync wiki index', details: 'Keep hub sections indexed.', section: 'SuperWiki', source: 'hub', readiness: 'raw', effort: 'heavy' },
    ]
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project, other],
      snapshot: {
        version: 1, chats: [],
        projects: [
          { id: project, name: 'Switchboard', backlogItems: itemsA, backlogItemsOmitted: 2 },
          { id: other, name: 'SuperWiki', backlogItems: itemsB },
        ],
      },
    }
    await render(device)

    // Backlog items are informational cards and do not inflate "Needed from you".
    expect(container.textContent).toContain(s('nothingNeedsYou'))
    expect(container.textContent).toContain('More backlog items are on the Mac: 2.')

    const cards = [...container.querySelectorAll('.backlog-item-card')]
    expect(cards).toHaveLength(3)
    expect(cards[0].textContent).toContain('Add Overview backlog cards')
    expect(cards[0].textContent).toContain('Switchboard · Web UI')
    expect(cards[0].textContent).toContain('Ready')
    expect(cards[0].textContent).toContain('Medium')
    expect(cards[0].textContent).toContain('Hub')
    expect(cards[0].textContent).toContain('Render open backlog items from snapshot.')

    expect(cards[1].textContent).toContain('Clarify archive retention')
    expect(cards[1].textContent).toContain('Needs decision')
    expect(cards[1].textContent).toContain('Light')
    expect(cards[1].textContent).toContain('Local')
    expect(cards[1].textContent).toContain('Closing')

    // Filter by readiness status.
    const readyFilter = [...container.querySelectorAll<HTMLButtonElement>('.backlog-filter')].find((btn) => btn.textContent?.startsWith('Ready'))!
    await act(async () => readyFilter.click())
    expect(container.querySelectorAll('.backlog-item-card')).toHaveLength(1)
    expect(container.querySelector('.backlog-item-card')?.textContent).toContain('Add Overview backlog cards')

    // Russian localization works cleanly too.
    setLanguage('ru')
    await render(device)
    expect(container.textContent).toContain('Бэклог')
    expect(container.querySelector('.backlog-item-card')?.textContent).toContain('Готово к запуску')
    expect(container.querySelector('.backlog-item-card')?.textContent).toContain('Средняя')
  })

  it('paginates backlog item cards when there are more than one page', async () => {
    const many: RemoteBacklogItem[] = Array.from({ length: 10 }, (_, index) => ({
      id: `item-${index}`, title: `Backlog task #${index + 1}`, source: 'local', readiness: 'raw', effort: 'light',
    }))
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, chats: [], projects: [{ id: project, name: 'Switchboard', backlogItems: many }] },
    }
    await render(device)
    expect(container.querySelectorAll('.backlog-item-card')).toHaveLength(8)
    const nextBtn = [...container.querySelectorAll<HTMLButtonElement>('.overview-pager button')].find((btn) => btn.textContent === s('nextPage'))!
    await act(async () => nextBtn.click())
    expect(container.querySelectorAll('.backlog-item-card')).toHaveLength(2)
    expect(container.textContent).toContain('Backlog task #9')
    expect(container.textContent).toContain('Backlog task #10')
  })

  it('opens the backlog page of a Mac that has it, whichever list names the capability', async () => {
    const summary = { total: 5, raw: 1, needsDecision: 2, waitingExternal: 0, ready: 1, deferred: 1, untagged: 0, pendingInbox: 0 }
    const device = (capabilities: { remoteCapabilities?: string[] }, ofProject: { remoteCapabilities?: string[] }): RemoteDevice => ({
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: {
        version: 1, chats: [], ...capabilities,
        projects: [{ id: project, name: 'Switchboard', ...ofProject, backlogSummary: summary, backlogItemsOmitted: 2, backlogItems: [{ id: 'b1', title: 'Old card', source: 'local' }] }],
      },
    })
    const capability = { remoteCapabilities: ['backlog_cards_v1'] }
    for (const value of [device(capability, {}), device({}, capability)]) {
      await render(value)
      expect(container.querySelector('.backlog-link')?.textContent).toBe('Backlog4need a decision: 2')
      expect(container.querySelector('.backlog-item-card')).toBeNull()
      expect(container.textContent).not.toContain('More backlog items are on the Mac')
    }
    await act(async () => container.querySelector<HTMLButtonElement>('.backlog-link')!.click())
    expect(container.querySelector('.backlog-page input[type=search]')).not.toBeNull()
    await act(async () => container.querySelector<HTMLButtonElement>('.overview-back')!.click())
    expect(container.querySelector('.backlog-link')).not.toBeNull()

    await render(device({}, {}))
    expect(container.querySelector('.backlog-link')).toBeNull()
    expect(container.querySelector('.backlog-item-card')?.textContent).toContain('Old card')
  })
})

describe('load of the Mac', () => {
  const gigabyte = 1024 ** 3
  const load = { cpuPercent: 70, memoryUsedBytes: 42.3 * gigabyte, memoryTotalBytes: 64 * gigabyte, heavyJobs: 1, buildRunning: true, queueCount: 1, at: '2026-12-31T10:00:00Z' }
  const idle = { ...load, cpuPercent: undefined, memoryUsedBytes: 8.46 * gigabyte, heavyJobs: 0, buildRunning: false, queueCount: 0 }
  afterEach(() => setLanguage('en'))

  it('names every activity in both languages', () => {
    setLanguage('en')
    expect(formatHostLoadText(load)).toBe('Mac online · CPU 70% · memory 42 of 64 GB · build running, 1 heavy job, 1 in queue')
    expect(formatHostLoadText({ ...load, buildRunning: false, heavyJobs: 2, queueCount: 0 })).toBe('Mac online · CPU 70% · memory 42 of 64 GB · 2 heavy jobs')
    expect(formatHostLoadText(idle)).toBe('Mac online · memory 8.5 of 64 GB')
    setLanguage('ru')
    expect(formatHostLoadText(load)).toBe('Mac в сети · CPU 70% · память 42 из 64 ГБ · идёт сборка, 1 тяжёлая задача, 1 в очереди')
    expect(formatHostLoadText(idle)).toBe('Mac в сети · память 8,5 из 64 ГБ')
    const jobs = (heavyJobs: number) => formatHostLoadText({ ...idle, heavyJobs }).split(' · ').at(-1)
    expect([2, 5, 11, 21].map(jobs)).toEqual(['2 тяжёлые задачи', '5 тяжёлых задач', '11 тяжёлых задач', '21 тяжёлая задача'])
  })

  it('shows small text in the page header while the Mac is online', async () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    const device: RemoteDevice = { id: deviceID.toUpperCase(), owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, chats: [], projects: [{ id: project, name: 'p', backlogCardsOmitted: 1 }] } }
    const engine = new Engine({} as SupabaseClient, owner)
    const container = document.createElement('div'), root = createRoot(container)
    const render = (online: boolean, hostLoad: ReadonlyMap<string, typeof load>) => act(async () => root.render(
      <OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map(online ? [[deviceID, null]] : []), hostLoad }} device={device} onOpen={() => {}} />))
    const line = () => container.querySelector('.overview-host-load')
    await render(true, new Map([[deviceID, load]]))
    expect(line()?.textContent).toBe(formatHostLoadText(load))
    expect(line()?.closest('.toolbar-subtitle')?.textContent).toBe('Mac · ' + formatHostLoadText(load))
    expect(container.querySelector('.attention-page')!.textContent).not.toContain('CPU')
    await render(true, new Map())
    expect(line()).toBeNull()
    await render(false, new Map([[deviceID, load]]))
    expect(line()).toBeNull()
    act(() => root.unmount())
  })
})

describe('the page of a Mac with the assistant', () => {
  const second = '44444444-4444-4444-8444-444444444444', at = '2027-01-01T10:00:00Z'
  let root: Root, container: HTMLElement, engine: Engine
  const needed = (id: string, projectID: string | null) => ({ id, dedupKey: id, kind: 'installed_unpublished', priority: 0, projectID, title: id, summary: '', createdAt: at, updatedAt: at, confirmDigest: 'c', canDirectApprove: true, actions: [] })
  const briefing = {
    generatedAt: at, windowDays: 7, decisionsMade: [], fixedInBackground: [], shadowReviewItems: [],
    shipped: [{ id: 's', episodeKey: 's', sourceKind: 'x', projectID: second, projectName: 'Lab', title: 'Shipped it', summary: '', timestamp: at }],
    trulyNeedsYou: [needed('one', project), needed('two', second), needed('app', null)], needsYouCount: 3, needsYouByProject: { [project]: 1, [second]: 1 },
  }
  const render = (capabilities: string[], width = 1280) => act(async () => {
    (window as unknown as { happyDOM: { setViewport(size: { width: number; height: number }): void } }).happyDOM.setViewport({ width, height: 800 })
    const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project, second], snapshot: {
      version: 1, remoteCapabilities: capabilities, chats: [{ id: 'coordinator', project, title: 'Overview Coordinator', coordinator: true, running: false, messages: [], approvals: [], state: { section: 'done' } }],
      projects: [
        { id: project, name: 'Shop', assistantBriefing: briefing, waiting: [{ id: 'n', kind: 'notice', title: 'Only a notice' }], backlogSummary: { total: 5, deferred: 1, needsDecision: 2 } as never,
          readyPool: { phaseCode: 'idle', readyCount: 0, unpublishedCount: 1, unpublishedConfirmDigest: 'c', canFlush: false } as never,
          routines: [{ id: 'r', name: 'Nightly', enabled: true, timeZone: 'UTC' }] as never },
        { id: second, name: 'Lab', overview: { version: 1, cards: [], routines: [{ id: 'r2', name: 'Weekly', enabled: true }] } as never },
      ],
    } }
    const load = { cpuPercent: 10, memoryUsedBytes: 1, memoryTotalBytes: 2, heavyJobs: 0, queueCount: 0, buildRunning: false } as never
    root.render(<OverviewPage engine={engine} state={{ ...engine.getState(), macs: new Map([[deviceID, null]]), hostLoad: new Map([[deviceID, load]]) }} device={device} onOpen={() => {}} onRoutines={() => {}} />)
  })
  const cards = () => [...container.querySelectorAll('.briefing-card')].map((card) => card.getAttribute('aria-label'))
  const badge = () => container.querySelector<HTMLButtonElement>('.overview-cross-project-badge')

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('keeps the tiles of an older Mac', async () => {
    await render(['backlog_cards_v1'])
    expect([container.querySelector('.assistant-briefing'), badge(), tileCount(container, 'notices')]).toEqual([null, null, '1'])
    expect(container.querySelector('.pool-banner')).not.toBeNull()
  })

  it('replaces only the tiles that need the user, and offers a release once', async () => {
    await render(['backlog_cards_v1', 'assistant_briefing_v1'])
    expect(cards()).toEqual(['app', 'one', 'two'])
    expect(container.querySelector('.overview-tile.tone-notices, .pool-banner')).toBeNull()
    expect(container.querySelector('.shipped-link .attention-count')!.textContent).toBe('1')
    expect(container.querySelector('.backlog-link .attention-count')!.textContent).toBe('4')
    expect([...container.querySelectorAll('.overview-main h2')].map((item) => item.textContent)).not.toContain('Right now')
    expect([...container.querySelectorAll('.overview-main button')].filter((item) => item.textContent!.includes('Routines'))).toEqual([])
    expect(container.querySelector('.overview-host-load')).not.toBeNull()
    expect(container.querySelector('aside.overview-coordinator')).not.toBeNull()
    await act(async () => container.querySelector<HTMLButtonElement>('.backlog-link')!.click())
    expect(container.querySelector('.assistant-briefing')).toBeNull()
    expect(container.querySelector('.toolbar-title')!.textContent).toBe(s('backlogSection'))
  })

  it('filters every block by the project and tells what waits elsewhere', async () => {
    await render(['assistant_briefing_v1'])
    expect(badge()).toBeNull()
    await act(async () => container.querySelector<HTMLButtonElement>('.toolbar .select-trigger')!.click())
    const options = [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')]
    expect(options.map((option) => option.textContent)).toEqual(['All projects (3)', 'Shop (1)', 'Lab (1)'])
    await act(async () => options[2]!.click())
    expect(cards()).toEqual(['two'])
    expect(container.querySelector('.shipped-link')).not.toBeNull()
    expect(container.textContent).toContain('Weekly')
    expect(badge()!.textContent).toBe('2 more elsewhere')
    await act(async () => setLanguage('ru'))
    await render(['assistant_briefing_v1'])
    expect(badge()!.textContent).toBe('Ещё ждут: 2')
    await act(async () => badge()!.click())
    expect(cards()).toHaveLength(3)
    expect(badge()).toBeNull()
  })

  it('counts the briefing on the tab of a narrow window and keeps the question to the coordinator', async () => {
    await render(['assistant_briefing_v1'], 390)
    expect(container.querySelector('.overview-tabs .nav-badge')!.textContent).toBe('3')
    expect(container.querySelector('.overview-ask')).not.toBeNull()
  })
})
