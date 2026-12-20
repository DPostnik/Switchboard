import type { TranscriptMessage } from '../protocol/messages'

export const BOTTOM_THRESHOLD_PX = 80
export const UNREAD_TOP_OFFSET_PX = 16

/** True when the scroll container is within the bottom follow threshold. */
export function isNearBottom(scrollHeight: number, scrollTop: number, clientHeight: number): boolean {
  return scrollHeight - scrollTop - clientHeight < BOTTOM_THRESHOLD_PX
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

/** Finds a rendered message article inside `container` by its `data-message-id` attribute. */
export function findMessageElement(container: HTMLElement, id: string): HTMLElement | null {
  if (typeof CSS !== 'undefined' && typeof CSS.escape === 'function') {
    return container.querySelector<HTMLElement>(`[data-message-id="${CSS.escape(id)}"]`)
  }
  for (const node of container.querySelectorAll<HTMLElement>('[data-message-id]')) {
    if (node.dataset.messageId === id) return node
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
