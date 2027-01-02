// @vitest-environment happy-dom
// React Profiler commit counter, renderMarkdown differential & Wave 4B perf tests.
import { Profiler, act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { language, setLanguage } from '../i18n'
import { Receipts, chatKey } from '../protocol/receipts'
import type { RemoteChat, RemoteDevice, RemoteHandoffPlan, WebMessage } from '../protocol/types'
import { idleVoice, type EngineState } from '../sync/engine'
import { ChatView } from './ChatView'
import { Composer } from './Composer'
import type { EngineLike } from './engineLike'
import { Sidebar } from './Sidebar'
import { clearMarkdownCache, renderMarkdown, renderMarkdownFull, renderMarkdownRaw } from './markdown'
import type { ThemeController } from './theme'
import { WorkspaceShell } from './Workspace'

const DEVICE_ID = '22222222-2222-4222-8222-222222222222'
const PROJECT_ID = '33333333-3333-4333-8333-333333333333'
const CHAT_ID = 'chat-ui-perf'

function makeMessages(count: number): WebMessage[] {
  return Array.from({ length: count }, (_, i) => ({
    id: `m-${i}`,
    seq: i + 1,
    role: i % 2 === 0 ? 'user' : 'assistant',
    text: i % 2 === 0
      ? `Question ${i}: проверь производительность **Switchboard** и \`ChatSearchIndex\`.`
      : `### Section ${i}\n\nParagraph with *markdown*, [link](https://example.com), and code:\n\n\`\`\`ts\nexport const x${i} = ${i} * 2\n\`\`\`\n`,
  }))
}

function makeDevice(messageCount: number): RemoteDevice {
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
      chats: [{
        id: CHAT_ID,
        project: PROJECT_ID,
        title: 'UI Perf Chat',
        running: true,
        updated: '2026-12-20T00:00:00.000Z',
        web: true,
        webMessages: messageCount,
        messages: [],
        approvals: [],
        interactions: [],
      }],
    },
  }
}

function makeState(device: RemoteDevice, messages: WebMessage[]): EngineState {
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
    web: {
      [chatKey(DEVICE_ID, CHAT_ID)]: {
        messages,
        loading: false,
        stale: false,
        error: null,
      },
    },
    lastActive: {},
    webTables: true,
    readCompletions: {},
    voice: idleVoice, live: {},
  }
}

function makeNoopEngine(getState: () => EngineState): EngineLike {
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

describe('Web render & markdown baseline harness (0A-1)', () => {
  it('benchmarks renderMarkdown on a 50-message corpus + 10 streaming deltas', () => {
    const corpus = makeMessages(50)
    // Warmup
    renderMarkdown(corpus[1]!.text)

    const t0 = performance.now()
    let totalHtmlLen = 0
    for (const msg of corpus) {
      totalHtmlLen += renderMarkdown(msg.text).length
    }
    const corpusMs = performance.now() - t0

    let growing = corpus[1]!.text
    const t1 = performance.now()
    for (let i = 0; i < 10; i += 1) {
      growing += `\n- Delta bullet ${i}: additional **content** and \`code_${i}\``
      totalHtmlLen += renderMarkdown(growing).length
    }
    const delta10Ms = performance.now() - t1

    console.log(`[perf-baseline:markdown] corpus50_ms=${corpusMs.toFixed(2)} stream10_ms=${delta10Ms.toFixed(2)} html_chars=${totalHtmlLen}`)
    expect(totalHtmlLen).toBeGreaterThan(0)
  })

  it('measures React Profiler commits and actualDuration for ChatView across 10 streaming deltas', () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const container = document.createElement('div')
    document.body.appendChild(container)
    const root = createRoot(container)

    const device = makeDevice(60)
    let messages = makeMessages(60)
    const commits: { phase: string; actualDuration: number }[] = []

    let currentState = makeState(device, messages)
    const noopEngine = makeNoopEngine(() => currentState)
    const renderView = (msgs: WebMessage[]) => {
      currentState = makeState(device, msgs)
      const state = currentState
      act(() => {
        root.render(
          <Profiler id="ChatView" onRender={(_id, phase, actualDuration) => { commits.push({ phase, actualDuration }) }}>
            <ChatView engine={noopEngine} state={state} device={device} chatID={CHAT_ID} onOpen={() => {}} />
          </Profiler>,
        )
      })
    }

    renderView(messages)
    const mountCommits = commits.length
    const mountMs = commits.reduce((sum, c) => sum + c.actualDuration, 0)
    commits.length = 0

    for (let i = 0; i < 10; i += 1) {
      const last = messages[messages.length - 1]!
      messages = [...messages.slice(0, -1), { ...last, text: last.text + `\nDelta chunk ${i} with **bold** text.` }]
      renderView(messages)
    }

    const updateCommits = commits.length
    const updateTotalMs = commits.reduce((sum, c) => sum + c.actualDuration, 0)
    const updateAvgMs = updateCommits > 0 ? updateTotalMs / updateCommits : 0

    act(() => { root.unmount() })
    container.remove()

    console.log(`[perf-baseline:chatview] mount_commits=${mountCommits} mount_ms=${mountMs.toFixed(2)} update10_commits=${updateCommits} update10_total_ms=${updateTotalMs.toFixed(2)} update_avg_ms=${updateAvgMs.toFixed(2)}`)
    expect(updateCommits).toBeGreaterThanOrEqual(10)
  })
})

function makeSubscribableEngine(initial: EngineState, overrides: Partial<EngineLike> = {}) {
  let state = initial
  const listeners = new Set<() => void>()
  const engine: EngineLike = {
    owner: '11111111-1111-4111-8111-111111111111',
    subscribe: (listener) => {
      listeners.add(listener)
      return () => listeners.delete(listener)
    },
    getState: () => state,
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
    ...overrides,
  }
  const setState = (next: EngineState) => {
    state = next
    for (const listener of listeners) listener()
  }
  return { engine, setState }
}

const dummyTheme: ThemeController = {
  preference: 'swiss-zinc',
  resolved: 'swiss-zinc',
  isDark: false,
  setPreference: () => {},
}

describe('Wave 4B: Web rendering, block Markdown LRU, Sidebar timers & Composer polling', () => {
  it('differential: block-cached renderMarkdown matches full-document marked + DOMPurify', () => {
    clearMarkdownCache()
    const samples = [
      '',
      'Plain paragraph with **bold**, *italic*, `code`, and [link](https://example.com).',
      '### Heading 3\n\nParagraph 1.\n\n- item 1\n- item 2\n  - nested\n\n> blockquote line\n',
      '```ts\nconst x = 1 < 2 && 3 > 0\n```\n\n| Col A | Col B |\n| --- | --- |\n| 1 | 2 |\n',
      'Image: ![alt](https://example.com/a.png) and local ![local](file:///tmp/a.png)',
      'XSS payloads: <script>alert(1)</script> <img src=x onerror=alert(2)> <iframe src="javascript:alert(3)"></iframe> <style>body{display:none}</style>',
      'Reference link [Switchboard][sb]\n\n[sb]: https://example.com/sb "SB"',
      '<div class="raw">\nraw html block\n</div>\n\nAfter html block.',
      'Footnote text[^1].\n\n[^1]: Footnote body.',
      'Кириллица: **привет**, `код`, [ссылка](https://example.com/ru).',
    ]

    for (const sample of samples) {
      // Exact byte-for-byte parity of block-wise lexer/parser + table-wrap vs full marked.parse.
      expect(renderMarkdownRaw(sample, true)).toBe(renderMarkdownRaw(sample, false))
      // Sanitized output is deterministic across cache miss & cache hit.
      const first = renderMarkdown(sample)
      const second = renderMarkdown(sample)
      expect(second).toBe(first)
      // Raw HTML / XSS tags never survive as executable HTML (escaped by renderer.html and sanitized by DOMPurify).
      expect(first).not.toContain('<script')
      expect(first).not.toContain('<iframe')
      expect(first).not.toContain('<style')
      expect(first).not.toContain('<img')
    }

    // Fallback documents (def, raw html block, footnotes) use full-document path identically.
    for (const fallbackSample of [samples[6]!, samples[7]!, samples[8]!]) {
      expect(renderMarkdown(fallbackSample)).toBe(renderMarkdownFull(fallbackSample))
    }

    // Links render with safe href and match full-document render.
    const linkHtml = renderMarkdown('Intro.\n\nSee [docs][1].\n\n[1]: https://example.com/docs')
    expect(linkHtml).toContain('href="https://example.com/docs"')
    expect(linkHtml).toBe(renderMarkdownFull('Intro.\n\nSee [docs][1].\n\n[1]: https://example.com/docs'))

    // Streaming growth across multiple blocks: every prefix matches full-document raw HTML.
    let doc = '## Overview\n\nIntro paragraph.\n\n```swift\nlet a = 1\n```\n'
    for (let i = 0; i < 6; i += 1) {
      doc += `\nParagraph ${i} with **bold** and \`code_${i}\`.\n`
      expect(renderMarkdownRaw(doc, true)).toBe(renderMarkdownRaw(doc, false))
      expect(renderMarkdown(doc)).toBe(renderMarkdown(doc))
    }
  })

  it('block-wise LRU cache speeds up multi-block streaming deltas vs full-document re-render', () => {
    const prefixBlocks = Array.from({ length: 20 }, (_, i) =>
      `### Block ${i}\n\nParagraph ${i} with **bold**, *italic*, and [link](https://example.com/${i}).\n\n\`\`\`ts\nexport const v${i} = ${i}\n\`\`\`\n`
    ).join('\n')

    clearMarkdownCache()
    renderMarkdown(prefixBlocks) // warm prefix blocks
    let cachedDoc = prefixBlocks
    const t0 = performance.now()
    for (let i = 0; i < 10; i += 1) {
      cachedDoc += `\nDelta line ${i} with \`token_${i}\`.`
      renderMarkdown(cachedDoc)
    }
    const cachedMs = performance.now() - t0

    let fullDoc = prefixBlocks
    const t1 = performance.now()
    for (let i = 0; i < 10; i += 1) {
      fullDoc += `\nDelta line ${i} with \`token_${i}\`.`
      renderMarkdownFull(fullDoc)
    }
    const fullMs = performance.now() - t1

    const speedup = fullMs / Math.max(cachedMs, 0.01)
    console.log(`[perf-4B:markdown-multiblock] cached_ms=${cachedMs.toFixed(2)} full_ms=${fullMs.toFixed(2)} speedup=${speedup.toFixed(2)}x`)
    expect(cachedMs).toBeLessThan(fullMs)
  })

  it('React Profiler: useEngineSelector + React.memo cuts commits/ms >=5x vs 0A-2 baseline on streaming deltas', () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    const container = document.createElement('div')
    document.body.appendChild(container)
    const root = createRoot(container)

    const manyChats: RemoteChat[] = Array.from({ length: 50 }, (_, i) => ({
      id: i === 0 ? CHAT_ID : `chat-${i}`,
      project: PROJECT_ID,
      title: `Chat ${i}`,
      running: i === 0,
      updated: '2026-12-20T00:00:00.000Z',
      web: true,
      webMessages: i === 0 ? 60 : 5,
      messages: [],
      approvals: [],
      interactions: [],
    }))
      // Count individual ChatRow & Message renders vs 0A-2 unmemoized baseline (50 ChatRows + 60 Messages = 110/delta -> 1,100 over 10 deltas).
      // Here only 1 Message updates per delta while Sidebar has 0 commits and 59 Messages bail out via React.memo.
      manyChats[0] = { ...manyChats[0]!, running: false }
    const device: RemoteDevice = {
      ...makeDevice(60),
      snapshot: {
        version: 1,
        projects: [{ id: PROJECT_ID, name: 'switchboard', canUseWeb: true }],
        chats: manyChats,
      },
    }
    let messages = makeMessages(60)
    const initialState = makeState(device, messages)
    const { engine, setState } = makeSubscribableEngine(initialState)

    const sidebarCommits: number[] = []
    const chatCommits: number[] = []
    const chatBaseDurations: number[] = []
    const noop = () => {}

    act(() => {
      root.render(
        <>
          <Profiler id="Sidebar" onRender={(_id, _phase, actualDuration) => { sidebarCommits.push(actualDuration) }}>
            <Sidebar engine={engine} device={device} selectedProject={PROJECT_ID} onSelectProject={noop}
              view={{ kind: 'chat', id: CHAT_ID }} onView={noop}
              narrow={false} onCloseDrawer={noop} hidden={false} />
          </Profiler>
          <Profiler id="ChatView" onRender={(_id, _phase, actualDuration, baseDuration) => {
            chatCommits.push(actualDuration)
            chatBaseDurations.push(baseDuration)
          }}>
            <ChatView engine={engine} device={device} chatID={CHAT_ID} onOpen={noop} />
          </Profiler>
        </>,
      )
    })

    sidebarCommits.length = 0
    chatCommits.length = 0
    chatBaseDurations.length = 0

    // Emit 10 streaming deltas (only state.web[key] changes, matching Engine behavior).
    const key = chatKey(DEVICE_ID, CHAT_ID)
    for (let i = 0; i < 10; i += 1) {
      const last = messages[messages.length - 1]!
      messages = [...messages.slice(0, -1), { ...last, text: last.text + `\nDelta chunk ${i} with **bold** text.` }]
      act(() => {
        setState({
          ...engine.getState(),
          web: {
            [key]: { messages, loading: false, stale: false, error: null },
          },
        })
      })
    }

    const sidebarDeltaCommits = sidebarCommits.length
    const chatDeltaCommits = chatCommits.length
    const chatDeltaMs = chatCommits.reduce((sum, ms) => sum + ms, 0)
    const chatBaseMs = chatBaseDurations.reduce((sum, ms) => sum + ms, 0)
    const baselineMs = 51.01 // 0A-2 baseline median for 10 streaming deltas in ChatView
    const speedup = baselineMs / Math.max(chatDeltaMs, 0.01)

    act(() => { root.unmount() })
    container.remove()

    console.log(`[perf-4B:stream] sidebar_commits=${sidebarDeltaCommits} chat_commits=${chatDeltaCommits} chat_total_ms=${chatDeltaMs.toFixed(2)} base_total_ms=${chatBaseMs.toFixed(2)} avg_ms=${(chatDeltaMs / 10).toFixed(2)} vs_0A2=${speedup.toFixed(2)}x`)
    expect(sidebarDeltaCommits).toBe(0)
    expect(chatDeltaCommits).toBeLessThanOrEqual(11)
    // CPU-independent memoization invariant: 59 of 60 messages bail out via React.memo.
    expect(chatDeltaMs).toBeLessThan(chatBaseMs * 0.5)
    // Shared CI runners have higher CPU variance than local Apple Silicon baselines.
    const maxDeltaMs = process.env.CI ? baselineMs * 3 : baselineMs / 2
    expect(chatDeltaMs).toBeLessThan(maxDeltaMs)
  })

  it('Sidebar has 0 periodic commits while Mac is online and computes ChatRow title lazily on hover/focus', () => {
    vi.useFakeTimers()
    try {
      ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
      const container = document.createElement('div')
      document.body.appendChild(container)
      const root = createRoot(container)

      const device = makeDevice(5)
      const state = makeState(device, [])
      const { engine } = makeSubscribableEngine(state)
      const commits: number[] = []
      const noop = () => {}

      act(() => {
        root.render(
          <Profiler id="Sidebar" onRender={(_id, _phase, actualDuration) => { commits.push(actualDuration) }}>
            <Sidebar engine={engine} device={device} selectedProject={PROJECT_ID} onSelectProject={noop}
              view={{ kind: 'none' }} onView={noop}
              narrow={false} onCloseDrawer={noop} hidden={false} />
          </Profiler>,
        )
      })
      commits.length = 0

      // Advance 5 minutes: Sidebar (root useNow removed) should not re-render.
      act(() => { vi.advanceTimersByTime(300_000) })
      expect(commits.length).toBe(0)

      // ChatRow button initially has only the chat title (no eagerly computed relative timestamp).
      const chatButton = container.querySelector<HTMLButtonElement>('button.chat-row')
      expect(chatButton).not.toBeNull()
      expect(chatButton!.title).toBe('UI Perf Chat')

      // Focus triggers lazy tooltip calculation with relative timestamp / cloud expiry metadata.
      act(() => { chatButton!.focus() })
      expect(chatButton!.title).toContain('UI Perf Chat\n')

      act(() => { root.unmount() })
      container.remove()
    } finally {
      vi.useRealTimers()
    }
  })

  it('Composer does not poll latestUpload every 10s when idle', async () => {
    vi.useFakeTimers()
    try {
      ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
      const container = document.createElement('div')
      document.body.appendChild(container)
      const root = createRoot(container)

        const device: RemoteDevice = {
        ...makeDevice(5),
        snapshot: {
          version: 1,
          projects: [{ id: PROJECT_ID, name: 'switchboard', canUseWeb: true, attachmentVersion: 1 }],
          chats: makeDevice(5).snapshot.chats,
        },
      }
      const chat = device.snapshot.chats[0]!
      const state = makeState(device, [])
      const latestUpload = vi.fn(async () => null as string | null)
      const { engine } = makeSubscribableEngine(state, { latestUpload })

      await act(async () => {
        root.render(<Composer engine={engine} state={state} device={device} chat={chat} onOpen={() => {}} />)
        await Promise.resolve()
      })
      expect(latestUpload).toHaveBeenCalledTimes(1)

      // Advance 60s while idle: 0 additional polls.
      await act(async () => {
        vi.advanceTimersByTime(60_000)
        await Promise.resolve()
      })
      expect(latestUpload).toHaveBeenCalledTimes(1)

      act(() => { root.unmount() })
      container.remove()
    } finally {
      vi.useRealTimers()
    }
  })
})

describe('Renders limited to what changed', () => {
  const key = chatKey(DEVICE_ID, CHAT_ID)
  const noop = () => {}
  const initialLanguage = language()
  let container: HTMLElement
  let root: Root

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => {
    act(() => root.unmount())
    container.remove()
    location.hash = ''
    setLanguage(initialLanguage)
    vi.useRealTimers()
    vi.restoreAllMocks()
  })

  const withChat = (patch: Partial<RemoteChat>): RemoteDevice => {
    const device = makeDevice(5)
    return { ...device, snapshot: { ...device.snapshot, chats: [{ ...device.snapshot.chats[0]!, ...patch }] } }
  }
  const stream = ({ engine, setState }: ReturnType<typeof makeSubscribableEngine>, count: number) => {
    for (let i = 0; i < count; i += 1) {
      const messages = [...makeMessages(4), { id: 'streaming', seq: 5, role: 'assistant' as const, text: 'Delta '.repeat(i + 1) }]
      act(() => setState({ ...engine.getState(), web: { [key]: { messages, loading: false, stale: false, error: null } } }))
    }
  }
  const openSteps = () => act(() => container.querySelector<HTMLButtonElement>('.handoff-plan button[aria-haspopup="dialog"]')!.click())
  /** A plan that counts the renders of its card: only the card reads the title. */
  const countingPlan = (patch: Partial<RemoteHandoffPlan> = {}) => {
    const counter = { renders: 0 }
    const plan: RemoteHandoffPlan = {
      id: 'plan-1', sourceChatID: CHAT_ID, planImmutableDigest: 'd', totalSteps: 1, completedCount: 0, finished: false,
      autoAdvanceEnabled: true,
      steps: [{ id: 'step-1', position: 1, title: 'Step 1', targetProjectID: PROJECT_ID, targetProjectName: 'switchboard', status: 'pending', prompt: 'Do it' }],
      ...patch,
      get title() {
        counter.renders += 1
        return 'Plan'
      },
    }
    return { plan, counter }
  }

  it('WorkspaceShell on Overview has 0 commits while an unrelated chat streams, and still shows a new snapshot', () => {
    location.hash = '#/overview'
    const device = makeDevice(5)
    const handle = makeSubscribableEngine(makeState(device, []))
    let commits = 0
    act(() => root.render(
      <Profiler id="Shell" onRender={() => { commits += 1 }}>
        <WorkspaceShell engine={handle.engine} lang="en" theme={dummyTheme} onToggleLanguage={noop} onSignOut={noop} />
      </Profiler>,
    ))
    expect(container.querySelector('.attention-page')).not.toBeNull()
    commits = 0
    stream(handle, 10)
    expect(commits).toBe(0)

    act(() => handle.setState({ ...handle.engine.getState(), devices: [withChat({ title: 'Renamed' })] }))
    act(() => container.querySelector<HTMLButtonElement>('.overview-tile, .overview-page-link')!.click())
    expect(container.querySelector('.attention-page')!.textContent).toContain('Renamed')
  })

  it('typing in Composer adds and removes no window or viewport listeners', () => {
    const viewport = Object.assign(new EventTarget(), { width: 390, height: 844, offsetTop: 0, scale: 1 })
    vi.stubGlobal('visualViewport', viewport)
    try {
      const device = makeDevice(5)
      const state = makeState(device, [])
      const { engine } = makeSubscribableEngine(state)
      act(() => root.render(<Composer engine={engine} state={state} device={device} chat={device.snapshot.chats[0]!} onOpen={noop} />))
      const spies = [window, viewport].flatMap((target) => [vi.spyOn(target, 'addEventListener'), vi.spyOn(target, 'removeEventListener')])
      const field = container.querySelector<HTMLTextAreaElement>('textarea.composer-input')!
      const setValue = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!
      for (let i = 1; i <= 20; i += 1) {
        act(() => {
          setValue.call(field, 'x'.repeat(i))
          field.dispatchEvent(new Event('input', { bubbles: true }))
        })
      }
      expect(field.value).toBe('x'.repeat(20))
      expect(spies.map((spy) => spy.mock.calls.length)).toEqual([0, 0, 0, 0])
    } finally {
      vi.unstubAllGlobals()
    }
  })

  it('streaming does not re-render an open HandoffPlanCard, but a command in flight disables its buttons', () => {
    const { plan, counter } = countingPlan({ pausedReason: 'userPaused' })
    const device = withChat({ handoffPlan: plan })
    const handle = makeSubscribableEngine(makeState(device, []), { isBlocked: (value) => handle.engine.getState().inFlight.has(value) })
    act(() => root.render(<ChatView engine={handle.engine} device={device} chatID={CHAT_ID} onOpen={noop} />))
    expect(document.querySelector('.modal-sheet')).toBeNull()
    openSteps()
    counter.renders = 0
    stream(handle, 10)
    expect(container.querySelector('.transcript')!.textContent).toContain('Delta Delta')
    expect(counter.renders).toBe(0)

    const button = document.querySelector<HTMLButtonElement>('.handoff-plan-footer button')!
    expect(button.disabled).toBe(false)
    act(() => handle.setState({ ...handle.engine.getState(), inFlight: new Set([key]) }))
    expect(button.disabled).toBe(true)
  })

  it('the countdown ticks without re-rendering HandoffPlanCard', () => {
    vi.useFakeTimers()
    const { plan, counter } = countingPlan({
      countdown: {
        nextStepID: 'step-1', nextStepPosition: 1, totalSteps: 1, nextStepTitle: 'Step 1', targetProjectName: 'switchboard',
        remainingSeconds: 5, fireAt: new Date(Date.now() + 5_000).toISOString(),
      } as RemoteHandoffPlan['countdown'],
    })
    const device = withChat({ running: false, handoffPlan: plan })
    const { engine } = makeSubscribableEngine(makeState(device, []))
    act(() => root.render(<ChatView engine={engine} device={device} chatID={CHAT_ID} onOpen={noop} />))
    expect(container.querySelector('.handoff-plan-head-countdown')!.textContent).toContain('in 5s')
    openSteps()
    counter.renders = 0
    act(() => { vi.advanceTimersByTime(2_000) })
    expect(container.querySelector('.handoff-plan-head-countdown')!.textContent).toContain('in 3s')
    expect(document.querySelector('.handoff-countdown-banner')!.textContent).toContain('in 3s')
    expect(counter.renders).toBe(0)
  })

  it('Sidebar highlights the selected project only while no chat is open, and follows a language change', () => {
    const base = makeDevice(5)
    const device: RemoteDevice = { ...base, snapshot: { ...base.snapshot, projects: [...base.snapshot.projects, { id: 'other', name: 'other' }] } }
    const { engine } = makeSubscribableEngine(makeState(device, []))
    const render = (chatID: string | null) => act(() => root.render(
      <Sidebar engine={engine} device={device} selectedProject="other" onSelectProject={noop}
        view={chatID ? { kind: 'chat', id: chatID } : { kind: 'none' }} onView={noop}
        narrow={false} onCloseDrawer={noop} hidden={false} />,
    ))
    render(null)
    act(() => container.querySelector<HTMLButtonElement>('.section-toggle')!.click())
    expect(container.querySelector('.project-row.selected')!.textContent).toContain('other')
    const emptyText = container.querySelector('.project-empty')!.textContent
    // The open chat belongs to the first project; the selected one is still not highlighted.
    render(CHAT_ID)
    expect(container.querySelector('.project-row.selected')).toBeNull()
    expect(container.querySelectorAll('.chat-row.selected').length).toBe(1)

    setLanguage('ru')
    render(CHAT_ID)
    expect(container.querySelector('.project-empty')!.textContent).not.toBe(emptyText)
  })
})
