import type { TranscriptMessage } from '../protocol/messages'

export const BOTTOM_THRESHOLD_PX = 80
export const UNREAD_TOP_OFFSET_PX = 16

/** True when the scroll container is within the bottom follow threshold. */
export function isNearBottom(scrollHeight: number, scrollTop: number, clientHeight: number): boolean {
  return scrollHeight - scrollTop - clientHeight < BOTTOM_THRESHOLD_PX
}

/**
 * Whether the transcript keeps following its end after the reader moved it from `previousTop` to `scrollTop`.
 * Near the bottom a move up already means reading: following would pull the reader back on the next update.
 * At the very bottom a smaller `scrollTop` only means that the content became shorter.
 */
export function followsBottom(previousTop: number | null, scrollHeight: number, scrollTop: number, clientHeight: number): boolean {
  if (!isNearBottom(scrollHeight, scrollTop, clientHeight)) return false
  const movedUp = previousTop !== null && scrollTop < previousTop
  return !movedUp || scrollHeight - scrollTop - clientHeight <= 2
}

/**
 * Returns the ID of the first message in the latest unread assistant reply block
 * (all trailing non-user messages after the last user message), or `null` when
 * the chat is not unread or ends with a user message.
 */
export function findUnreadAnchorMessageID(
  messages: readonly Pick<TranscriptMessage, 'id' | 'role'>[],
  unread: boolean,
): string | null {
  if (!unread || messages.length === 0) return null
  let index = messages.length - 1
  if (messages[index]!.role === 'user') return null
  while (index > 0 && messages[index - 1]!.role !== 'user') {
    index -= 1
  }
  return messages[index]!.id
}

export interface OpenScrollMetrics {
  scrollHeight: number
  clientHeight: number
  /** Content-space distance from the top of the scroll container to the unread anchor, or null. */
  anchorTop: number | null
}

/**
 * Computes the target `scrollTop` when opening or hydrating a chat:
 * - If an unread anchor exists and scrolling to the bottom would hide its top above the viewport,
 *   land at `anchorTop - UNREAD_TOP_OFFSET_PX`.
 * - Otherwise, land at the bottom (`maxScrollTop`).
 */
export function computeOpenScrollTop(metrics: OpenScrollMetrics): { top: number; mode: 'unread' | 'bottom' } {
  const maxScrollTop = Math.max(0, metrics.scrollHeight - metrics.clientHeight)
  if (metrics.anchorTop !== null) {
    const unreadTop = Math.max(0, Math.min(maxScrollTop, metrics.anchorTop - UNREAD_TOP_OFFSET_PX))
    if (unreadTop < maxScrollTop) {
      return { top: unreadTop, mode: 'unread' }
    }
  }
  return { top: maxScrollTop, mode: 'bottom' }
}

/** What can hold the reading position: messages, and the turn details between them, which grow when they are opened. */
const anchorSelector = '[data-message-id], [data-turn-anchor]'
const anchorID = (node: HTMLElement) => node.dataset.messageId ?? node.dataset.turnAnchor

/** Finds a rendered message article, or turn details, inside `container` by its ID attribute. */
export function findMessageElement(container: HTMLElement, id: string): HTMLElement | null {
  if (typeof CSS !== 'undefined' && typeof CSS.escape === 'function') {
    return container.querySelector<HTMLElement>(`[data-message-id="${CSS.escape(id)}"], [data-turn-anchor="${CSS.escape(id)}"]`)
  }
  for (const node of container.querySelectorAll<HTMLElement>(anchorSelector)) {
    if (anchorID(node) === id) return node
  }
  return null
}

/** Measures `anchor`'s content-space top offset inside `scroller`. */
export function measureAnchorTop(scroller: HTMLElement, anchor: HTMLElement): number {
  const scrollerRect = scroller.getBoundingClientRect()
  const anchorRect = anchor.getBoundingClientRect()
  if (scrollerRect.height === 0 && anchorRect.top === 0 && scrollerRect.top === 0 && anchor.offsetTop > 0) {
    return anchor.offsetTop
  }
  return anchorRect.top - scrollerRect.top + scroller.scrollTop
}

export interface ViewportScrollAnchor {
  id: string
  /** Content-space distance from the top of the scroll container to the anchor's top edge. */
  contentTop: number
}

/** True when `node` has a laid-out box, so its rect can anchor scroll position. */
export function hasMeasuredLayout(node: HTMLElement): boolean {
  const rect = node.getBoundingClientRect()
  return rect.height > 0 || rect.width > 0
}

/**
 * Captures the first message intersecting or below the top edge of `scroller`
 * (falling back to the last measured message when scrolled past all messages) so prepended
 * history or layout growth above can be compensated without disturbing user scrolling.
 */
export function captureViewportAnchor(scroller: HTMLElement): ViewportScrollAnchor | null {
  const nodes = scroller.querySelectorAll<HTMLElement>(anchorSelector)
  if (nodes.length === 0) return null
  const scrollerTop = scroller.getBoundingClientRect().top
  let chosen: HTMLElement | null = null
  let lastMeasured: HTMLElement | null = null
  for (const node of nodes) {
    const rect = node.getBoundingClientRect()
    if (rect.height <= 0 && rect.width <= 0) continue
    lastMeasured = node
    if (rect.bottom > scrollerTop) {
      chosen = node
      break
    }
  }
  const target = chosen ?? lastMeasured
  const id = target && anchorID(target)
  if (!target || !id) return null
  return { id, contentTop: measureAnchorTop(scroller, target) }
}

/**
 * Computes the `scrollTop` adjustment needed to keep a viewport anchor visually
 * stationary when content above it is prepended or changes height.
 */
export function computeAnchoredScrollTop(
  currentScrollTop: number,
  scrollHeight: number,
  clientHeight: number,
  previousContentTop: number,
  currentContentTop: number,
): number | null {
  const delta = currentContentTop - previousContentTop
  if (Math.abs(delta) <= 0.5) return null
  const maxScrollTop = Math.max(0, scrollHeight - clientHeight)
  const nextTop = Math.max(0, Math.min(maxScrollTop, currentScrollTop + delta))
  return Math.abs(nextTop - currentScrollTop) <= 0.5 ? null : nextTop
}
