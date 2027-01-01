// Wave 4A-1 / 4A-2 verification suite: incremental web transcript sync, reconciliation, safety probe,
// frozen IndexedDB v1 schema + kill-switch + purge triggers, IndexedDB persistence, and bounded prefetch.
import 'fake-indexeddb/auto'
import type { SupabaseClient } from '@supabase/supabase-js'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { pendingCreations } from '../components/selectors'
import { RemoteError } from '../protocol/api'
import { mergeLive } from '../protocol/live'
import { mergeTranscript } from '../protocol/messages'
import { commands } from '../protocol/commands'
import { chatKey, creationKey } from '../protocol/receipts'
import type { RemoteChat, RemoteCommand, RemoteDevice, WebMessage } from '../protocol/types'
import { Engine, creationListingMs } from './engine'
import {
  CACHE_MAX_BYTES,
  CACHE_MAX_CHATS,
  CACHE_TTL_MS,
  DB_NAME,
  DB_VERSION,
  DISABLE_CACHE_STORAGE_KEY,
  META_KEY,
  META_STORE,
  TRANSCRIPTS_STORE,
  allocateFetchSeq,
  areTranscriptCacheWritesHalted,
  bootTranscriptCache,
  decideTranscriptCacheWrite,
  isTranscriptCacheEnabled,
  purgeTranscriptCache,
  readCachedTranscript,
  readTranscriptCacheMeta,
  resetTranscriptCacheWritesHalted,
  shouldPurgeOnAuthChange,
  writeCachedTranscript,
  type CachedTranscriptRecord,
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
  broadcastCommandChanged(id: string): void
  /** The channel's Presence state changed. */
  presence(state: Record<string, unknown[]>): void
  /** A `live` packet from the Mac. */
  live(packet: Record<string, string>): void
  /** What this tab announced in Presence and sent to the Mac. */
  tracked: Record<string, unknown>[]
  /** Reports a status of the newest main channel. */
  channelStatus(status: string): void
  /** With false a new channel stays silent until `channelStatus`. */
  setAutoSubscribe(value: boolean): void
  /** Main channels opened and removed, and sockets closed. */
  connections: { opened: number; removed: number; disconnects: number }
  sent: Record<string, unknown>[]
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
  let autoSubscribe = true
  let statusHandler: ((status: string) => void) | null = null
  const connections = { opened: 0, removed: 0, disconnects: 0 }
  let broadcastHandler: ((msg: { payload?: unknown }) => void) | null = null
  let presenceHandler: (() => void) | null = null
  let presenceState: Record<string, unknown[]> = {}
  let liveHandler: ((msg: { payload?: unknown }) => void) | null = null
  const tracked: Record<string, unknown>[] = []
  const sent: Record<string, unknown>[] = []
  let systemHandler: ((payload: Record<string, unknown>) => void) | null = null

  const currentDevices = () =>
    devicesOverride ?? [makeDevice(options.snapshotCount ?? rows.length, running, updatedISO)]

  const makeChannel = (name: string) => {
    const isMain = name.startsWith('remote:')
    if (isMain) connections.opened += 1
    const stub = {
      isMain,
      on(type: string, filter: unknown, cb: (arg: unknown) => void) {
        if (!isMain && (filter as { event?: string }).event === 'live') liveHandler = cb as (msg: { payload?: unknown }) => void
        if (isMain && type === 'presence') presenceHandler = cb as () => void
        if (isMain && type === 'broadcast') broadcastHandler = cb as (msg: { payload?: unknown }) => void
        if (isMain && type === 'system') systemHandler = cb as (payload: Record<string, unknown>) => void
        return stub
      },
      subscribe(cb: (status: string) => void) {
        if (isMain) statusHandler = cb
        if (isMain && !autoSubscribe) return stub
        queueMicrotask(() => {
          if (isMain) systemHandler?.({ extension: 'system', status: 'ok' })
          cb('SUBSCRIBED')
        })
        return stub
      },
      track: async (meta: Record<string, unknown>) => { tracked.push(meta); return 'ok' },
      send: async (message: { payload: Record<string, unknown> }) => { sent.push(message.payload); return 'ok' },
      untrack: async () => 'ok',
      presenceState: () => presenceState,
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
      disconnect: async () => { connections.disconnects += 1; return 'ok' },
    },
    channel: (name: string) => makeChannel(name),
    removeChannel: async (channel: { isMain: boolean }) => {
      if (channel.isMain) connections.removed += 1
      return 'ok'
    },
    rpc: (name: string, params?: Record<string, unknown>) => ({
      abortSignal: async () => {
        if (name === 'remote_protocol_version') return { data: 2, error: null, status: 200 }
        if (name === 'read_remote_updates') {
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
    broadcastCommandChanged(id) {
      broadcastHandler?.({ payload: { entity: 'command', device: DEVICE, id } })
    },
    presence(state) {
      presenceState = state
      presenceHandler?.()
    },
    channelStatus(status) { statusHandler?.(status) },
    setAutoSubscribe(value) { autoSubscribe = value },
    connections,
    live(packet) { liveHandler?.({ payload: { device: DEVICE, chat: CHAT, ...packet } }) },
    tracked,
    sent,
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

async function flushIDB(turns = 12): Promise<void> {
  for (let i = 0; i < turns; i += 1) {
    await new Promise<void>((resolve) => setImmediate(resolve))
  }
}

async function runStreamingFixture(name: string, initial: WebMessage[], evictOnFirstTick: boolean) {
  const harness = createMockSupabase(initial, { running: true })
  const engine = new Engine(harness.client, OWNER)
  engine.start()
  await vi.advanceTimersByTimeAsync(100)
  await flushIDB()
  engine.watch(DEVICE, CHAT)
  await flushIDB()
  await vi.advanceTimersByTimeAsync(50)
  await flushIDB()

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
    await flushIDB()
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
  let windowListeners: Map<string, Set<() => void>>
  let docState: { visibilityState: string; listeners: Map<string, Set<() => void>> }

  beforeEach(() => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'] })
    vi.setSystemTime(BASE_TIME_MS)
    resetTranscriptCacheWritesHalted()
    storageMap = new Map<string, string>()
    const listeners = new Map<string, Set<() => void>>()
    windowListeners = listeners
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

  it('follows the restart a present Mac announces', async () => {
    const mock = createMockSupabase(makeMessages(1))
    const engine = new Engine(mock.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(0)
    const seen: unknown[] = []
    const sync = (...metas: unknown[]) => {
      mock.presence(metas.length ? { mac: metas } : {})
      seen.push([...engine.getState().macs])
    }
    const id = DEVICE.toLowerCase()
    sync({ role: 'mac', device: DEVICE })
    sync({ role: 'mac', device: DEVICE, restart: 'pending' })
    sync({ role: 'mac', device: DEVICE, restart: 'restarting' })
    sync()
    sync({ role: 'mac', device: DEVICE })
    expect(seen).toEqual([[[id, null]], [[id, 'pending']], [[id, 'restarting']], [], [[id, null]]])
    engine.stop()
    expect(engine.getState().macs.size).toBe(0)
  })

  const macMeta = { mac: [{ role: 'mac', device: DEVICE }] }
  const settle = async (time = 100) => {
    await vi.advanceTimersByTimeAsync(time)
    await flushIDB()
  }
  async function openIdle(macs: Record<string, unknown[]>) {
    const mock = createMockSupabase(makeMessages(1), { running: false })
    const engine = new Engine(mock.client, OWNER)
    engine.start()
    expect(engine.getState().checkingConnection).toBe(true)
    await settle()
    mock.presence(macs)
    return { mock, engine }
  }

  it('checks the connection on open and ends the check when the Mac appears or the time is up', async () => {
    const present = await openIdle(macMeta)
    expect(present.engine.getState()).toMatchObject({ connection: 'connected', checkingConnection: false, checkResult: null })
    present.engine.stop()
    const absent = await openIdle({})
    expect(absent.engine.getState().checkingConnection).toBe(true)
    await settle(3100)
    expect(absent.engine.getState()).toMatchObject({ connection: 'connected', checkingConnection: false, checkResult: null })
    expect(absent.mock.connections).toEqual({ opened: 1, removed: 0, disconnects: 0 })
    absent.engine.stop()
  })

  it('does not call a lost channel connected because a read over HTTP worked', async () => {
    const { mock, engine } = await openIdle(macMeta)
    mock.channelStatus('CHANNEL_ERROR')
    expect(engine.getState().connection).toBe('retrying')
    expect(engine.getState().macs.size).toBe(0)
    engine.requestFullSync()
    await settle()
    expect(engine.getState()).toMatchObject({ connection: 'retrying', error: null })
    mock.broadcastDeviceChanged()
    await settle()
    expect(engine.getState().connection).toBe('retrying')
    // The channel recovers by itself.
    mock.channelStatus('SUBSCRIBED')
    mock.presence(macMeta)
    await settle()
    expect(engine.getState().connection).toBe('connected')
    expect(engine.getState().macs.has(DEVICE.toLowerCase())).toBe(true)
    engine.stop()
  })

  it('keeps the load of a Mac only while it is fresh and the Mac is online', async () => {
    const { mock, engine } = await openIdle(macMeta)
    const send = (cpuPercent: number) => mock.live({ kind: 'host_load', data: JSON.stringify({
      cpuPercent, memoryUsedBytes: 1, memoryTotalBytes: 2, heavyJobs: 0, buildRunning: false, queueCount: 0, at: isoAt(0) }) })
    const shown = () => engine.getState().hostLoad.get(DEVICE)?.cpuPercent
    send(10)
    expect(shown()).toBe(10)
    await vi.advanceTimersByTimeAsync(20_000)
    send(20)
    await vi.advanceTimersByTimeAsync(29_000)
    expect(shown()).toBe(20)
    await vi.advanceTimersByTimeAsync(1_000)
    expect(engine.getState().hostLoad.size).toBe(0)
    expect(engine.getState().macs.has(DEVICE)).toBe(true)

    send(30)
    mock.live({ kind: 'host_status', reason: 'sleep', at: isoAt(0) })
    expect(shown()).toBeUndefined()
    send(40)
    mock.presence({})
    expect(shown()).toBeUndefined()
    mock.presence(macMeta)
    send(50)
    mock.channelStatus('CHANNEL_ERROR')
    expect(shown()).toBeUndefined()
    send(60)
    engine.stop()
    expect(shown()).toBeUndefined()
  })

  it('replaces a channel lost in the background on return and checks until the Mac is back', async () => {
    const { mock, engine } = await openIdle(macMeta)
    setVisibility('hidden')
    mock.channelStatus('CHANNEL_ERROR')
    mock.presence({})
    mock.setAutoSubscribe(false)
    setVisibility('visible')
    // The focus event of the same return does not start a second check.
    windowListeners.get('focus')?.forEach((listener) => listener())
    await settle()
    expect(mock.connections).toEqual({ opened: 2, removed: 1, disconnects: 1 })
    expect(engine.getState()).toMatchObject({ connection: 'connecting', checkingConnection: true })
    mock.channelStatus('SUBSCRIBED')
    mock.presence(macMeta)
    // This silent channel never reports replication, so the engine waits out its limit.
    await settle(5100)
    expect(engine.getState()).toMatchObject({ connection: 'connected', checkingConnection: false, checkResult: null })
    engine.stop()
  })

  it('keeps a working channel on return, and ends a check that gets no answer', async () => {
    const { mock, engine } = await openIdle(macMeta)
    setVisibility('hidden')
    setVisibility('visible')
    expect(engine.getState().checkingConnection).toBe(true)
    await settle()
    expect(mock.connections.opened).toBe(1)
    expect(engine.getState().checkingConnection).toBe(false)
    mock.setAutoSubscribe(false)
    mock.presence({})
    windowListeners.get('focus')?.forEach((listener) => listener())
    await settle(14_000)
    expect(engine.getState()).toMatchObject({ connection: 'connecting', checkingConnection: true })
    await settle(1100)
    expect(engine.getState().checkingConnection).toBe(false)
    engine.stop()
    expect(engine.getState()).toMatchObject({ connection: 'stopped', checkingConnection: false })
  })

  it('reports how a check the user started ended', async () => {
    const { mock, engine } = await openIdle({})
    await settle(3100)
    void engine.checkConnection(DEVICE)
    await settle()
    expect(engine.getState()).toMatchObject({ checkingConnection: true, checkResult: null })
    expect(mock.connections.opened).toBe(2)
    await settle(3100)
    const device = DEVICE.toLowerCase()
    expect(engine.getState().checkResult).toEqual({ device, outcome: 'unreachable' })
    await settle(60_000)
    expect(engine.getState().checkResult).toBeNull()
    void engine.checkConnection(DEVICE)
    await settle()
    mock.presence(macMeta)
    expect(engine.getState().checkResult).toEqual({ device, outcome: 'restored' })
    await settle(4100)
    expect(engine.getState().checkResult).toBeNull()
    engine.stop()
  })

  it('stores a message sent to an absent Mac once, across checks and reconnects', async () => {
    const { mock, engine } = await openIdle({})
    await settle(3100)
    const submitted: string[] = []
    const stored = new Map<string, RemoteCommand>()
    engine.api.submit = async (command) => { submitted.push(command.id); stored.set(command.id, command) }
    engine.api.command = async (id) => stored.get(id) ?? null
    const sent = await engine.perform((owner) => commands.send({ owner, device: DEVICE, project: PROJECT }, CHAT, 'hello'))
    void engine.checkConnection(DEVICE)
    await settle(3200)
    mock.channelStatus('CHANNEL_ERROR')
    void engine.checkConnection(DEVICE)
    await settle()
    expect(mock.connections.opened).toBe(3)
    expect(engine.getState().outgoing.map((item) => item.status)).toEqual(['pending'])
    mock.presence(macMeta)
    stored.set(sent!.id, { ...stored.get(sent!.id)!, status: 'submitted' })
    engine.requestFullSync()
    await settle()
    expect(engine.getState().outgoing.map((item) => item.status)).toEqual(['submitted'])
    expect(submitted).toEqual([sent!.id])
    engine.stop()
  })

  describe('a chat that is still starting', () => {
    async function openCreation() {
      const { mock, engine } = await openIdle(macMeta)
      const stored = new Map<string, RemoteCommand>()
      engine.api.submit = async (command) => { stored.set(command.id, command) }
      engine.api.command = async (id) => stored.get(id) ?? null
      engine.api.commands = async () => [...stored.values()]
      const creation = (await engine.perform((owner) => commands.create({ owner, device: DEVICE, project: PROJECT }, 'Build it', { model: 'm' })))!
      await settle()
      const base = makeDevice(1, false)
      const replied: RemoteChat = { ...base.snapshot.chats[0]!, id: creation.chat, messages: [{ id: 'a', role: 'assistant', text: 'Done' }] }
      return {
        mock, engine, creation, stored,
        finish: () => stored.set(creation.id, { ...creation, status: 'submitted' }),
        list: (listed: boolean, revision = 2) => mock.setDevices([{ ...base, revision, snapshot: { ...base.snapshot, chats: listed ? [replied] : [] } }]),
        waiting: () => pendingCreations(engine.getState(), engine.getState().devices[0]!).length === 1,
        reply: () => engine.getState().devices[0]!.snapshot.chats.find((chat) => chat.id === creation.chat)?.messages[0]?.text,
      }
    }

    it.each(['CLOSED', 'CHANNEL_ERROR'])('appears after a %s channel comes back when the Mac replied meanwhile', async (status) => {
      const { mock, engine, finish, list, waiting, reply } = await openCreation()
      expect(waiting()).toBe(true)
      mock.channelStatus(status)
      finish()
      list(true)
      // The engine replaces a closed channel; the client joins a failed one again by itself.
      if (status === 'CHANNEL_ERROR') mock.channelStatus('SUBSCRIBED')
      await settle(2000)
      expect(mock.connections.opened).toBe(status === 'CLOSED' ? 2 : 1)
      expect([engine.getState().connection, waiting(), reply()]).toEqual(['connected', false, 'Done'])
      engine.stop()
    })

    it('stops waiting after a reconnect when the Mac replied and archived it meanwhile', async () => {
      const { mock, engine, creation, finish, list, waiting } = await openCreation()
      mock.channelStatus('CLOSED')
      finish()
      list(false)
      await settle(2000)
      expect(waiting()).toBe(true)
      await settle(creationListingMs)
      expect(waiting()).toBe(false)
      expect(engine.getState().settledCreations.has(creation.id)).toBe(true)
      engine.stop()

      const reloaded = new Engine(mock.client, OWNER)
      expect(reloaded.getState().own.size).toBe(0)
      expect(reloaded.getState().receipts.commands).toEqual([])
    })

    it('appears without any broadcast on a channel that looks connected', async () => {
      const { engine, finish, list, waiting, reply } = await openCreation()
      finish()
      list(true)
      await settle(creationListingMs - 1000)
      expect(waiting()).toBe(true)
      await settle(1500)
      expect([waiting(), reply()]).toEqual([false, 'Done'])
      engine.stop()
    })

    it('is not given up while the list cannot be read', async () => {
      const { mock, engine, creation, finish, list, waiting, reply } = await openCreation()
      finish()
      mock.broadcastCommandChanged(creation.id)
      await settle()
      const { changes, devices } = engine.api
      engine.api.changes = engine.api.devices = async () => { throw new RemoteError('request') }
      await settle(creationListingMs * 3)
      expect(waiting()).toBe(true)
      Object.assign(engine.api, { changes, devices })
      list(true)
      await settle(creationListingMs * 2)
      expect([waiting(), reply()]).toEqual([false, 'Done'])
      engine.stop()
    })

    it('is read with growing pauses, not while hidden and not once it is listed', async () => {
      const { engine, list, waiting } = await openCreation()
      const read = vi.spyOn(engine.api, 'changes')
      await settle(211_000)
      expect(read).toHaveBeenCalledTimes(3)
      setVisibility('hidden')
      await settle(300_000)
      expect(read).toHaveBeenCalledTimes(3)
      setVisibility('visible')
      await settle()
      list(true, 3)
      await settle(121_000)
      expect(waiting()).toBe(false)
      read.mockClear()
      await settle(600_000)
      expect(read).not.toHaveBeenCalled()
      engine.stop()
    })

    it('clears an unconfirmed creation once the Mac lists its chat', async () => {
      const { mock, engine } = await openIdle(macMeta)
      let id = ''
      engine.api.submit = async (command) => { id = command.id; throw new RemoteError('uncertain') }
      await engine.perform((owner) => commands.create({ owner, device: DEVICE, project: PROJECT }, 'Build it', { model: 'm' }))
      await settle()
      expect(engine.isBlocked(creationKey(DEVICE, PROJECT))).toBe(true)
      const base = makeDevice(1, false)
      mock.setDevices([{ ...base, revision: 2, snapshot: { ...base.snapshot, chats: [{ ...base.snapshot.chats[0]!, id: 'web:' + id }] } }])
      await settle(creationListingMs + 100)
      expect(engine.isBlocked(creationKey(DEVICE, PROJECT))).toBe(false)
      expect(pendingCreations(engine.getState(), engine.getState().devices[0]!)).toEqual([])
      engine.stop()
    })
  })

  async function openRunningChat() {
    const mock = createMockSupabase(makeMessages(3))
    const engine = new Engine(mock.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()
    mock.presence({ mac: [{ role: 'mac', device: DEVICE }] })
    engine.watch(DEVICE, CHAT)
    await flushIDB()
    await vi.advanceTimersByTimeAsync(50)
    await flushIDB()
    mock.live({ kind: 'activity', turn: 't', text: 'Bash', tool: '' })
    const key = chatKey(DEVICE, CHAT)
    const text = (at: number, value: string, run = 1, done = false) =>
      mock.live({ kind: 'text', message: 'reply', run: String(run), at: String(at), text: value, ...(done ? { done: '1' } : {}) })
    const shown = () => {
      const { web, live } = engine.getState()
      return mergeLive(mergeTranscript(web[key]!.messages, []), live[key], true).find((message) => message.id === 'reply')?.text
    }
    return { mock, engine, key, text, shown }
  }
  const watches = (mock: MockHarness) => mock.sent.filter((packet) => packet.kind === 'watch' && packet.chat === CHAT).length

  it('shows streamed text without reading the database until the message ends', async () => {
    const { mock, engine, key, text, shown } = await openRunningChat()
    expect(mock.tracked.at(-1)).toMatchObject({ role: 'phone', live: '1' })
    expect(mock.sent.at(-1)).toMatchObject({ kind: 'watch', device: DEVICE, chat: CHAT, phone: mock.tracked.at(-1)!.device })
    expect(engine.getState().live[key]?.activity?.text).toBe('Bash')
    mock.resetCounters()
    text(0, 'One ')
    expect(shown()).toBe('One ')
    text(4, 'two')
    text(7, ' three', 1, true)
    await vi.advanceTimersByTimeAsync(5000)
    expect(shown()).toBe('One two three')
    expect(mock.getWebCalls()).toBe(0)

    mock.setMessages([...makeMessages(3), { id: 'reply', seq: 4, role: 'assistant', text: 'One two three', updated: isoAt(1000) }])
    mock.broadcastWebChanged()
    await vi.advanceTimersByTimeAsync(400)
    await flushIDB()
    expect(shown()).toBe('One two three')
    expect(engine.getState().live[key]?.texts).toEqual([])
    // Packets of a chat that is no longer on screen are ignored.
    engine.watch(null, null)
    text(0, 'late', 2)
    expect(engine.getState().live).toEqual({})
    engine.stop()
  })

  it('asks again for a lost part and after a reconnect, not for a reordered one', async () => {
    const { mock, engine, text, shown } = await openRunningChat()
    const before = watches(mock)
    text(4, 'two')
    await vi.advanceTimersByTimeAsync(100)
    text(0, 'One ')
    expect(shown()).toBe('One two')
    await vi.advanceTimersByTimeAsync(1000)
    expect(watches(mock)).toBe(before)

    text(20, 'far')
    await vi.advanceTimersByTimeAsync(500)
    expect(watches(mock)).toBe(before + 1)
    expect(shown()).toBe('One two')
    text(0, 'One two, then far', 2)
    expect(shown()).toBe('One two, then far')

    // The Mac's connection was replaced in the middle of the message.
    mock.presence({})
    mock.presence({ mac: [{ role: 'mac', device: DEVICE }] })
    expect(watches(mock)).toBe(before + 2)
    text(0, 'One two, then far and on', 3, true)
    expect(shown()).toBe('One two, then far and on')
    engine.stop()
  })

  it('returns to the database when the Mac does not answer, within the Presence limit', async () => {
    const { mock, engine } = await openRunningChat()
    engine.watch(null, null)
    const asked = watches(mock)
    engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(10_000)
    expect(watches(mock)).toBe(asked + 3)
    expect(mock.tracked.at(-1)!.live).toBeUndefined()
    const calls = mock.tracked.length
    for (let round = 0; round < 5; round += 1) {
      engine.watch(null, null)
      engine.watch(DEVICE, CHAT)
      await vi.advanceTimersByTimeAsync(10_000)
    }
    expect(mock.tracked).toHaveLength(calls)
    mock.presence({})
    mock.presence({ mac: [{ role: 'mac', device: DEVICE }] })
    expect(mock.tracked.at(-1)!.live).toBe('1')
    engine.stop()
  })

  /** Seconds at which this tab changed its Presence, with the `live` it announced. */
  async function presenceChanges(mock: MockHarness, seconds: number) {
    const changes: [number, unknown][] = []
    for (let second = 1; second <= seconds; second += 1) {
      const before = mock.tracked.length
      await vi.advanceTimersByTimeAsync(1000)
      for (const meta of mock.tracked.slice(before)) changes.push([second, meta.live])
    }
    return changes
  }
  async function openUnansweredChat() {
    const opened = await openRunningChat()
    opened.engine.watch(null, null)
    opened.engine.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(9000)
    expect(opened.mock.tracked.at(-1)!.live).toBeUndefined()
    return opened
  }
  function setVisibility(value: string) {
    docState.visibilityState = value
    docState.listeners.get('visibilitychange')?.forEach((listener) => listener())
  }

  it('asks a silent Mac for live text three more times with a growing pause', async () => {
    const { mock, engine } = await openUnansweredChat()
    // Each attempt announces `live` and withdraws it after 9 s without an answer.
    expect(await presenceChanges(mock, 400)).toEqual([[15, '1'], [24, undefined], [54, '1'], [63, undefined], [123, '1'], [132, undefined]])
    setVisibility('hidden')
    setVisibility('visible')
    expect(mock.tracked.at(-1)!.live).toBe('1')
    expect((await presenceChanges(mock, 30))).toEqual([[9, undefined], [24, '1']])
    // An answer makes the next failure start from the shortest pause again.
    mock.live({ kind: 'activity', turn: 't', text: 'Bash', tool: '' })
    engine.watch(null, null)
    engine.watch(DEVICE, CHAT)
    expect(await presenceChanges(mock, 25)).toEqual([[9, undefined], [24, '1']])
    engine.stop()
    expect(await presenceChanges(mock, 100)).toEqual([])
  })

  it('does not ask again while the chat is closed, hidden or idle', async () => {
    const { mock, engine } = await openUnansweredChat()
    engine.watch(null, null)
    expect(await presenceChanges(mock, 100)).toEqual([])
    engine.watch(DEVICE, CHAT)
    setVisibility('hidden')
    expect(await presenceChanges(mock, 100)).toEqual([])
    setVisibility('visible')
    expect(await presenceChanges(mock, 10)).toEqual([[9, undefined]])
    mock.setDevices([makeDevice(3, false, isoAt(0), DEVICE, 2)])
    mock.broadcastDeviceChanged()
    expect(await presenceChanges(mock, 100)).toEqual([])
    mock.setDevices([makeDevice(3, true, isoAt(1000), DEVICE, 3)])
    mock.broadcastDeviceChanged()
    expect((await presenceChanges(mock, 20)).map(([, live]) => live)).toEqual(['1'])
    engine.stop()
  })

  it('drops streamed text the database never got once its turn has ended', async () => {
    const { mock, engine, key, text, shown } = await openRunningChat()
    text(0, 'Never stored')
    mock.broadcastWebChanged()
    await vi.advanceTimersByTimeAsync(400)
    await flushIDB()
    expect(shown()).toBe('Never stored')
    mock.setDevices([makeDevice(3, false, isoAt(0), DEVICE, 2)])
    mock.broadcastDeviceChanged()
    await vi.advanceTimersByTimeAsync(1000)
    await flushIDB()
    expect(engine.getState().live[key]?.texts).toEqual([])
    engine.stop()
  })

  it('drops streamed text of the previous turn when a new one starts', async () => {
    const { mock, engine, key, text, shown } = await openRunningChat()
    const publish = async (turn: string, revision: number) => {
      const device = makeDevice(3, true, isoAt(revision), DEVICE, revision)
      device.snapshot.chats[0]!.turn = turn
      mock.setDevices([device])
      mock.broadcastDeviceChanged()
      await vi.advanceTimersByTimeAsync(1000)
      await flushIDB()
    }
    await publish('t1', 2)
    text(0, 'Old turn')
    await publish('t1', 3)
    expect(shown()).toBe('Old turn')
    await publish('t2', 4)
    expect(engine.getState().live[key]?.texts).toEqual([])
    engine.stop()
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
    await flushIDB()
    engine.watch(DEVICE, CHAT)
    await flushIDB()
    await vi.advanceTimersByTimeAsync(50)
    await flushIDB()
    harness.resetCounters()

    // 2 minutes of quiet running chat: probes at t=30s and t=90s (next at t=210s).
    await vi.advanceTimersByTimeAsync(120_000)
    await flushIDB()
    expect(harness.getProbeCalls()).toBe(2)
    expect(harness.getReconcileCalls()).toBe(0)
    expect(harness.getWebBytes()).toBeLessThanOrEqual(1024)

    // Hide tab -> safety probe must pause (0 calls during next 5 minutes).
    harness.resetCounters()
    docState.visibilityState = 'hidden'
    for (const fn of docState.listeners.get('visibilitychange') ?? []) fn()
    await vi.advanceTimersByTimeAsync(300_000)
    await flushIDB()
    expect(harness.getProbeCalls()).toBe(0)
    expect(harness.getWebBytes()).toBe(0)
    engine.stop()
  })

  it('verifies 0 B/min for open idle chat', async () => {
    const harness = createMockSupabase(makeMessages(100), { running: false, updatedISO: isoAt(-300_000) })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()
    engine.watch(DEVICE, CHAT)
    await flushIDB()
    await vi.advanceTimersByTimeAsync(50)
    await flushIDB()
    harness.resetCounters()

    await vi.advanceTimersByTimeAsync(120_000)
    await flushIDB()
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
    await flushIDB()
    engine.watch(DEVICE, CHAT)
    await flushIDB()
    await vi.advanceTimersByTimeAsync(50)
    await flushIDB()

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
    await flushIDB()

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
    await flushIDB()
    engine.watch(DEVICE, CHAT)
    await flushIDB()
    await vi.advanceTimersByTimeAsync(50)
    await flushIDB()
    harness.resetCounters()

    // Server deletes msg-5 and updates snapshot webMessages to 19.
    const remaining = initial.filter((m) => m.id !== 'msg-5')
    harness.setMessages(remaining)
    harness.setDevices([makeDevice(19, true, isoAt(1_000), DEVICE, 2)])
    harness.broadcastDeviceChanged(DEVICE)
    await vi.advanceTimersByTimeAsync(500)
    await flushIDB()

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
    await flushIDB()
    engine.watch(DEVICE, CHAT)
    await flushIDB()
    await vi.advanceTimersByTimeAsync(50)
    await flushIDB()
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
    await flushIDB()
    const local = engine.getState().web[chatKey(DEVICE, CHAT)]?.messages ?? []
    expect(harness.getProbeCalls()).toBe(1)
    expect(harness.getReconcileCalls()).toBe(1)
    expect(local).toHaveLength(11)
    expect(local[10]?.text).toBe('recovered after dropped broadcast')
    engine.stop()
  })

  it('4A-2 data present + kill-switch/4A-1 rollback boots with same owner -> store empty & epoch bumped', async () => {
    await seed4A2Database(OWNER, 3, 42, [
      { key: chatKey(DEVICE, CHAT), messages: makeMessages(5) },
      { key: chatKey(DEVICE, 'chat-2'), messages: makeMessages(3) },
    ])

    // Emergency kill-switch (or 4A-1 rollback where cache is disabled) must still purge and bump epoch.
    storageMap.set(DISABLE_CACHE_STORAGE_KEY, '1')
    const harness = createMockSupabase(makeMessages(5), { running: false })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)

    const keys = await readAllTranscriptKeys()
    const meta = await readTranscriptCacheMeta()
    expect(keys).toEqual([])
    expect(meta).toEqual({ owner: null, epoch: 4, nextFetchSeq: 42 })
    engine.stop()

    // Explicit disabled bootTranscriptCache also purges and bumps epoch.
    await seed4A2Database(OWNER, 4, 42, [{ key: chatKey(DEVICE, CHAT), messages: makeMessages(2) }])
    const res = await bootTranscriptCache(OWNER, { enabled: false })
    expect(res).toEqual({ enabled: false, purged: true, epoch: 5 })
    expect(await readAllTranscriptKeys()).toEqual([])
  })

  it('respects kill-switch env and localStorage emergency override', () => {
    // In 4A-2, default (undefined) is enabled unless explicitly disabled via env or localStorage kill-switch.
    expect(isTranscriptCacheEnabled(undefined)).toBe(true)
    expect(isTranscriptCacheEnabled('false')).toBe(false)
    expect(isTranscriptCacheEnabled('true')).toBe(true)
    storageMap.set(DISABLE_CACHE_STORAGE_KEY, '1')
    expect(isTranscriptCacheEnabled('true')).toBe(false)
    expect(isTranscriptCacheEnabled(undefined)).toBe(false)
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
    await flushIDB()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()

    expect(areTranscriptCacheWritesHalted()).toBe(true)
    expect(await readAllTranscriptKeys()).toEqual([chatKey(DEVICE, CHAT)])

    // Now 401 WITH no session -> purges cache and bumps epoch.
    harness.setSessionPresent(false)
    harness.setNextWebStatus(401)
    engine.watch(DEVICE, CHAT)
    await flushIDB()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()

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

class MockBroadcastChannel {
  static channels = new Map<string, Set<MockBroadcastChannel>>()
  readonly name: string
  onmessage: ((event: MessageEvent) => void) | null = null
  private closed = false

  constructor(name: string) {
    this.name = name
    let set = MockBroadcastChannel.channels.get(name)
    if (!set) {
      set = new Set()
      MockBroadcastChannel.channels.set(name, set)
    }
    set.add(this)
  }

  postMessage(data: unknown): void {
    if (this.closed) return
    for (const peer of MockBroadcastChannel.channels.get(this.name) ?? []) {
      if (peer !== this && !peer.closed) {
        peer.onmessage?.({ data } as MessageEvent)
      }
    }
  }

  close(): void {
    this.closed = true
    MockBroadcastChannel.channels.get(this.name)?.delete(this)
  }

  static reset(): void {
    MockBroadcastChannel.channels.clear()
  }
}

async function readRecordDirect(key: string): Promise<CachedTranscriptRecord | undefined> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, DB_VERSION)
    req.onsuccess = () => {
      const db = req.result
      const tx = db.transaction([TRANSCRIPTS_STORE], 'readonly')
      const getReq = tx.objectStore(TRANSCRIPTS_STORE).get(key)
      getReq.onsuccess = () => {
        const res = getReq.result as CachedTranscriptRecord | undefined
        db.close()
        resolve(res)
      }
      getReq.onerror = () => { db.close(); reject(getReq.error) }
    }
    req.onerror = () => reject(req.error)
  })
}

function makeMultiChatDevice(
  chats: Array<{ id: string; running: boolean; webMessages?: number; web?: boolean; updated?: string }>,
  revision = 1,
): RemoteDevice {
  return {
    id: DEVICE,
    owner: OWNER,
    name: 'Test Mac',
    seen: isoAt(0),
    revision,
    projects: [PROJECT],
    snapshot: {
      version: 1,
      projects: [{ id: PROJECT, name: 'switchboard' }],
      chats: chats.map((c): RemoteChat => ({
        id: c.id,
        project: PROJECT,
        title: `Chat ${c.id}`,
        running: c.running,
        updated: c.updated ?? isoAt(0),
        web: c.web ?? true,
        webMessages: c.webMessages ?? 2,
        messages: [],
        approvals: [],
        interactions: [],
      })),
    },
  }
}

describe('Engine Wave 4A-2 IndexedDB transcript cache & bounded prefetch', () => {
  let storageMap: Map<string, string>
  let docState: { visibilityState: string; listeners: Map<string, Set<() => void>> }
  let onlineState: boolean

  beforeEach(() => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'] })
    vi.setSystemTime(BASE_TIME_MS)
    resetTranscriptCacheWritesHalted()
    MockBroadcastChannel.reset()
    storageMap = new Map<string, string>()
    onlineState = true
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
    vi.stubGlobal('BroadcastChannel', MockBroadcastChannel)
    vi.stubGlobal('document', {
      get visibilityState() { return docState.visibilityState },
      addEventListener: (k: string, fn: () => void) => {
        (docState.listeners.get(k) ?? docState.listeners.set(k, new Set()).get(k)!).add(fn)
      },
      removeEventListener: (k: string, fn: () => void) => {
        docState.listeners.get(k)?.delete(fn)
      },
    })
    vi.stubGlobal('navigator', {
      get onLine() { return onlineState },
    })
  })

  afterEach(async () => {
    vi.useRealTimers()
    vi.unstubAllGlobals()
    MockBroadcastChannel.reset()
    await new Promise<void>((resolve) => {
      const req = indexedDB.deleteDatabase(DB_NAME)
      req.onsuccess = () => resolve()
      req.onerror = () => resolve()
      req.onblocked = () => resolve()
    })
  })

  it('persists transcripts across page reload with monotonic fetchSeq, hydrates as stale:true, and always reconciles', async () => {
    const initial = makeMessages(10)
    const harness1 = createMockSupabase(initial, { running: false })
    const engine1 = new Engine(harness1.client, OWNER)
    engine1.start()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()
    engine1.watch(DEVICE, CHAT)
    await flushIDB()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()

    const metaAfterFirst = await readTranscriptCacheMeta()
    expect(metaAfterFirst).toEqual({ owner: OWNER, epoch: 0, nextFetchSeq: 1 })
    const storedAfterFirst = await readRecordDirect(chatKey(DEVICE, CHAT))
    expect(storedAfterFirst?.fetchSeq).toBe(1)
    expect(storedAfterFirst?.authoritative).toBe(true)
    expect(storedAfterFirst?.messages).toHaveLength(10)
    engine1.stop()

    // Simulate page reload: new Engine instance, server has 1 additional message.
    const updatedServer = [
      ...initial,
      { id: 'msg-11', seq: 11, role: 'assistant' as const, text: 'after reload', updated: isoAt(10_000) },
    ]
    const harness2 = createMockSupabase(updatedServer, { running: false })
    const engine2 = new Engine(harness2.client, OWNER)

    const observedStates: Array<{ count: number | null; stale: boolean; loading: boolean }> = []
    engine2.subscribe(() => {
      const entry = engine2.getState().web[chatKey(DEVICE, CHAT)]
      if (entry) observedStates.push({ count: entry.messages?.length ?? null, stale: entry.stale, loading: entry.loading })
    })

    engine2.start()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()
    harness2.resetCounters()
    engine2.watch(DEVICE, CHAT)
    await flushIDB()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()

    // Must have hydrated cached 10 messages with stale: true before reconciliation completed.
    expect(observedStates.some((s) => s.count === 10 && s.stale === true)).toBe(true)
    // Must ALWAYS trigger select('id,updated') reconciliation on cold-open hydration.
    expect(harness2.getReconcileCalls()).toBe(1)
    // Final state has all 11 messages and fetchSeq monotonically increased past 1 (never reset on reload).
    const finalEntry = engine2.getState().web[chatKey(DEVICE, CHAT)]
    expect(finalEntry?.messages).toHaveLength(11)
    expect(finalEntry?.stale).toBe(false)
    const metaAfterReload = await readTranscriptCacheMeta()
    expect(metaAfterReload?.nextFetchSeq).toBeGreaterThan(1)
    const storedAfterReload = await readRecordDirect(chatKey(DEVICE, CHAT))
    expect(storedAfterReload?.fetchSeq).toBe(2)
    expect(storedAfterReload?.authoritative).toBe(true)
    engine2.stop()
  })

  it('cold-open hydration never overwrites an already-arrived network response', async () => {
    const staleCached = makeMessages(3)
    const freshNetwork = makeMessages(8)
    await bootTranscriptCache(OWNER, { enabled: true })
    await writeCachedTranscript({
      owner: OWNER,
      expectedEpoch: 0,
      key: chatKey(DEVICE, CHAT),
      messages: staleCached,
      cursor: staleCached[2]!.updated!,
      authoritative: true,
      fetchSeq: 1,
    })

    // Hold the 2nd indexedDB.open (hydration read) BEFORE calling real open so no IDBDatabase leaks.
    const originalOpen = indexedDB.open.bind(indexedDB)
    const releaseRef: { fn: (() => void) | null } = { fn: null }
    let openCalls = 0
    const openSpy = vi.spyOn(indexedDB, 'open').mockImplementation((...args: Parameters<typeof indexedDB.open>) => {
      openCalls += 1
      if (openCalls === 2) {
        const fakeReq: Record<string, unknown> = {
          onupgradeneeded: null,
          onblocked: null,
          onsuccess: null,
          onerror: null,
          result: null,
          error: null,
        }
        releaseRef.fn = () => {
          const realReq = originalOpen(...args)
          realReq.onsuccess = (ev) => {
            fakeReq.result = realReq.result
            if (typeof fakeReq.onsuccess === 'function') (fakeReq.onsuccess as (e: Event) => void)(ev)
          }
          realReq.onerror = (ev) => {
            fakeReq.error = realReq.error
            if (typeof fakeReq.onerror === 'function') (fakeReq.onerror as (e: Event) => void)(ev)
          }
        }
        return fakeReq as unknown as IDBOpenDBRequest
      }
      return originalOpen(...args)
    })

    const harness = createMockSupabase(freshNetwork, { running: false })
    const engine = new Engine(harness.client, OWNER)
    try {
      engine.start()
      // Call watch BEFORE synchronize finishes, so hydrateAndLoadWeb blocks on IDB while synchronize() triggers loadWeb.
      engine.watch(DEVICE, CHAT)
      await vi.advanceTimersByTimeAsync(100)
      await flushIDB()

      // Network response already arrived with 8 messages!
      expect(engine.getState().web[chatKey(DEVICE, CHAT)]?.messages).toHaveLength(8)

      // Now release the delayed IDB hydration read returning stale 3 messages.
      openSpy.mockRestore()
      releaseRef.fn?.()
      await flushIDB()

      // Must NOT have overwritten the 8 fresh network messages with the 3 stale cached messages!
      expect(engine.getState().web[chatKey(DEVICE, CHAT)]?.messages).toHaveLength(8)
    } finally {
      openSpy.mockRestore()
      engine.stop()
    }
  })

  it('handles 2-tab fetchSeq race and BroadcastChannel epoch purge cleanly', async () => {
    await bootTranscriptCache(OWNER, { enabled: true })

    // Two tabs allocate fetchSeq concurrently from the same IndexedDB _meta.nextFetchSeq.
    const [alloc1, alloc2] = await Promise.all([
      allocateFetchSeq(OWNER, 0),
      allocateFetchSeq(OWNER, 0),
    ])
    expect(alloc1.epochMismatch).toBe(false)
    expect(alloc2.epochMismatch).toBe(false)
    expect(alloc1.fetchSeq).not.toBe(alloc2.fetchSeq)
    const olderSeq = Math.min(alloc1.fetchSeq!, alloc2.fetchSeq!)
    const newerSeq = Math.max(alloc1.fetchSeq!, alloc2.fetchSeq!)

    const key = chatKey(DEVICE, CHAT)
    // Tab 2 (newerSeq) finishes and writes first.
    const tab2Write = await writeCachedTranscript({
      owner: OWNER,
      expectedEpoch: 0,
      key,
      messages: makeMessages(5),
      cursor: isoAt(5_000),
      authoritative: true,
      fetchSeq: newerSeq,
    })
    expect(tab2Write.written).toBe(true)

    // Tab 1 (olderSeq) finishes late -> rejected, does NOT overwrite Tab 2's fresher data.
    const tab1Write = await writeCachedTranscript({
      owner: OWNER,
      expectedEpoch: 0,
      key,
      messages: makeMessages(2),
      cursor: isoAt(1_000),
      authoritative: true,
      fetchSeq: olderSeq,
    })
    expect(tab1Write.written).toBe(false)
    expect((await readRecordDirect(key))?.messages).toHaveLength(5)

    // Start Tab 1 Engine (listening on BroadcastChannel) and trigger purge from Tab 2.
    const harness = createMockSupabase(makeMessages(5), { running: false })
    const tab1Engine = new Engine(harness.client, OWNER)
    tab1Engine.start()
    await vi.advanceTimersByTimeAsync(100)

    // Tab 2 purges (e.g. sign-out) -> bumps epoch and broadcasts on CACHE_BROADCAST_CHANNEL.
    const purgeRes = await purgeTranscriptCache('sign-out')
    expect(purgeRes.epoch).toBe(1)
    expect(areTranscriptCacheWritesHalted()).toBe(true)

    // Even if Tab 1 had an in-flight write with old expectedEpoch=0 (resetting in-memory halt to test DB guard):
    resetTranscriptCacheWritesHalted()
    const staleEpochWrite = await writeCachedTranscript({
      owner: OWNER,
      expectedEpoch: 0,
      key,
      messages: makeMessages(5),
      cursor: isoAt(5_000),
      authoritative: true,
      fetchSeq: 99,
    })
    expect(staleEpochWrite.written).toBe(false)
    expect(staleEpochWrite.epochMismatch).toBe(true)
    expect(await readAllTranscriptKeys()).toEqual([])
    tab1Engine.stop()
  })

  it('enforces all 4 (existing.authoritative, incoming.authoritative) vs fetchSeq merge combinations', async () => {
    // Pure decision table checks:
    // Row 1: auth + auth -> higher fetchSeq wins.
    expect(decideTranscriptCacheWrite({ authoritative: true, fetchSeq: 5 }, { authoritative: true, fetchSeq: 6 })).toBe('accept')
    expect(decideTranscriptCacheWrite({ authoritative: true, fetchSeq: 5 }, { authoritative: true, fetchSeq: 5 })).toBe('reject')
    expect(decideTranscriptCacheWrite({ authoritative: true, fetchSeq: 5 }, { authoritative: true, fetchSeq: 4 })).toBe('reject')

    // Row 2: auth + delta -> accept only if incoming.fetchSeq > existing.fetchSeq AND baseFetchSeq === existing.fetchSeq.
    expect(decideTranscriptCacheWrite({ authoritative: true, fetchSeq: 5 }, { authoritative: false, fetchSeq: 6, baseFetchSeq: 5 })).toBe('accept')
    expect(decideTranscriptCacheWrite({ authoritative: true, fetchSeq: 5 }, { authoritative: false, fetchSeq: 6, baseFetchSeq: 4 })).toBe('reject')
    expect(decideTranscriptCacheWrite({ authoritative: true, fetchSeq: 5 }, { authoritative: false, fetchSeq: 5, baseFetchSeq: 5 })).toBe('reject')

    // Row 3: non-auth + auth -> accept if incoming.fetchSeq >= existing.fetchSeq; else reject-and-reconcile.
    expect(decideTranscriptCacheWrite({ authoritative: false, fetchSeq: 6 }, { authoritative: true, fetchSeq: 6 })).toBe('accept')
    expect(decideTranscriptCacheWrite({ authoritative: false, fetchSeq: 6 }, { authoritative: true, fetchSeq: 7 })).toBe('accept')
    expect(decideTranscriptCacheWrite({ authoritative: false, fetchSeq: 6 }, { authoritative: true, fetchSeq: 5 })).toBe('reject-and-reconcile')

    // Row 4: non-auth + non-auth -> higher fetchSeq wins.
    expect(decideTranscriptCacheWrite({ authoritative: false, fetchSeq: 6 }, { authoritative: false, fetchSeq: 7 })).toBe('accept')
    expect(decideTranscriptCacheWrite({ authoritative: false, fetchSeq: 6 }, { authoritative: false, fetchSeq: 6 })).toBe('reject')

    // End-to-end IndexedDB verification of all 4 rows:
    await bootTranscriptCache(OWNER, { enabled: true })
    const key = chatKey(DEVICE, CHAT)

    // Initial auth write (seq 5).
    expect((await writeCachedTranscript({
      owner: OWNER, expectedEpoch: 0, key, messages: makeMessages(5), cursor: isoAt(1_000), authoritative: true, fetchSeq: 5,
    })).written).toBe(true)

    // Row 1: older auth (seq 4) rejected.
    expect((await writeCachedTranscript({
      owner: OWNER, expectedEpoch: 0, key, messages: makeMessages(2), cursor: isoAt(500), authoritative: true, fetchSeq: 4,
    })).written).toBe(false)

    // Row 2: delta with wrong base (baseFetchSeq=3) rejected; delta merged on baseFetchSeq=5 (seq 6) accepted.
    expect((await writeCachedTranscript({
      owner: OWNER, expectedEpoch: 0, key, messages: makeMessages(6), cursor: isoAt(2_000), authoritative: false, fetchSeq: 6, baseFetchSeq: 3,
    })).written).toBe(false)
    expect((await writeCachedTranscript({
      owner: OWNER, expectedEpoch: 0, key, messages: makeMessages(6), cursor: isoAt(2_000), authoritative: false, fetchSeq: 6, baseFetchSeq: 5,
    })).written).toBe(true)

    // Row 4: non-auth (seq 7) beats non-auth (seq 6); older non-auth (seq 5) rejected.
    expect((await writeCachedTranscript({
      owner: OWNER, expectedEpoch: 0, key, messages: makeMessages(7), cursor: isoAt(3_000), authoritative: false, fetchSeq: 7, baseFetchSeq: 6,
    })).written).toBe(true)
    expect((await writeCachedTranscript({
      owner: OWNER, expectedEpoch: 0, key, messages: makeMessages(3), cursor: isoAt(1_500), authoritative: false, fetchSeq: 5,
    })).written).toBe(false)

    // Row 3: stale auth (seq 6 < existing non-auth seq 7) rejected AND returns needsReconcile: true.
    const staleAuth = await writeCachedTranscript({
      owner: OWNER, expectedEpoch: 0, key, messages: makeMessages(4), cursor: isoAt(1_000), authoritative: true, fetchSeq: 6,
    })
    expect(staleAuth.written).toBe(false)
    expect(staleAuth.needsReconcile).toBe(true)
    expect((await readRecordDirect(key))?.messages).toHaveLength(7)

    // Row 3: fresh auth (seq 8 >= existing non-auth seq 7) accepted and upgrades record to authoritative: true.
    const freshAuth = await writeCachedTranscript({
      owner: OWNER, expectedEpoch: 0, key, messages: makeMessages(8), cursor: isoAt(4_000), authoritative: true, fetchSeq: 8,
    })
    expect(freshAuth.written).toBe(true)
    expect(freshAuth.needsReconcile).toBe(false)
    const finalRec = await readRecordDirect(key)
    expect(finalRec?.authoritative).toBe(true)
    expect(finalRec?.fetchSeq).toBe(8)
  })

  it('enforces TTL (7 days), LRU (50 chats), 15 MiB byte cap, and prunes removed chats on full sync', async () => {
    await bootTranscriptCache(OWNER, { enabled: true })

    // 1. TTL 7 days: expired record returns null on read and is deleted.
    const expiredKey = chatKey(DEVICE, 'chat-expired')
    await writeCachedTranscript({
      owner: OWNER,
      expectedEpoch: 0,
      key: expiredKey,
      messages: makeMessages(2),
      cursor: isoAt(0),
      authoritative: true,
      fetchSeq: 1,
      now: BASE_TIME_MS,
    })
    const expiredRead = await readCachedTranscript(OWNER, 0, expiredKey, { now: BASE_TIME_MS + CACHE_TTL_MS + 1 })
    expect(expiredRead).toBeNull()
    expect(await readRecordDirect(expiredKey)).toBeUndefined()

    // 2. LRU 50 chats: write 55 chats, touch chat-0 so it becomes newest-accessed -> chats 1..5 evicted.
    for (let i = 0; i < 55; i += 1) {
      if (i === 50) {
        // Touch chat-0 before exceeding 50 so it stays hot in LRU.
        const touched = await readCachedTranscript(OWNER, 0, chatKey(DEVICE, 'chat-0'), { now: BASE_TIME_MS + 100_000 })
        expect(touched).not.toBeNull()
      }
      await writeCachedTranscript({
        owner: OWNER,
        expectedEpoch: 0,
        key: chatKey(DEVICE, `chat-${i}`),
        messages: makeMessages(1),
        cursor: isoAt(i * 1000),
        authoritative: true,
        fetchSeq: i + 2,
        now: BASE_TIME_MS + i * 1000,
      })
    }
    const lruKeys = await readAllTranscriptKeys()
    expect(lruKeys).toHaveLength(CACHE_MAX_CHATS)
    expect(lruKeys).toContain(chatKey(DEVICE, 'chat-0'))
    expect(lruKeys).not.toContain(chatKey(DEVICE, 'chat-1'))
    expect(lruKeys).not.toContain(chatKey(DEVICE, 'chat-5'))
    expect(lruKeys).toContain(chatKey(DEVICE, 'chat-54'))

    // 3. 15 MiB byte cap: reset store and write 4 large chats (~4.5 MiB each -> 18 MiB > 15 MiB).
    await purgeTranscriptCache('test-reset')
    const bootRes = await bootTranscriptCache(OWNER, { enabled: true })
    const bigPayload = 'a'.repeat(4_500_000)
    for (let i = 0; i < 4; i += 1) {
      const msg: WebMessage = { id: `big-${i}`, seq: 1, role: 'assistant', text: bigPayload, updated: isoAt(i * 1000) }
      const res = await writeCachedTranscript({
        owner: OWNER,
        expectedEpoch: bootRes.epoch,
        key: chatKey(DEVICE, `big-chat-${i}`),
        messages: [msg],
        cursor: msg.updated!,
        authoritative: true,
        fetchSeq: i + 1,
        now: BASE_TIME_MS + i * 1000,
      })
      expect(res.written).toBe(true)
    }
    const bigKeys = await readAllTranscriptKeys()
    expect(bigKeys).toHaveLength(3) // 3 * ~4.5 MiB = ~13.5 MiB <= 15 MiB; oldest (big-chat-0) evicted.
    expect(bigKeys).not.toContain(chatKey(DEVICE, 'big-chat-0'))
    expect(CACHE_MAX_BYTES).toBe(15 * 1024 * 1024)

    // 4. Prune removed chats on full sync: synchronize() only lists CHAT, so big-chat-1..3 are pruned.
    const harness = createMockSupabase(makeMessages(2), { running: false })
    const engine = new Engine(harness.client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()
    expect(await readAllTranscriptKeys()).toEqual([])
    engine.stop()
  })

  it('runs bounded background prefetch on running true->false with concurrency=1, maxQueue=8 overflow, pause during loadWeb, hidden/offline skip, and stop() cancel', async () => {
    const requestedChats: string[] = []
    let inFlightCount = 0
    let maxConcurrent = 0
    const pendingResolvers: Array<{ chat: string; resolve: () => void }> = []

    const chatIDs = Array.from({ length: 11 }, (_, i) => `pf-chat-${i}`)
    let currentDevices: RemoteDevice[] = [
      makeMultiChatDevice(
        [
          { id: 'watched-chat', running: false, webMessages: 2 },
          ...chatIDs.map((id) => ({ id, running: true, webMessages: 2 })),
        ],
        1,
      ),
    ]

    const handlers: {
      broadcast: ((msg: { payload?: unknown }) => void) | null
      system: ((payload: Record<string, unknown>) => void) | null
    } = { broadcast: null, system: null }

    const client = {
      auth: { getSession: async () => ({ data: { session: { user: { id: OWNER } } } }) },
      realtime: { setAuth: async () => {} },
      channel: (name: string) => {
        const isMain = name.startsWith('remote:')
        const stub = {
          on(type: string, _filter: unknown, cb: (arg: unknown) => void) {
            if (isMain && type === 'broadcast') handlers.broadcast = cb as (msg: { payload?: unknown }) => void
            if (isMain && type === 'system') handlers.system = cb as (payload: Record<string, unknown>) => void
            return stub
          },
          subscribe(cb: (status: string) => void) {
            queueMicrotask(() => {
              if (isMain) handlers.system?.({ extension: 'system', status: 'ok' })
              cb('SUBSCRIBED')
            })
            return stub
          },
          track: async () => 'ok',
      send: async () => 'ok',
          untrack: async () => 'ok',
          presenceState: () => ({}),
        }
        return stub
      },
      removeChannel: async () => 'ok',
      rpc: (name: string) => ({
        abortSignal: async () => {
          if (name === 'remote_protocol_version') return { data: 2, error: null, status: 200 }
          if (name === 'read_remote_updates') {
            const d = currentDevices[0]!
            return {
              data: { device: { ...d, snapshot: { ...d.snapshot, chats: [] } }, chats: d.snapshot.chats, order: d.snapshot.chats.map((c) => c.id) },
              error: null,
              status: 200,
            }
          }
          return { data: null, error: null, status: 200 }
        },
      }),
      from: (table: string) => {
        let chatFilter = ''
        const builder: Record<string, (...args: unknown[]) => unknown> = {
          select() { return builder },
          eq(col: unknown, val: unknown) {
            if (col === 'chat') chatFilter = String(val)
            return builder
          },
          gte() { return builder },
          in() { return builder },
          order() { return builder },
          limit() { return builder },
          range() { return builder },
          abortSignal() {
            if (table === 'remote_devices') return Promise.resolve({ data: currentDevices, error: null, status: 200 })
            if (table === 'remote_commands') return Promise.resolve({ data: [], error: null, status: 200 })
            if (table === 'remote_web_chats') return Promise.resolve({ data: [], error: null, status: 200 })
            if (table === 'remote_web_messages') {
              requestedChats.push(chatFilter)
              inFlightCount += 1
              maxConcurrent = Math.max(maxConcurrent, inFlightCount)
              return new Promise((resolve) => {
                pendingResolvers.push({
                  chat: chatFilter,
                  resolve: () => {
                    inFlightCount -= 1
                    resolve({ data: makeMessages(2), error: null, status: 200 })
                  },
                })
              })
            }
            return Promise.resolve({ data: [], error: null, status: 200 })
          },
        }
        return builder
      },
    } as unknown as SupabaseClient

    const engine = new Engine(client, OWNER)
    engine.start()
    await vi.advanceTimersByTimeAsync(100)
    await flushIDB()

    // Start foreground loadWeb on watched-chat so prefetch is paused while loadWeb is active.
    engine.watch(DEVICE, 'watched-chat')
    await flushIDB()
    await vi.advanceTimersByTimeAsync(50)
    await flushIDB()
    expect(requestedChats).toEqual(['watched-chat'])

    // Transition 10 non-watched chats from running:true -> false while watched-chat loadWeb is still in flight.
    // Max queue = 8, so oldest 2 unstarted (pf-chat-0, pf-chat-1) must be dropped; pf-chat-2..9 queued.
    currentDevices = [
      makeMultiChatDevice(
        [
          { id: 'watched-chat', running: false, webMessages: 2 },
          ...chatIDs.slice(0, 10).map((id) => ({ id, running: false, webMessages: 2 })),
          { id: 'pf-chat-10', running: true, webMessages: 2 },
        ],
        2,
      ),
    ]
    handlers.broadcast?.({ payload: { entity: 'device', device: DEVICE } })
    await vi.advanceTimersByTimeAsync(60)
    await flushIDB()

    // Still paused during active loadWeb!
    expect(requestedChats).toEqual(['watched-chat'])

    // Resolve watched-chat -> prefetch drains one at a time (concurrency = 1).
    pendingResolvers.shift()!.resolve()
    await flushIDB()
    await vi.advanceTimersByTimeAsync(50)
    await flushIDB()
    expect(maxConcurrent).toBe(1)
    expect(requestedChats).toEqual(['watched-chat', 'pf-chat-2'])

    // Drain remaining 7 queued items one by one.
    while (pendingResolvers.length > 0) {
      pendingResolvers.shift()!.resolve()
      await flushIDB()
      await vi.advanceTimersByTimeAsync(50)
      await flushIDB()
    }
    expect(maxConcurrent).toBe(1)
    expect(requestedChats).toEqual([
      'watched-chat',
      'pf-chat-2',
      'pf-chat-3',
      'pf-chat-4',
      'pf-chat-5',
      'pf-chat-6',
      'pf-chat-7',
      'pf-chat-8',
      'pf-chat-9',
    ])
    // Verify prefetched transcript landed in IndexedDB.
    expect(await readRecordDirect(chatKey(DEVICE, 'pf-chat-9'))).toBeDefined()

    // Hidden tab -> skip prefetch.
    docState.visibilityState = 'hidden'
    currentDevices = [
      makeMultiChatDevice(
        [
          { id: 'watched-chat', running: false, webMessages: 2 },
          ...chatIDs.map((id) => ({ id, running: false, webMessages: 2 })),
        ],
        3,
      ),
    ]
    handlers.broadcast?.({ payload: { entity: 'device', device: DEVICE } })
    await vi.advanceTimersByTimeAsync(60)
    expect(requestedChats).not.toContain('pf-chat-10')

    // Offline -> skip prefetch.
    docState.visibilityState = 'visible'
    onlineState = false
    currentDevices = [
      makeMultiChatDevice(
        [
          { id: 'watched-chat', running: false, webMessages: 2 },
          ...chatIDs.map((id) => ({ id, running: true, webMessages: 2 })),
        ],
        4,
      ),
    ]
    handlers.broadcast?.({ payload: { entity: 'device', device: DEVICE } })
    await vi.advanceTimersByTimeAsync(60)
    currentDevices = [
      makeMultiChatDevice(
        [
          { id: 'watched-chat', running: false, webMessages: 2 },
          ...chatIDs.map((id) => ({ id, running: false, webMessages: 2 })),
        ],
        5,
      ),
    ]
    handlers.broadcast?.({ payload: { entity: 'device', device: DEVICE } })
    await vi.advanceTimersByTimeAsync(60)
    expect(requestedChats).toHaveLength(9)

    // stop() cancels queue cleanly.
    engine.stop()
    expect(engine.getState().connection).toBe('stopped')
  })

  it('falls back gracefully on SecurityError, InvalidStateError, and QuotaExceededError (Safari Private Mode)', async () => {
    const originalOpen = indexedDB.open.bind(indexedDB)

    // 1. SecurityError on indexedDB.open -> Engine still loads transcripts in memory without throwing.
    const openSpy = vi.spyOn(indexedDB, 'open').mockImplementation(() => {
      throw new DOMException('The operation is insecure.', 'SecurityError')
    })
    const harness1 = createMockSupabase(makeMessages(4), { running: false })
    const engine1 = new Engine(harness1.client, OWNER)
    engine1.start()
    await vi.advanceTimersByTimeAsync(100)
    engine1.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(100)
    expect(engine1.getState().web[chatKey(DEVICE, CHAT)]?.messages).toHaveLength(4)
    engine1.stop()

    // 2. InvalidStateError via IDBOpenDBRequest.onerror -> Engine continues normally.
    openSpy.mockImplementation(() => {
      const fakeReq: Record<string, unknown> = {
        error: new DOMException('Database closing', 'InvalidStateError'),
        onupgradeneeded: null,
        onblocked: null,
        onsuccess: null,
        onerror: null,
      }
      queueMicrotask(() => {
        if (typeof fakeReq.onerror === 'function') (fakeReq.onerror as () => void)()
      })
      return fakeReq as unknown as IDBOpenDBRequest
    })
    const harness2 = createMockSupabase(makeMessages(3), { running: false })
    const engine2 = new Engine(harness2.client, OWNER)
    engine2.start()
    await vi.advanceTimersByTimeAsync(100)
    engine2.watch(DEVICE, CHAT)
    await vi.advanceTimersByTimeAsync(100)
    expect(engine2.getState().web[chatKey(DEVICE, CHAT)]?.messages).toHaveLength(3)
    engine2.stop()
    openSpy.mockRestore()

    // 3. QuotaExceededError during writeCachedTranscript -> returns quotaExceeded: true without throwing.
    await bootTranscriptCache(OWNER, { enabled: true })
    const quotaSpy = vi.spyOn(indexedDB, 'open').mockImplementation((...args: Parameters<typeof indexedDB.open>) => {
      const req = originalOpen(...args)
      const origSuccess = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(req), 'onsuccess')
      void origSuccess
      const wrapped = new Proxy(req, {
        set(target, prop, value) {
          if (prop === 'onsuccess' && typeof value === 'function') {
            target.onsuccess = (ev) => {
              const db = target.result
              const origTx = db.transaction.bind(db)
              db.transaction = ((...txArgs: Parameters<IDBDatabase['transaction']>) => {
                const tx = origTx(...txArgs)
                const origStore = tx.objectStore.bind(tx)
                tx.objectStore = ((storeName: string) => {
                  const store = origStore(storeName)
                  if (storeName === TRANSCRIPTS_STORE) {
                    store.put = () => {
                      throw new DOMException('Quota exceeded', 'QuotaExceededError')
                    }
                  }
                  return store
                }) as IDBTransaction['objectStore']
                return tx
              }) as IDBDatabase['transaction']
              value.call(target, ev)
            }
            return true
          }
          ;(target as unknown as Record<PropertyKey, unknown>)[prop] = value
          return true
        },
      })
      return wrapped
    })
    const quotaRes = await writeCachedTranscript({
      owner: OWNER,
      expectedEpoch: 0,
      key: chatKey(DEVICE, CHAT),
      messages: makeMessages(2),
      cursor: isoAt(0),
      authoritative: true,
      fetchSeq: 1,
    })
    expect(quotaRes.written).toBe(false)
    expect(quotaRes.quotaExceeded).toBe(true)
    quotaSpy.mockRestore()
  })

  it('sendTelemetry submits ui_actions without storing blocking receipts or mutating command state', async () => {
    const submitted: RemoteCommand[] = []
    let failNext = true
    const client = {
      auth: { getSession: async () => ({ data: { session: { user: { id: OWNER } } }, error: null }) },
      channel: () => ({ on() { return this }, subscribe() { return this }, unsubscribe() {} }),
      removeChannel: () => {},
      from: (table: string) => {
        const builder: Record<string, (...args: unknown[]) => unknown> = {
          insert(row: unknown) {
            if (table === 'remote_commands') {
              if (failNext) {
                failNext = false
                return { abortSignal: () => Promise.reject(new Error('network blip')) }
              }
              submitted.push(row as RemoteCommand)
              return { abortSignal: () => Promise.resolve({ data: null, error: null, status: 201 }) }
            }
            return { abortSignal: () => Promise.resolve({ data: null, error: null, status: 201 }) }
          },
        }
        return builder
      },
    } as unknown as SupabaseClient

    const engine = new Engine(client, OWNER)
    const makeBatch = (owner: string) => commands.uiActions(
      { owner, device: DEVICE, project: PROJECT },
      'web-sess-telemetry',
      [{ ts: Date.now(), session: 'web-sess-telemetry', screen: 'settings', element: 'nav.screen_view', action: 'screen_view', category: 'navigation' }],
    )

    // First attempt fails transiently: returns false, does not throw, does not record a blocking receipt.
    expect(await engine.sendTelemetry(makeBatch)).toBe(false)
    expect(engine.isBlocked(chatKey(DEVICE, 'ui-actions:web-sess-telemetry'))).toBe(false)
    expect(engine.getState().commands).toHaveLength(0)

    // Second attempt succeeds cleanly and does not pollute UI command state.
    expect(await engine.sendTelemetry(makeBatch)).toBe(true)
    expect(submitted).toHaveLength(1)
    expect(submitted[0]!.chat).toBe('ui-actions:web-sess-telemetry')
    expect(engine.getState().commands).toHaveLength(0)
    expect(engine.isBlocked(chatKey(DEVICE, 'ui-actions:web-sess-telemetry'))).toBe(false)
  })
})

describe('Engine skills of the composer', () => {
  it('asks the Mac once per project and agent, reuses the answer for a minute and asks again after a failure', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'Date'] })
    try {
      const engine = new Engine({} as SupabaseClient, OWNER)
      const requests: Record<string, string>[] = []
      const state = engine.getState()
      Object.assign(engine, {
        voiceSubscribed: true,
        api: { sendLive: async (payload: Record<string, string>) => { requests.push(payload) } },
        state: { ...state, macs: new Map([[DEVICE, null]]) },
      })
      const skills = [{ name: 'plan', invocation: '/plan ', description: '', origin: 'user' }]
      const answer = (request: Record<string, string>) => (engine as unknown as { receiveLive(payload: unknown): void })
        .receiveLive({ ...request, data: JSON.stringify({ skills }) })

      const first = engine.fetchSkills(DEVICE, PROJECT, 'claude')
      const second = engine.fetchSkills(DEVICE, PROJECT, 'claude')
      expect(requests).toHaveLength(1)
      expect(requests[0]).toMatchObject({ kind: 'skills_list', device: DEVICE, project: PROJECT, agent: 'claude' })
      answer(requests[0]!)
      expect(await first).toEqual({ skills })
      expect(await second).toEqual({ skills })

      const other = engine.fetchSkills(DEVICE, PROJECT, 'codex')
      expect(requests).toHaveLength(2)
      const failed = expect(other).rejects.toThrow('timeout')
      await vi.advanceTimersByTimeAsync(6000)
      await failed
      void engine.fetchSkills(DEVICE, PROJECT, 'codex').catch(() => {})
      expect(requests).toHaveLength(3)

      await vi.advanceTimersByTimeAsync(60_000)
      void engine.fetchSkills(DEVICE, PROJECT, 'claude').catch(() => {})
      expect(requests).toHaveLength(4)
      await vi.advanceTimersByTimeAsync(6000)
    } finally {
      vi.useRealTimers()
    }
  })
})

describe('Engine archive requests', () => {
  it('sends text fields only and gives each answer to its own request', async () => {
    const engine = new Engine({} as SupabaseClient, OWNER)
    const requests: Record<string, string>[] = []
    Object.assign(engine, {
      voiceSubscribed: true,
      api: { sendLive: async (payload: Record<string, string>) => { requests.push(payload) } },
      state: { ...engine.getState(), macs: new Map([[DEVICE, null]]) },
    })
    const receive = (request: Record<string, string>, detail: object) => (engine as unknown as { receiveLive(payload: unknown): void })
      .receiveLive({ ...request, data: JSON.stringify(detail) })

    const list = engine.fetchArchiveList(DEVICE, { project: PROJECT, query: 'deploy', offset: 50 })
    const chat = engine.fetchArchiveChat(DEVICE, 'chat-1', 'm-9')
    expect(requests).toMatchObject([
      { kind: 'archive_list', device: DEVICE, project: PROJECT, query: 'deploy', offset: '50' }, { kind: 'archive_chat', device: DEVICE, chat: 'chat-1', before: 'm-9' },
    ])
    receive(requests[1]!, { messages: [], notFound: true })
    receive(requests[0]!, { chats: [], offset: 50, total: 50 })
    expect(await chat).toEqual({ messages: [], notFound: true })
    expect(await list).toEqual({ chats: [], offset: 50, total: 50 })

    const all = engine.fetchArchiveList(DEVICE, { project: '', query: '', offset: 0 })
    expect(Object.keys(requests[2]!).sort()).toEqual(['device', 'kind', 'phone', 'req'])
    receive({ ...requests[2]!, project: '' }, { chats: [], offset: 0, total: 0 })
    expect((await all).total).toBe(0)
  })
})

describe('Engine backlog cards', () => {
  it('sends only the filters that are set, as text, and resolves with the page', async () => {
    const engine = new Engine({} as SupabaseClient, OWNER)
    const requests: Record<string, string>[] = []
    Object.assign(engine, {
      voiceSubscribed: true,
      api: { sendLive: async (payload: Record<string, string>) => { requests.push(payload) } },
      state: { ...engine.getState(), macs: new Map([[DEVICE, null]]) },
    })
    const first = engine.fetchBacklogCards(DEVICE, { project: '', status: 'active', query: '', offset: 0 })
    const next = engine.fetchBacklogCards(DEVICE, { project: PROJECT, zone: 'red', sort: 'added_desc', offset: 20 })
    expect(requests[0]).toEqual({ kind: 'backlog_cards', status: 'active', device: DEVICE, phone: expect.any(String), req: expect.any(String) })
    expect(requests[1]).toMatchObject({ kind: 'backlog_cards', project: PROJECT, zone: 'red', sort: 'added_desc', offset: '20' })
    const receive = (request: Record<string, string>, detail: object) => (engine as unknown as { receiveLive(payload: unknown): void })
      .receiveLive({ ...request, data: JSON.stringify(detail) })
    receive(requests[1]!, { cards: [], offset: 20, total: 20 })
    receive(requests[0]!, { cards: [], offset: 0, total: 3 })
    expect((await first).total).toBe(3)
    expect((await next).total).toBe(20)
  })
})

describe('Engine chat history and turn details', () => {
  const setUp = (online = true) => {
    const engine = new Engine({} as SupabaseClient, OWNER)
    const requests: Record<string, string>[] = []
    Object.assign(engine, {
      voiceSubscribed: true,
      api: { sendLive: async (payload: Record<string, string>) => { requests.push(payload) } },
      state: { ...engine.getState(), macs: new Map(online ? [[DEVICE, null]] : []) },
    })
    const receive = (request: Record<string, string>, detail: object) => (engine as unknown as { receiveLive(payload: unknown): void })
      .receiveLive({ ...request, data: JSON.stringify(detail) })
    return { engine, requests, receive }
  }

  it('sends text fields only and gives each answer to its own request', async () => {
    const { engine, requests, receive } = setUp()
    const latest = engine.fetchChatHistory(DEVICE, 'chat-1')
    const older = engine.fetchChatHistory(DEVICE, 'chat-1', 'm-9')
    const thinking = engine.fetchTurnDetail(DEVICE, 'chat-1', 'm-2', 'thinking')
    const step = engine.fetchTurnDetail(DEVICE, 'chat-1', 'm-2', 'step', { step: 's-1', offset: 10_000 })
    const common = ['device', 'kind', 'phone', 'req', 'chat']
    expect(requests.map((request) => Object.keys(request).sort())).toEqual([
      common, [...common, 'before'], [...common, 'turn', 'section'], [...common, 'turn', 'section', 'step', 'offset'],
    ].map((keys) => keys.sort()))
    expect(requests).toMatchObject([
      { kind: 'chat_history', device: DEVICE, chat: 'chat-1' }, { kind: 'chat_history', before: 'm-9' },
      { kind: 'turn_detail', chat: 'chat-1', turn: 'm-2', section: 'thinking' }, { kind: 'turn_detail', section: 'step', step: 's-1', offset: '10000' },
    ])
    receive(requests[3]!, { text: 'end', offset: 10_000 })
    receive(requests[2]!, { text: 'why', offset: 0 })
    receive(requests[1]!, { messages: [], total: 9 })
    receive(requests[0]!, { messages: [], total: 10 })
    expect(await step).toEqual({ text: 'end', offset: 10_000 })
    expect(await thinking).toEqual({ text: 'why', offset: 0 })
    expect(await older).toEqual({ messages: [], total: 9 })
    expect(await latest).toEqual({ messages: [], total: 10 })
  })

  it('fails at once without the Mac, and when the engine stops', async () => {
    const offline = setUp(false)
    await expect(offline.engine.fetchChatHistory(DEVICE, 'c')).rejects.toThrow('mac_offline')
    await expect(offline.engine.fetchTurnDetail(DEVICE, 'c', 't', 'plan')).rejects.toThrow('mac_offline')
    expect(offline.requests).toEqual([])

    const { engine } = setUp()
    const waiting = [engine.fetchChatHistory(DEVICE, 'c'), engine.fetchTurnDetail(DEVICE, 'c', 't', 'plan')]
    const failed = waiting.map((request) => expect(request).rejects.toThrow('stopped'))
    ;(engine as unknown as { rejectDetailWaiters(reason: string): void }).rejectDetailWaiters('stopped')
    await Promise.all(failed)
  })
})
