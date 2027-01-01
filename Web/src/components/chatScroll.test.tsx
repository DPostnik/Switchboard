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
  captureViewportAnchor,
  computeAnchoredScrollTop,
  computeOpenScrollTop,
  findUnreadAnchorMessageID,
  followsBottom,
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
    checkingConnection: false,
    checkResult: null,
    synced: true,
    devices: [device],
    commands: [],
    own: new Set(),
    macs: new Map([[DEVICE_ID, null]]), macOfflineReason: new Map(), hostLoad: new Map(), linkFailure: null,
    receipts: new Receipts(),
    outgoing: [],
    settledCreations: new Set(),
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
    checkConnection: async () => {},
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

  it('stops following on a small move up, but not when the content became shorter', () => {
    expect(followsBottom(1400, 2000, 1370, 600)).toBe(false)
    expect(followsBottom(1300, 2000, 1370, 600)).toBe(true)
    expect(followsBottom(1400, 1900, 1300, 600)).toBe(true)
    expect(followsBottom(null, 2000, 1000, 600)).toBe(false)
  })

  it('computes anchored scrollTop delta when content above grows or shrinks', () => {
    expect(computeAnchoredScrollTop(880, 6000, 600, 400, 4400)).toBe(4880)
    expect(computeAnchoredScrollTop(4880, 5976, 600, 4400, 4376)).toBe(4856)
    expect(computeAnchoredScrollTop(880, 6000, 600, 400, 400)).toBeNull()
    expect(computeAnchoredScrollTop(880, 2000, 600, 400, 4000)).toBe(1400)
  })

  it('ignores unmeasured 0x0 message nodes when capturing a viewport anchor', () => {
    const scroller = document.createElement('div')
    const msg = document.createElement('article')
    msg.dataset.messageId = 'm-0'
    scroller.appendChild(msg)
    scroller.scrollTop = 1200
    scroller.getBoundingClientRect = () =>
      ({ top: 0, bottom: 600, left: 0, right: 800, width: 800, height: 600, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect
    msg.getBoundingClientRect = () =>
      ({ top: 0, bottom: 0, left: 0, right: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect
    expect(captureViewportAnchor(scroller)).toBeNull()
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

  it('preserves scroll position near the latest messages when older messages load above after a slight scroll up', () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const triggerResize = setupResizeObserverMock()
    globalThis.requestAnimationFrame = () => 1
    globalThis.cancelAnimationFrame = () => {}

    const container = document.createElement('div')
    document.body.appendChild(container)
    const root = createRoot(container)

    const chatID = 'chat-prepend-after-scroll-up'
    // Snapshot initially carries only the latest 4 messages while full history is still loading.
    const recentMsgs: WebMessage[] = [
      { id: 'tail-1', seq: 21, role: 'user', text: 'Recent question 1' },
      { id: 'tail-2', seq: 22, role: 'assistant', text: 'Recent answer 1' },
      { id: 'tail-3', seq: 23, role: 'user', text: 'Recent question 2' },
      { id: 'tail-4', seq: 24, role: 'assistant', text: 'Recent answer 2' },
    ]
    const chat = makeChat(chatID, {
      webMessages: 24,
      messages: recentMsgs.map(({ id, role, text }) => ({ id, role, text })),
    })
    const device = makeDevice(chat)
    let state = makeState(device, chatID, { messages: null, loading: true })
    const engine = makeEngine(() => state)

    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
    })

    const scroller = container.querySelector<HTMLElement>('.transcript')!
    mockScrollMetrics(
      scroller,
      { scrollHeight: 1600, clientHeight: 600 },
      { 'tail-1': 0, 'tail-2': 400, 'tail-3': 800, 'tail-4': 1200 },
    )
    act(() => { triggerResize() })
    expect(scroller.scrollTop).toBe(1000)

    // User scrolls up slightly (120 px) from the bottom.
    scroller.scrollTop = 880
    act(() => { scroller.dispatchEvent(new Event('scroll')) })
    expect(container.querySelector('.jump-button')?.classList.contains('visible')).toBe(true)

    // 20 older messages finish loading above the snapshot tail (+8000 px).
    const olderMsgs = makeMessages(
      Array.from({ length: 20 }, (_, i) => (i % 2 === 0 ? 'user' : 'assistant')),
      'older',
    )
    const allMsgs = [...olderMsgs, ...recentMsgs]
    state = makeState(device, chatID, { messages: allMsgs, loading: false })
    const prependedOffset = 8000
    const nextAnchorTops: Record<string, number> = {
      'tail-1': prependedOffset,
      'tail-2': prependedOffset + 400,
      'tail-3': prependedOffset + 800,
      'tail-4': prependedOffset + 1200,
    }
    olderMsgs.forEach((msg, index) => {
      nextAnchorTops[msg.id] = index * 400
    })

    act(() => {
      // Simulate DOM height growth before useLayoutEffect aligns the viewport.
      mockScrollMetrics(scroller, { scrollHeight: 1600 + prependedOffset, clientHeight: 600 }, nextAnchorTops)
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
      // Update newly inserted nodes' bounding rects and trigger ResizeObserver as layout settles.
      mockScrollMetrics(scroller, { scrollHeight: 1600 + prependedOffset, clientHeight: 600 }, nextAnchorTops)
      triggerResize()
    })

    // Viewport stays anchored 120 px above the bottom instead of jumping to scrollTop=880 (the beginning).
    expect(scroller.scrollTop).toBe(880 + prependedOffset)

    // Async scroll event from the programmatic compensation must not reset userScrolled or jump.
    act(() => { scroller.dispatchEvent(new Event('scroll')) })
    expect(scroller.scrollTop).toBe(880 + prependedOffset)

    // Additional content-visibility expansion above (+600 px) also preserves the reading position.
    const expandedOffset = prependedOffset + 600
    mockScrollMetrics(
      scroller,
      { scrollHeight: 1600 + expandedOffset, clientHeight: 600 },
      { ...nextAnchorTops, 'tail-2': expandedOffset + 400, 'tail-3': expandedOffset + 800, 'tail-4': expandedOffset + 1200 },
    )
    act(() => { triggerResize() })
    expect(scroller.scrollTop).toBe(880 + expandedOffset)

    // Streaming new text below while scrolled up does not move scrollTop.
    const streamedMsgs = [...allMsgs, { id: 'tail-5', seq: 25, role: 'assistant', text: 'Streaming below' }]
    state = makeState(device, chatID, { messages: streamedMsgs, loading: false })
    mockScrollMetrics(
      scroller,
      { scrollHeight: 2000 + expandedOffset, clientHeight: 600 },
      { ...nextAnchorTops, 'tail-2': expandedOffset + 400, 'tail-3': expandedOffset + 800, 'tail-4': expandedOffset + 1200, 'tail-5': expandedOffset + 1600 },
    )
    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
      triggerResize()
    })
    expect(scroller.scrollTop).toBe(880 + expandedOffset)

    // Returning from background (visibilitychange) preserves scroll position.
    Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'hidden' })
    act(() => { document.dispatchEvent(new Event('visibilitychange')) })
    Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'visible' })
    act(() => { document.dispatchEvent(new Event('visibilitychange')) })
    expect(scroller.scrollTop).toBe(880 + expandedOffset)

    act(() => { root.unmount() })
  })

  /** An open chat, measured and aligned once. */
  function openMeasured(chatID: string, unread: boolean, anchors: Record<string, number> = {}) {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const triggerResize = setupResizeObserverMock()
    globalThis.requestAnimationFrame = () => 1
    globalThis.cancelAnimationFrame = () => {}
    const container = document.body.appendChild(document.createElement('div'))
    const root = createRoot(container)
    const messages = makeMessages(['user', 'assistant', 'user', 'assistant'])
    const device = makeDevice(makeChat(chatID, { webMessages: 4, ...(unread ? { unread: true, unreadCompletionID: 'turn:1' } : {}) }))
    const state = makeState(device, chatID, { messages, loading: false })
    const engine = makeEngine(() => state)
    act(() => root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />))
    const scroller = container.querySelector<HTMLElement>('.transcript')!
    const resize = (scrollHeight: number) => {
      mockScrollMetrics(scroller, { scrollHeight, clientHeight: 600 }, anchors)
      act(() => { triggerResize() })
    }
    const scroll = () => act(() => { scroller.dispatchEvent(new Event('scroll')) })
    resize(3000)
    return { scroller, resize, scroll, close: () => act(() => root.unmount()) }
  }

  it('takes only one scroll event for its own scroll, so a return to the same place counts as reading', () => {
    const { scroller, resize, scroll, close } = openMeasured('chat-consume', true, { 'm-3': 1000 })
    const opened = 1000 - UNREAD_TOP_OFFSET_PX
    expect(scroller.scrollTop).toBe(opened)
    scroll()
    // A second event at that place is the reader's: the unread anchor no longer holds the transcript.
    scroll()
    scroller.scrollTop = opened + 300
    resize(3400)
    expect(scroller.scrollTop).toBe(opened + 300)
    close()
  })

  it('does not pull back a reader whose scroll event has not arrived yet', () => {
    for (const [unread, opened, moved] of [[true, 1000 - UNREAD_TOP_OFFSET_PX, 1300], [false, 2400, 2000]] as const) {
      const { scroller, resize, scroll, close } = openMeasured('chat-pending-' + unread, unread, { 'm-3': 1000 })
      expect(scroller.scrollTop).toBe(opened)
      scroll()
      scroller.scrollTop = moved
      resize(3400)
      expect(scroller.scrollTop).toBe(moved)
      close()
    }
  })

  it('leaves the end on a small scroll up and follows again on the way down', () => {
    const { scroller, resize, scroll, close } = openMeasured('chat-small-up', false)
    scroll()
    scroller.scrollTop = 2370
    scroll()
    resize(3200)
    expect(scroller.scrollTop).toBe(2370)
    scroller.scrollTop = 2590
    scroll()
    resize(3300)
    expect(scroller.scrollTop).toBe(2700)
    close()
  })

  it('keeps position anchored when user starts scrolling up before scroll event arrives and older history prepends', () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const triggerResize = setupResizeObserverMock()
    globalThis.requestAnimationFrame = () => 1
    globalThis.cancelAnimationFrame = () => {}

    const container = document.body.appendChild(document.createElement('div'))
    const root = createRoot(container)

    const chatID = 'chat-pending-scroll-prepend'
    const recentMsgs: WebMessage[] = [
      { id: 'tail-1', seq: 21, role: 'user', text: 'Recent question 1' },
      { id: 'tail-2', seq: 22, role: 'assistant', text: 'Recent answer 1' },
      { id: 'tail-3', seq: 23, role: 'user', text: 'Recent question 2' },
      { id: 'tail-4', seq: 24, role: 'assistant', text: 'Recent answer 2' },
    ]
    const chat = makeChat(chatID, {
      webMessages: 24,
      messages: recentMsgs.map(({ id, role, text }) => ({ id, role, text })),
    })
    const device = makeDevice(chat)
    let state = makeState(device, chatID, { messages: null, loading: true })
    const engine = makeEngine(() => state)

    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
    })

    const scroller = container.querySelector<HTMLElement>('.transcript')!
    mockScrollMetrics(
      scroller,
      { scrollHeight: 1600, clientHeight: 600 },
      { 'tail-1': 0, 'tail-2': 400, 'tail-3': 800, 'tail-4': 1200 },
    )
    act(() => { triggerResize() })
    expect(scroller.scrollTop).toBe(1000)

    // User starts slowly scrolling up (40 px), but the browser has not delivered `scroll` yet.
    scroller.scrollTop = 960

    // Older history (+8000 px) hydrates and prepends above the snapshot tail.
    const olderMsgs = makeMessages(
      Array.from({ length: 20 }, (_, i) => (i % 2 === 0 ? 'user' : 'assistant')),
      'older',
    )
    const allMsgs = [...olderMsgs, ...recentMsgs]
    state = makeState(device, chatID, { messages: allMsgs, loading: false })
    const prependedOffset = 8000
    const nextAnchorTops: Record<string, number> = {
      'tail-1': prependedOffset,
      'tail-2': prependedOffset + 400,
      'tail-3': prependedOffset + 800,
      'tail-4': prependedOffset + 1200,
    }
    olderMsgs.forEach((msg, index) => {
      nextAnchorTops[msg.id] = index * 400
    })

    act(() => {
      mockScrollMetrics(scroller, { scrollHeight: 1600 + prependedOffset, clientHeight: 600 }, nextAnchorTops)
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
      mockScrollMetrics(scroller, { scrollHeight: 1600 + prependedOffset, clientHeight: 600 }, nextAnchorTops)
      triggerResize()
    })

    // Must stay 40 px above the bottom (8960), NOT trapped at 960 (the beginning of the conversation).
    expect(scroller.scrollTop).toBe(960 + prependedOffset)

    // Async scroll event from programmatic compensation preserves the anchored position.
    act(() => { scroller.dispatchEvent(new Event('scroll')) })
    expect(scroller.scrollTop).toBe(960 + prependedOffset)

    act(() => { root.unmount() })
  })

  it('stays at the bottom when iOS rubber-band overscroll coincides with older history prepending', () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const triggerResize = setupResizeObserverMock()
    globalThis.requestAnimationFrame = () => 1
    globalThis.cancelAnimationFrame = () => {}

    const container = document.body.appendChild(document.createElement('div'))
    const root = createRoot(container)

    const chatID = 'chat-rubber-band-prepend'
    const recentMsgs: WebMessage[] = [
      { id: 'tail-1', seq: 21, role: 'user', text: 'Recent question 1' },
      { id: 'tail-2', seq: 22, role: 'assistant', text: 'Recent answer 1' },
      { id: 'tail-3', seq: 23, role: 'user', text: 'Recent question 2' },
      { id: 'tail-4', seq: 24, role: 'assistant', text: 'Recent answer 2' },
    ]
    const chat = makeChat(chatID, {
      webMessages: 24,
      messages: recentMsgs.map(({ id, role, text }) => ({ id, role, text })),
    })
    const device = makeDevice(chat)
    let state = makeState(device, chatID, { messages: null, loading: true })
    const engine = makeEngine(() => state)

    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
    })

    const scroller = container.querySelector<HTMLElement>('.transcript')!
    mockScrollMetrics(
      scroller,
      { scrollHeight: 1600, clientHeight: 600 },
      { 'tail-1': 0, 'tail-2': 400, 'tail-3': 800, 'tail-4': 1200 },
    )
    act(() => { triggerResize() })
    expect(scroller.scrollTop).toBe(1000)

    // iOS rubber-band overscroll slightly past the bottom before `scroll` fires.
    scroller.scrollTop = 1015

    const olderMsgs = makeMessages(
      Array.from({ length: 20 }, (_, i) => (i % 2 === 0 ? 'user' : 'assistant')),
      'older',
    )
    state = makeState(device, chatID, { messages: [...olderMsgs, ...recentMsgs], loading: false })
    const prependedOffset = 8000
    const nextAnchorTops: Record<string, number> = {
      'tail-1': prependedOffset,
      'tail-2': prependedOffset + 400,
      'tail-3': prependedOffset + 800,
      'tail-4': prependedOffset + 1200,
    }
    olderMsgs.forEach((msg, index) => {
      nextAnchorTops[msg.id] = index * 400
    })

    act(() => {
      mockScrollMetrics(scroller, { scrollHeight: 1600 + prependedOffset, clientHeight: 600 }, nextAnchorTops)
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
      mockScrollMetrics(scroller, { scrollHeight: 1600 + prependedOffset, clientHeight: 600 }, nextAnchorTops)
      triggerResize()
    })

    expect(scroller.scrollTop).toBe(1000 + prependedOffset)
    act(() => { root.unmount() })
  })

  it('compensates layout growth above even when scroll fires before ResizeObserver', () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const triggerResize = setupResizeObserverMock()
    globalThis.requestAnimationFrame = () => 1
    globalThis.cancelAnimationFrame = () => {}

    const container = document.body.appendChild(document.createElement('div'))
    const root = createRoot(container)

    const chatID = 'chat-scroll-before-resize'
    const msgs = makeMessages(['user', 'assistant', 'user', 'assistant'])
    const chat = makeChat(chatID, { webMessages: msgs.length })
    const device = makeDevice(chat)
    const state = makeState(device, chatID, { messages: msgs, loading: false })
    const engine = makeEngine(() => state)

    act(() => {
      root.render(<ChatView engine={engine} state={state} device={device} chatID={chatID} onOpen={() => {}} />)
    })

    const scroller = container.querySelector<HTMLElement>('.transcript')!
    mockScrollMetrics(
      scroller,
      { scrollHeight: 1600, clientHeight: 600 },
      { 'm-0': 0, 'm-1': 400, 'm-2': 800, 'm-3': 1200 },
    )
    act(() => { triggerResize() })
    expect(scroller.scrollTop).toBe(1000)

    // User scrolls up slightly from the bottom.
    scroller.scrollTop = 880
    act(() => { scroller.dispatchEvent(new Event('scroll')) })

    // Content above grows by +1200 px AND user slowly scrolls up another 20 px;
    // `scroll` fires before `ResizeObserver` (per the HTML rendering pipeline).
    const growth = 1200
    scroller.scrollTop = 860
    mockScrollMetrics(
      scroller,
      { scrollHeight: 1600 + growth, clientHeight: 600 },
      { 'm-0': 0, 'm-1': 400 + growth, 'm-2': 800 + growth, 'm-3': 1200 + growth },
    )
    act(() => { scroller.dispatchEvent(new Event('scroll')) })
    expect(scroller.scrollTop).toBe(860 + growth)

    // Subsequent ResizeObserver does not double-compensate.
    act(() => { triggerResize() })
    expect(scroller.scrollTop).toBe(860 + growth)

    act(() => { root.unmount() })
  })
})
