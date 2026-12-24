// Live packets of the chat on screen, mirroring RemoteLiveReply.swift: text the Mac streams past the database, and the
// agent's current action. Packets are not stored and may be lost, repeated or reordered, so each one carries its place in
// the text (`at`, in UTF-16 units) and its `run`; a newer run repeats a message from the start or begins the next one.
import { isUUID } from './commands'
import type { TranscriptMessage } from './messages'
import type { RemoteChat, WebMessage } from './types'

interface LivePart {
  at: number
  text: string
  /** The message ends with this part; its text is the Mac's final text. */
  done: boolean
}

export interface LiveTextPacket extends LivePart {
  kind: 'text'
  device: string
  chat: string
  message: string
  run: number
}

export interface LiveActivity {
  /** Empty when the chat does not run. */
  turn: string
  text: string
  tool: string
}

export type LivePacket = LiveTextPacket | (LiveActivity & { kind: 'activity'; device: string; chat: string })

export interface LiveText {
  message: string
  run: number
  text: string
  done: boolean
  /** Parts that arrived before the text in front of them. */
  early: readonly LivePart[]
}

export interface LiveChat {
  /** Messages the database may not hold yet, oldest run first. */
  texts: readonly LiveText[]
  activity: LiveActivity | null
}

export const emptyLive: LiveChat = { texts: [], activity: null }

const maxTexts = 8
const maxEarly = 64

/** Parses a `live` broadcast of the Mac; malformed or unknown payloads return null. */
export function parseLivePacket(payload: unknown): LivePacket | null {
  if (!payload || typeof payload !== 'object') return null
  const { device, chat, kind, text, message, run, at, done, turn, tool } = payload as Record<string, unknown>
  if (typeof device !== 'string' || !isUUID(device) || typeof chat !== 'string' || !chat || typeof text !== 'string') return null
  const target = { device: device.toLowerCase(), chat }
  if (kind === 'activity') {
    return { kind, ...target, text, turn: typeof turn === 'string' ? turn : '', tool: typeof tool === 'string' ? tool : '' }
  }
  const place = Number(at)
  const number = Number(run)
  if (kind !== 'text' || typeof message !== 'string' || !message || at === '' || !Number.isSafeInteger(place) || place < 0 || !Number.isSafeInteger(number)) return null
  return { kind, ...target, message, run: number, at: place, text, done: done === '1' }
}

/** Adds one packet. A text with `early` parts afterwards misses something before them. */
export function applyLiveText(live: LiveChat, packet: LiveTextPacket): LiveChat {
  const known = live.texts.find((value) => value.message === packet.message)
  if (known && packet.run < known.run) return live
  const current = known?.run === packet.run ? known : { message: packet.message, run: packet.run, text: '', done: false, early: [] }
  let { text, done } = current
  let early = [...current.early, { at: packet.at, text: packet.text, done: packet.done }]
  for (let next = early.find((part) => part.at <= text.length); next; next = early.find((part) => part.at <= text.length)) {
    const part = next
    early = early.filter((value) => value !== part)
    const end = part.at + part.text.length
    if (end > text.length) text = text.slice(0, part.at) + part.text
    if (part.done && end === text.length) done = true
  }
  const texts = [...live.texts.filter((value) => value !== known), { ...current, text, done, early: early.slice(-maxEarly) }]
  return { ...live, texts: texts.sort((a, b) => a.run - b.run).slice(-maxTexts) }
}

/** True when a text waits for a lost part. */
export function hasLiveGap(live: LiveChat | undefined): boolean {
  return live?.texts.some((value) => value.early.length > 0) ?? false
}

/** The transcript with the live texts: a message the database lacks goes last; a finished live text is the final one. */
export function mergeLive(messages: TranscriptMessage[], live: LiveChat | undefined, running: boolean): TranscriptMessage[] {
  if (!live?.texts.length) return messages
  const result = [...messages]
  live.texts.forEach((value, order) => {
    const index = result.findIndex((message) => message.id === value.message)
    const row = result[index]
    if (!row) {
      if (value.text) result.push({ id: value.message, role: 'assistant', text: value.text, truncated: false, full: false })
      return
    }
    // Without its last packet a text is only trusted while it can still grow and continues what the database has.
    const grows = running && order === live.texts.length - 1 && value.text.length > row.text.length && (!row.full || value.text.startsWith(row.text))
    if (value.done || grows) result[index] = { ...row, text: value.text, truncated: false }
  })
  return result
}

/** Forgets live texts once `rows`, read from the database, replace them. */
export function settleLive(live: LiveChat, rows: readonly WebMessage[], running: boolean): LiveChat {
  const stored = new Map(rows.map((row) => [row.id, row]))
  const texts = running
    ? live.texts.filter((value, order) => {
      const row = stored.get(value.message)
      if (!row) return true
      return value.done ? row.text !== value.text && row.truncated !== true : order === live.texts.length - 1
    })
    : live.texts.filter((value) => !stored.has(value.message))
  return texts.length === live.texts.length ? live : { ...live, texts }
}

/** Forgets every live text: its turn is over, so the database has all that was kept. */
export function clearLiveTexts(live: LiveChat): LiveChat {
  return live.texts.length ? { ...live, texts: [] } : live
}

/** The chat with the agent's current action, which the database gets only together with other changes. */
export function withLiveActivity(chat: RemoteChat, activity: LiveActivity | null | undefined): RemoteChat {
  if (!activity || !chat.running || activity.turn !== chat.turn) return chat
  return {
    ...chat, activity: activity.text || null,
    ...(chat.progress ? { progress: { ...chat.progress, activeTool: activity.tool || null } } : {}),
  }
}
