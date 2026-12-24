import { memo, useCallback, useEffect, useMemo, useRef, useState, type PointerEvent, type RefObject } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import type { TranscriptMessage } from '../protocol/messages'
import {
  MINIMAP_MIN_CONTAINER_WIDTH_PX,
  MINIMAP_SLOT_HEIGHT_PX,
  MINIMAP_VERTICAL_PADDING_PX,
  buildMinimapEntries,
  buildMinimapTicks,
  computeVisibleTickRange,
  computeVisibleTickRangeByGeometry,
  formatMinimapCounter,
  maxTicksForHeight,
  tickIndexFromClientY,
  type MinimapTick,
  type VisibleTickRange,
} from './minimapModel'

interface Props {
  scrollerRef: RefObject<HTMLDivElement | null>
  messages: readonly TranscriptMessage[]
  author: string
  lang: string
  onJump: (messageID: string, instant: boolean) => void
}

function sameRange(a: VisibleTickRange | null, b: VisibleTickRange | null): boolean {
  if (a === b) return true
  if (!a || !b) return false
  return a.start === b.start && a.end === b.end
}

function areMinimapPropsEqual(prev: Props, next: Props): boolean {
  if (
    prev.scrollerRef !== next.scrollerRef ||
    prev.author !== next.author ||
    prev.lang !== next.lang ||
    prev.onJump !== next.onJump
  ) {
    return false
  }
  if (prev.messages === next.messages) return true
  const n = prev.messages.length
  if (n !== next.messages.length) return false
  for (let i = 0; i < n; i += 1) {
    const a = prev.messages[i]!
    const b = next.messages[i]!
    if (a.id !== b.id || a.role !== b.role) return false
    if (a.text !== b.text) {
      // Once a streaming message's first 160 chars are stable, its 96-char preview cannot change, unless they open
      // a code block: prose behind it replaces the code in the preview.
      const head = a.text.slice(0, 160)
      if (head.length < 160 || head !== b.text.slice(0, 160) || head.includes('```')) return false
    }
  }
  return true
}

/**
 * Vertical tick-mark mini-navigation bar floating along the transcript's left edge on desktop viewports.
 * Visible messages render darker; hovering previews the message; clicking or dragging jumps to it.
 */
export const ChatMinimap = memo(function ChatMinimap({ scrollerRef, messages, author, lang, onJump }: Props) {
  const listRef = useRef<HTMLDivElement>(null)
  const visibleIDsRef = useRef<Set<string>>(new Set())
  const draggingRef = useRef(false)
  const lastDragIndexRef = useRef<number | null>(null)
  const [viewport, setViewport] = useState<{ width: number; height: number }>({ width: 0, height: 640 })
  const [visibleRange, setVisibleRange] = useState<VisibleTickRange | null>(null)
  const [hoveredIndex, setHoveredIndex] = useState<number | null>(null)

  const entries = useMemo(
    () => buildMinimapEntries(messages, { user: s('you'), assistant: author || s('agent') }),
    [messages, author, lang],
  )
  const maxTicks = useMemo(
    () => maxTicksForHeight(Math.max(160, viewport.height - 100)),
    [viewport.height],
  )
  const ticks = useMemo(() => buildMinimapTicks(entries, maxTicks), [entries, maxTicks])
  const ticksRef = useRef(ticks)
  ticksRef.current = ticks
  const messageIDsKey = useMemo(() => messages.map((m) => m.id).join('\0'), [messages])
  const hasRoom = viewport.width === 0 || viewport.width >= MINIMAP_MIN_CONTAINER_WIDTH_PX
  const shown = hasRoom && ticks.length >= 2

  const updateRangeFromIDs = useCallback((nextTicks: readonly MinimapTick[]) => {
    const next = computeVisibleTickRange(nextTicks, visibleIDsRef.current)
    setVisibleRange((current) => (sameRange(current, next) ? current : next))
  }, [])

  // Track scroller dimensions so long chats cap ticks cleanly and narrow viewports hide the bar.
  useEffect(() => {
    const scroller = scrollerRef.current
    if (!scroller) return
    const readSize = () => {
      const width = scroller.clientWidth
      const height = scroller.clientHeight
      setViewport((prev) => (prev.width === width && prev.height === height ? prev : { width, height }))
    }
    readSize()
    if (typeof ResizeObserver === 'undefined') return
    const observer = new ResizeObserver(readSize)
    observer.observe(scroller)
    return () => observer.disconnect()
  }, [scrollerRef])

  // Observe visible message nodes with IntersectionObserver for near-zero scroll-time overhead.
  useEffect(() => {
    const scroller = scrollerRef.current
    if (!scroller || !shown) {
      visibleIDsRef.current.clear()
      setVisibleRange(null)
      return
    }
    visibleIDsRef.current.clear()
    const nodes = [...scroller.querySelectorAll<HTMLElement>('[data-message-id]')]

    const syncGeometry = () => {
      const next = computeVisibleTickRangeByGeometry(ticksRef.current, scroller)
      if (next) setVisibleRange((current) => (sameRange(current, next) ? current : next))
    }

    if (typeof IntersectionObserver === 'undefined') {
      syncGeometry()
      let raf: number | null = null
      const onScroll = () => {
        if (raf !== null) return
        raf = requestAnimationFrame(() => {
          raf = null
          syncGeometry()
        })
      }
      scroller.addEventListener('scroll', onScroll, { passive: true })
      return () => {
        scroller.removeEventListener('scroll', onScroll)
        if (raf !== null) cancelAnimationFrame(raf)
      }
    }

    const observer = new IntersectionObserver(
      (observerEntries) => {
        for (const entry of observerEntries) {
          const id = (entry.target as HTMLElement).dataset.messageId
          if (!id) continue
          if (entry.isIntersecting) visibleIDsRef.current.add(id)
          else visibleIDsRef.current.delete(id)
        }
        updateRangeFromIDs(ticksRef.current)
      },
      { root: scroller, threshold: 0 },
    )
    for (const node of nodes) observer.observe(node)
    // Immediate geometry sync before the first async IntersectionObserver delivery.
    syncGeometry()
    return () => observer.disconnect()
  }, [scrollerRef, shown, messageIDsKey, maxTicks, updateRangeFromIDs])

  useEffect(() => {
    if (hoveredIndex !== null && hoveredIndex >= ticks.length) {
      setHoveredIndex(null)
    }
  }, [hoveredIndex, ticks.length])

  if (!shown) return null

  const indexForClientY = (clientY: number, clamp: boolean): number | null => {
    const list = listRef.current
    if (!list) return null
    const rect = list.getBoundingClientRect()
    return tickIndexFromClientY(
      clientY,
      rect.top + MINIMAP_VERTICAL_PADDING_PX,
      MINIMAP_SLOT_HEIGHT_PX,
      ticks.length,
      clamp,
    )
  }

  const onPointerDown = (event: PointerEvent<HTMLDivElement>) => {
    if (event.button !== 0) return
    const index = indexForClientY(event.clientY, true)
    if (index === null) return
    draggingRef.current = true
    lastDragIndexRef.current = index
    setHoveredIndex(index)
    try {
      event.currentTarget.setPointerCapture(event.pointerId)
    } catch {
      // Synthetic events in tests may not have an active pointer ID.
    }
    onJump(ticks[index]!.targetID, false)
  }

  const onPointerMove = (event: PointerEvent<HTMLDivElement>) => {
    if (!draggingRef.current) return
    const index = indexForClientY(event.clientY, true)
    if (index === null) return
    setHoveredIndex(index)
    if (index !== lastDragIndexRef.current) {
      lastDragIndexRef.current = index
      onJump(ticks[index]!.targetID, true)
    }
  }

  const endDrag = (event: PointerEvent<HTMLDivElement>) => {
    if (!draggingRef.current) return
    draggingRef.current = false
    lastDragIndexRef.current = null
    try {
      if (event.currentTarget.hasPointerCapture(event.pointerId)) {
        event.currentTarget.releasePointerCapture(event.pointerId)
      }
    } catch {
      // Ignore release errors when pointer capture was not acquired.
    }
    // `mouseleave` is ignored during a drag, so a drag that ends outside hides the preview here.
    const rect = event.currentTarget.closest('nav')?.getBoundingClientRect()
    const inside = rect && event.clientX >= rect.left && event.clientX <= rect.right
      && event.clientY >= rect.top && event.clientY <= rect.bottom
    if (event.type === 'pointercancel' || !inside) setHoveredIndex(null)
  }

  const hoveredTick = hoveredIndex !== null ? ticks[hoveredIndex] ?? null : null
  const previewTop = hoveredIndex !== null
    ? MINIMAP_VERTICAL_PADDING_PX + (hoveredIndex + 0.5) * MINIMAP_SLOT_HEIGHT_PX
    : 0

  return (
    <nav
      className="chat-minimap"
      aria-label={s('messageNavigation')}
      onMouseLeave={() => {
        if (!draggingRef.current) setHoveredIndex(null)
      }}
    >
      <div
        ref={listRef}
        className="minimap-ticks"
        onPointerDown={onPointerDown}
        onPointerMove={onPointerMove}
        onPointerUp={endDrag}
        onPointerCancel={endDrag}
      >
        {ticks.map((tick) => {
          const isVisible = visibleRange !== null && tick.index >= visibleRange.start && tick.index <= visibleRange.end
          const isHovered = hoveredIndex === tick.index
          const start = tick.entryStart + 1
          const end = tick.entryEnd + 1
          const pos = start === end
            ? t(`Сообщение ${start} из ${entries.length}`, `Message ${start} of ${entries.length}`)
            : t(`Сообщения ${start}–${end} из ${entries.length}`, `Messages ${start}–${end} of ${entries.length}`)
          const label = `${pos} · ${tick.speaker}: ${tick.preview || s('imageMessagePreview')}`
          return (
            <button
              key={tick.index}
              type="button"
              className={
                'minimap-tick'
                + (tick.isBucketed ? ' bucketed' : tick.isUser ? ' user' : ' assistant')
                + (isVisible ? ' visible' : '')
                + (isHovered ? ' hovered' : '')
              }
              data-tick-index={tick.index}
              data-target-id={tick.targetID}
              aria-label={label}
              aria-current={isVisible ? 'true' : undefined}
              onMouseEnter={() => {
                if (!draggingRef.current) setHoveredIndex(tick.index)
              }}
              onFocus={() => setHoveredIndex(tick.index)}
              onBlur={() => {
                if (!draggingRef.current) setHoveredIndex(null)
              }}
              onClick={(event) => {
                // Pointer click already jumped on pointerDown; keyboard activation (detail === 0) jumps here.
                if (event.detail === 0) onJump(tick.targetID, false)
              }}
            >
              <span className="minimap-tick-bar" aria-hidden="true" />
            </button>
          )
        })}
      </div>
      {hoveredTick && (
        <div
          className="minimap-preview"
          role="tooltip"
          style={{ top: `${previewTop}px` }}
        >
          <div className="minimap-preview-head">
            {hoveredTick.speaker} · {formatMinimapCounter(hoveredTick, entries.length)}
          </div>
          <div className="minimap-preview-body">
            {hoveredTick.preview || s('imageMessagePreview')}
          </div>
        </div>
      )}
    </nav>
  )
}, areMinimapPropsEqual)
