// Wave 4A-1 verification suite: incremental web transcript sync, reconciliation, safety probe,
// and frozen IndexedDB v1 schema + kill-switch + purge triggers.
import 'fake-indexeddb/auto'
import type { SupabaseClient } from '@supabase/supabase-js'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { chatKey } from '../protocol/receipts'
import type { RemoteDevice, WebMessage } from '../protocol/types'
import { Engine } from './engine'
import {
  DB_NAME,
  DB_VERSION,
  DISABLE_CACHE_STORAGE_KEY,
  META_KEY,
  META_STORE,
  TRANSCRIPTS_STORE,
  areTranscriptCacheWritesHalted,
  bootTranscriptCache,
  isTranscriptCacheEnabled,
  purgeTranscriptCache,
  readTranscriptCacheMeta,
  resetTranscriptCacheWritesHalted,
  shouldPurgeOnAuthChange,
} from './transcriptCache'

const OWNER = '11111111-1111-4111-8111-111111111111'
const OTHER_OWNER = '99999999-9999-4999-8999-999999999999'
const DEVICE = '22222222-2222-4222-8222-222222222222'
const OTHER_DEVICE = '44444444-4444-4444-8444-444444444444'
const PROJECT = '33333333-3333-4333-8333-333333333333'
const CHAT = 'chat-perf-1'

// Wave 0A-2 recorded baselines (full refetch on every tick):
const BASELINE_100_BYTES = 241_450
const BASELINE_500_BYTES = 1_183_450
const BASELINE_500_NEW_BYTES = 1_183_560

const BASE_TIME_MS = Date.parse('2026-12-20T12:00:00.000Z')

function isoAt(offsetMs: number): string {
  return new Date(BASE_TIME_MS + offsetMs).toISOString()
}

function makeMessages(count: number, startSeq = 1, baseOffsetMs = -6_000_000): WebMessage[] {
  return Array.from({ length: count }, (_, idx) => {
    const seq = startSeq + idx
    return {
      id: `msg-${seq}`,
      seq,
      role: idx % 2 === 0 ? 'user' : 'assistant',
      text: `Message #${seq}: ` + 'payload token '.repeat(12),
      updated: isoAt(baseOffsetMs + idx * 10_000),
    }
  })
}

function makeDevice(
  messageCount: number,
  running = true,
  updatedISO = isoAt(-300_000),
  deviceID = DEVICE,
  revision = 1,
): RemoteDevice {
  return {
    id: deviceID,
    owner: OWNER,
    name: 'Test Mac',
    seen: updatedISO,
    revision,
    projects: [PROJECT],
    snapshot: {
      version: 1,
      projects: [{ id: PROJECT, name: 'switchboard' }],
      chats: [{
        id: CHAT,
        project: PROJECT,
        title: 'Perf Chat',
        running,
        updated: updatedISO,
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
  setDevices(devices: RemoteDevice[]): void
  setSessionPresent(present: boolean): void
  setNextWebStatus(status: number | null): void
  broadcastWebChanged(): void
  broadcastDeviceChanged(deviceID?: string): void
  getWebBytes(): number
  getWebCalls(): number
  getReconcileCalls(): number
  getProbeCalls(): number
  resetCounters(): void
}

function createMockSupabase(
  initialMessages: WebMessage[],
  options: { running?: boolean; updatedISO?: string; snapshotCount?: number } = {},
): MockHarness {
  const running = options.running ?? true
  const updatedISO = options.updatedISO ?? isoAt(-300_000)
  let rows = initialMessages
  let devicesOverride: RemoteDevice[] | null = null
  let sessionPresent = true
  let nextWebStatus: number | null = null
  let webBytes = 0
  let webCalls = 0
  let reconcileCalls = 0
  let probeCalls = 0
  let broadcastHandler: ((msg: { payload?: unknown }) => void) | null = null
  let systemHandler: ((payload: Record<string, unknown>) => void) | null = null

  const currentDevices = () =>
    devicesOverride ?? [makeDevice(options.snapshotCount ?? rows.length, running, updatedISO)]

  const makeChannel = (name: string) => {
    const isMain = name.startsWith('remote:')
    const stub = {
      on(type: string, _filter: unknown, cb: (arg: unknown) => void) {
        if (isMain && type === 'broadcast') broadcastHandler = cb as (msg: { payload?: unknown }) => void
        if (isMain && type === 'system') systemHandler = cb as (payload: Record<string, unknown>) => void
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
      untrack: async () => 'ok',
      presenceState: () => ({}),
    }
    return stub
  }

  const from = (table: string) => {
    const state: {
      columns: string
      countExact: boolean
      gteUpdated: string | null
      inIDs: string[] | null
      orderCol: string | null
      ascending: boolean
      limitN: number | null
      range: [number, number] | null
    } = {
      columns: '*',
      countExact: false,
      gteUpdated: null,
      inIDs: null,
      orderCol: null,
      ascending: true,
      limitN: null,
      range: null,
    }

    const builder: Record<string, (...args: unknown[]) => unknown> = {
      select(columns: unknown, opts?: unknown) {
        state.columns = String(columns ?? '*')
        state.countExact = Boolean((opts as { count?: string } | undefined)?.count === 'exact')
        return builder
      },
      eq() { return builder },
      gte(col: unknown, val: unknown) {
        if (col === 'updated') state.gteUpdated = String(val)
        return builder
      },
      in(col: unknown, vals: unknown) {
        if (col === 'id' && Array.isArray(vals)) state.inIDs = vals.map(String)
        return builder
      },
      order(col: unknown, opts?: unknown) {
        state.orderCol = String(col)
        state.ascending = (opts as { ascending?: boolean } | undefined)?.ascending !== false
        return builder
      },
      limit(n: unknown) {
        state.limitN = Number(n)
        return builder
      },
      range(fromIdx: unknown, toIdx: unknown) {
        state.range = [Number(fromIdx), Number(toIdx)]
        return builder
      },
      abortSignal() {
        if (table === 'remote_devices') {
          return Promise.resolve({ data: currentDevices(), error: null, status: 200 })
        }
        if (table === 'remote_commands') {
          return Promise.resolve({ data: [], error: null, status: 200 })
        }
        if (table === 'remote_web_chats') {
          return Promise.resolve({ data: [{ chat: CHAT, last_active: updatedISO }], error: null, status: 200 })
        }
        if (table === 'remote_web_messages') {
          if (nextWebStatus !== null) {
            const status = nextWebStatus
            nextWebStatus = null
            return Promise.resolve({ data: null, error: { message: `HTTP ${status}` }, status })
          }

          let filtered = [...rows]
          if (state.gteUpdated) {
            const sinceMs = Date.parse(state.gteUpdated)
            filtered = filtered.filter((r) => {
              if (!r.updated) return true
              return Date.parse(r.updated) >= sinceMs
            })
          }
          if (state.inIDs) {
            const idSet = new Set(state.inIDs)
            filtered = filtered.filter((r) => idSet.has(r.id))
          }
          if (state.orderCol === 'updated') {
            filtered.sort((a, b) => {
              const ta = a.updated ? Date.parse(a.updated) : 0
              const tb = b.updated ? Date.parse(b.updated) : 0
              return state.ascending ? ta - tb : tb - ta
            })
          } else {
            filtered.sort((a, b) => (state.ascending ? a.seq - b.seq : b.seq - a.seq))
          }

          const totalCount = filtered.length
          if (state.range) {
            filtered = filtered.slice(state.range[0], state.range[1] + 1)
          }
          if (state.limitN !== null) {
            filtered = filtered.slice(0, state.limitN)
          }

          let payload: unknown[]
          if (state.columns === 'updated' && state.countExact) {
            probeCalls += 1
            payload = filtered.map((r) => ({ updated: r.updated ?? null }))
          } else if (state.columns === 'id,updated') {
            reconcileCalls += 1
            payload = filtered.map((r) => ({ id: r.id, updated: r.updated ?? null }))
          } else {
            payload = filtered
          }

          webCalls += 1
          const wireObj = state.countExact ? { data: payload, count: totalCount } : payload
          webBytes += Buffer.byteLength(JSON.stringify(wireObj), 'utf8')
          return Promise.resolve({
            data: payload,
            count: state.countExact ? totalCount : null,
            error: null,
            status: 200,
          })
        }
        return Promise.resolve({ data: [], error: null, status: 200 })
      },
    }
    return builder
  }

  const client = {
    auth: {
      getSession: async () => ({
        data: { session: sessionPresent ? { user: { id: OWNER } } : null },
      }),
    },
    realtime: {
      setAuth: async () => {},
    },
    channel: (name: string) => makeChannel(name),
    removeChannel: async () => 'ok',
    rpc: (name: string, params?: Record<string, unknown>) => ({
      abortSignal: async () => {
        if (name === 'remote_protocol_version') return { data: 2, error: null, status: 200 }
        if (name === 'read_remote_changes') {
          const targetID = String(params?.device_id ?? '')
          const found = currentDevices().find((d) => d.id === targetID)
          if (!found) return { data: null, error: null, status: 200 }
          return {
            data: {
              device: { ...found, snapshot: { ...found.snapshot, chats: [] } },
              chats: found.snapshot.chats,
              order: found.snapshot.chats.map((c) => c.id),
            },
            error: null,
            status: 200,
          }
        }
        return { data: null, error: null, status: 200 }
      },
    }),
    from,
  } as unknown as SupabaseClient

  return {
    client,
    setMessages(next) { rows = next },
    setDevices(next) { devicesOverride = next },
    setSessionPresent(present) { sessionPresent = present },
    setNextWebStatus(status) { nextWebStatus = status },
    broadcastWebChanged() {
      broadcastHandler?.({ payload: { entity: 'web', device: DEVICE, chat: CHAT } })
    },
    broadcastDeviceChanged(deviceID = DEVICE) {
      broadcastHandler?.({ payload: { entity: 'device', device: deviceID } })
    },
    getWebBytes: () => webBytes,
    getWebCalls: () => webCalls,
    getReconcileCalls: () => reconcileCalls,
    getProbeCalls: () => probeCalls,
    resetCounters() {
      webBytes = 0
      webCalls = 0
      reconcileCalls = 0
      probeCalls = 0
    },
  }
}

async function seed4A2Database(owner: string, epoch: number, nextFetchSeq: number, entries: Array<{ key: string; messages: WebMessage[] }>): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, DB_VERSION)
    req.onupgradeneeded = () => {
      const db = req.result
      if (!db.objectStoreNames.contains(META_STORE)) db.createObjectStore(META_STORE)
      if (!db.objectStoreNames.contains(TRANSCRIPTS_STORE)) db.createObjectStore(TRANSCRIPTS_STORE, { keyPath: 'key' })
    }
    req.onsuccess = () => {
      const db = req.result
      const tx = db.transaction([META_STORE, TRANSCRIPTS_STORE], 'readwrite')
      tx.objectStore(META_STORE).put({ owner, epoch, nextFetchSeq }, META_KEY)
      for (const entry of entries) {
        tx.objectStore(TRANSCRIPTS_STORE).put(entry)
      }
      tx.oncomplete = () => { db.close(); resolve() }
      tx.onerror = () => { db.close(); reject(tx.error) }
    }
    req.onerror = () => reject(req.error)
  })
}

async function readAllTranscriptKeys(): Promise<string[]> {
  return new Promise<string[]>((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, DB_VERSION)
    req.onupgradeneeded = () => {
      const db = req.result
      if (!db.objectStoreNames.contains(META_STORE)) db.createObjectStore(META_STORE)
      if (!db.objectStoreNames.contains(TRANSCRIPTS_STORE)) db.createObjectStore(TRANSCRIPTS_STORE, { keyPath: 'key' })
    }
    req.onsuccess = () => {
      const db = req.result
      const tx = db.transaction([TRANSCRIPTS_STORE], 'readonly')
      const getKeys = tx.objectStore(TRANSCRIPTS_STORE).getAllKeys()
      getKeys.onsuccess = () => {
        const result = (getKeys.result as IDBValidKey[]).map(String)
        db.close()
        resolve(result)
      }
      getKeys.onerror = () => { db.close(); reject(getKeys.error) }
    }
    req.onerror = () => reject(req.error)
  })
}

async function runStreamingFixture(name: string, initial: WebMessage[], evictOnFirstTick: boolean) {
  const harness = createMockSupabase(initial, { running: true })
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
      updated: isoAt(1_000),
    }]
  } else {
    current[current.length - 1] = {
      ...current[current.length - 1]!,
      text: 'x'.repeat(200),
      updated: isoAt(1_000),
    }
  }

  // 10 streaming ticks growing the last message from 200 B -> 2,000 B (10 s apart so overlap window stays tight)
  for (let tick = 0; tick < 10; tick += 1) {
    const len = 200 + tick * 200
    current = [
      ...current.slice(0, -1),
      { ...current[current.length - 1]!, text: 'x'.repeat(len), updated: isoAt(10_000 + tick * 10_000) },
    ]
    harness.setMessages(current)
    harness.broadcastWebChanged()
    await vi.advanceTimersByTimeAsync(400)
  }

  const deltaBytes = harness.getWebBytes()
  const deltaCalls = harness.getWebCalls()
  const reconcileCalls = harness.getReconcileCalls()
  const finalMessages = engine.getState().web[chatKey(DEVICE, CHAT)]?.messages ?? []
  engine.stop()
  console.log(
    `[perf-4A-1:engine] fixture=${name} initial_bytes=${initialBytes} stream_10ticks_bytes=${deltaBytes} calls=${deltaCalls} reconciles=${reconcileCalls}`,
  )
  return { initialBytes, deltaBytes, deltaCalls, reconcileCalls, finalMessages, expectedMessages: current }
}

describe('Engine Wave 4A-1 incremental web sync & IndexedDB purge', () => {
  let storageMap: Map<string, string>
  let docState: { visibilityState: string; listeners: Map<string, Set<() => void>> }

  beforeEach(() => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'] })
    vi.setSystemTime(BASE_TIME_MS)
    resetTranscriptCacheWritesHalted()
    storageMap = new Map<string, string>()
    const listeners = new Map<string, Set<() => void>>()
    const localStorageStub = {
      getItem: (k: string) => storageMap.get(k) ?? null,
      setItem: (k: string, v: string) => { storageMap.set(k, v) },
      removeItem: (k: string) => { storageMap.delete(k) },
    }
    const stubWindow = {
      addEventListener: (k: string, fn: () => void) => {
        (listeners.get(k) ?? listeners.set(k, new Set()).get(k)!).add(fn)
      },
      removeEventListener: (k: string, fn: () => void) => {
        listeners.get(k)?.delete(fn)
      },
      localStorage: localStorageStub,
    }
    docState = { visibilityState: 'visible', listeners: new Map() }
    vi.stubGlobal('window', stubWindow)
    vi.stubGlobal('localStorage', localStorageStub)
    vi.stubGlobal('document', {
      get visibilityState() { return docState.visibilityState },
      addEventListener: (k: string, fn: () => void) => {
        (docState.listeners.get(k) ?? docState.listeners.set(k, new Set()).get(k)!).add(fn)
      },
      removeEventListener: (k: string, fn: () => void) => {
        docState.listeners.get(k)?.delete(fn)
      },
    })
    vi.stubGlobal('navigator', { onLine: true })
  })

  afterEach(async () => {
    vi.useRealTimers()
    vi.unstubAllGlobals()
    await new Promise<void>((resolve) => {
      const req = indexedDB.deleteDatabase(DB_NAME)
      req.onsuccess = () => resolve()
      req.onerror = () => resolve()
      req.onblocked = () => resolve()
    })
  })

  it('achieves >=10x byte savings on 100-message growing streaming deltas', async () => {
    const res = await runStreamingFixture('100', makeMessages(100), false)
    expect(res.finalMessages).toHaveLength(100)
    expect(res.finalMessages[99]?.text).toHaveLength(2000)
    expect(res.reconcileCalls).toBe(0)
    expect(BASELINE_100_BYTES / res.deltaBytes).toBeGreaterThanOrEqual(10)
  })

  it('achieves >=10x byte savings on 500-message growing streaming deltas', async () => {
    const res = await runStreamingFixture('500', makeMessages(500), false)
    expect(res.finalMessages).toHaveLength(500)
    expect(res.finalMessages[499]?.text).toHaveLength(2000)
    expect(res.reconcileCalls).toBe(0)
    expect(BASELINE_500_BYTES / res.deltaBytes).toBeGreaterThanOrEqual(10)
  })

  it('achieves >=10x byte savings on 500+new eviction fixture including reconciliation', async () => {
    const res = await runStreamingFixture('500+new', makeMessages(500), true)
    expect(res.finalMessages).toHaveLength(500)
    expect(res.finalMessages[0]?.id).toBe('msg-2')
    expect(res.finalMessages[499]?.id).toBe('msg-501')
    expect(res.finalMessages[499]?.text).toHaveLength(2000)
    expect(res.reconcileCalls).toBe(1)
    expect(BASELINE_500_NEW_BYTES / res.deltaBytes).toBeGreaterThanOrEqual(10)
  })

  it('keeps running-quiet safety probe <= 1 KB / 2 min with 30s->60s->120s backoff and pauses when hidden', async () => {
    const harness = createMockSupabase(makeMessages(100), { running: true })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(50)
    harness.resetCounters()

    // 2 minutes of quiet running chat: probes at t=30s and t=90s (next at t=210s).
    await vi.advanceTimersByTimeAsync(120_000)
    expect(harness.getProbeCalls()).toBe(2)
    expect(harness.getReconcileCalls()).toBe(0)
    expect(harness.getWebBytes()).toBeLessThanOrEqual(1024)

    // Hide tab -> safety probe must pause (0 calls during next 5 minutes).
    harness.resetCounters()
    docState.visibilityState = 'hidden'
    for (const fn of docState.listeners.get('visibilitychange') ?? []) fn()
    await vi.advanceTimersByTimeAsync(300_000)
    expect(harness.getProbeCalls()).toBe(0)
    expect(harness.getWebBytes()).toBe(0)
    engine.stop()
  })

  it('verifies 0 B/min for open idle chat', async () => {
    const harness = createMockSupabase(makeMessages(100), { running: false, updatedISO: isoAt(-300_000) })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(50)
    harness.resetCounters()

    await vi.advanceTimersByTimeAsync(120_000)
    expect(harness.getWebBytes()).toBe(0)
    expect(harness.getWebCalls()).toBe(0)
    engine.stop()
  })

  it('handles same-timestamp writes and late-commit (Postgres tx-start now() skew) via 5s overlap window', async () => {
    const initial = makeMessages(10, 1, -10_000)
    const lastUpdated = initial[9]!.updated!
    const harness = createMockSupabase(initial, { running: true })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(50)

    // Same-timestamp append + late-commit row whose updated is 3 seconds BEFORE cursor.
    const sameTsRow: WebMessage = { id: 'msg-11', seq: 11, role: 'assistant', text: 'same-ts', updated: lastUpdated }
    const lateCommitRow: WebMessage = {
      id: 'msg-12',
      seq: 12,
      role: 'user',
      text: 'late-commit',
      updated: new Date(Date.parse(lastUpdated) - 3_000).toISOString(),
    }
    harness.setMessages([...initial, sameTsRow, lateCommitRow])
    harness.broadcastWebChanged()
    await vi.advanceTimersByTimeAsync(400)

    const ids = (engine.getState().web[chatKey(DEVICE, CHAT)]?.messages ?? []).map((m) => m.id)
    expect(ids).toContain('msg-11')
    expect(ids).toContain('msg-12')
    expect(ids).toHaveLength(12)
    engine.stop()
  })

  it('reconciles deletions without refetching unchanged rows', async () => {
    const initial = makeMessages(20)
    const harness = createMockSupabase(initial, { running: true })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(50)
    harness.resetCounters()

    // Server deletes msg-5 and updates snapshot webMessages to 19.
    const remaining = initial.filter((m) => m.id !== 'msg-5')
    harness.setMessages(remaining)
    harness.setDevices([makeDevice(19, true, isoAt(1_000), DEVICE, 2)])
    harness.broadcastDeviceChanged(DEVICE)
    await vi.advanceTimersByTimeAsync(500)

    const local = engine.getState().web[chatKey(DEVICE, CHAT)]?.messages ?? []
    expect(local).toHaveLength(19)
    expect(local.some((m) => m.id === 'msg-5')).toBe(false)
    expect(harness.getReconcileCalls()).toBe(1)
    engine.stop()
  })

  it('recovers from dropped broadcast via safety probe escalation', async () => {
    const initial = makeMessages(10)
    const harness = createMockSupabase(initial, { running: true })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(50)
    harness.resetCounters()

    // Server appends a message WITHOUT sending a Realtime broadcast.
    const missed: WebMessage = {
      id: 'msg-11',
      seq: 11,
      role: 'assistant',
      text: 'recovered after dropped broadcast',
      updated: isoAt(5_000),
    }
    harness.setMessages([...initial, missed])

    // Advance 30s -> safety probe detects count/maxUpdated mismatch -> reconciles + fetches msg-11.
    await vi.advanceTimersByTimeAsync(30_100)
    const local = engine.getState().web[chatKey(DEVICE, CHAT)]?.messages ?? []
    expect(harness.getProbeCalls()).toBe(1)
    expect(harness.getReconcileCalls()).toBe(1)
    expect(local).toHaveLength(11)
    expect(local[10]?.text).toBe('recovered after dropped broadcast')
    engine.stop()
  })

  it('4A-2 data present + 4A-1 boots with same owner -> store empty & epoch bumped', async () => {
    await seed4A2Database(OWNER, 3, 42, [
      { key: chatKey(DEVICE, CHAT), messages: makeMessages(5) },
      { key: chatKey(DEVICE, 'chat-2'), messages: makeMessages(3) },
    ])

    // 4A-1 defaults to disabled persistence; boot with the SAME owner must still purge and bump epoch.
    const harness = createMockSupabase(makeMessages(5), { running: false })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)

    const keys = await readAllTranscriptKeys()
    const meta = await readTranscriptCacheMeta()
    expect(keys).toEqual([])
    expect(meta).toEqual({ owner: null, epoch: 4, nextFetchSeq: 42 })
    engine.stop()
  })

  it('respects kill-switch env and localStorage emergency override', () => {
    expect(isTranscriptCacheEnabled(undefined)).toBe(false)
    expect(isTranscriptCacheEnabled('false')).toBe(false)
    expect(isTranscriptCacheEnabled('true')).toBe(true)
    storageMap.set(DISABLE_CACHE_STORAGE_KEY, '1')
    expect(isTranscriptCacheEnabled('true')).toBe(false)
  })

  it('does NOT purge on TOKEN_REFRESHED, SIGNED_IN(same), INITIAL_SESSION(same), USER_UPDATED; purges on SIGNED_OUT and user mismatch', () => {
    expect(shouldPurgeOnAuthChange('TOKEN_REFRESHED', OWNER, OWNER)).toBe(false)
    expect(shouldPurgeOnAuthChange('SIGNED_IN', OWNER, OWNER)).toBe(false)
    expect(shouldPurgeOnAuthChange('INITIAL_SESSION', OWNER, OWNER)).toBe(false)
    expect(shouldPurgeOnAuthChange('INITIAL_SESSION', null, OWNER)).toBe(false)
    expect(shouldPurgeOnAuthChange('USER_UPDATED', OWNER, OWNER)).toBe(false)

    expect(shouldPurgeOnAuthChange('SIGNED_OUT', OWNER, null)).toBe(true)
    expect(shouldPurgeOnAuthChange('SIGNED_IN', OWNER, OTHER_OWNER)).toBe(true)
  })

  it('purges only unpaired device entries on device unpair', async () => {
    await seed4A2Database(OWNER, 1, 5, [
      { key: chatKey(DEVICE, CHAT), messages: makeMessages(2) },
      { key: chatKey(OTHER_DEVICE, 'other-chat'), messages: makeMessages(2) },
    ])

    const harness = createMockSupabase(makeMessages(2), { running: false })
    // Enable cache check bypass only for boot seeding check by verifying device-unpair purge directly via Engine.
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)

    // Re-seed after 4A-1 boot purge to test device-unpair trigger in isolation.
    await seed4A2Database(OWNER, 5, 10, [
      { key: chatKey(DEVICE, CHAT), messages: makeMessages(2) },
      { key: chatKey(OTHER_DEVICE, 'other-chat'), messages: makeMessages(2) },
    ])

    // Device disappears on next full sync.
    harness.setDevices([makeDevice(2, false, isoAt(-300_000), OTHER_DEVICE, 2)])
    engine.requestFullSync()
    await vi.advanceTimersByTimeAsync(100)

    const keys = await readAllTranscriptKeys()
    const meta = await readTranscriptCacheMeta()
    expect(keys).toEqual([chatKey(OTHER_DEVICE, 'other-chat')])
    expect(meta?.epoch).toBe(6)
    engine.stop()
  })

  it('on 401 halts writes immediately and purges only after getSession() confirms no session', async () => {
    const harness = createMockSupabase(makeMessages(5), { running: true })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)

    // Seed cache and verify 401 WITH active session halts writes but does NOT purge.
    await seed4A2Database(OWNER, 2, 7, [{ key: chatKey(DEVICE, CHAT), messages: makeMessages(2) }])
    resetTranscriptCacheWritesHalted()
    harness.setSessionPresent(true)
    harness.setNextWebStatus(401)
    engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(100)

    expect(areTranscriptCacheWritesHalted()).toBe(true)
    expect(await readAllTranscriptKeys()).toEqual([chatKey(DEVICE, CHAT)])

    // Now 401 WITH no session -> purges cache and bumps epoch.
    harness.setSessionPresent(false)
    harness.setNextWebStatus(401)
    engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(100)

    expect(await readAllTranscriptKeys()).toEqual([])
    expect((await readTranscriptCacheMeta())?.epoch).toBe(3)
    engine.stop()
  })

  it('bootTranscriptCache purges on owner mismatch when enabled and preserves on matching owner', async () => {
    await seed4A2Database(OWNER, 2, 9, [{ key: chatKey(DEVICE, CHAT), messages: makeMessages(2) }])

    const same = await bootTranscriptCache(OWNER, { enabled: true })
    expect(same).toEqual({ enabled: true, purged: false, epoch: 2 })
    expect(await readAllTranscriptKeys()).toEqual([chatKey(DEVICE, CHAT)])

    const mismatch = await bootTranscriptCache(OTHER_OWNER, { enabled: true })
    expect(mismatch).toEqual({ enabled: true, purged: true, epoch: 3 })
    expect(await readAllTranscriptKeys()).toEqual([])

    const explicitPurge = await purgeTranscriptCache('sign-out')
    expect(explicitPurge.epoch).toBe(4)
  })
})
