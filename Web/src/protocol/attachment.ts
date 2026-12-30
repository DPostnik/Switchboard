import type { SupabaseClient } from '@supabase/supabase-js'
import { validateOriginalFile } from './attachments'
import type { RemoteCommand } from './types'

const chunkSize = 4 * 1024 * 1024
/** Five retries with incrementing backoff for transient Storage/Cloudflare upload errors (e.g. HTTP 520). */
export const uploadRetryDelaysMs = [1000, 2000, 4000, 8000, 16000] as const

const defaultSleep = (ms: number): Promise<void> => new Promise(resolve => setTimeout(resolve, ms))

class RetryableStepError {
  readonly cause: unknown
  readonly retryable: boolean
  constructor(cause: unknown, retryable: boolean) {
    this.cause = cause
    this.retryable = retryable
  }
}

function errorStatus(error: unknown, fallback?: number): number | null {
  if (typeof fallback === 'number' && Number.isFinite(fallback) && fallback > 0) return fallback
  if (error && typeof error === 'object') {
    const record = error as { status?: unknown; statusCode?: unknown }
    if (typeof record.status === 'number' && Number.isFinite(record.status) && record.status > 0) return record.status
    const parsed = typeof record.statusCode === 'number'
      ? record.statusCode
      : typeof record.statusCode === 'string' && /^\d{3}$/.test(record.statusCode)
        ? Number(record.statusCode)
        : NaN
    if (Number.isFinite(parsed) && parsed > 0) return parsed
  }
  return null
}

/** Transient HTTP/network failures worth retrying on idempotent upload staging; permanent 4xx errors fail at once. */
export function isRetryableUploadError(error: unknown, status?: number): boolean {
  const code = errorStatus(error, status)
  if (code !== null) return code === 408 || code === 429 || (code >= 500 && code <= 599)
  return error !== null && error !== undefined
}

function isAlreadyExistsError(error: unknown, status?: number): boolean {
  if (errorStatus(error, status) === 409) return true
  if (error && typeof error === 'object') {
    const record = error as { statusCode?: unknown; code?: unknown; message?: unknown }
    if (record.statusCode === '409' || record.statusCode === 409) return true
    if (record.code === 'ResourceAlreadyExists' || record.code === '23505') return true
    if (typeof record.message === 'string' && /already exists|duplicate/i.test(record.message)) return true
  }
  return false
}

async function retryStep<T>(
  operation: (attempt: number) => Promise<T>,
  sleep: (ms: number) => Promise<void>,
): Promise<T> {
  for (let attempt = 0; ; attempt++) {
    try {
      return await operation(attempt)
    } catch (error) {
      const retryable = error instanceof RetryableStepError ? error.retryable : isRetryableUploadError(error)
      const cause = error instanceof RetryableStepError ? error.cause : error
      if (!retryable || attempt >= uploadRetryDelaysMs.length) throw cause
      await sleep(uploadRetryDelaysMs[attempt])
    }
  }
}

const media: Record<string, string> = {
  aac: 'audio/aac', m4a: 'audio/mp4', mp3: 'audio/mpeg',
  jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', webp: 'image/webp',
}

/** The Mac keeps such a file as opaque bytes and never opens it. */
const anyFileType = 'application/octet-stream'

function mediaType(name: string): string | undefined {
  const dot = name.lastIndexOf('.')
  const extension = dot >= 0 ? name.slice(dot + 1).toLowerCase() : ''
  return Object.hasOwn(media, extension) ? media[extension] : undefined
}

export interface AttachmentUpload {
  file: File
  /** The project takes files of any type (`attachmentVersion` 2). */
  anyFile?: boolean
  progress: (fraction: number) => void
}

export interface PreparedUpload {
  id: string
  /** `localStorage` key of the record that lets the upload resume. */
  key: string
  type: string
  digest: string
}

/** Gives `command` its attachment, and the ID of the interrupted command when the same file was being uploaded before.
 * The ID is final afterwards, so nothing may refer to the command by ID earlier. */
export async function prepareUpload(command: RemoteCommand, { file, anyFile = false }: AttachmentUpload): Promise<PreparedUpload> {
  const type = mediaType(file.name) ?? (anyFile ? anyFileType : undefined)
  if (!type || validateOriginalFile(file, anyFile)) throw Error('Invalid attachment')
  const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', await file.arrayBuffer()))
  const digest = Array.from(hash, byte => byte.toString(16).padStart(2, '0')).join('')
  const nameHash = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(file.name))
  const scope = [Array.from(new Uint8Array(nameHash)).join('.'), command.owner, command.device, command.project, command.kind, command.kind === 'create' ? 'new' : command.chat, digest]
  const key = 'switchboard.upload.' + JSON.stringify(scope)
  let id = crypto.randomUUID() as string
  const saved = localStorage.getItem(key)
  if (saved) {
    const record = JSON.parse(saved)
    if (Date.now() < record.until) {
      id = record.id
      command.id = record.command
      if (command.kind === 'create') command.chat = 'web:' + command.id
    }
  }
  command.attachment_ids = [id]
  return { id, key, type, digest }
}

/** Chunk names and the command UUID survive a reload. The owner reselects the
 * local file to resume. Never replay a send whose receipt is unresolved. */
export async function uploadAttachment(
  client: SupabaseClient,
  command: RemoteCommand,
  upload: AttachmentUpload,
  sleep: (ms: number) => Promise<void> = defaultSleep,
  prepared?: PreparedUpload,
): Promise<() => void> {
  const { file, progress } = upload
  const { id, key, type, digest } = prepared ?? await prepareUpload(command, upload)
  const readRow = () => retryStep(async () => {
    const query = await client.from('remote_attachments').select('state,expires_at').eq('id', id).maybeSingle()
    if (query.error) throw new RetryableStepError(query.error, isRetryableUploadError(query.error, query.status))
    return query.data
  }, sleep)
  let row = await readRow()
  if (row && Date.parse(row.expires_at) <= Date.now()) {
    localStorage.removeItem(key)
    throw Error('Attachment expired')
  }
  if (!row) {
    localStorage.setItem(key, JSON.stringify({ id, command: command.id, until: Date.now() + 86400000 }))
    row = await retryStep(async (attempt) => {
      if (attempt > 0) {
        const existing = await client.from('remote_attachments').select('state,expires_at').eq('id', id).maybeSingle()
        if (!existing.error && existing.data) return existing.data
      }
      const result = await client.from('remote_attachments').insert({
        id, device: command.device, project: command.project, chat: command.chat, command_id: command.id,
        ordinal: 0, direction: 'upload', media_type: type, byte_count: file.size, sha256: digest,
      })
      if (result.error) {
        if (isAlreadyExistsError(result.error, result.status)) {
          const existing = await client.from('remote_attachments').select('state,expires_at').eq('id', id).maybeSingle()
          if (!existing.error && existing.data) return existing.data
        }
        throw new RetryableStepError(result.error, isRetryableUploadError(result.error, result.status))
      }
      return { state: 'uploading', expires_at: new Date(Date.now() + 86400000).toISOString() }
    }, sleep)
  }
  if (row.state !== 'uploading' && row.state !== 'ready') {
    localStorage.removeItem(key)
    throw Error('Attachment unavailable')
  }
  if (row.state !== 'ready') {
    const store = client.storage.from('remote-attachments')
    const listChunks = () => retryStep(async () => {
      const listed = await store.list(id, { limit: 300 })
      if (listed.error) throw new RetryableStepError(listed.error, isRetryableUploadError(listed.error))
      const sizes = new Map<string, number | undefined>()
      for (const item of listed.data) {
        const size = (item as { metadata?: { size?: unknown } }).metadata?.size
        sizes.set(item.name, typeof size === 'number' ? size : undefined)
      }
      return sizes
    }, sleep)
    let uploaded = await listChunks()
    async function put(name: string, value: Blob) {
      const hasMatching = (map: Map<string, number | undefined>) => {
        if (!map.has(name)) return false
        const size = map.get(name)
        return size === undefined || size === value.size
      }
      if (hasMatching(uploaded)) return
      await retryStep(async (attempt) => {
        if (attempt > 0) {
          uploaded = await listChunks()
          if (hasMatching(uploaded)) return
          if (uploaded.has(name)) {
            const removed = await store.remove([id + '/' + name])
            if (removed.error) throw new RetryableStepError(removed.error, isRetryableUploadError(removed.error))
            uploaded.delete(name)
          }
        }
        const result = await store.upload(id + '/' + name, value, { contentType: 'application/octet-stream' })
        if (result.error) {
          if (isAlreadyExistsError(result.error)) {
            uploaded = await listChunks()
            if (hasMatching(uploaded)) return
            if (uploaded.has(name)) {
              const removed = await store.remove([id + '/' + name])
              if (removed.error) throw new RetryableStepError(removed.error, isRetryableUploadError(removed.error))
              uploaded.delete(name)
              const retry = await store.upload(id + '/' + name, value, { contentType: 'application/octet-stream' })
              if (!retry.error) { uploaded.set(name, value.size); return }
              throw new RetryableStepError(retry.error, isRetryableUploadError(retry.error))
            }
          }
          throw new RetryableStepError(result.error, isRetryableUploadError(result.error))
        }
        uploaded.set(name, value.size)
      }, sleep)
    }
    await put('name', new Blob([file.name]))
    for (let start = 0; start < file.size; start += chunkSize) {
      await put(String(start / chunkSize), file.slice(start, start + chunkSize))
      progress(Math.min(file.size, start + chunkSize) / file.size)
    }
    await retryStep(async (attempt) => {
      if (attempt > 0) {
        const existing = await client.from('remote_attachments').select('state').eq('id', id).maybeSingle()
        if (!existing.error && existing.data?.state === 'ready') return
      }
      const result = await client.from('remote_attachments').update({ state: 'ready' }).eq('id', id).select('id').single()
      if (result.error) throw new RetryableStepError(result.error, isRetryableUploadError(result.error, result.status))
    }, sleep)
  }
  return () => localStorage.removeItem(key)
}

export async function fetchOriginal(client: SupabaseClient, command: RemoteCommand, image: string): Promise<Blob> {
  const end = Date.now() + 120_000
  while (Date.now() < end) {
    const result = await client.from('remote_attachments').select('id,media_type,byte_count,sha256,expires_at')
      .eq('device', command.device).eq('project', command.project).eq('chat', command.chat)
      .eq('command_id', command.id).eq('direction', 'download').eq('state', 'ready').maybeSingle()
    if (result.error) throw result.error
    const row = result.data
    if (row) {
      if (Date.parse(row.expires_at) <= Date.now() || row.sha256 !== image.split('.')[0] || row.byte_count < 1 || row.byte_count > 40 * 1024 * 1024) throw Error()
      const parts: Blob[] = []
      const store = client.storage.from('remote-attachments')
      for (let start = 0; start < row.byte_count; start += chunkSize) {
        const part = await store.download(row.id + '/' + start / chunkSize)
        if (part.error || part.data.size !== Math.min(chunkSize, row.byte_count - start)) throw Error()
        parts.push(part.data)
      }
      const blob = new Blob(parts, { type: row.media_type })
      const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', await blob.arrayBuffer()))
      if (Array.from(hash, byte => byte.toString(16).padStart(2, '0')).join('') !== row.sha256) throw Error()
      return blob
    }
    const status = await client.from('remote_commands').select('status').eq('id', command.id).single()
    if (status.error || ['rejected','uncertain'].includes(status.data.status)) throw Error()
    await new Promise(resolve => setTimeout(resolve, 1500))
  }
  throw Error()
}
