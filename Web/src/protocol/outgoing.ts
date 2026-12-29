// Messages sent from this browser, shown in the chat from the moment of sending until the Mac's transcript has them.
// The transcript entry first carries the command ID (`local-user:remote:<id>`, `local-user:phone:<id>` from the queue),
// then the agent's own ID replaces it, so an entry is recognized by ID where possible and by text otherwise.
import type { Bilingual } from '../i18n'
import { isQueueControlText, newCommandID } from './commands'
import type { TranscriptMessage } from './messages'
import { displayPastedTexts, hasPastedTexts } from './pastedText'
import { chatKey, receiptKey, type Receipts } from './receipts'
import type { RemoteChat, RemoteCommand } from './types'

export interface Outgoing {
  /** Photo data stays in memory; a stored copy keeps `photoCount` only. */
  command: RemoteCommand
  /** `sending` and `failed` (proven not stored) are local; the rest are statuses of the cloud queue. */
  status: string
  sent: number
  photoCount: number
  error?: Bilingual | null
  /** Latest transcript IDs known when it was sent (or left the desktop queue): its own entry comes after them. */
  before: string[]
  /** User messages that still had a temporary ID then; their replacements are not this message. */
  ahead: { id: string; text: string }[]
  /** The running turn while the desktop queue lists the message, `paused` while no turn runs. */
  listed?: string | null
  /** It left the desktop queue, so the Mac is sending it. */
  released?: boolean
}

export type DeliveryPhase = 'sending' | 'unknown' | 'failed' | 'pending' | 'claimed' | 'submitted' | 'rejected' | 'uncertain'

interface DeliveryState {
  receipts: Receipts
  undelivered: ReadonlySet<string>
  inFlight: ReadonlySet<string>
}

const knownIDs = 20
const keptMessages = 50
const keptMs = 24 * 60 * 60 * 1000

/** The Mac rewrites the text of such a message with file paths, which contain the command ID. */
function hasFiles(item: Outgoing): boolean {
  return Boolean(item.photoCount || item.command.attachment_ids?.length) || hasPastedTexts(item.command.text)
}

/** Messages the user sent to an existing chat, not commands that only use the same kinds. */
export function isMessageCommand(command: Pick<RemoteCommand, 'kind' | 'text'>): boolean {
  return command.kind === 'send' || ((command.kind === 'queue' || command.kind === 'interrupt') && !isQueueControlText(command.text))
}

export function outgoingKey(item: Outgoing): string {
  return chatKey(item.command.device, item.command.chat)
}

export function deliveryPhase(item: Outgoing, state: DeliveryState): DeliveryPhase {
  const { id } = item.command
  if (state.receipts.contains(id)) {
    if (state.inFlight.has(receiptKey(item.command))) return 'sending'
    return state.undelivered.has(id) ? 'failed' : 'unknown'
  }
  switch (item.status) {
    case 'sending': case 'failed': case 'pending': case 'claimed': case 'submitted': case 'rejected': return item.status
    default: return 'uncertain'
  }
}

/** Sending again cannot deliver twice: the queue never stored the message, or the Mac refused it. */
export function canRetry(item: Outgoing, phase: DeliveryPhase): boolean {
  if (phase !== 'failed' && phase !== 'rejected') return false
  if (item.command.kind === 'create' || (item.command.photos?.length ?? 0) < item.photoCount) return false
  // Uploaded files belong to one command ID, and a refused ID cannot be used again.
  return phase === 'failed' || !item.command.attachment_ids?.length
}

/** The command to send again: the same ID while the queue never stored it, a new one after a refusal. */
export function retryCommand(item: Outgoing, chat: RemoteChat | undefined): RemoteCommand {
  const command = { ...item.command, id: item.status === 'rejected' ? newCommandID() : item.command.id, status: 'pending' }
  return chat?.canQueue === true ? { ...command, kind: 'queue', turn: null } : { ...command, kind: 'send', turn: chat?.turn ?? null }
}

// MARK: Recognizing transcript entries

const normalized = (text: string): string => text.replace(/\r\n/g, '\n').trim()
const isTemporary = (id: string): boolean => id.startsWith('local-user:')
const temporaryIDs = (command: string): string[] => ['local-user:remote:' + command.toLowerCase(), 'local-user:phone:' + command.toLowerCase()]

/** Removes one whole message from an entry's text; the desktop queue joins several with a blank line. */
function cut(rest: string, part: string, truncated: boolean): string | null {
  if (!part) return null
  for (let at = rest.indexOf(part); at >= 0; at = rest.indexOf(part, at + 1)) {
    const end = at + part.length
    if ((at === 0 || rest.startsWith('\n\n', at - 2)) && (end === rest.length || rest.startsWith('\n\n', end))) return rest.slice(0, at) + rest.slice(end)
  }
  return truncated && part.length >= 200 && rest.startsWith(part.slice(0, 200)) ? '' : null
}

interface Match { id: string; temporary: boolean }

/** Transcript entries of one chat's messages, by command ID. Each entry text is used once, so equal messages stay apart. */
export function matchOutgoing(items: readonly Outgoing[], messages: readonly TranscriptMessage[], running: boolean): Map<string, Match> {
  const found = new Map<string, Match>()
  if (!items.length) return found
  const position = new Map(messages.map((message, index) => [message.id, index]))
  const entries = messages.flatMap((message, index) => (message.role === 'user'
    ? [{ id: message.id, lower: message.id.toLowerCase(), index, text: normalized(message.text), rest: normalized(message.text), truncated: message.truncated, temporary: isTemporary(message.id) }] : []))
  type Entry = typeof entries[number]
  const start = (item: Outgoing): number => item.before.reduce((last, id) => Math.max(last, position.get(id) ?? -1), -1)
  const take = (item: Outgoing, text: string, eligible: (entry: Entry) => boolean): Entry | undefined => {
    const after = start(item)
    for (const entry of entries) {
      if (entry.index <= after || !eligible(entry)) continue
      const rest = cut(entry.rest, normalized(text), entry.truncated)
      if (rest === null) continue
      entry.rest = rest
      return entry
    }
    return undefined
  }

  const passed = new Set<string>()
  for (const item of items) {
    for (const earlier of item.ahead) {
      if (passed.has(earlier.id)) continue
      passed.add(earlier.id)
      if (!position.has(earlier.id)) take(item, earlier.text, (entry) => !entry.temporary)
    }
    const { id, text } = item.command
    const own = hasFiles(item)
      ? entries.find((entry) => !entry.temporary && entry.text.toLowerCase().includes(id.toLowerCase())) : undefined
    if (own) own.rest = cut(own.rest, normalized(text), own.truncated) ?? ''
    const entry = own ?? take(item, text, (value) => !value.temporary)
    if (entry) found.set(id, { id: entry.id, temporary: false })
  }
  for (const item of items) {
    if (found.has(item.command.id)) continue
    const ids = temporaryIDs(item.command.id)
    const entry = entries.find((value) => ids.includes(value.lower))
    if (!entry) continue
    entry.rest = cut(entry.rest, normalized(item.command.text), entry.truncated) ?? ''
    found.set(item.command.id, { id: entry.id, temporary: true })
  }
  for (const item of items) {
    if (found.has(item.command.id)) continue
    // The desktop queue sends several messages as one entry under the first one's ID.
    const joined = take(item, item.command.text, (entry) => entry.temporary && !entry.lower.startsWith('local-user:remote:'))
    // Text the agent rewrote: once its turn ended, the first unclaimed entry after the message is its own.
    const entry = joined ?? (item.status === 'submitted' && !running && item.listed == null
      ? entries.find((value) => value.index > start(item) && !value.temporary && value.rest !== '' && value.rest === value.text) : undefined)
    if (!entry) continue
    if (!joined) entry.rest = ''
    found.set(item.command.id, { id: entry.id, temporary: entry.temporary })
  }
  return found
}

// MARK: Life cycle

export function trackOutgoing(list: readonly Outgoing[], command: RemoteCommand, messages: readonly TranscriptMessage[], status = 'sending', now = Date.now()): Outgoing[] {
  const key = chatKey(command.device, command.chat)
  const tracked = new Set([...matchOutgoing(list.filter((item) => outgoingKey(item) === key), messages, true).values()].map((match) => match.id))
  const recent = messages.slice(-knownIDs)
  return [...list, {
    command, status, sent: now, photoCount: command.photos?.length ?? 0,
    before: recent.map((message) => message.id),
    ahead: recent.filter((message) => message.role === 'user' && isTemporary(message.id) && !tracked.has(message.id)).map(({ id, text }) => ({ id, text })),
  }]
}

/** Follows the queue, the desktop queue and the transcript; returns the same list when nothing changed. */
export function advanceOutgoing(list: readonly Outgoing[], commands: readonly RemoteCommand[], context: (item: Outgoing) => { chat: RemoteChat; messages: TranscriptMessage[] } | null, now = Date.now()): readonly Outgoing[] {
  if (!list.length) return list
  const reported = new Map(commands.map((command) => [command.id.toLowerCase(), command.status]))
  let next: Outgoing[] = list.map((item) => {
    const status = reported.get(item.command.id.toLowerCase())
    return status && status !== item.status ? { ...item, status } : item
  })
  for (const key of new Set(next.map(outgoingKey))) {
    const group = next.filter((item) => outgoingKey(item) === key)
    const view = context(group[0])
    if (!view) continue
    const { chat, messages } = view
    const matches = matchOutgoing(group, messages, chat.running)
    const present = new Set(messages.map((message) => message.id.toLowerCase()))
    const finished = new Map<string, string>()
    const changed = new Map<string, Outgoing | null>()
    for (const item of group) {
      const { id } = item.command
      const match = matches.get(id)
      if (match) {
        if (!match.temporary && item.status === 'submitted' && !temporaryIDs(id).some((value) => present.has(value))) {
          finished.set(id, match.id)
          changed.set(id, null)
        }
        continue
      }
      const row = chat.queue?.find((value) => value.command?.toLowerCase() === id.toLowerCase())
      if (row) {
        const listed = chat.running ? chat.turn ?? '' : 'paused'
        // An edit in the queue changes the text that will reach the transcript.
        const text = row.truncated || hasFiles(item) ? item.command.text : row.text
        if (item.listed !== listed || item.command.text !== text) changed.set(id, { ...item, listed, command: { ...item.command, text } })
      } else if (item.listed != null) {
        // The queue moves only when a turn ends or starts: gone during the same turn or pause means removed by the user.
        const removed = item.listed === 'paused' ? !chat.running : item.listed && chat.running && chat.turn === item.listed
        changed.set(id, removed ? null
          : { ...item, listed: null, released: true, before: messages.slice(-knownIDs).map((message) => message.id) })
      }
    }
    if (!changed.size) continue
    next = next.flatMap((item) => {
      const value = changed.get(item.command.id)
      if (value === null) return []
      const kept = value ?? item
      if (!finished.size || outgoingKey(item) !== key) return [kept]
      const others = [...finished.values()].filter((id) => id !== matches.get(item.command.id)?.id && !kept.before.includes(id))
      return [others.length ? { ...kept, before: [...kept.before, ...others] } : kept]
    })
  }
  // Settled messages the transcript never showed, for example a command such as /compact.
  const settled = (item: Outgoing) => ['submitted', 'rejected', 'uncertain'].includes(item.status)
  let excess = next.length - keptMessages
  next = next.filter((item) => !settled(item) || (now - item.sent < keptMs && excess-- <= 0))
  return next.length === list.length && next.every((item, index) => item === list[index]) ? list : next
}

// MARK: Presentation

/** Shown as a row of the desktop queue rather than in the transcript. */
export function waitsInQueue(item: Outgoing, phase: DeliveryPhase, chat: RemoteChat): boolean {
  return chat.running && !item.released && (item.command.kind === 'queue' || item.command.kind === 'interrupt')
    && ['sending', 'pending', 'claimed', 'submitted'].includes(phase)
}

export interface ShownMessage extends TranscriptMessage {
  outgoing?: Outgoing
}

/** The transcript with this browser's messages: a published entry carries its delivery, the others get their own row. */
export function withOutgoing(messages: TranscriptMessage[], items: readonly Outgoing[], chat: RemoteChat, phase: (item: Outgoing) => DeliveryPhase): ShownMessage[] {
  if (!items.length) return messages
  const matches = matchOutgoing(items, messages, chat.running)
  const byMessage = new Map<string, Outgoing>()
  const replaced = new Set<string>()
  const inserted = new Map<number, ShownMessage[]>()
  const last: ShownMessage[] = []
  const position = new Map(messages.map((message, index) => [message.id, index]))
  let previous = -1
  for (const item of items) {
    const match = matches.get(item.command.id)
    const current = phase(item)
    if (match) {
      previous = Math.max(previous, position.get(match.id) ?? -1)
      if (current !== 'submitted') byMessage.set(match.id, item)
      if (!match.temporary) for (const id of temporaryIDs(item.command.id)) replaced.add(id)
      continue
    }
    if (item.listed != null && chat.queue?.some((row) => row.command?.toLowerCase() === item.command.id.toLowerCase())) continue
    if (waitsInQueue(item, current, chat)) continue
    const sentAt = Number.isFinite(item.sent) ? new Date(item.sent).toISOString() : undefined
    const row: ShownMessage = {
      id: 'outgoing:' + item.command.id, role: 'user', text: displayPastedTexts(item.command.text), truncated: false, full: true, outgoing: item,
      ...(sentAt ? { at: sentAt } : {}),
      ...(item.command.photos?.length ? { images: item.command.photos.map((photo, index) => ({ id: photo.id, name: `photo-${index + 1}.jpg`, mimeType: 'image/jpeg', data: photo.data })) } : {}),
    }
    if (current !== 'submitted') {
      last.push(row)
      continue
    }
    const known = item.before.reduce((index, id) => Math.max(index, position.get(id) ?? -1), -1)
    // The published window has moved past the message.
    if (known < 0 && item.before.length && messages.length) continue
    previous = Math.max(previous, known)
    inserted.set(previous, [...(inserted.get(previous) ?? []), row])
  }
  const result: ShownMessage[] = [...(inserted.get(-1) ?? [])]
  messages.forEach((message, index) => {
    if (!replaced.has(message.id.toLowerCase())) {
      const item = byMessage.get(message.id)
      const fallbackAt = !message.at && item && Number.isFinite(item.sent) ? new Date(item.sent).toISOString() : undefined
      result.push(item ? { ...message, outgoing: item, ...(fallbackAt ? { at: fallbackAt } : {}) } : message)
    }
    result.push(...(inserted.get(index) ?? []))
  })
  return [...result, ...last]
}

// MARK: Storage

export function outgoingStorageKey(owner: string): string {
  return 'switchboard.outgoing.' + owner.toLowerCase()
}

export function parseOutgoing(text: string | null): Outgoing[] {
  if (!text) return []
  try {
    const value = JSON.parse(text) as unknown
    return Array.isArray(value) ? (value as Outgoing[]).filter((item) => typeof item?.command?.id === 'string' && typeof item.command.text === 'string'
      && typeof item.status === 'string' && Array.isArray(item.before) && Array.isArray(item.ahead)) : []
  } catch {
    return []
  }
}

/** Leaves out photo data, and messages whose sending has not reached the network (no receipt yet). */
export function serializeOutgoing(list: readonly Outgoing[], receipts: Receipts): string | null {
  const kept = list.filter((item) => item.status !== 'sending' || receipts.contains(item.command.id))
  return kept.length ? JSON.stringify(kept.map((item) => ({ ...item, command: { ...item.command, photos: null } }))) : null
}
