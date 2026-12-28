import { useEffect, useMemo, useRef, useState, type PointerEvent } from 'react'
import { createPortal } from 'react-dom'
import { s } from '../i18n/strings'
import type { RemoteImage } from '../protocol/types'
import { Icon } from './Icon'

const extensions: Record<string, string> = { 'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp', 'image/gif': 'gif' }

/** Only host-delivered raster bytes are displayed. Agent Markdown cannot load arbitrary URLs. */
function imageURL(image: RemoteImage): string | null {
  if (!image || !['image/jpeg', 'image/png', 'image/webp', 'image/gif'].includes(image.mimeType)
    || typeof image.data !== 'string' || image.data.length > 300_000
    || !/^[A-Za-z0-9+/]+={0,2}$/.test(image.data)) return null
  try {
    const bytes = Uint8Array.from(atob(image.data), (char) => char.charCodeAt(0))
    return URL.createObjectURL(new Blob([bytes], { type: image.mimeType }))
  } catch {
    return null
  }
}

type Original = (id: string) => Promise<Blob>
type Shown = { image: RemoteImage; url: string }

const previewName = (image: RemoteImage) => 'preview.' + (extensions[image.mimeType] ?? 'jpg')
const hasOriginal = (image: RemoteImage) => /^[a-f0-9]{64}\.(png|jpe?g|webp)$/.test(image.id)
const GRID_LIMIT = 6
const MAX_ZOOM = 8

function ImageActions({ image, url, original }: Shown & { original?: Original }) {
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState(false)
  const download = async () => {
    if (!original || loading) return
    setLoading(true)
    setError(false)
    try {
      const object = URL.createObjectURL(await original(image.id))
      const link = document.createElement('a')
      link.href = object
      link.download = image.name
      link.click()
      setTimeout(() => URL.revokeObjectURL(object), 60_000)
    } catch {
      setError(true)
    } finally {
      setLoading(false)
    }
  }
  return (
    <>
      <a className="image-action" href={url} target="_blank" rel="noopener noreferrer" title={s('openImage')} aria-label={s('openImage')}>
        <Icon name="external" size={13} />
        <span>{s('open')}</span>
      </a>
      <a className="image-action" href={url} download={previewName(image)} title={s('downloadPreview')} aria-label={s('downloadPreview')}>
        <Icon name="download" size={13} />
        <span>{s('downloadPreview')}</span>
      </a>
      {original && hasOriginal(image) && (
        <button type="button" className="image-action primary" disabled={loading} onClick={() => void download()}>
          {loading ? <span className="spinner small" aria-hidden="true" /> : <Icon name="download" size={13} />}
          <span>{s(loading ? 'loadingImage' : 'downloadOriginal')}</span>
        </button>
      )}
      {error && <span className="message-note error" role="alert">{s('imageUnavailable')}</span>}
    </>
  )
}

/** What a key does in the viewer; codes, not characters, so it works in every keyboard layout. */
export function lightboxKey(event: Pick<KeyboardEvent, 'code' | 'altKey' | 'ctrlKey' | 'metaKey'>): 'close' | 'previous' | 'next' | 'first' | 'last' | 'in' | 'out' | 'fit' | 'actual' | null {
  if (event.altKey || event.ctrlKey || event.metaKey) return null
  switch (event.code) {
    case 'Escape': return 'close'
    case 'ArrowLeft': case 'ArrowUp': case 'PageUp': return 'previous'
    case 'ArrowRight': case 'ArrowDown': case 'PageDown': return 'next'
    case 'Home': return 'first'
    case 'End': return 'last'
    case 'Equal': case 'NumpadAdd': return 'in'
    case 'Minus': case 'NumpadSubtract': return 'out'
    case 'Digit0': case 'Numpad0': return 'fit'
    case 'Digit1': case 'Numpad1': return 'actual'
    default: return null
  }
}

type View = { scale: number; x: number; y: number }
const fitted: View = { scale: 1, x: 0, y: 0 }

/** Scale 1 is the image fitted to the canvas; `x` and `y` move its centre in CSS pixels. */
function Lightbox({ items, index, onIndex, onClose, original }: {
  items: Shown[]; index: number; onIndex: (index: number) => void; onClose: () => void; original?: Original
}) {
  const [view, setView] = useState<View>(fitted)
  const [percent, setPercent] = useState<number | null>(null)
  const dialog = useRef<HTMLDivElement>(null)
  const canvas = useRef<HTMLDivElement>(null)
  const picture = useRef<HTMLImageElement>(null)
  const strip = useRef<HTMLDivElement>(null)
  const pointers = useRef(new Map<number, { x: number; y: number }>())
  const gesture = useRef<{ x: number; y: number; distance: number; view: View; pinched: boolean } | null>(null)
  const { image, url } = items[index]
  const title = image.name || s('attachedPhoto')

  /** Fitted scale 1 in percent of the actual size (one image pixel per CSS pixel). */
  const base = () => {
    const element = picture.current
    return element?.naturalWidth ? element.offsetWidth / element.naturalWidth : 1
  }
  const change = (next: View) => {
    const scale = Math.min(MAX_ZOOM, Math.max(1, next.scale))
    const element = picture.current, area = canvas.current
    const limit = (size = 0, room = 0) => Math.max(0, (size * scale - room) / 2)
    const maxX = limit(element?.offsetWidth, area?.clientWidth), maxY = limit(element?.offsetHeight, area?.clientHeight)
    setView({ scale, x: Math.min(maxX, Math.max(-maxX, next.x)), y: Math.min(maxY, Math.max(-maxY, next.y)) })
    setPercent(Math.round(base() * scale * 100))
  }
  const step = (delta: number) => onIndex((index + delta + items.length) % items.length)
  const actual = () => change({ ...view, scale: 1 / base() })

  useEffect(() => {
    setView(fitted)
    pointers.current.clear()
    gesture.current = null
    strip.current?.children[index]?.scrollIntoView?.({ block: 'nearest', inline: 'center' })
  }, [index])

  useEffect(() => {
    const before = document.activeElement as HTMLElement | null
    dialog.current?.focus()
    return () => before?.focus?.()
  }, [])

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Tab') {
        // Focus stays in the dialog.
        const controls = [...(dialog.current?.querySelectorAll<HTMLElement>('a[href], button:not(:disabled)') ?? [])]
        const edge = event.shiftKey ? controls[0] : controls[controls.length - 1]
        if (controls.length && (document.activeElement === edge || !dialog.current?.contains(document.activeElement) || (event.shiftKey && document.activeElement === dialog.current))) {
          event.preventDefault()
          ;(event.shiftKey ? controls[controls.length - 1] : controls[0]).focus()
        }
        return
      }
      const action = lightboxKey(event)
      if (!action) return
      event.preventDefault()
      event.stopPropagation()
      switch (action) {
        case 'close': return onClose()
        case 'previous': return step(-1)
        case 'next': return step(1)
        case 'first': return onIndex(0)
        case 'last': return onIndex(items.length - 1)
        case 'in': return change({ ...view, scale: view.scale * 1.25 })
        case 'out': return change({ ...view, scale: view.scale * 0.8 })
        case 'fit': return change(fitted)
        case 'actual': return actual()
      }
    }
    window.addEventListener('keydown', onKeyDown, true)
    return () => window.removeEventListener('keydown', onKeyDown, true)
  })

  const measure = () => {
    const [a, b] = [...pointers.current.values()]
    return b ? { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2, distance: Math.hypot(a.x - b.x, a.y - b.y) } : { x: a.x, y: a.y, distance: 0 }
  }
  const restart = () => {
    gesture.current = pointers.current.size
      ? { ...measure(), view, pinched: pointers.current.size > 1 || (gesture.current?.pinched ?? false) }
      : null
  }
  const onPointerDown = (event: PointerEvent) => {
    if ((event.target as Element).closest('button')) return
    pointers.current.set(event.pointerId, { x: event.clientX, y: event.clientY })
    canvas.current?.setPointerCapture?.(event.pointerId)
    restart()
  }
  const onPointerMove = (event: PointerEvent) => {
    if (!pointers.current.has(event.pointerId) || !gesture.current) return
    pointers.current.set(event.pointerId, { x: event.clientX, y: event.clientY })
    const start = gesture.current, now = measure()
    if (start.distance > 0 && now.distance > 0) {
      change({ scale: start.view.scale * now.distance / start.distance, x: start.view.x + now.x - start.x, y: start.view.y + now.y - start.y })
    } else if (start.view.scale > 1) {
      change({ ...start.view, x: start.view.x + now.x - start.x, y: start.view.y + now.y - start.y })
    }
  }
  const onPointerUp = (event: PointerEvent) => {
    const start = gesture.current
    if (!pointers.current.delete(event.pointerId)) return
    if (start && !start.pinched && start.view.scale === 1 && event.type === 'pointerup') {
      const x = event.clientX - start.x, y = event.clientY - start.y
      if (items.length > 1 && Math.abs(x) > 50 && Math.abs(x) > Math.abs(y) * 1.5) step(x < 0 ? 1 : -1)
      else if (Math.hypot(x, y) < 6 && !picture.current?.contains(document.elementFromPoint?.(event.clientX, event.clientY) ?? null)) onClose()
    }
    restart()
  }

  return (
    <div ref={dialog} className="lightbox" role="dialog" aria-modal="true" aria-label={title} tabIndex={-1}>
      <div className="lightbox-head">
        <span className="lightbox-title ellipsis" title={title}>{title}</span>
        {items.length > 1 && <span className="lightbox-count" aria-live="polite">{index + 1} / {items.length}</span>}
        <div className="lightbox-actions">
          <div className="lightbox-zoom">
            <button type="button" className="image-action" onClick={() => change({ ...view, scale: view.scale * 0.8 })} aria-label={s('zoomOut')} title={s('zoomOut') + ' (−)'}>−</button>
            <span className="lightbox-percent">{percent === null ? '' : percent + '%'}</span>
            <button type="button" className="image-action" onClick={() => change({ ...view, scale: view.scale * 1.25 })} aria-label={s('zoomIn')} title={s('zoomIn') + ' (+)'}>+</button>
            <button type="button" className="image-action" aria-pressed={view.scale === 1} onClick={() => change(fitted)} title={s('zoomFit') + ' (0)'}>{s('zoomFit')}</button>
            <button type="button" className="image-action" onClick={actual} aria-label={s('zoomActual')} title={s('zoomActual') + ' (1)'}>1:1</button>
          </div>
          <ImageActions key={image.id || index} image={image} url={url} original={original} />
          <button type="button" className="icon-button" onClick={onClose} aria-label={s('close')} title={s('close') + ' (Esc)'}>
            <Icon name="close" size={16} />
          </button>
        </div>
      </div>
      <div ref={canvas} className={'lightbox-canvas' + (view.scale > 1 ? ' zoomed' : '')}
        onPointerDown={onPointerDown} onPointerMove={onPointerMove} onPointerUp={onPointerUp} onPointerCancel={onPointerUp}
        onDoubleClick={() => (view.scale > 1 ? change(fitted) : change({ ...view, scale: Math.max(2, 1 / base()) }))}>
        <img ref={picture} src={url} alt={title} draggable={false} onLoad={() => setPercent(Math.round(base() * 100))}
          style={{ transform: `translate(${view.x}px, ${view.y}px) scale(${view.scale})` }} />
        {items.length > 1 && (
          <>
            <button type="button" className="lightbox-arrow previous" onClick={() => step(-1)} aria-label={s('previousImage')} title={s('previousImage') + ' (←)'}><Icon name="chevronRight" size={20} /></button>
            <button type="button" className="lightbox-arrow next" onClick={() => step(1)} aria-label={s('nextImage')} title={s('nextImage') + ' (→)'}><Icon name="chevronRight" size={20} /></button>
          </>
        )}
      </div>
      {items.length > 1 && (
        <div ref={strip} className="lightbox-strip">
          {items.map((item, position) => (
            <button key={item.image.id || position} type="button" aria-current={position === index} aria-label={item.image.name || s('attachedPhoto')} onClick={() => onIndex(position)}>
              <img src={item.url} alt="" draggable={false} />
            </button>
          ))}
        </div>
      )}
    </div>
  )
}

export function MessageImages({ images, imageError, onLoad, original }: { original?: Original; images?: RemoteImage[] | null; imageError?: boolean | null; onLoad?: () => void }) {
  const list = (Array.isArray(images) ? images : []).slice(0, 16).filter((image) => image && typeof image.data === 'string')
  // The same bytes keep their object URLs when a poll delivers the message again.
  const signature = list.map((image) => `${image.id}:${image.mimeType}:${image.data.length}:${image.data.slice(-32)}`).join('|')
  const latest = useMemo(() => list, [signature])
  const [items, setItems] = useState<Shown[] | null>(null)
  const [broken, setBroken] = useState<string[]>([])
  const [open, setOpen] = useState<number | null>(null)

  useEffect(() => {
    const next = latest.flatMap((image) => {
      const url = imageURL(image)
      return url ? [{ image, url }] : []
    })
    setItems(next)
    setBroken([])
    setOpen(null)
    return () => next.forEach((item) => URL.revokeObjectURL(item.url))
  }, [latest])

  const shown = (items ?? []).filter((item) => !broken.includes(item.url))
  const failed = imageError || broken.length > 0 || (items !== null && items.length < latest.length)
  const fail = (url: string) => { setBroken((all) => [...all, url]); setOpen(null) }
  const visible = shown.length > GRID_LIMIT ? shown.slice(0, GRID_LIMIT) : shown

  return (
    <>
      {shown.length === 1 && (
        <figure className="message-image">
          <button type="button" className="message-image-frame" onClick={() => setOpen(0)} aria-label={s('zoomImage')} title={s('zoomImage')}>
            <img src={shown[0].url} alt={shown[0].image.name || s('attachedPhoto')} onLoad={onLoad} onError={() => fail(shown[0].url)} />
          </button>
          <figcaption className="message-image-bar">
            <span className="message-image-name ellipsis" title={shown[0].image.name}>{shown[0].image.name || s('attachedPhoto')}</span>
            <span className="message-image-actions"><ImageActions {...shown[0]} original={original} /></span>
          </figcaption>
        </figure>
      )}
      {shown.length > 1 && (
        <div className="message-gallery" role="group" aria-label={s('images') + ': ' + shown.length}>
          {visible.map((item, position) => {
            const hidden = position === visible.length - 1 ? shown.length - visible.length : 0
            return (
              <button key={item.url} type="button" onClick={() => setOpen(position)} aria-label={(item.image.name || s('attachedPhoto')) + (hidden ? ` +${hidden + 1}` : '')} title={s('zoomImage')}>
                <img src={item.url} alt="" onLoad={onLoad} onError={() => fail(item.url)} />
                {hidden > 0 && <span className="message-gallery-more" aria-hidden="true">+{hidden + 1}</span>}
              </button>
            )
          })}
        </div>
      )}
      {failed && <p className="message-note error" role="status">{s('imageUnavailable')}</p>}
      {/* A message is a containing block of its own (`content-visibility`), so a fixed viewer inside it would not cover the window. */}
      {open !== null && shown[open] && createPortal(
        <Lightbox items={shown} index={open} onIndex={setOpen} onClose={() => setOpen(null)} original={original} />, document.body)}
    </>
  )
}
