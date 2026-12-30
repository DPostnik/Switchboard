import type { SupabaseClient } from '@supabase/supabase-js'
import { beforeEach, describe, expect, it } from 'vitest'
import { isRetryableUploadError, prepareUpload, uploadAttachment, uploadRetryDelaysMs } from './attachment'
import { commands } from './commands'

const base = {
  owner: '6f1c2a3b-0000-4000-8000-000000000001',
  device: '0a1b2c3d-1111-4222-8333-444455556666',
  project: 'A1B2C3D4-0000-4000-8000-0000000000AA',
}

function installLocalStorage() {
  const map = new Map<string, string>()
  const store = {
    getItem: (key: string) => map.get(key) ?? null,
    setItem: (key: string, value: string) => { map.set(key, value) },
    removeItem: (key: string) => { map.delete(key) },
    clear: () => { map.clear() },
  }
  Object.defineProperty(globalThis, 'localStorage', { value: store, configurable: true })
  return store
}

interface FakeStorageHooks {
  onUpload?: (path: string, value: Blob, attempt: number) => { error: unknown } | null
  onUpdateReady?: (attempt: number) => { error: unknown; status?: number; committed?: boolean } | null
}

function fakeSupabase(hooks: FakeStorageHooks = {}) {
  let row: { id: string; state: string; expires_at: string } | null = null
  const objects = new Map<string, number>()
  const uploadAttempts = new Map<string, number>()
  let readyAttempts = 0

  const client = {
    from(table: string) {
      if (table !== 'remote_attachments') throw Error('unexpected table ' + table)
      return {
        select(_columns: string) {
          return {
            eq(_col: string, _val: string) {
              return {
                async maybeSingle() {
                  return { data: row ? { ...row } : null, error: null, status: 200 }
                },
              }
            },
          }
        },
        async insert(values: { id: string }) {
          row = { id: values.id, state: 'uploading', expires_at: new Date(Date.now() + 86400000).toISOString() }
          return { data: null, error: null, status: 201 }
        },
        update(values: { state: string }) {
          return {
            eq(_col: string, _val: string) {
              return {
                select(_columns: string) {
                  return {
                    async single() {
                      readyAttempts++
                      const override = hooks.onUpdateReady?.(readyAttempts)
                      if (override) {
                        if (override.committed && row) row.state = values.state
                        return { data: null, error: override.error, status: override.status ?? 500 }
                      }
                      if (row && row.state !== 'uploading') {
                        return { data: null, error: { message: 'invalid attachment transition' }, status: 400 }
                      }
                      if (row) row.state = values.state
                      return { data: { id: row?.id }, error: null, status: 200 }
                    },
                  }
                },
              }
            },
          }
        },
      }
    },
    storage: {
      from(_bucket: string) {
        return {
          async list(prefix: string) {
            const items = Array.from(objects.entries())
              .filter(([path]) => path.startsWith(prefix + '/'))
              .map(([path, size]) => ({ name: path.slice(prefix.length + 1), metadata: { size } }))
            return { data: items, error: null }
          },
          async upload(path: string, value: Blob) {
            const count = (uploadAttempts.get(path) ?? 0) + 1
            uploadAttempts.set(path, count)
            const override = hooks.onUpload?.(path, value, count)
            if (override) return { data: null, error: override.error }
            if (objects.has(path)) {
              return { data: null, error: Object.assign(new Error('The resource already exists'), { status: 400, statusCode: '409', code: 'ResourceAlreadyExists' }) }
            }
            objects.set(path, value.size)
            return { data: { path }, error: null }
          },
          async remove(paths: string[]) {
            for (const path of paths) objects.delete(path)
            return { data: [], error: null }
          },
        }
      },
    },
  }
  return { client: client as unknown as SupabaseClient, objects, uploadAttempts, getRow: () => row }
}

function audioFile(size = 128): File {
  return new File([new Uint8Array(size).fill(7)], 'meeting.m4a', { type: 'audio/mp4' })
}

describe('attachment upload retries', () => {
  beforeEach(() => {
    installLocalStorage()
  })

  it('classifies transient 5xx/429/408/network errors as retryable and permanent 4xx as non-retryable', () => {
    expect(isRetryableUploadError({ status: 520, statusCode: '520', message: 'HTTP 520 error' })).toBe(true)
    expect(isRetryableUploadError({ status: 502, statusCode: '502' })).toBe(true)
    expect(isRetryableUploadError({ status: 429, statusCode: '429' })).toBe(true)
    expect(isRetryableUploadError({ status: 408, statusCode: '408' })).toBe(true)
    expect(isRetryableUploadError(new TypeError('Failed to fetch'))).toBe(true)
    expect(isRetryableUploadError({ status: 403, statusCode: '403' })).toBe(false)
    expect(isRetryableUploadError({ status: 401, statusCode: '401' })).toBe(false)
    expect(isRetryableUploadError({ status: 413, statusCode: '413' })).toBe(false)
  })

  it('retries HTTP 520 on a chunk up to 5 times with incrementing backoff and succeeds on the 6th attempt', async () => {
    const delays: number[] = []
    const fake = fakeSupabase({
      onUpload(path, _value, attempt) {
        if (path.endsWith('/0') && attempt <= 5) {
          return { error: Object.assign(new Error('HTTP 520 error'), { status: 520, statusCode: '520' }) }
        }
        return null
      },
    })
    const command = commands.create(base, 'Upload', { model: 'gemini-4-neon', role: 'developer' })
    const clear = await uploadAttachment(fake.client, command, { file: audioFile(), progress: () => {} }, async ms => { delays.push(ms) })
    expect(delays).toEqual([...uploadRetryDelaysMs])
    expect(fake.getRow()?.state).toBe('ready')
    clear()
  })

  it('stops after 5 retries (6 failed 520 attempts) and surfaces the error', async () => {
    const delays: number[] = []
    const fake = fakeSupabase({
      onUpload(path) {
        if (path.endsWith('/0')) {
          return { error: Object.assign(new Error('HTTP 520 error'), { status: 520, statusCode: '520' }) }
        }
        return null
      },
    })
    const command = commands.create(base, 'Upload', { model: 'gemini-4-neon', role: 'developer' })
    await expect(uploadAttachment(fake.client, command, { file: audioFile(), progress: () => {} }, async ms => { delays.push(ms) }))
      .rejects.toThrow('HTTP 520 error')
    expect(delays).toEqual([...uploadRetryDelaysMs])
    expect(fake.getRow()?.state).toBe('uploading')
  })

  it('recovers when a 520 occurred after storage already saved the chunk', async () => {
    const delays: number[] = []
    const fake = fakeSupabase({
      onUpload(path, value, attempt) {
        if (path.endsWith('/0') && attempt === 1) {
          // Simulate origin saving the chunk before Cloudflare returned 520.
          fake.objects.set(path, value.size)
          return { error: Object.assign(new Error('HTTP 520 error'), { status: 520, statusCode: '520' }) }
        }
        return null
      },
    })
    const command = commands.create(base, 'Upload', { model: 'gemini-4-neon', role: 'developer' })
    await uploadAttachment(fake.client, command, { file: audioFile(), progress: () => {} }, async ms => { delays.push(ms) })
    expect(delays).toEqual([1000])
    expect(fake.getRow()?.state).toBe('ready')
  })

  it('fails immediately without sleeping on permanent 403 errors', async () => {
    const delays: number[] = []
    const fake = fakeSupabase({
      onUpload(path) {
        if (path.endsWith('/0')) {
          return { error: Object.assign(new Error('Forbidden'), { status: 403, statusCode: '403' }) }
        }
        return null
      },
    })
    const command = commands.create(base, 'Upload', { model: 'gemini-4-neon', role: 'developer' })
    await expect(uploadAttachment(fake.client, command, { file: audioFile(), progress: () => {} }, async ms => { delays.push(ms) }))
      .rejects.toThrow('Forbidden')
    expect(delays).toEqual([])
  })

  it('resumes an interrupted upload under its command ID, known before the upload starts', async () => {
    const fake = fakeSupabase({ onUpload: () => ({ error: { status: 403 } }) })
    const upload = { file: audioFile(), progress: () => {} }
    const make = () => commands.create(base, 'Upload', { model: 'gemini-4-neon', role: 'developer' })
    const first = make()
    await expect(uploadAttachment(fake.client, first, upload)).rejects.toMatchObject({ status: 403 })
    const resumed = make()
    expect(resumed.id).not.toBe(first.id)
    await prepareUpload(resumed, upload)
    expect(resumed).toMatchObject({ id: first.id, chat: 'web:' + first.id, attachment_ids: first.attachment_ids })
  })

  it('recovers when a 520 occurred after marking the attachment ready already committed', async () => {
    const delays: number[] = []
    const fake = fakeSupabase({
      onUpdateReady(attempt) {
        if (attempt === 1) {
          return { error: new Error('HTTP 520 error'), status: 520, committed: true }
        }
        return null
      },
    })
    const command = commands.create(base, 'Upload', { model: 'gemini-4-neon', role: 'developer' })
    await uploadAttachment(fake.client, command, { file: audioFile(), progress: () => {} }, async ms => { delays.push(ms) })
    expect(delays).toEqual([1000])
    expect(fake.getRow()?.state).toBe('ready')
  })
})

describe('files of any type', () => {
  beforeEach(() => { installLocalStorage() })
  const prepare = (name: string, anyFile?: boolean) =>
    prepareUpload(commands.send(base, 'c', 'Look', null), { file: new File(['data'], name), anyFile, progress: () => {} })

  it('uploads an unknown type as opaque bytes and keeps the known ones', async () => {
    expect((await prepare('spec.pdf', true)).type).toBe('application/octet-stream')
    // An extension needs a dot, and an object property is not a type.
    expect((await prepare('mp3', true)).type).toBe('application/octet-stream')
    expect((await prepare('a.constructor', true)).type).toBe('application/octet-stream')
    expect((await prepare('memo.mp3', true)).type).toBe('audio/mpeg')
  })

  it('refuses it without the capability, and an unsafe name always', async () => {
    await expect(prepare('spec.pdf')).rejects.toThrow('Invalid attachment')
    await expect(prepare('.env', true)).rejects.toThrow('Invalid attachment')
  })
})
