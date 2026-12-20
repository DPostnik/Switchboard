// Baseline network byte-counter harness for Engine web transcript sync (Wave 0A-1).
// Measures current full-refetch bytes on 100, 500, and 500+new fixtures with 10 streaming deltas (200 B -> 2000 B).
import 'fake-indexeddb/auto'
import type { SupabaseClient } from '@supabase/supabase-js'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { RemoteDevice, WebMessage } from '../protocol/types'
import { Engine } from './engine'

const OWNER = '11111111-1111-4111-8111-111111111111'
const DEVICE = '22222222-2222-4222-8222-222222222222'
const PROJECT = '33333333-3333-4333-8333-333333333333'
const CHAT = 'chat-perf-1'

function makeMessages(count: number, startSeq = 1): WebMessage[] {
  return Array.from({ length: count }, (_, idx) => {
    const seq = startSeq + idx
    return {
      id: `msg-${seq}`,
      seq,
      role: idx % 2 === 0 ? 'user' : 'assistant',
      text: `Message #${seq}: ` + 'payload token '.repeat(12),
    }
  })
}

function makeDevice(messageCount: number, running = true): RemoteDevice {
  return {
    id: DEVICE,
    owner: OWNER,
    name: 'Test Mac',
    seen: '2026-12-20T00:00:00.000Z',
    revision: 1,
    projects: [PROJECT],
    snapshot: {
      version: 1,
      projects: [{ id: PROJECT, name: 'switchboard' }],
      chats: [{
        id: CHAT,
        project: PROJECT,
        title: 'Perf Chat',
        running,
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

interface MockHarness {
  client: SupabaseClient
  setMessages(rows: WebMessage[]): void
  broadcastWebChanged(): void
  getWebBytes(): number
  getWebCalls(): number
  resetCounters(): void
}

function createMockSupabase(initialMessages: WebMessage[], running = true): MockHarness {
  let rows = initialMessages
  let webBytes = 0
  let webCalls = 0
  let broadcastHandler: ((msg: { payload?: unknown }) => void) | null = null
  let systemHandler: ((payload: Record<string, unknown>) => void) | null = null

  const makeChannel = (name: string) => {
    const isMain = name.startsWith('remote:')
    const stub = {
      on(type: string, _filter: unknown, cb: (arg: any) => void) {
        if (isMain && type === 'broadcast') broadcastHandler = cb
        if (isMain && type === 'system') systemHandler = cb
        return stub
      },
      subscribe(cb: (status: string) => void) {
        queueMicrotask(() => {
          if (isMain) systemHandler?.({ extension: 'system', status: 'ok' })
          cb('SUBSCRIBED')
        })
        return stub
      },
      track: async () => 'ok',
      presenceState: () => ({}),
    }
    return stub
  }

  const from = (table: string) => {
    const builder: any = {
      select() { return builder },
      eq() { return builder },
      order() { return builder },
      limit() { return builder },
      range(fromIdx: number, toIdx: number) {
        builder._range = [fromIdx, toIdx]
        return builder
      },
      abortSignal() {
        if (table === 'remote_devices') {
          return Promise.resolve({ data: [makeDevice(rows.length, running)], error: null, status: 200 })
        }
        if (table === 'remote_commands') {
          return Promise.resolve({ data: [], error: null, status: 200 })
        }
        if (table === 'remote_web_chats') {
          return Promise.resolve({ data: [{ chat: CHAT, last_active: '2026-12-20T00:00:00.000Z' }], error: null, status: 200 })
        }
        if (table === 'remote_web_messages') {
          const [start, end] = builder._range ?? [0, rows.length - 1]
          const slice = rows.slice(start, end + 1)
          webCalls += 1
          webBytes += Buffer.byteLength(JSON.stringify(slice), 'utf8')
          return Promise.resolve({ data: slice, error: null, status: 200 })
        }
        return Promise.resolve({ data: [], error: null, status: 200 })
      },
    }
    return builder
  }

  const client = {
    auth: {
      getSession: async () => ({ data: { session: { user: { id: OWNER } } } }),
    },
    realtime: {
      setAuth: async () => {},
    },
    channel: (name: string) => makeChannel(name),
    removeChannel: async () => 'ok',
    rpc: (name: string) => ({
      abortSignal: async () => ({ data: name === 'remote_protocol_version' ? 2 : null, error: null, status: 200 }),
    }),
    from,
  } as unknown as SupabaseClient

  return {
    client,
    setMessages(next) { rows = next },
    broadcastWebChanged() {
      broadcastHandler?.({ payload: { entity: 'web', device: DEVICE, chat: CHAT } })
    },
    getWebBytes: () => webBytes,
    getWebCalls: () => webCalls,
    resetCounters() { webBytes = 0; webCalls = 0 },
  }
}

async function runStreamingFixture(name: string, initial: WebMessage[], evictOnFirstTick: boolean) {
  const harness = createMockSupabase(initial, true)
  const engine = new Engine(harness.client, OWNER)
  engine.start()
  await vi.advanceTimersByTimeAsync(100)
  engine.watch(DEVICE, CHAT)
  await vi.advanceTimersByTimeAsync(50)

  const initialBytes = harness.getWebBytes()
  harness.resetCounters()

  let current = [...initial]
  if (evictOnFirstTick) {
    // 500+new: evict oldest message, append new streaming message at seq = max + 1
    current = [...current.slice(1), {
      id: `msg-${current[current.length - 1]!.seq + 1}`,
      seq: current[current.length - 1]!.seq + 1,
      role: 'assistant',
      text: 'x'.repeat(200),
    }]
  } else {
    current[current.length - 1] = { ...current[current.length - 1]!, text: 'x'.repeat(200) }
  }

  // 10 streaming ticks growing the last message from 200 B -> 2,000 B
  for (let tick = 0; tick < 10; tick += 1) {
    const len = 200 + tick * 200
    current = [...current.slice(0, -1), { ...current[current.length - 1]!, text: 'x'.repeat(len) }]
    harness.setMessages(current)
    harness.broadcastWebChanged()
    await vi.advanceTimersByTimeAsync(400)
  }

  const deltaBytes = harness.getWebBytes()
  const deltaCalls = harness.getWebCalls()
  engine.stop()
  // Emit structured baseline line for 0A-2 report capture
  console.log(`[perf-baseline:engine] fixture=${name} initial_bytes=${initialBytes} stream_10ticks_bytes=${deltaBytes} calls=${deltaCalls}`)
  return { initialBytes, deltaBytes, deltaCalls }
}

describe('Engine web sync baseline byte counter (0A-1)', () => {
  beforeEach(() => {
    vi.useFakeTimers()
    const listeners = new Map<string, Set<() => void>>()
    const stubWindow = {
      addEventListener: (k: string, fn: () => void) => { (listeners.get(k) ?? listeners.set(k, new Set()).get(k)!).add(fn) },
      removeEventListener: (k: string, fn: () => void) => { listeners.get(k)?.delete(fn) },
      localStorage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
    }
    vi.stubGlobal('window', stubWindow)
    vi.stubGlobal('localStorage', stubWindow.localStorage)
    vi.stubGlobal('document', {
      visibilityState: 'visible',
      addEventListener: () => {},
      removeEventListener: () => {},
    })
    vi.stubGlobal('navigator', { onLine: true })
  })

  afterEach(() => {
    vi.useRealTimers()
    vi.unstubAllGlobals()
  })

  it('measures 100-message streaming baseline bytes', async () => {
    const res = await runStreamingFixture('100', makeMessages(100), false)
    expect(res.deltaCalls).toBe(10)
    expect(res.deltaBytes).toBeGreaterThan(100_000)
  })

  it('measures 500-message streaming baseline bytes', async () => {
    const res = await runStreamingFixture('500', makeMessages(500), false)
    expect(res.deltaCalls).toBe(10)
    expect(res.deltaBytes).toBeGreaterThan(500_000)
  })

  it('measures 500+new eviction streaming baseline bytes', async () => {
    const res = await runStreamingFixture('500+new', makeMessages(500), true)
    expect(res.deltaCalls).toBe(10)
    expect(res.deltaBytes).toBeGreaterThan(500_000)
  })

  it('verifies 0 B/min for open idle chat', async () => {
    const harness = createMockSupabase(makeMessages(100), false)
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(50)
    harness.resetCounters()
    await vi.advanceTimersByTimeAsync(120_000)
    const idleBytes = harness.getWebBytes()
    engine.stop()
    console.log(`[perf-baseline:engine] fixture=idle_2min bytes=${idleBytes} calls=${harness.getWebCalls()}`)
    expect(idleBytes).toBe(0)
  })
})
