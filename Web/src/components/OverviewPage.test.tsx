// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteBacklogCard, RemoteChat, RemoteCommand, RemoteDevice, RemoteOverviewCard } from '../protocol/types'
import { Engine } from '../sync/engine'
import { ChatView } from './ChatView'
import { armDelay } from './DecisionsModal'
import { OverviewPage } from './OverviewPage'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const [d1, d2] = ['1'.repeat(64), '2'.repeat(64)]

/** Opens the page of one tile of the Overview in `container`. */
const openTile = (container: HTMLElement, category: string) => act(async () => container.querySelector<HTMLButtonElement>(`.overview-tile.tone-${category}`)!.click())
const tileCount = (container: HTMLElement, category: string) => container.querySelector(`.overview-tile.tone-${category} .overview-tile-count`)?.textContent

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
      autonomyEvents: [{ id: 'e1', kind: 'queueBlocked', tone: 'critical', title: 'Plan stopped', chatID: 'listed', needsAttention: true, occurrences: 3, at },
        { id: 'e3', kind: 'queueBlocked', tone: 'warning', title: 'Settled', chatID: 'listed', needsAttention: true, resolved: true, occurrences: 3, at: '2026-12-27T11:00:00Z' }] },
    { id: other, name: 'Second', autonomyEvents: [{ id: 'e2', kind: 'digest', tone: 'success', title: 'Work finished', chatID: 'gone', needsAttention: false, occurrences: 1, at }] },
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
    // The finished chat has no date here, so it comes last; the open event is not repeated.
    expect(cards().map((card) => card.getAttribute('aria-label'))).toEqual(['Settled', 'Work finished', 'Listed chat'])
    expect(cards()[0]!.textContent).toContain('seen 3 times')
    expect(cards()[1]!.querySelector('button')).toBeNull()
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
    expect(container.querySelector('.overview-tile')).toBeNull()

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

  it('dismisses deliverables one by one or all at once instead of offering their chat', async () => {
    const event = (id: string, kind = 'deliverables') => ({ id, kind, tone: 'success', title: id, chatID: 'gone', canRestoreChat: true, needsAttention: false, occurrences: 1, at })
    const deviceWith = (...events: ReturnType<typeof event>[]): RemoteDevice => ({
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, chats: [], projects: [{ id: project, name: 'Shop', autonomyEvents: events }] },
    })
    const labels = () => [...container.querySelectorAll('.attention-page button')].map((button) => button.textContent)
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
    await press('ArrowRight', dialog().querySelector('textarea')!)
    expect(title()).toBe('Second')
    for (let step = 0; step < 7; step += 1) await press('ArrowRight')
    expect(dialog().textContent).toContain('Still waiting: 7')
  })

  it('sends a follow-up to the chat of the decision, or to the coordinator with its context when that chat takes none', async () => {
    const asks: RemoteChat = { ...failed('a', 'First'), approvals: [{ id: 'q', kind: 'command', detail: 'ls' }] as unknown as RemoteChat['approvals'] }
    await render([asks, coordinator])
    await openTile(container, 'attention')
    await act(async () => button(container, s('answerCard')).click())
    await typeInto(dialog().querySelector('textarea')!, 'Try again')
    await act(async () => button(dialog(), s('send')).click())
    expect([...stored.values()].map(({ chat, kind, text }) => [chat, kind, text])).toEqual([['a', 'send', 'Try again']])

    await render([{ ...asks, readOnly: true }, coordinator])
    await typeInto(dialog().querySelector('textarea')!, 'Why?')
    await act(async () => button(dialog(), s('send')).click())
    const last = [...stored.values()].at(-1)!
    expect(last.chat).toBe('coordinator')
    expect(last.text).toContain('First')
    expect(last.text).toContain('Why?')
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

  it('shows the texts of the Mac in the language of the page and marks a warning', async () => {
    await renderBacklog(decision('branch', { category: 'merge', tag: 'Не проверено', warns: true, detail: 'Сам', questions: [], chips: ['b'], texts: { en: { tag: 'Unverified', detail: 'Yourself' } } }))
    await openTile(container, 'merge')
    expect(container.querySelector('.item-chip.warning')?.textContent).toBe('Unverified')
    const text = container.querySelector('.item-card')!.textContent
    expect(text).toContain('Yourself')
    expect(text).toContain('branch')
    expect(text).not.toContain('Сам')
  })

  it('accepts together only what is safe to, and delivers a branch after a second click', async () => {
    const plain = { questions: [], batch: null }
    await renderBacklog(decision('a'), decision('b'), ...Array.from({ length: 6 }, (_, index) => decision(`p${index}`, plain)))
    await openTile(container, 'decisions')
    await act(async () => button(container, 'Accept 2').click())
    expect(controls().map(({ card, answers }) => [card, answers])).toEqual([['a', [1]], ['b', [1]]])

    stored.clear()
    act(() => root.unmount())
    root = createRoot(container)
    await renderBacklog(decision('branch', { ...plain, category: 'merge', actions: ['deliver'], confirmation: { title: 'Merge it?', message: 'Pushes nothing.', button: 'Merge branch' } }))
    await openTile(container, 'merge')
    await act(async () => button(container, s('backlogDeliver')).click())
    expect(controls()).toEqual([])
    expect(container.textContent).toContain('Pushes nothing.')
    await act(async () => button(container, 'Merge branch').click())
    expect(controls()).toEqual([{ action: 'backlog_action', card: 'branch', cardAction: 'deliver', digest: 'v1' }])
  })
})

describe('a new coordinator conversation', () => {
  let root: Root, container: HTMLElement, engine: Engine, stored: Map<string, RemoteCommand>, chats: RemoteChat[], online: boolean, opened: string[]
  const setViewport = (width: number) => (window as unknown as { happyDOM: { setViewport(size: { width: number; height: number }): void } }).happyDOM.setViewport({ width, height: 800 })
  const chat = (id: string, title: string, extra: Partial<RemoteChat> = {}): RemoteChat => ({ id, project, title, coordinator: true, running: false, messages: [], approvals: [], state: { section: 'done' }, ...extra })
  const render = (chatID?: string) => act(async () => {
    const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, chats, projects: [{ id: project, name: 'Shop', canStartCoordinator: true }] } }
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
