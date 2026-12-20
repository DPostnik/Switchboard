// Frozen IndexedDB schema (DB_VERSION = 1), kill-switch, purge, and persistence for Web transcript cache (Waves 4A-1 / 4A-2).
import type { WebMessage } from '../protocol/types'

export const DB_NAME = 'switchboard-web-cache'
export const DB_VERSION = 1
export const META_STORE = '_meta'
export const TRANSCRIPTS_STORE = 'transcripts'
export const META_KEY = 'meta'
export const DISABLE_CACHE_STORAGE_KEY = 'switchboard.disableTranscriptCache'
export const CACHE_BROADCAST_CHANNEL = 'switchboard-web-cache-events'

/** Enabled by default in Wave 4A-2 (Decision #6 Option 1); can be disabled via env or localStorage kill-switch. */
export const DEFAULT_TRANSCRIPT_CACHE_ENABLED = true

export const CACHE_TTL_MS = 7 * 24 * 60 * 60 * 1000
export const CACHE_MAX_CHATS = 50
export const CACHE_MAX_BYTES = 15 * 1024 * 1024

export interface CacheMetaRecord {
  owner: string | null
  epoch: number
  nextFetchSeq: number
}

export interface CachedTranscriptRecord {
  key: string
  messages: WebMessage[]
  cursor: string | null
  authoritative: boolean
  fetchSeq: number
  savedAt: number
  lastAccessedAt: number
  approxBytes: number
}

export type MergeDecision = 'accept' | 'reject' | 'reject-and-reconcile'

export interface CachePurgeBroadcast {
  type: 'purge' | 'purge-device'
  epoch: number
  reason?: string
  deviceID?: string
}

const OPEN_BLOCKED_TIMEOUT_MS = 1500
const RECORD_OVERHEAD_BYTES = 128

let writesHalted = false

export function areTranscriptCacheWritesHalted(): boolean {
  return writesHalted
}

export function haltTranscriptCacheWrites(): void {
  writesHalted = true
}

export function resetTranscriptCacheWritesHalted(): void {
  writesHalted = false
}

/** Returns true when build-time flag is enabled (default true in 4A-2) AND the runtime emergency kill-switch is not set. */
export function isTranscriptCacheEnabled(envValue: unknown = import.meta.env?.VITE_TRANSCRIPT_CACHE_ENABLED): boolean {
  const flagEnabled =
    envValue === undefined || envValue === ''
      ? DEFAULT_TRANSCRIPT_CACHE_ENABLED
      : envValue === 'true' || envValue === true || envValue === '1'
  if (!flagEnabled) return false
  try {
    if (typeof localStorage !== 'undefined' && localStorage.getItem(DISABLE_CACHE_STORAGE_KEY) === '1') {
      return false
    }
  } catch {
    return false
  }
  return true
}

/** Approximate UTF-8 byte size of a cached transcript record for the 15 MiB budget. */
export function estimateTranscriptBytes(messages: readonly WebMessage[]): number {
  const json = JSON.stringify(messages)
  if (typeof TextEncoder !== 'undefined') {
    return new TextEncoder().encode(json).byteLength + RECORD_OVERHEAD_BYTES
  }
  return json.length * 2 + RECORD_OVERHEAD_BYTES
}

/** Explicit 4-row `(existing.authoritative, incoming.authoritative)` vs `fetchSeq` merge decision table. */
export function decideTranscriptCacheWrite(
  existing: Pick<CachedTranscriptRecord, 'authoritative' | 'fetchSeq'> | null | undefined,
  incoming: { authoritative: boolean; fetchSeq: number; baseFetchSeq?: number | null },
): MergeDecision {
  if (!existing) return 'accept'

  if (existing.authoritative && incoming.authoritative) {
    // Row 1 (auth + auth): higher fetchSeq wins.
    return incoming.fetchSeq > existing.fetchSeq ? 'accept' : 'reject'
  }

  if (existing.authoritative && !incoming.authoritative) {
    // Row 2 (auth + delta): accept only when incoming.fetchSeq > existing.fetchSeq
    // and the delta was merged on top of this exact auth base.
    return incoming.fetchSeq > existing.fetchSeq && incoming.baseFetchSeq === existing.fetchSeq
      ? 'accept'
      : 'reject'
  }

  if (!existing.authoritative && incoming.authoritative) {
    // Row 3 (non-auth + auth): accept when incoming.fetchSeq >= existing.fetchSeq;
    // otherwise reject and trigger fresh reconciliation instead of clobbering a newer delta.
    return incoming.fetchSeq >= existing.fetchSeq ? 'accept' : 'reject-and-reconcile'
  }

  // Row 4 (non-auth + non-auth): higher fetchSeq wins.
  return incoming.fetchSeq > existing.fetchSeq ? 'accept' : 'reject'
}

/** Strict filter for `supabase.auth.onAuthStateChange`: purge only on `SIGNED_OUT` or `user.id` mismatch. */
export function shouldPurgeOnAuthChange(
  event: string,
  previousUserID: string | null | undefined,
  nextUserID: string | null | undefined,
): boolean {
  if (event === 'SIGNED_OUT') return true
  if (previousUserID && nextUserID && previousUserID !== nextUserID) return true
  return false
}

function broadcastEvent(message: CachePurgeBroadcast): void {
  if (typeof BroadcastChannel === 'undefined') return
  try {
    const channel = new BroadcastChannel(CACHE_BROADCAST_CHANNEL)
    channel.postMessage(message)
    channel.close()
  } catch {
    // BroadcastChannel may be unavailable in restricted contexts.
  }
}

function ensureSchema(db: IDBDatabase): void {
  if (!db.objectStoreNames.contains(META_STORE)) {
    db.createObjectStore(META_STORE)
  }
  if (!db.objectStoreNames.contains(TRANSCRIPTS_STORE)) {
    db.createObjectStore(TRANSCRIPTS_STORE, { keyPath: 'key' })
  }
}

interface OpenResult {
  db: IDBDatabase | null
  fallbackDelete: boolean
}

function openDatabase(): Promise<OpenResult> {
  if (typeof indexedDB === 'undefined') {
    return Promise.resolve({ db: null, fallbackDelete: false })
  }
  return new Promise<OpenResult>((resolve) => {
    let settled = false
    let blockedTimer: ReturnType<typeof setTimeout> | null = null
    const finish = (result: OpenResult) => {
      if (settled) return
      settled = true
      if (blockedTimer) clearTimeout(blockedTimer)
      resolve(result)
    }

    let request: IDBOpenDBRequest
    try {
      request = indexedDB.open(DB_NAME, DB_VERSION)
    } catch (error) {
      const name = (error as { name?: string } | null)?.name
      finish({ db: null, fallbackDelete: name === 'VersionError' })
      return
    }

    request.onupgradeneeded = () => {
      try {
        ensureSchema(request.result)
      } catch {
        // Handled by onerror/onabort.
      }
    }

    request.onblocked = () => {
      blockedTimer = setTimeout(() => {
        finish({ db: null, fallbackDelete: true })
      }, OPEN_BLOCKED_TIMEOUT_MS)
    }

    request.onsuccess = () => {
      const db = request.result
      db.onversionchange = () => {
        try {
          db.close()
        } catch {
          // Ignore close errors.
        }
      }
      if (settled) {
        try {
          db.close()
        } catch {
          // Ignore close errors.
        }
        return
      }
      finish({ db, fallbackDelete: false })
    }

    request.onerror = () => {
      const name = request.error?.name
      finish({ db: null, fallbackDelete: name === 'VersionError' || name === 'InvalidStateError' })
    }
  })
}

function deleteDatabaseFallback(): Promise<void> {
  if (typeof indexedDB === 'undefined') return Promise.resolve()
  return new Promise<void>((resolve) => {
    try {
      const request = indexedDB.deleteDatabase(DB_NAME)
      request.onsuccess = () => resolve()
      request.onerror = () => resolve()
      request.onblocked = () => resolve()
    } catch {
      resolve()
    }
  })
}

function requestToPromise<T>(request: IDBRequest<T>): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    request.onsuccess = () => resolve(request.result)
    request.onerror = () => reject(request.error)
  })
}

function waitTransaction(tx: IDBTransaction): Promise<void> {
  return new Promise<void>((resolve, reject) => {
    tx.oncomplete = () => resolve()
    tx.onerror = () => reject(tx.error)
    tx.onabort = () => reject(tx.error ?? new Error('Transaction aborted'))
  })
}

export interface PurgeResult {
  purged: boolean
  epoch: number
  usedDeleteFallback: boolean
}

/** Purges all cached transcripts: `epoch++` + `transcripts.clear()` in one readwrite tx + BroadcastChannel,
 *  falling back to `deleteDatabase` on `VersionError` or `blocked`. */
export async function purgeTranscriptCache(reason = 'purge'): Promise<PurgeResult> {
  haltTranscriptCacheWrites()
  const { db, fallbackDelete } = await openDatabase()
  if (!db) {
    if (fallbackDelete) {
      await deleteDatabaseFallback()
      broadcastEvent({ type: 'purge', epoch: 1, reason })
      return { purged: true, epoch: 1, usedDeleteFallback: true }
    }
    return { purged: false, epoch: 0, usedDeleteFallback: false }
  }

  try {
    const tx = db.transaction([META_STORE, TRANSCRIPTS_STORE], 'readwrite')
    const txDone = waitTransaction(tx)
    const metaStore = tx.objectStore(META_STORE)
    const transcriptsStore = tx.objectStore(TRANSCRIPTS_STORE)
    const existing = (await requestToPromise(metaStore.get(META_KEY))) as CacheMetaRecord | undefined
    const nextEpoch = (typeof existing?.epoch === 'number' ? existing.epoch : 0) + 1
    const nextMeta: CacheMetaRecord = {
      owner: null,
      epoch: nextEpoch,
      nextFetchSeq: typeof existing?.nextFetchSeq === 'number' ? existing.nextFetchSeq : 0,
    }
    metaStore.put(nextMeta, META_KEY)
    transcriptsStore.clear()
    await txDone
    broadcastEvent({ type: 'purge', epoch: nextEpoch, reason })
    return { purged: true, epoch: nextEpoch, usedDeleteFallback: false }
  } catch {
    await deleteDatabaseFallback()
    broadcastEvent({ type: 'purge', epoch: 1, reason })
    return { purged: true, epoch: 1, usedDeleteFallback: true }
  } finally {
    try {
      db.close()
    } catch {
      // Ignore close errors.
    }
  }
}

/** Removes cached transcripts belonging to one unpaired Mac and bumps `epoch` in one readwrite tx. */
export async function purgeDeviceTranscripts(deviceID: string): Promise<PurgeResult> {
  const prefix = deviceID.toLowerCase() + '|'
  const { db, fallbackDelete } = await openDatabase()
  if (!db) {
    if (fallbackDelete) {
      await deleteDatabaseFallback()
      broadcastEvent({ type: 'purge-device', epoch: 1, deviceID: deviceID.toLowerCase(), reason: 'device-unpair' })
      return { purged: true, epoch: 1, usedDeleteFallback: true }
    }
    return { purged: false, epoch: 0, usedDeleteFallback: false }
  }

  try {
    const tx = db.transaction([META_STORE, TRANSCRIPTS_STORE], 'readwrite')
    const txDone = waitTransaction(tx)
    const metaStore = tx.objectStore(META_STORE)
    const transcriptsStore = tx.objectStore(TRANSCRIPTS_STORE)
    const existing = (await requestToPromise(metaStore.get(META_KEY))) as CacheMetaRecord | undefined
    const keys = (await requestToPromise(transcriptsStore.getAllKeys())) as IDBValidKey[]
    for (const key of keys) {
      if (typeof key === 'string' && key.toLowerCase().startsWith(prefix)) {
        transcriptsStore.delete(key)
      }
    }
    const nextEpoch = (typeof existing?.epoch === 'number' ? existing.epoch : 0) + 1
    const nextMeta: CacheMetaRecord = {
      owner: existing?.owner ?? null,
      epoch: nextEpoch,
      nextFetchSeq: typeof existing?.nextFetchSeq === 'number' ? existing.nextFetchSeq : 0,
    }
    metaStore.put(nextMeta, META_KEY)
    await txDone
    broadcastEvent({ type: 'purge-device', epoch: nextEpoch, deviceID: deviceID.toLowerCase(), reason: 'device-unpair' })
    return { purged: true, epoch: nextEpoch, usedDeleteFallback: false }
  } catch {
    await deleteDatabaseFallback()
    broadcastEvent({ type: 'purge-device', epoch: 1, deviceID: deviceID.toLowerCase(), reason: 'device-unpair' })
    return { purged: true, epoch: 1, usedDeleteFallback: true }
  } finally {
    try {
      db.close()
    } catch {
      // Ignore close errors.
    }
  }
}

/** Reads `_meta` for diagnostics/tests. Returns null when unavailable. */
export async function readTranscriptCacheMeta(): Promise<CacheMetaRecord | null> {
  const { db } = await openDatabase()
  if (!db) return null
  try {
    const tx = db.transaction([META_STORE], 'readonly')
    const txDone = waitTransaction(tx)
    const meta = (await requestToPromise(tx.objectStore(META_STORE).get(META_KEY))) as CacheMetaRecord | undefined
    await txDone
    return meta ?? null
  } catch {
    return null
  } finally {
    try {
      db.close()
    } catch {
      // Ignore close errors.
    }
  }
}

/** Boot hook: whenever persistence is disabled (kill-switch / 4A-1 rollback), ALWAYS runs `purgeAll()`.
 *  When enabled, purges on missing session or mismatched `owner`, and claims ownership in `_meta`. */
export async function bootTranscriptCache(
  owner: string | null,
  options?: { enabled?: boolean },
): Promise<{ enabled: boolean; purged: boolean; epoch: number }> {
  const enabled = options?.enabled ?? isTranscriptCacheEnabled()
  if (!enabled) {
    const res = await purgeTranscriptCache('disabled')
    return { enabled: false, purged: res.purged, epoch: res.epoch }
  }
  if (!owner) {
    const res = await purgeTranscriptCache('no-session')
    return { enabled: true, purged: res.purged, epoch: res.epoch }
  }

  const { db } = await openDatabase()
  if (!db) {
    return { enabled: true, purged: false, epoch: 0 }
  }

  try {
    const tx = db.transaction([META_STORE, TRANSCRIPTS_STORE], 'readwrite')
    const txDone = waitTransaction(tx)
    const metaStore = tx.objectStore(META_STORE)
    const transcriptsStore = tx.objectStore(TRANSCRIPTS_STORE)
    const existing = (await requestToPromise(metaStore.get(META_KEY))) as CacheMetaRecord | undefined

    if (existing?.owner && existing.owner !== owner) {
      const nextEpoch = (typeof existing.epoch === 'number' ? existing.epoch : 0) + 1
      const nextMeta: CacheMetaRecord = {
        owner,
        epoch: nextEpoch,
        nextFetchSeq: typeof existing.nextFetchSeq === 'number' ? existing.nextFetchSeq : 0,
      }
      metaStore.put(nextMeta, META_KEY)
      transcriptsStore.clear()
      await txDone
      broadcastEvent({ type: 'purge', epoch: nextEpoch, reason: 'owner-mismatch' })
      resetTranscriptCacheWritesHalted()
      return { enabled: true, purged: true, epoch: nextEpoch }
    }

    const epoch = typeof existing?.epoch === 'number' ? existing.epoch : 0
    const nextFetchSeq = typeof existing?.nextFetchSeq === 'number' ? existing.nextFetchSeq : 0
    if (!existing || existing.owner !== owner) {
      metaStore.put({ owner, epoch, nextFetchSeq }, META_KEY)
    }
    await txDone
    resetTranscriptCacheWritesHalted()
    return { enabled: true, purged: false, epoch }
  } catch {
    return { enabled: true, purged: false, epoch: 0 }
  } finally {
    try {
      db.close()
    } catch {
      // Ignore close errors.
    }
  }
}

export interface AllocateFetchSeqResult {
  fetchSeq: number | null
  epochMismatch: boolean
}

/** Atomically allocates a monotonic `fetchSeq` from `_meta.nextFetchSeq` inside IndexedDB,
 *  verifying `_meta.owner === owner && _meta.epoch === expectedEpoch`. */
export async function allocateFetchSeq(owner: string, expectedEpoch: number): Promise<AllocateFetchSeqResult> {
  if (writesHalted) return { fetchSeq: null, epochMismatch: false }
  const { db } = await openDatabase()
  if (!db) return { fetchSeq: null, epochMismatch: false }
  try {
    const tx = db.transaction([META_STORE], 'readwrite')
    const txDone = waitTransaction(tx)
    const metaStore = tx.objectStore(META_STORE)
    const meta = (await requestToPromise(metaStore.get(META_KEY))) as CacheMetaRecord | undefined
    if (!meta || meta.owner !== owner || meta.epoch !== expectedEpoch) {
      await txDone
      return { fetchSeq: null, epochMismatch: true }
    }
    const nextSeq = (typeof meta.nextFetchSeq === 'number' ? meta.nextFetchSeq : 0) + 1
    metaStore.put({ ...meta, nextFetchSeq: nextSeq }, META_KEY)
    await txDone
    return { fetchSeq: nextSeq, epochMismatch: false }
  } catch {
    return { fetchSeq: null, epochMismatch: false }
  } finally {
    try {
      db.close()
    } catch {
      // Ignore close errors.
    }
  }
}

/** Reads one cached transcript if `_meta.owner`/`epoch` match and TTL has not expired.
 *  Updates `lastAccessedAt` for LRU tracking or removes an expired record in the same tx. */
export async function readCachedTranscript(
  owner: string,
  expectedEpoch: number,
  key: string,
  options?: { now?: number; ttlMs?: number },
): Promise<CachedTranscriptRecord | null> {
  if (writesHalted) return null
  const now = options?.now ?? Date.now()
  const ttlMs = options?.ttlMs ?? CACHE_TTL_MS
  const { db } = await openDatabase()
  if (!db) return null
  try {
    const tx = db.transaction([META_STORE, TRANSCRIPTS_STORE], 'readwrite')
    const txDone = waitTransaction(tx)
    const metaStore = tx.objectStore(META_STORE)
    const transcriptsStore = tx.objectStore(TRANSCRIPTS_STORE)
    const meta = (await requestToPromise(metaStore.get(META_KEY))) as CacheMetaRecord | undefined
    if (!meta || meta.owner !== owner || meta.epoch !== expectedEpoch) {
      await txDone
      return null
    }
    const record = (await requestToPromise(transcriptsStore.get(key))) as CachedTranscriptRecord | undefined
    if (!record || !Array.isArray(record.messages)) {
      await txDone
      return null
    }
    if (typeof record.savedAt === 'number' && now - record.savedAt > ttlMs) {
      transcriptsStore.delete(key)
      await txDone
      return null
    }
    const touched: CachedTranscriptRecord = {
      ...record,
      lastAccessedAt: now,
    }
    transcriptsStore.put(touched)
    await txDone
    return touched
  } catch {
    return null
  } finally {
    try {
      db.close()
    } catch {
      // Ignore close errors.
    }
  }
}

export interface WriteCachedTranscriptInput {
  owner: string
  expectedEpoch: number
  key: string
  messages: WebMessage[]
  cursor: string | null
  authoritative: boolean
  fetchSeq: number
  baseFetchSeq?: number | null
  now?: number
  ttlMs?: number
  maxChats?: number
  maxBytes?: number
}

export interface WriteCachedTranscriptResult {
  written: boolean
  needsReconcile: boolean
  epochMismatch: boolean
  quotaExceeded: boolean
}

/** Persists a transcript in one `readwrite` transaction after verifying `_meta.owner`/`epoch`,
 *  applying the 4-row merge decision table, and enforcing TTL (7d), LRU (50 chats), and 15 MiB caps. */
export async function writeCachedTranscript(input: WriteCachedTranscriptInput): Promise<WriteCachedTranscriptResult> {
  if (writesHalted) {
    return { written: false, needsReconcile: false, epochMismatch: false, quotaExceeded: false }
  }
  const now = input.now ?? Date.now()
  const ttlMs = input.ttlMs ?? CACHE_TTL_MS
  const maxChats = input.maxChats ?? CACHE_MAX_CHATS
  const maxBytes = input.maxBytes ?? CACHE_MAX_BYTES
  const approxBytes = estimateTranscriptBytes(input.messages)
  if (approxBytes > maxBytes) {
    return { written: false, needsReconcile: false, epochMismatch: false, quotaExceeded: false }
  }

  const { db } = await openDatabase()
  if (!db) {
    return { written: false, needsReconcile: false, epochMismatch: false, quotaExceeded: false }
  }

  try {
    const tx = db.transaction([META_STORE, TRANSCRIPTS_STORE], 'readwrite')
    const txDone = waitTransaction(tx)
    const metaStore = tx.objectStore(META_STORE)
    const transcriptsStore = tx.objectStore(TRANSCRIPTS_STORE)
    const meta = (await requestToPromise(metaStore.get(META_KEY))) as CacheMetaRecord | undefined
    if (!meta || meta.owner !== input.owner || meta.epoch !== input.expectedEpoch) {
      await txDone
      return { written: false, needsReconcile: false, epochMismatch: true, quotaExceeded: false }
    }

    const existing = (await requestToPromise(transcriptsStore.get(input.key))) as CachedTranscriptRecord | undefined
    const existingValid =
      existing && (typeof existing.savedAt !== 'number' || now - existing.savedAt <= ttlMs) ? existing : null
    const decision = decideTranscriptCacheWrite(existingValid, {
      authoritative: input.authoritative,
      fetchSeq: input.fetchSeq,
      baseFetchSeq: input.baseFetchSeq,
    })

    if (decision === 'reject') {
      await txDone
      return { written: false, needsReconcile: false, epochMismatch: false, quotaExceeded: false }
    }
    if (decision === 'reject-and-reconcile') {
      await txDone
      return { written: false, needsReconcile: true, epochMismatch: false, quotaExceeded: false }
    }

    const nextRecord: CachedTranscriptRecord = {
      key: input.key,
      messages: input.messages,
      cursor: input.cursor,
      authoritative: input.authoritative,
      fetchSeq: input.fetchSeq,
      savedAt: now,
      lastAccessedAt: now,
      approxBytes,
    }
    transcriptsStore.put(nextRecord)

    // Enforce TTL, LRU 50-chat cap, and 15 MiB approximate byte cap in the same transaction.
    const all = (await requestToPromise(transcriptsStore.getAll())) as CachedTranscriptRecord[]
    const others: CachedTranscriptRecord[] = []
    let totalBytes = approxBytes
    for (const rec of all) {
      if (!rec || rec.key === input.key) continue
      if (typeof rec.savedAt === 'number' && now - rec.savedAt > ttlMs) {
        transcriptsStore.delete(rec.key)
        continue
      }
      others.push(rec)
      totalBytes += typeof rec.approxBytes === 'number' ? rec.approxBytes : estimateTranscriptBytes(rec.messages ?? [])
    }

    if (others.length + 1 > maxChats || totalBytes > maxBytes) {
      others.sort((a, b) => (a.lastAccessedAt ?? a.savedAt ?? 0) - (b.lastAccessedAt ?? b.savedAt ?? 0))
      let totalCount = others.length + 1
      while (others.length > 0 && (totalCount > maxChats || totalBytes > maxBytes)) {
        const victim = others.shift()!
        transcriptsStore.delete(victim.key)
        totalCount -= 1
        totalBytes -= typeof victim.approxBytes === 'number' ? victim.approxBytes : estimateTranscriptBytes(victim.messages ?? [])
      }
    }

    await txDone
    return { written: true, needsReconcile: false, epochMismatch: false, quotaExceeded: false }
  } catch (error) {
    const name = (error as { name?: string } | null)?.name
    return {
      written: false,
      needsReconcile: false,
      epochMismatch: false,
      quotaExceeded: name === 'QuotaExceededError',
    }
  } finally {
    try {
      db.close()
    } catch {
      // Ignore close errors.
    }
  }
}

/** Removes cached transcripts for chats no longer present in the full device snapshot. */
export async function pruneRemovedTranscripts(
  owner: string,
  expectedEpoch: number,
  validKeys: ReadonlySet<string>,
): Promise<void> {
  if (writesHalted) return
  const { db } = await openDatabase()
  if (!db) return
  try {
    const tx = db.transaction([META_STORE, TRANSCRIPTS_STORE], 'readwrite')
    const txDone = waitTransaction(tx)
    const metaStore = tx.objectStore(META_STORE)
    const transcriptsStore = tx.objectStore(TRANSCRIPTS_STORE)
    const meta = (await requestToPromise(metaStore.get(META_KEY))) as CacheMetaRecord | undefined
    if (!meta || meta.owner !== owner || meta.epoch !== expectedEpoch) {
      await txDone
      return
    }
    const keys = (await requestToPromise(transcriptsStore.getAllKeys())) as IDBValidKey[]
    for (const key of keys) {
      if (typeof key === 'string' && !validKeys.has(key)) {
        transcriptsStore.delete(key)
      }
    }
    await txDone
  } catch {
    // Ignore pruning errors; next write/TTL will clean up.
  } finally {
    try {
      db.close()
    } catch {
      // Ignore close errors.
    }
  }
}
