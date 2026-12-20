// Frozen IndexedDB schema (DB_VERSION = 1), kill-switch, and purge infrastructure for Web transcript cache (Wave 4A-1).
// Persistence is disabled in 4A-1; boot always purges any leftover 4A-2 data and bumps epoch.

export const DB_NAME = 'switchboard-web-cache'
export const DB_VERSION = 1
export const META_STORE = '_meta'
export const TRANSCRIPTS_STORE = 'transcripts'
export const META_KEY = 'meta'
export const DISABLE_CACHE_STORAGE_KEY = 'switchboard.disableTranscriptCache'
export const CACHE_BROADCAST_CHANNEL = 'switchboard-web-cache-events'

export interface CacheMetaRecord {
  owner: string | null
  epoch: number
  nextFetchSeq: number
}

export interface CachePurgeBroadcast {
  type: 'purge' | 'purge-device'
  epoch: number
  reason?: string
  deviceID?: string
}

const OPEN_BLOCKED_TIMEOUT_MS = 1500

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

/** Returns true only when build-time flag is enabled AND the runtime emergency kill-switch is not set. */
export function isTranscriptCacheEnabled(envValue: unknown = import.meta.env?.VITE_TRANSCRIPT_CACHE_ENABLED): boolean {
  if (envValue !== 'true' && envValue !== true) return false
  try {
    if (typeof localStorage !== 'undefined' && localStorage.getItem(DISABLE_CACHE_STORAGE_KEY) === '1') {
      return false
    }
  } catch {
    return false
  }
  return true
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
    await waitTransaction(tx)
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
    await waitTransaction(tx)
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
    const meta = (await requestToPromise(tx.objectStore(META_STORE).get(META_KEY))) as CacheMetaRecord | undefined
    await waitTransaction(tx)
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

/** Boot hook: whenever persistence is disabled (default in 4A-1 or kill-switch), ALWAYS runs `purgeAll()`.
 *  When enabled, purges on missing session or mismatched `owner`. */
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
  const meta = await readTranscriptCacheMeta()
  if (meta?.owner && meta.owner !== owner) {
    const res = await purgeTranscriptCache('owner-mismatch')
    return { enabled: true, purged: res.purged, epoch: res.epoch }
  }
  resetTranscriptCacheWritesHalted()
  return { enabled: true, purged: false, epoch: meta?.epoch ?? 0 }
}
