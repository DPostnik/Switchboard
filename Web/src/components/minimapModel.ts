import type { TranscriptMessage } from '../protocol/messages'

export const MINIMAP_MAX_TICKS = 60
export const MINIMAP_SLOT_HEIGHT_PX = 10
export const MINIMAP_VERTICAL_PADDING_PX = 8
export const MINIMAP_MIN_CONTAINER_WIDTH_PX = 820

export interface MinimapEntry {
  id: string
  isUser: boolean
  speaker: string
  preview: string
  /** All rendered message IDs covered by this entry (e.g. consecutive assistant messages in one turn). */
  messageIDs: readonly string[]
  ordinal: number
}

export interface MinimapTick {
  index: number
  targetID: string
  isUser: boolean
  isBucketed: boolean
  speaker: string
  preview: string
  messageIDs: readonly string[]
  entryStart: number
  entryEnd: number
}

export interface VisibleTickRange {
  start: number
  end: number
}

/** How much more code is read, once a code block fills the preview, to look for prose behind it. */
const FENCE_SCAN_LINES = 64
const FENCE_SCAN_CHARS = 4096

/** Strips Markdown block markers and collapses whitespace into a compact single-line preview; reads only the lines it shows. */
export function formatMinimapPreview(raw: string, limit = 96): string {
  let prose = ''
  let codeFallback = ''
  let inFence = false
  let fenceLines = 0
  let fenceChars = 0
  const append = (text: string, line: string) =>
    text.length > limit ? text : (text ? text + ' ' : '') + line.replace(/\s+/g, ' ')
  for (let start = 0; start < raw.length && prose.length <= limit; ) {
    const newline = raw.indexOf('\n', start)
    const end = newline < 0 ? raw.length : newline
    if (inFence && codeFallback.length > limit) {
      fenceLines += 1
      fenceChars += end - start + 1
      if (fenceLines > FENCE_SCAN_LINES || fenceChars > FENCE_SCAN_CHARS) break
    }
    let line = raw.slice(start, end).trim()
    start = end + 1
    if (line.startsWith('```')) {
      inFence = !inFence
      continue
    }
    if (!line) continue
    if (inFence) {
      codeFallback = append(codeFallback, line)
      continue
    }
    line = line.replace(/^[#>\s]+/, '').replace(/^[-*+]\s+/, '').trim()
    if (line) prose = append(prose, line)
  }
  const collapsed = prose || codeFallback
  if (collapsed.length <= limit) return collapsed
  return collapsed.slice(0, Math.max(1, limit - 1)).trimEnd() + '…'
}

/**
 * Builds navigable entries from Web transcript messages:
 * - Each user message is one entry.
 * - Each contiguous run of assistant messages collapses into one assistant entry
 *   targeting the final non-empty assistant reply in that run.
 */
export function buildMinimapEntries(
  messages: readonly Pick<TranscriptMessage, 'id' | 'role' | 'text'>[],
  labels: { user: string; assistant: string },
): MinimapEntry[] {
  const result: MinimapEntry[] = []
  let runIDs: string[] = []
  let target: Pick<TranscriptMessage, 'id' | 'role' | 'text'> | null = null

  const flushRun = () => {
    if (runIDs.length > 0 && target) {
      result.push({
        id: target.id,
        isUser: false,
        speaker: labels.assistant,
        preview: formatMinimapPreview(target.text),
        messageIDs: runIDs,
        ordinal: result.length + 1,
      })
    }
    runIDs = []
    target = null
  }

  for (const message of messages) {
    if (message.role === 'user') {
      flushRun()
      result.push({
        id: message.id,
        isUser: true,
        speaker: labels.user,
        preview: formatMinimapPreview(message.text),
        messageIDs: [message.id],
        ordinal: result.length + 1,
      })
      continue
    }
    runIDs.push(message.id)
    if (message.text.trim() !== '' || target === null) {
      target = message
    }
  }
  flushRun()
  return result
}

/** Computes how many ticks fit inside the available vertical height, capped at `MINIMAP_MAX_TICKS`. */
export function maxTicksForHeight(availableHeight: number): number {
  const usable = availableHeight - 2 * MINIMAP_VERTICAL_PADDING_PX
  if (usable < MINIMAP_SLOT_HEIGHT_PX * 2) return 0
  return Math.min(MINIMAP_MAX_TICKS, Math.floor(usable / MINIMAP_SLOT_HEIGHT_PX))
}

/** Maps navigable entries into at most `maxTicks` ticks; returns empty when fewer than 2 entries exist. */
export function buildMinimapTicks(entries: readonly MinimapEntry[], maxTicks = MINIMAP_MAX_TICKS): MinimapTick[] {
  if (entries.length < 2 || maxTicks < 2) return []
  if (entries.length <= maxTicks) {
    return entries.map((entry, index) => ({
      index,
      targetID: entry.id,
      isUser: entry.isUser,
      isBucketed: false,
      speaker: entry.speaker,
      preview: entry.preview,
      messageIDs: entry.messageIDs,
      entryStart: index,
      entryEnd: index,
    }))
  }

  const count = entries.length
  const ticks: MinimapTick[] = []
  for (let bucket = 0; bucket < maxTicks; bucket += 1) {
    const start = Math.floor((bucket * count) / maxTicks)
    const end = Math.floor(((bucket + 1) * count) / maxTicks)
    if (start >= end) continue
    const slice = entries.slice(start, end)
    const representative =
      bucket === maxTicks - 1
        ? slice[slice.length - 1]!
        : (slice.find((entry) => entry.isUser) ?? slice[0]!)
    const messageIDs: string[] = []
    for (const entry of slice) {
      for (const id of entry.messageIDs) messageIDs.push(id)
    }
    ticks.push({
      index: ticks.length,
      targetID: representative.id,
      isUser: representative.isUser,
      isBucketed: true,
      speaker: representative.speaker,
      preview: representative.preview,
      messageIDs,
      entryStart: start,
      entryEnd: end - 1,
    })
  }
  return ticks
}

/** Finds the inclusive tick range whose message IDs intersect `visibleIDs`. */
export function computeVisibleTickRange(
  ticks: readonly MinimapTick[],
  visibleIDs: ReadonlySet<string>,
): VisibleTickRange | null {
  if (ticks.length === 0 || visibleIDs.size === 0) return null
  let start = -1
  let end = -1
  for (let i = 0; i < ticks.length; i += 1) {
    if (ticks[i]!.messageIDs.some((id) => visibleIDs.has(id))) {
      if (start === -1) start = i
      end = i
    }
  }
  return start === -1 ? null : { start, end }
}

/** Geometry fallback for initial mount or environments without IntersectionObserver. */
export function computeVisibleTickRangeByGeometry(
  ticks: readonly MinimapTick[],
  scroller: HTMLElement,
): VisibleTickRange | null {
  if (ticks.length === 0) return null
  const scrollerRect = scroller.getBoundingClientRect()
  const topEdge = scrollerRect.top
  const bottomEdge = scrollerRect.bottom
  const visible = new Set<string>()
  const nodes = scroller.querySelectorAll<HTMLElement>('[data-message-id]')
  for (const node of nodes) {
    const id = node.dataset.messageId
    if (!id) continue
    const rect = node.getBoundingClientRect()
    if (rect.height === 0 && scrollerRect.height === 0) continue
    if (rect.bottom > topEdge && rect.top < bottomEdge) {
      visible.add(id)
    }
  }
  return computeVisibleTickRange(ticks, visible)
}

/** Maps a pointer clientY coordinate inside the tick list to a tick index. */
export function tickIndexFromClientY(
  clientY: number,
  listTop: number,
  slotHeight: number,
  count: number,
  clamp: boolean,
): number | null {
  if (count <= 0 || slotHeight <= 0) return null
  const raw = Math.floor((clientY - listTop) / slotHeight)
  if (clamp) return Math.min(Math.max(raw, 0), count - 1)
  if (raw < 0 || raw >= count) return null
  return raw
}

/** Counter label for a tick's preview pill (`3 / 12` or `12–14 / 120`). */
export function formatMinimapCounter(tick: MinimapTick, totalEntries: number): string {
  const start = tick.entryStart + 1
  const end = tick.entryEnd + 1
  return start === end ? `${start} / ${totalEntries}` : `${start}–${end} / ${totalEntries}`
}
