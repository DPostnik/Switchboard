// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import type { RemoteBacklogCardEntry, RemoteBacklogCardsPage, RemoteCommand, RemoteDevice } from '../protocol/types'
import { Receipts } from '../protocol/receipts'
import type { Engine, EngineState } from '../sync/engine'
import { BacklogCardsView } from './BacklogCardsView'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const allActions = ['approve_ready', 'defer', 'waiting_external', 'close_duplicate', 'ask_coordinator', 'from_the_future']
const entry = (id: string, more: Partial<RemoteBacklogCardEntry> = {}): RemoteBacklogCardEntry =>
  ({ id, project, title: `Item ${id}`, source: 'hub', status: 'raw', digest: `digest-${id}`, actions: allActions, ...more })

describe('BacklogCardsView', () => {
  let root: Root, container: HTMLElement, commands: RemoteCommand[], page: RemoteBacklogCardsPage, raw: number, online: boolean, delivers: boolean
  const fetchBacklogCards = vi.fn(async (_device: string, _filter: Record<string, unknown>) => page)
  const onAsked = vi.fn()
  const perform = async (make: (owner: string) => RemoteCommand) => {
    const command = make(owner)
    if (!delivers) return null
    commands = [command, ...commands]
    return command
  }
  const engine = { owner, isBlocked: () => false, perform, fetchBacklogCards } as unknown as Engine

  const render = (projectID?: string) => act(async () => {
    const summary = { total: 50, raw, needsDecision: 0, waitingExternal: 0, ready: 0, deferred: 0, untagged: 0, pendingInbox: 0 }
    const device: RemoteDevice = { id: deviceID, owner, name: 'Mac', seen: '', projects: [project], snapshot: { version: 1, chats: [], projects: [{ id: project, name: 'Switchboard', backlogSummary: summary }] } }
    const state = { devices: [device], commands, inFlight: new Set(), macs: new Map(online ? [[deviceID, null]] : []), receipts: new Receipts(), chatErrors: {}, outgoing: [], undelivered: new Set() } as unknown as EngineState
    root.render(<BacklogCardsView engine={engine} state={state} device={device} projectID={projectID} onAsked={onAsked} />)
  })
  const button = (label: string) => [...document.querySelectorAll<HTMLButtonElement>('button')].find((value) => value.textContent === label)
  const press = async (label: string) => { await act(async () => button(label)!.click()); await render() }
  const settle = async (status: RemoteCommand['status']) => { commands = commands.map((command) => ({ ...command, status })); await render() }
  const lastFilter = () => fetchBacklogCards.mock.lastCall![1]

  beforeEach(async () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    fetchBacklogCards.mockClear(); onAsked.mockClear()
    commands = []; raw = 50; online = true; delivers = true
    page = { cards: [entry('a', { summary: 'Why', section: 'Web', zone: 'yellow', effort: 'light', added: '2026-12-01', phase: 'running' }), entry('b', { source: 'local', actions: ['defer'] })], offset: 0, total: 50, nextOffset: 2 }
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
    await render()
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); vi.useRealTimers() })

  it('asks for active items first and shows only known actions, in both languages', async () => {
    expect(lastFilter()).toMatchObject({ project: '', status: 'active', zone: 'all', effort: 'all', origin: 'all', query: '', sort: 'priority', offset: 0 })
    const [hub, local] = container.querySelectorAll('article')
    for (const text of ['Raw', 'Switchboard · Web', 'Why', 'Yellow zone', 'Light', 'Hub', '2026-12-01', 'Working']) expect(hub!.textContent).toContain(text)
    expect([...hub!.querySelectorAll('button')].map((value) => value.textContent)).toEqual(['Approve', 'Postpone', 'Waiting external', 'Close as duplicate', 'Ask the coordinator'])
    expect([...local!.querySelectorAll('button')].map((value) => value.textContent)).toEqual(['Postpone'])
    setLanguage('ru')
    await render()
    for (const text of ['Найдено: 50', 'Жёлтая зона', 'Закрыть как дубль', 'Без отложенных']) expect(container.textContent).toContain(text)
  })

  it('pages by the offsets of the Mac and starts anew with a filter', async () => {
    page = { cards: [entry('c')], offset: 2, total: 50, nextOffset: 3 }
    await press('Next')
    expect(lastFilter().offset).toBe(2)
    expect(container.textContent).toContain('3-3 of 50')
    await press('Next')
    expect(lastFilter().offset).toBe(3)
    await press('Previous')
    expect(lastFilter().offset).toBe(2)

    await act(async () => container.querySelector<HTMLButtonElement>('[aria-label^="Zone:"]')!.click())
    await press('Red zone')
    expect(lastFilter()).toMatchObject({ zone: 'red', offset: 0 })
  })

  it('goes back a page when the last one is empty now', async () => {
    page = { cards: [], offset: 2, total: 2 }
    await press('Next')
    expect(fetchBacklogCards.mock.calls.map(([, filter]) => filter.offset)).toEqual([0, 2, 0])
  })

  it('sends one search after the typing stops', async () => {
    vi.useFakeTimers()
    const field = container.querySelector<HTMLInputElement>('input[type=search]')!
    for (const text of ['d', 'deploy ']) await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(field, text)
      field.dispatchEvent(new Event('input', { bubbles: true }))
    })
    expect(fetchBacklogCards).toHaveBeenCalledTimes(1)
    await act(async () => { vi.advanceTimersByTime(300) })
    expect(fetchBacklogCards).toHaveBeenCalledTimes(2)
    expect(lastFilter().query).toBe('deploy')
  })

  it('marks a hub item at once and keeps the mark until a page after the command comes', async () => {
    await press('Approve')
    expect(commands[0]).toMatchObject({ kind: 'control', chat: 'backlog-item:a', project })
    expect(JSON.parse(commands[0]!.text)).toEqual({ action: 'backlog_card_action', card: 'a', cardAction: 'approve_ready', digest: 'digest-a' })
    expect(container.textContent).toContain('Waits for the hub')
    expect(button('Approve')!.disabled).toBe(true)
    // Another reason to load the page does not end the command.
    raw = 49
    await render()
    expect(fetchBacklogCards).toHaveBeenCalledTimes(2)
    expect(container.textContent).toContain('Waits for the hub')

    page = { cards: [entry('a', { status: 'ready', actions: ['defer'] })], offset: 0, total: 1 }
    await settle('submitted')
    await render()
    expect(fetchBacklogCards).toHaveBeenCalledTimes(3)
    expect(container.textContent).not.toContain('Waits for the hub')
    expect(button('Postpone')!.disabled).toBe(false)
  })

  it('retries a failed grooming with one click and loads the page again', async () => {
    expect(button('Retry grooming')).toBeUndefined()
    page = { cards: [entry('a', { groomingFailed: true, actions: [] })], offset: 0, total: 1 }
    raw = 49
    await render()
    setLanguage('ru')
    await render()
    expect(button('Повторить разбор')).toBeDefined()
    setLanguage('en')
    await render()
    await press('Retry grooming')
    expect(commands[0]).toMatchObject({ kind: 'control', chat: 'backlog-item:a', project })
    expect(JSON.parse(commands[0]!.text)).toEqual({ action: 'retry_backlog_grooming', card: 'a', digest: 'digest-a' })
    expect(button('Retry grooming')!.disabled).toBe(true)
    expect(container.textContent).not.toContain('Waits for the hub')
    page = { cards: [entry('a')], offset: 0, total: 1 }
    await settle('submitted')
    await render()
    expect(fetchBacklogCards).toHaveBeenCalledTimes(3)
    expect(button('Retry grooming')).toBeUndefined()
  })

  it('takes the mark back and loads the page again when the Mac refuses', async () => {
    await press('Postpone')
    await settle('rejected')
    await render()
    expect(container.textContent).not.toContain('Waits for the hub')
    expect(container.textContent).toContain('The Mac did not do it')
    expect(fetchBacklogCards).toHaveBeenCalledTimes(2)
    expect(button('Postpone')!.disabled).toBe(false)
  })

  it('takes the mark back when the command was not sent, and never marks a local item', async () => {
    delivers = false
    await press('Approve')
    expect(container.textContent).not.toContain('Waits for the hub')
    delivers = true
    await act(async () => container.querySelectorAll('article')[1]!.querySelector('button')!.click())
    await render()
    expect(container.textContent).toContain('The Mac is working on it')
    expect(container.textContent).not.toContain('Waits for the hub')
  })

  it('opens the coordinator after a question and marks nothing', async () => {
    await press('Ask the coordinator')
    expect(container.textContent).not.toContain('Waits for the hub')
    expect(onAsked).not.toHaveBeenCalled()
    await settle('submitted')
    expect(onAsked).toHaveBeenCalledTimes(1)
    expect(button('Ask the coordinator')!.disabled).toBe(false)
  })

  it('offers another try after a failure and keeps the cards when the Mac leaves', async () => {
    online = false
    await render()
    expect(container.querySelectorAll('article')).toHaveLength(2)
    expect(button('Approve')!.disabled).toBe(true)
    fetchBacklogCards.mockRejectedValueOnce(new Error('timeout'))
    online = true
    await render()
    expect(container.textContent).toContain('Could not load the backlog')
    await press('Try again')
    expect(container.textContent).not.toContain('Could not load the backlog')
  })

  it('has no project filter on the page of one project', async () => {
    expect(container.querySelector('[aria-label^="Project:"]')).not.toBeNull()
    await act(async () => root.unmount())
    root = createRoot(container)
    await render(project)
    expect(container.querySelector('[aria-label^="Project:"]')).toBeNull()
    expect(lastFilter().project).toBe(project)
  })
})
