// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot } from 'react-dom/client'
import { afterEach, describe, expect, it } from 'vitest'
import { Receipts, chatKey } from '../protocol/receipts'
import type { RemoteChat, RemoteDevice, WebMessage } from '../protocol/types'
import { idleVoice, type EngineState } from '../sync/engine'
import { ChatView } from './ChatView'
import {
  UNREAD_TOP_OFFSET_PX,
  computeOpenScrollTop,
  findUnreadAnchorMessageID,
  isNearBottom,
} from './chatScroll'
import type { EngineLike } from './engineLike'

const DEVICE_ID = '22222222-2222-4222-8222-222222222222'
const PROJECT_ID = '33333333-3333-4333-8333-333333333333'

function makeMessages(roles: Array<'user' | 'assistant'>, prefix = 'm'): WebMessage[] {
  return roles.map((role, index) => ({
    id: `${prefix}-${index}`,
    seq: index + 1,
    role,
    text: `${role} message ${index}`,
  }))
}

function makeDevice(chat: RemoteChat): RemoteDevice {
  return {
    id: DEVICE_ID,
    owner: '11111111-1111-4111-8111-111111111111',
    name: 'Test Mac',
    seen: '2026-12-20T00:00:00.000Z',
    revision: 1,
    projects: [PROJECT_ID],
    snapshot: {
      version: 1,
      projects: [{ id: PROJECT_ID, name: 'switchboard' }],
      chats: [chat],
    },
  }
}

function makeChat(id: string, overrides: Partial<RemoteChat> = {}): RemoteChat {
  return {
    id,
    project: PROJECT_ID,
    title: 'Scroll Test Chat',
    running: false,
    updated: '2026-12-20T00:00:00.000Z',
    web: true,
    webMessages: 0,
    messages: [],
    approvals: [],
    interactions: [],
    ...overrides,
  }
}

function makeState(
  device: RemoteDevice,
  chatID: string,
  web?: { messages: WebMessage[] | null; loading: boolean; stale?: boolean },
): EngineState {
  return {
    connection: 'connected',
    error: null,
    synced: true,
    devices: [device],
    commands: [],
    own: new Set(),
    macs: new Map([[DEVICE_ID, null]]),
    receipts: new Receipts(),
    outgoing: [],
    undelivered: new Set(),
    inFlight: new Set(),
    chatErrors: {},
    web: web
      ? {
          [chatKey(DEVICE_ID, chatID)]: {
            messages: web.messages,
            loading: web.loading,
            stale: web.stale ?? false,
            error: null,
          },
        }
      : {},
    lastActive: {},
    webTables: true,
    readCompletions: {},
    voice: idleVoice, live: {},
  }
}

function makeEngine(getState: () => EngineState): EngineLike {
  return {
    owner: '11111111-1111-4111-8111-111111111111',
    subscribe: () => () => {},
    getState,
    watch() {},
    perform: async () => null,
    markRead: async () => true,
    isBlocked: () => false,
    checkDelivery: async () => {},
    resend: async () => {},
    discard() {},
    retry: async () => {},
    forget() {},
    clearError() {},
    toggleVoice: async () => {},
    cancelVoice() {},
  }
}

function mockScrollMetrics(
  scroller: HTMLElement,
  { scrollHeight, clientHeight }: { scrollHeight: number; clientHeight: number },
  anchorTops: Record<string, number> = {},
) {
  Object.defineProperty(scroller, 'scrollHeight', { configurable: true, get: () => scrollHeight })
  Object.defineProperty(scroller, 'clientHeight', { configurable: true, get: () => clientHeight })
  scroller.getBoundingClientRect = () =>
    ({ top: 0, bottom: clientHeight, left: 0, right: 800, width: 800, height: clientHeight, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect

  for (const [id, contentTop] of Object.entries(anchorTops)) {
    const node = scroller.querySelector<HTMLElement>(`[data-message-id="${id}"]`)
    if (node) {
      node.getBoundingClientRect = () =>
        ({
          top: contentTop - scroller.scrollTop,
          bottom: contentTop - scroller.scrollTop + 400,
          left: 0,
          right: 760,
          width: 760,
          height: 400,
          x: 0,
          y: contentTop - scroller.scrollTop,
          toJSON: () => ({}),
        }) as DOMRect
    }
  }
}

describe('chatScroll helpers', () => {
  it('finds the first message of the trailing unread assistant block', () => {
    const msgs = makeMessages(['user', 'assistant', 'user', 'assistant', 'assistant'])
    expect(findUnreadAnchorMessageID(msgs, true)).toBe('m-3')
    expect(findUnreadAnchorMessageID(msgs, false)).toBeNull()
  })

  it('returns null when unread chat ends with a user message or has no messages', () => {
    expect(findUnreadAnchorMessageID(makeMessages(['user', 'assistant', 'user']), true)).toBeNull()
    expect(findUnreadAnchorMessageID([], true)).toBeNull()
  })

  it('handles assistant-only transcripts (e.g. scheduled jobs)', () => {
    expect(findUnreadAnchorMessageID(makeMessages(['assistant', 'assistant']), true)).toBe('m-0')
  })

  it('lands on unread anchor when unread reply is taller than viewport, else bottom', () => {
    expect(computeOpenScrollTop({ scrollHeight: 4000, clientHeight: 600, anchorTop: 2200 })).toEqual({
      top: 2200 - UNREAD_TOP_OFFSET_PX,
      mode: 'unread',
    })
    expect(computeOpenScrollTop({ scrollHeight: 4000, clientHeight: 600, anchorTop: 3700 })).toEqual({
      top: 3400,
      mode: 'bottom',
    })
    expect(computeOpenScrollTop({ scrollHeight: 4000, clientHeight: 600, anchorTop: null })).toEqual({
      top: 3400,
      mode: 'bottom',
    })
    expect(computeOpenScrollTop({ scrollHeight: 300, clientHeight: 600, anchorTop: 100 })).toEqual({
      top: 0,
      mode: 'bottom',
    })
  })

  it('checks near-bottom threshold accurately', () => {
    expect(isNearBottom(2000, 1400, 600)).toBe(true)
    expect(isNearBottom(2000, 1321, 600)).toBe(true)
    expect(isNearBottom(2000, 1320, 600)).toBe(false)
  })
})

describe('ChatView scroll behavior on open, hydration, and manual scroll', () => {
  const originalResizeObserver = globalThis.ResizeObserver
  const originalRAF = globalThis.requestAnimationFrame
  const originalCAF = globalThis.cancelAnimationFrame

  afterEach(() => {
    globalThis.ResizeObserver = originalResizeObserver
    globalThis.requestAnimationFrame = originalRAF
    globalThis.cancelAnimationFrame = originalCAF
    document.body.innerHTML = ''
  })

  function setupResizeObserverMock() {
    let callback: ResizeObserverCallback | null = null
    class MockResizeObserver {
      constructor(cb: ResizeObserverCallback) {
        callback = cb
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    globalThis.ResizeObserver = MockResizeObserver as unknown as typeof ResizeObserver
    return () => {
      if (callback) callback([], {} as ResizeObserver)
    }
  }

  it('scrolls to bottom on open and stays at bottom after hydration and content-visibility growth', () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const triggerResize = setupResizeObserverMock()
    globalThis.requestAnimationFrame = ((cb: FrameRequestCallback) => {
      cb(0)
      return 1
    }) as typeof requestAnimationFrame
    globalThis.cancelAnimationFrame = () => {}

    const container = document.createElement('div')
    document.body.appendChild(container)
    const root = createRoot(container)

    const chatID = 'chat-read-bottom'
    const initialMsgs = makeMessages(['user', 'assistant'])
    const chat = makeChat(chatID, { webMessages: 6, messages: initialMsgs.map(({ id, role, text }) => ({ id, role, text })) })
    const device = makeDevice(chat)
    let state = makeState(device, chatID, { messages: null, loading: true })
    const engine = makeEngine(() => state)

    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
    })

    const scroller = container.querySelector<HTMLElement>('.transcript')!
    expect(scroller).toBeTruthy()

    // Simulate initial layout height and ResizeObserver firing (as happens with content-visibility: auto).
    mockScrollMetrics(scroller, { scrollHeight: 1200, clientHeight: 500 })
    act(() => { triggerResize() })
    expect(scroller.scrollTop).toBe(700)

    // Browser fires async scroll event after programmatic scrollTop, while content grows further.
    mockScrollMetrics(scroller, { scrollHeight: 2000, clientHeight: 500 })
    act(() => { scroller.dispatchEvent(new Event('scroll')) })
    expect(scroller.scrollTop).toBe(1500)

    // IndexedDB / network hydration arrives with full history (same last message, expanded earlier messages).
    const hydratedMsgs = makeMessages(['user', 'assistant', 'user', 'assistant', 'user', 'assistant'])
    state = makeState(device, chatID, { messages: hydratedMsgs, loading: false })
    mockScrollMetrics(scroller, { scrollHeight: 3600, clientHeight: 500 })
    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
    })
    expect(scroller.scrollTop).toBe(3100)

    act(() => { root.unmount() })
  })

  it('scrolls to the start of a tall unread reply on open and preserves alignment across hydration', () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const triggerResize = setupResizeObserverMock()
    globalThis.requestAnimationFrame = () => 1
    globalThis.cancelAnimationFrame = () => {}

    const container = document.createElement('div')
    document.body.appendChild(container)
    const root = createRoot(container)

    const chatID = 'chat-unread-tall'
    const msgs = makeMessages(['user', 'assistant', 'user', 'assistant', 'assistant'])
    const chat = makeChat(chatID, {
      unread: true,
      unreadCompletionID: 'turn:1',
      webMessages: msgs.length,
    })
    const device = makeDevice(chat)
    let state = makeState(device, chatID, { messages: msgs, loading: false })
    const engine = makeEngine(() => state)

    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
    })

    const scroller = container.querySelector<HTMLElement>('.transcript')!
    // Unread block starts at m-3 (y=1800) and extends well below viewport (scrollHeight=4000, clientHeight=600).
    mockScrollMetrics(scroller, { scrollHeight: 4000, clientHeight: 600 }, { 'm-3': 1800 })
    act(() => { triggerResize() })

    expect(scroller.scrollTop).toBe(1800 - UNREAD_TOP_OFFSET_PX)
    // Jump-to-latest button should be visible because we landed above the bottom.
    expect(container.querySelector('.jump-button')?.classList.contains('visible')).toBe(true)

    // Programmatic scroll event should not break unread anchoring when layout expands above m-3.
    act(() => { scroller.dispatchEvent(new Event('scroll')) })
    mockScrollMetrics(scroller, { scrollHeight: 5200, clientHeight: 600 }, { 'm-3': 3000 })
    act(() => { triggerResize() })
    expect(scroller.scrollTop).toBe(3000 - UNREAD_TOP_OFFSET_PX)

    act(() => { root.unmount() })
  })

  it('preserves manual user scroll-up across incremental updates and resumes follow-bottom when returning to bottom', () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const triggerResize = setupResizeObserverMock()
    globalThis.requestAnimationFrame = () => 1
    globalThis.cancelAnimationFrame = () => {}

    const container = document.createElement('div')
    document.body.appendChild(container)
    const root = createRoot(container)

    const chatID = 'chat-manual-scroll'
    const msgs = makeMessages(['user', 'assistant', 'user', 'assistant'])
    const chat = makeChat(chatID, { webMessages: msgs.length })
    const device = makeDevice(chat)
    let state = makeState(device, chatID, { messages: msgs, loading: false })
    const engine = makeEngine(() => state)

    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
    })

    const scroller = container.querySelector<HTMLElement>('.transcript')!
    mockScrollMetrics(scroller, { scrollHeight: 3000, clientHeight: 600 })
    act(() => { triggerResize() })
    expect(scroller.scrollTop).toBe(2400)

    // User manually scrolls up to read history.
    scroller.scrollTop = 450
    act(() => { scroller.dispatchEvent(new Event('scroll')) })
    expect(container.querySelector('.jump-button')?.classList.contains('visible')).toBe(true)

    // Incremental streaming update arrives and grows scrollHeight.
    const nextMsgs = [...msgs, { id: 'm-4', seq: 5, role: 'assistant', text: 'New streaming reply' }]
    state = makeState(device, chatID, { messages: nextMsgs, loading: false })
    mockScrollMetrics(scroller, { scrollHeight: 3500, clientHeight: 600 })
    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
      triggerResize()
    })

    // User must stay at 450, NOT yanked to bottom.
    expect(scroller.scrollTop).toBe(450)

    // User scrolls back to the bottom.
    scroller.scrollTop = 2900
    act(() => { scroller.dispatchEvent(new Event('scroll')) })
    expect(container.querySelector('.jump-button')?.classList.contains('visible')).toBe(false)

    // Next incremental update follows the bottom again.
    const thirdMsgs = [...nextMsgs, { id: 'm-5', seq: 6, role: 'assistant', text: 'Another reply' }]
    state = makeState(device, chatID, { messages: thirdMsgs, loading: false })
    mockScrollMetrics(scroller, { scrollHeight: 3900, clientHeight: 600 })
    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
    })
    expect(scroller.scrollTop).toBe(3300)

    act(() => { root.unmount() })
  })
})
