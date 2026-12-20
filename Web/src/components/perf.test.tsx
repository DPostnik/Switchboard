// @vitest-environment happy-dom
// Baseline React Profiler commit counter & renderMarkdown harness (Wave 0A-1).
import { Profiler, act } from 'react'
import { createRoot } from 'react-dom/client'
import { describe, expect, it } from 'vitest'
import { Receipts, chatKey } from '../protocol/receipts'
import type { RemoteDevice, WebMessage } from '../protocol/types'
import { idleVoice, type EngineState } from '../sync/engine'
import { ChatView } from './ChatView'
import type { EngineLike } from './engineLike'
import { renderMarkdown } from './markdown'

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
    synced: true,
    devices: [device],
    commands: [],
    own: new Set(),
    macs: new Set([DEVICE_ID]),
    receipts: new Receipts(),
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
    voice: idleVoice,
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
    clearError() {},
    toggleVoice: async () => {},
    cancelVoice() {},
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
