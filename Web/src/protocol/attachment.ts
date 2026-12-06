import type { SupabaseClient } from '@supabase/supabase-js'
import type { RemoteCommand } from './types'

const chunkSize = 4 * 1024 * 1024
const media: Record<string, string> = {
  aac: 'audio/aac', m4a: 'audio/mp4', mp3: 'audio/mpeg',
  jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', webp: 'image/webp',
}

export interface AttachmentUpload {
  file: File
  progress: (fraction: number) => void
}

/** Chunk names and the command UUID survive a reload. The owner reselects the
 * local file to resume. Never replay a send whose receipt is unresolved. */
export async function uploadAttachment(client: SupabaseClient, command: RemoteCommand, upload: AttachmentUpload): Promise<() => void> {
  const { file, progress } = upload
  const type = media[file.name.split('.').pop()?.toLowerCase() ?? '']
  if (!type || !file.size || file.size > 128 * 1024 * 1024 || new TextEncoder().encode(file.name).length > 255) throw Error('Invalid attachment')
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
  const query = await client.from('remote_attachments').select('state,expires_at').eq('id', id).maybeSingle()
  if (query.error) throw query.error
  if (query.data && Date.parse(query.data.expires_at) <= Date.now()) {
    localStorage.removeItem(key)
    throw Error('Attachment expired')
  }
  if (!query.data) {
    localStorage.setItem(key, JSON.stringify({ id, command: command.id, until: Date.now() + 86400000 }))
    const result = await client.from('remote_attachments').insert({
      id, device: command.device, project: command.project, chat: command.chat, command_id: command.id,
      ordinal: 0, direction: 'upload', media_type: type, byte_count: file.size, sha256: digest,
    })
    if (result.error) throw result.error
  } else if (query.data.state !== 'uploading' && query.data.state !== 'ready') {
    localStorage.removeItem(key)
    throw Error('Attachment unavailable')
  }
  if (query.data?.state !== 'ready') {
    const store = client.storage.from('remote-attachments')
    const listed = await store.list(id, { limit: 300 })
    if (listed.error) throw listed.error
    const names = new Set(listed.data.map(item => item.name))
    async function put(name: string, value: Blob) {
      if (names.has(name)) return
      const result = await store.upload(id + '/' + name, value, { contentType: 'application/octet-stream' })
      if (result.error) throw result.error
    }
    await put('name', new Blob([file.name]))
    for (let start = 0; start < file.size; start += chunkSize) {
      await put(String(start / chunkSize), file.slice(start, start + chunkSize))
      progress(Math.min(file.size, start + chunkSize) / file.size)
    }
    const result = await client.from('remote_attachments').update({ state: 'ready' }).eq('id', id).select('id').single()
    if (result.error) throw result.error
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
