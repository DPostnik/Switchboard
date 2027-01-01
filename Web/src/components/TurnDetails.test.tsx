// @vitest-environment happy-dom
import { act, type ReactNode } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage, type Language } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { Receipts, chatKey } from '../protocol/receipts'
import type { RemoteChat, RemoteChatHistoryPage, RemoteDevice, RemoteMessage, RemoteTurnSummary, WebMessage } from '../protocol/types'
import { idleVoice, type Engine, type EngineState } from '../sync/engine'
import { ChatView } from './ChatView'
import type { EngineLike } from './engineLike'
import { TurnDetails } from './TurnDetails'

const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const fetchTurn = vi.fn<Engine['fetchTurnDetail']>()
const fetchHistory = vi.fn<Engine['fetchChatHistory']>()
const writeText = vi.fn(async (_text: string) => {})

let root: Root, container: HTMLElement
const render = (node: ReactNode) => act(async () => root.render(node))
const button = (text: string) => [...container.querySelectorAll('button')].find((item) => item.textContent?.includes(text) || item.getAttribute('aria-label') === text)
const press = (text: string) => act(async () => {
  const target = button(text)
  if (!target) throw new Error(`No button: ${text}`)
  target.click()
})

beforeEach(() => {
  ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  setLanguage('en')
  for (const mock of [fetchTurn, fetchHistory, writeText]) mock.mockClear()
  fetchTurn.mockReset()
  fetchHistory.mockReset()
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } })
  container = document.createElement('div')
  document.body.appendChild(container)
  root = createRoot(container)
})
afterEach(() => { act(() => root.unmount()); container.remove() })

describe('details of one turn', () => {
  const show = (summary: Partial<RemoteTurnSummary>, macOnline = true, lang: Language = 'en') => {
    setLanguage(lang)
    return render(<TurnDetails engine={{ fetchTurnDetail: fetchTurn } as unknown as EngineLike} deviceID={deviceID} chatID="c" summary={{ id: 'a1', ...summary }} macOnline={macOnline} lang={lang} />)
  }

  it('shows only what the turn has and loads nothing before a section opens', async () => {
    await show({ actions: 3 })
    expect([...container.querySelectorAll('button')].map((item) => item.textContent)).toEqual(['Actions · 3'])
    await show({ thinking: true, thinkingSeconds: 12, planDone: 2, planTotal: 3 }, true, 'ru')
    expect([...container.querySelectorAll('button')].map((item) => item.textContent)).toEqual(['Размышления · 12 с', 'План · 2/3'])
    await show({})
    expect(container.innerHTML).toBe('')
    expect(fetchTurn).not.toHaveBeenCalled()
  })

  it('pages the thinking with the offset of the Mac and shows titles in bold', async () => {
    fetchTurn.mockResolvedValueOnce({ text: '**First 😀**\n\nBody ', offset: 0, nextOffset: 17, capped: true }).mockResolvedValueOnce({ text: 'continues', offset: 17 })
    await show({ thinking: true })
    await press('Thinking')
    expect(container.querySelector('.turn-thinking strong')?.textContent).toBe('First 😀')
    expect(container.textContent).not.toContain('**')
    expect(container.textContent).toContain(s('turnCappedNote'))
    await press(s('archiveLoadMore'))
    expect(fetchTurn.mock.calls).toEqual([[deviceID, 'c', 'a1', 'thinking', {}], [deviceID, 'c', 'a1', 'thinking', { offset: 17 }]])
    expect(container.querySelector('.turn-thinking')?.textContent).toContain('Body continues')
    expect(button(s('archiveLoadMore'))).toBeUndefined()
  })

  it('lists actions, then opens one with its command and paged output', async () => {
    fetchTurn.mockImplementation(async (_device, _chat, _turn, section, opts) => {
      if (section === 'step') return opts?.offset ? { text: 'line 2', offset: 7 } : { text: 'line 1\n', offset: 0, nextOffset: 7, command: 'npm test\nnpm run build', status: 'completed', exitCode: 0, seconds: 5, locations: ['a.ts'] }
      if (opts?.offset) return { steps: [{ id: 's3', title: 'Edit', badge: 'MCP', status: 'awaitingApproval' }], offset: 2, totalSteps: 3 }
      return {
        steps: [{ id: 's1', title: 'npm test', command: 'npm test', status: 'completed', exitCode: 0, seconds: 5, hasDetail: true }, { id: 's2', title: 'Read file', failed: true, status: 'failed', exitCode: 2, locations: ['…/src/a.ts:4'] }],
        offset: 0, nextOffset: 2, totalSteps: 3,
      }
    })
    await show({ actions: 3 })
    await press('Actions')
    await press(s('archiveLoadMore'))
    const rows = [...container.querySelectorAll('.turn-action-row')]
    expect(rows.map((row) => row.textContent)).toEqual(['1$ npm testDone5s', '2Read file…/src/a.ts:4Failed · exit 2', '3EditMCPAwaiting approval'])
    expect(rows.map((row) => row.tagName)).toEqual(['BUTTON', 'DIV', 'DIV'])

    await press('$ npm test')
    expect(fetchTurn).toHaveBeenLastCalledWith(deviceID, 'c', 'a1', 'step', { step: 's1' })
    expect(container.querySelector('.turn-action-detail')?.textContent).toContain('Done · exit 0')
    await press(s('copyCommand'))
    expect(writeText).toHaveBeenLastCalledWith('npm test\nnpm run build')
    await press(s('archiveLoadMore'))
    expect(fetchTurn).toHaveBeenLastCalledWith(deviceID, 'c', 'a1', 'step', { step: 's1', offset: 7 })
    expect(container.querySelector('.turn-output')?.textContent).toBe('line 1\nline 2')
    await press(s('copyOutput'))
    expect(writeText).toHaveBeenLastCalledWith('line 1\nline 2')
  })

  it('shows the plan of the turn as a checklist', async () => {
    fetchTurn.mockResolvedValue({ plan: { explanation: 'Why', steps: [{ title: 'One', status: 'completed' }, { title: 'Two', status: 'in_progress' }] } })
    await show({ planDone: 1, planTotal: 2 })
    await press('Plan · 1/2')
    expect(container.querySelector('.agent-plan-explanation')?.textContent).toBe('Why')
    expect([...container.querySelectorAll('.agent-plan-step')].map((item) => item.className)).toEqual(['agent-plan-step completed', 'agent-plan-step in_progress'])
  })

  it.each<Language>(['ru', 'en'])('says in %s that the Mac is offline, and loads when it returns', async (lang) => {
    await show({ thinking: true }, false, lang)
    await press(lang === 'ru' ? 'Размышления' : 'Thinking')
    expect(container.textContent).toContain(lang === 'ru' ? 'Mac не в сети' : 'The Mac is offline')
    expect(fetchTurn).not.toHaveBeenCalled()
    fetchTurn.mockRejectedValueOnce(new Error('mac_offline')).mockResolvedValueOnce({ text: 'Done thinking' })
    await show({ thinking: true }, true, lang)
    expect(container.textContent).toContain(s('turnMacOffline'))
    await press(s('tryAgain'))
    expect(container.textContent).toContain('Done thinking')
  })

  it('offers a retry after a failure', async () => {
    fetchTurn.mockRejectedValueOnce(new Error('timeout')).mockResolvedValueOnce({ notFound: true }).mockResolvedValueOnce({ unavailable: true })
    await show({ thinking: true })
    await press('Thinking')
    for (const [index, key] of (['turnLoadFailed', 'turnNotFound', 'turnUnavailable'] satisfies StringKey[]).entries()) {
      if (index) await press(s('tryAgain'))
      expect(container.querySelector('[role=alert]')?.textContent).toContain(s(key))
    }
    expect(fetchTurn).toHaveBeenCalledTimes(3)
  })
})

describe('history of the open chat', () => {
  const at = '2026-12-01T10:00:00Z'
  const message = (index: number, fields: Partial<RemoteMessage> = {}): RemoteMessage =>
    ({ id: `m${index}`, role: index % 2 ? 'assistant' : 'user', text: `Text ${index}`, ...fields })
  const range = (from: number, to: number, fields?: Partial<RemoteMessage>) => Array.from({ length: to - from }, (_, index) => message(from + index, fields))
  const makeChat = (fields: Partial<RemoteChat>): RemoteChat =>
    ({ id: 'c', project, title: 'Chat', running: false, web: true, approvals: [], messages: range(60, 80, { at }), totalMessages: 80, ...fields })
  let engine: EngineLike | null = null
  beforeEach(() => { engine = null })
  const showChat = (chat: RemoteChat, { online = true, web }: { online?: boolean; web?: WebMessage[] } = {}) => {
    const device: RemoteDevice = { id: deviceID, owner: 'o', name: 'Mac', seen: '', projects: [project], snapshot: { version: 1, projects: [{ id: project, name: 'p' }], chats: [chat] } }
    const state: EngineState = {
      connection: 'connected', error: null, checkingConnection: false, checkResult: null, synced: true, devices: [device], commands: [], own: new Set(),
      macs: new Map(online ? [[deviceID, null]] : []), macOfflineReason: new Map(), hostLoad: new Map(), linkFailure: null, receipts: new Receipts(), outgoing: [], settledCreations: new Set(), undelivered: new Set(), inFlight: new Set(), chatErrors: {},
      web: web ? { [chatKey(deviceID, chat.id)]: { messages: web, loading: false, stale: false, error: null } } : {},
      lastActive: {}, webTables: true, readCompletions: {}, voice: idleVoice, live: {},
    }
    // One engine for all renders of a test, as in the app.
    engine ??= {
      owner: 'o', subscribe: () => () => {}, getState: () => state, watch() {}, perform: async () => null, markRead: async () => true, isBlocked: () => false, cancelVoice() {},
      fetchChatHistory: fetchHistory, fetchTurnDetail: fetchTurn,
    } as unknown as EngineLike
    return render(<ChatView engine={engine} state={state} device={device} chatID={chat.id} onOpen={() => {}} />)
  }
  const ids = () => [...container.querySelectorAll<HTMLElement>('article')].map((item) => item.dataset.messageId)
  const names = (from: number, to: number) => range(from, to).map((item) => item.id)
  const scroller = () => {
    const element = container.querySelector<HTMLElement>('.transcript')!
    // Every message is 100 px high.
    Object.defineProperty(element, 'scrollHeight', { configurable: true, get: () => element.querySelectorAll('article').length * 100 })
    Object.defineProperty(element, 'clientHeight', { configurable: true, get: () => 500 })
    return element
  }
  const scrollTo = async (top: number) => {
    const element = scroller()
    await act(async () => {
      element.scrollTop = top
      element.dispatchEvent(new Event('scroll'))
    })
  }

  it('loads older pages on scroll up and keeps the place of the reader', async () => {
    let answer: (page: RemoteChatHistoryPage) => void = () => {}
    fetchHistory.mockImplementation(() => new Promise((resolve) => { answer = resolve }))
    await showChat(makeChat({}))
    await scrollTo(800)
    expect(fetchHistory).not.toHaveBeenCalled()
    await scrollTo(120)
    await scrollTo(110)
    expect(fetchHistory.mock.calls).toEqual([[deviceID, 'c', 'm60']])
    await act(async () => answer({ messages: range(20, 60, { at, duration: 65 }), before: 'm20', total: 80, turnSummaries: [{ id: 'm21', actions: 4 }] }))
    expect(ids()).toEqual(names(20, 80))
    expect(scroller().scrollTop).toBe(110 + 4000)
    expect(container.querySelector('[data-message-id=m21] time')?.getAttribute('datetime')).toBe(at)
    expect(container.querySelector('[data-message-id=m21] .message-duration')?.textContent).toBe('Worked for 1m 5s')
    expect((container.querySelector('[data-message-id=m21]')!.previousElementSibling as HTMLElement).textContent).toBe('Actions · 4')

    await scrollTo(50)
    expect(fetchHistory).toHaveBeenLastCalledWith(deviceID, 'c', 'm20')
    await act(async () => answer({ messages: range(0, 20), total: 80 }))
    expect(ids()).toEqual(names(0, 80))
    await scrollTo(10)
    expect(fetchHistory).toHaveBeenCalledTimes(2)
    expect(container.querySelector('.history-more')).toBeNull()
  })

  it('adds times to messages of the cloud without replacing their text', async () => {
    const web = range(0, 80).map((item, index): WebMessage => ({ ...item, seq: index, text: `Full ${index}`, images: null }))
    fetchHistory.mockImplementation(async (_device, _chat, before) => (before === 'm60'
      ? { messages: range(30, 60, { at, truncated: true }), before: 'm30', total: 80 } : { messages: range(0, 30, { at }), total: 80, turnSummaries: [{ id: 'm1', thinking: true }] }))
    await showChat(makeChat({}), { web })
    expect(container.querySelector('.history-more')).toBeNull()
    expect(container.querySelector('[data-message-id=m5] time')).toBeNull()
    await scrollTo(100)
    expect(fetchHistory.mock.calls.map((call) => call[2])).toEqual(['m60', 'm30'])
    expect(ids()).toEqual(names(0, 80))
    expect(container.querySelector('[data-message-id=m5] time')?.getAttribute('datetime')).toBe(at)
    expect(container.querySelector('[data-message-id=m40]')?.textContent).toContain('Full 40')
    expect(container.textContent).not.toContain(s('messageTruncated'))
    expect(button('Thinking')).toBeDefined()
    expect(scroller().scrollTop).toBe(100)
  })

  it('offers a retry after a failure, and says when the Mac is offline', async () => {
    fetchHistory.mockRejectedValueOnce(new Error('timeout')).mockResolvedValueOnce({ messages: range(40, 60), before: 'm40', total: 80 })
    await showChat(makeChat({}))
    await scrollTo(0)
    expect(container.querySelector('.history-more')?.textContent).toContain(s('historyLoadFailed'))
    await scrollTo(20)
    expect(fetchHistory).toHaveBeenCalledTimes(1)
    await press(s('tryAgain'))
    expect(ids()).toEqual(names(40, 80))

    await showChat(makeChat({}), { online: false })
    expect(container.querySelector('.history-more')?.textContent).toBe(s('historyMacOffline'))
    await scrollTo(0)
    expect(fetchHistory).toHaveBeenCalledTimes(2)
  })

  it('keeps messages that a new snapshot pushes out, and drops the history of another chat', async () => {
    fetchHistory.mockResolvedValue({ messages: range(40, 60), before: 'm40', total: 80 })
    await showChat(makeChat({}))
    await press(s('archiveLoadEarlier'))
    await showChat(makeChat({ messages: range(62, 82), totalMessages: 82 }))
    expect(ids()).toEqual(names(40, 82))
    await showChat(makeChat({ id: 'other', messages: range(0, 2), totalMessages: 2 }))
    expect(ids()).toEqual(names(0, 2))
    await showChat(makeChat({}))
    expect(ids()).toEqual(names(60, 80))
  })

  it('leaves a history that the chat no longer has', async () => {
    fetchHistory.mockResolvedValue({ messages: range(40, 60), before: 'm40', total: 80 })
    await showChat(makeChat({}))
    await press(s('archiveLoadEarlier'))
    await showChat(makeChat({ messages: range(30, 50), totalMessages: 50 }))
    expect(ids()).toEqual(names(30, 50))
  })

  it('places summaries by turn and leaves the plan of the plan card out', async () => {
    const plan = { steps: [{ title: 'One', status: 'completed' }, { title: 'Two', status: 'pending' }] }
    await showChat(makeChat({
      messages: range(0, 5), totalMessages: 5, plan,
      turnSummaries: [{ id: 'leading', actions: 1 }, { id: 'm1', planDone: 2, planTotal: 2 }, { id: 'm3', actions: 2, planDone: 1, planTotal: 2 }, { id: 'm4', after: true, actions: 3 }],
    }))
    const order = [...container.querySelectorAll<HTMLElement>('article, .turn-details')].map((item) => item.dataset.messageId ?? item.textContent)
    expect(order).toEqual(['Actions · 1', 'm0', 'Plan · 2/2', 'm1', 'm2', 'Actions · 2', 'm3', 'm4', 'Actions · 3'])
  })

  it('keeps the old note for a Mac that does not count the messages', async () => {
    await showChat(makeChat({ totalMessages: null }), { web: range(0, 500).map((item, index) => ({ ...item, seq: index })) })
    expect(container.textContent).toContain(s('olderOnMac'))
    await scrollTo(0)
    expect(fetchHistory).not.toHaveBeenCalled()
  })
})
