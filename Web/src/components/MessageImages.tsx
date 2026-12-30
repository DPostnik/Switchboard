import { useEffect, useMemo, useRef, useState, type PointerEvent, type WheelEvent } from 'react'
import { createPortal } from 'react-dom'
import { s } from '../i18n/strings'
import type { RemoteImage } from '../protocol/types'
import { Icon } from './Icon'

const extensions: Record<string, string> = { 'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp', 'image/gif': 'gif', 'image/avif': 'avif' }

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
/** `videoSrc` streams a video from a link instead of loading the original first; `renewVideoSrc` gets another link when it has expired. */
export type ShownImage = { image: RemoteImage; url: string; videoSrc?: string; renewVideoSrc?: () => Promise<string> }
type Shown = ShownImage

/** Converts host-delivered base64 previews into stable object URLs, revoking them on change or unmount. */
export function useMessageImageURLs(images?: RemoteImage[] | null, imageError?: boolean | null, limit = 16) {
  const list = (Array.isArray(images) ? images : []).slice(0, limit).filter((image) => image && typeof image.data === 'string')
  // The same bytes keep their object URLs when a poll delivers the message again.
  const signature = list.map((image) => `${image.id}:${image.mimeType}:${image.data.length}:${image.data.slice(-32)}:${(image.refs ?? []).join(',')}`).join('|')
  const latest = useMemo(() => list, [signature])
  const [items, setItems] = useState<Shown[] | null>(null)
  const [broken, setBroken] = useState<string[]>([])

  useEffect(() => {
    const next = latest.flatMap((image) => {
      const url = imageURL(image)
      return url ? [{ image, url }] : []
    })
    setItems(next)
    setBroken([])
    return () => next.forEach((item) => URL.revokeObjectURL(item.url))
  }, [latest])

  const shown = (items ?? []).filter((item) => !broken.includes(item.url))
  const failed = Boolean(imageError) || broken.length > 0 || (items !== null && items.length < latest.length)
  const fail = (url: string) => { setBroken((all) => (all.includes(url) ? all : [...all, url])) }
  return { shown, failed, fail, signature }
}

const previewName = (image: RemoteImage) => 'preview.' + (extensions[image.mimeType] ?? 'jpg')
const hasOriginal = (image: RemoteImage) => /^[a-f0-9]{64}\.(png|jpe?g|webp|mp4|m4v|mov|webm)$/.test(image.id)
const GRID_LIMIT = 6
const MAX_ZOOM = 8

/** `openURL` is the image in full size, when it is here. */
function ImageActions({ image, url, original, openURL = url }: Shown & { original?: Original; openURL?: string }) {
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
      {!image.video && (
        <>
          <a className="image-action" href={openURL} target="_blank" rel="noopener noreferrer" title={s('openImage')} aria-label={s('openImage')}>
            <Icon name="external" size={13} />
            <span>{s('open')}</span>
          </a>
          <a className="image-action" href={url} download={previewName(image)} title={s('downloadPreview')} aria-label={s('downloadPreview')}>
            <Icon name="download" size={13} />
            <span>{s('downloadPreview')}</span>
          </a>
        </>
      )}
      {original && hasOriginal(image) && (
        <button type="button" className="image-action primary" disabled={loading} onClick={() => void download()}>
          {loading ? <span className="spinner small" aria-hidden="true" /> : <Icon name="download" size={13} />}
          <span>{s(loading ? (image.video ? 'loadingVideo' : 'loadingImage') : 'downloadOriginal')}</span>
        </button>
      )}
      {error && <span className="message-note error" role="alert">{s(image.video ? 'videoFailed' : 'imageUnavailable')}</span>}
    </>
  )
}

/** A link that failed sooner than this did not expire. */
const minimumLinkAge = 45_000

/** Plays from a link with range requests. A long video outlives its link, so playback goes on from the same moment with a new one. */
function StreamedVideo({ image, url, videoSrc, renewVideoSrc }: Shown & { videoSrc: string }) {
  const [source, setSource] = useState({ src: videoSrc, time: 0, play: true, since: Date.now() })
  const [problem, setProblem] = useState<'videoFailed' | 'videoUnplayable' | null>(null)
  const closed = useRef(false)
  useEffect(() => {
    closed.current = false
    return () => { closed.current = true }
  }, [])

  const renew = async (time: number, play: boolean) => {
    if (!renewVideoSrc) return setProblem('videoFailed')
    try {
      const src = await renewVideoSrc()
      if (closed.current) return
      setSource({ src, time, play, since: Date.now() })
      setProblem(null)
    } catch {
      if (closed.current) return
      setSource((last) => ({ ...last, time, play }))
      setProblem('videoFailed')
    }
  }

  if (problem) {
    return (
      <div className="lightbox-status" role="alert">
        <span>{s(problem)}</span>
        {problem === 'videoFailed' && <button type="button" className="image-action" onClick={() => void renew(source.time, source.play)}>{s('tryAgain')}</button>}
      </div>
    )
  }
  return (
    <video src={source.src} poster={url || undefined} controls autoPlay={source.play} playsInline aria-label={image.name}
      onLoadedMetadata={(event) => { if (source.time > 0) event.currentTarget.currentTime = source.time }}
      onError={(event) => {
        const { currentTime, paused } = event.currentTarget
        if (Date.now() - source.since < minimumLinkAge) setProblem('videoUnplayable')
        else void renew(currentTime || source.time, !paused)
      }}
      ref={(player) => { if (player && document.activeElement?.matches('.lightbox')) player.focus() }} />
  )
}

/** The poster until the Mac delivers the video, then the player. */
function LightboxVideo({ image, url, original }: Shown & { original?: Original }) {
  const [src, setSrc] = useState<string | null>(null)
  const [problem, setProblem] = useState<'videoFailed' | 'videoUnplayable' | null>(null)
  const [attempt, setAttempt] = useState(0)
  const load = hasOriginal(image) ? original : undefined

  useEffect(() => {
    if (!load) return
    let closed = false
    let object: string | null = null
    setSrc(null)
    setProblem(null)
    load(image.id).then((blob) => {
      if (closed) return
      object = URL.createObjectURL(blob)
      setSrc(object)
    }).catch(() => { if (!closed) setProblem('videoFailed') })
    return () => {
      closed = true
      if (object) URL.revokeObjectURL(object)
    }
    // `load` changes with every render of the viewer; the ID names immutable bytes.
  }, [image.id, attempt, !load])

  if (src && !problem) {
    return (
      <video src={src} poster={url} controls autoPlay playsInline aria-label={image.name} onError={() => setProblem('videoUnplayable')}
        ref={(player) => { if (player && document.activeElement?.matches('.lightbox')) player.focus() }} />
    )
  }
  return (
    <>
      <img className="lightbox-poster" src={url} alt={image.name} draggable={false} />
      <div className="lightbox-status" role={problem ? 'alert' : 'status'}>
        {load && !problem && <span className="spinner small" aria-hidden="true" />}
        <span>{s(problem ?? (load ? 'loadingVideo' : 'videoNotSent'))}</span>
        {problem === 'videoFailed' && <button type="button" className="image-action" onClick={() => setAttempt(attempt + 1)}>{s('tryAgain')}</button>}
      </div>
    </>
  )
}

/** What a key does in the viewer; codes, not characters, so it works in every keyboard layout. */
export type LightboxAction = 'close' | 'previous' | 'next' | 'first' | 'last' | 'in' | 'out' | 'fit' | 'actual' | 'panLeft' | 'panRight' | 'panUp' | 'panDown'

export function lightboxKey(event: Pick<KeyboardEvent, 'code' | 'altKey' | 'ctrlKey' | 'metaKey' | 'shiftKey'>): LightboxAction | null {
  if (event.altKey || event.ctrlKey || event.metaKey) return null
  if (event.shiftKey) {
    switch (event.code) {
      case 'ArrowLeft': return 'panLeft'
      case 'ArrowRight': return 'panRight'
      case 'ArrowUp': return 'panUp'
      case 'ArrowDown': return 'panDown'
      case 'Equal': return 'in'
      default: return null
    }
  }
  switch (event.code) {
    case 'Escape': case 'Space': return 'close'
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
export function ImageLightbox({ items, index, onIndex, onClose, original, preferOriginal = false }: {
  items: Shown[]; index: number; onIndex: (index: number) => void; onClose: () => void; original?: Original
  /** Replaces each preview with the original as soon as the Mac delivers it. */
  preferOriginal?: boolean
}) {
  const [view, setView] = useState<View>(fitted)
  const [percent, setPercent] = useState<number | null>(null)
  const [dragging, setDragging] = useState(false)
  const dialog = useRef<HTMLDivElement>(null)
  const canvas = useRef<HTMLDivElement>(null)
  const picture = useRef<HTMLImageElement>(null)
  const strip = useRef<HTMLDivElement>(null)
  // An original crosses the network once per opened viewer, also when the user steps back to it or downloads it.
  const originals = useRef(new Map<string, Promise<Blob>>())
  /** Object URLs of the originals by image ID; null for one that this browser cannot show. */
  const [fullURLs, setFullURLs] = useState<Readonly<Record<string, string | null>>>({})
  const createdURLs = useRef(new Map<string, string>())
  const pointers = useRef(new Map<number, { x: number; y: number }>())
  const gesture = useRef<{ x: number; y: number; distance: number; view: View; pinched: boolean } | null>(null)
  const safeIndex = Math.min(Math.max(0, index), Math.max(0, items.length - 1))
  const current = items[safeIndex]
  const image = current?.image
  const url = current?.url ?? ''
  const title = image?.name || s('attachedPhoto')

  const cached = original && ((id: string) => {
    const known = originals.current.get(id)
    if (known) return known
    const loading = original(id)
    originals.current.set(id, loading)
    loading.catch(() => originals.current.delete(id))
    return loading
  })

  const fullID = preferOriginal && original && image && !image.video && hasOriginal(image) ? image.id : null
  const fullURL = (fullID && fullURLs[fullID]) || null
  useEffect(() => {
    if (!fullID || !cached || createdURLs.current.has(fullID)) return
    let stale = false
    cached(fullID).then((blob) => {
      if (stale) return
      const object = URL.createObjectURL(blob)
      createdURLs.current.set(fullID, object)
      setFullURLs((all) => ({ ...all, [fullID]: object }))
    }, () => {
      // The preview stays.
    })
    return () => { stale = true }
    // `original` changes with every render of the viewer; the ID names immutable bytes.
  }, [fullID])
  useEffect(() => {
    const created = createdURLs.current
    return () => {
      created.forEach((object) => URL.revokeObjectURL(object))
      created.clear()
    }
  }, [])

  /** Fitted scale 1 in percent of the actual size (one image pixel per CSS pixel). */
  const base = () => {
    const element = picture.current
    return element?.naturalWidth ? element.offsetWidth / element.naturalWidth : 1
  }
  const change = (next: View) => {
    if (image?.video) return
    const scale = Math.min(MAX_ZOOM, Math.max(1, next.scale))
    const element = picture.current, area = canvas.current
    const limit = (size = 0, room = 0) => Math.max(0, (size * scale - room) / 2)
    const maxX = limit(element?.offsetWidth, area?.clientWidth), maxY = limit(element?.offsetHeight, area?.clientHeight)
    setView({ scale, x: Math.min(maxX, Math.max(-maxX, next.x)), y: Math.min(maxY, Math.max(-maxY, next.y)) })
    setPercent(Math.round(base() * scale * 100))
  }
  const step = (delta: number) => {
    if (items.length <= 1) return
    onIndex((safeIndex + delta + items.length) % items.length)
  }
  const actual = () => change({ ...view, scale: 1 / base() })
  const panBy = (dx: number, dy: number) => {
    if (view.scale <= 1) return
    const area = canvas.current
    const stepX = (area?.clientWidth || 400) * 0.2
    const stepY = (area?.clientHeight || 400) * 0.2
    change({ ...view, x: view.x - dx * stepX, y: view.y - dy * stepY })
  }

  useEffect(() => {
    setView(fitted)
    setDragging(false)
    pointers.current.clear()
    gesture.current = null
    strip.current?.children[safeIndex]?.scrollIntoView?.({ block: 'nearest', inline: 'center' })
  }, [safeIndex])

  useEffect(() => {
    const before = document.activeElement as HTMLElement | null
    dialog.current?.focus()
    return () => before?.focus?.()
  }, [])

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Tab') {
        // Focus stays in the dialog.
        const controls = [...(dialog.current?.querySelectorAll<HTMLElement>('a[href], button:not(:disabled), video') ?? [])]
        const edge = event.shiftKey ? controls[0] : controls[controls.length - 1]
        if (controls.length && (document.activeElement === edge || !dialog.current?.contains(document.activeElement) || (event.shiftKey && document.activeElement === dialog.current))) {
          event.preventDefault()
          ;(event.shiftKey ? controls[controls.length - 1] : controls[0]).focus()
        }
        return
      }
      // Space activates a focused button/link rather than closing the viewer.
      if (event.code === 'Space' && document.activeElement && document.activeElement !== dialog.current && document.activeElement.matches('button, a[href]')) {
        return
      }
      // A focused player has its own keys: Space, seek and volume.
      if (event.code !== 'Escape' && document.activeElement?.tagName === 'VIDEO') return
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
        case 'panLeft': return panBy(-1, 0)
        case 'panRight': return panBy(1, 0)
        case 'panUp': return panBy(0, -1)
        case 'panDown': return panBy(0, 1)
      }
    }
    window.addEventListener('keydown', onKeyDown, true)
    return () => window.removeEventListener('keydown', onKeyDown, true)
  })

  if (!current || !image) return null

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
    if ((event.target as Element).closest('button, video, .lightbox-poster, .lightbox-status')) return
    pointers.current.set(event.pointerId, { x: event.clientX, y: event.clientY })
    canvas.current?.setPointerCapture?.(event.pointerId)
    if (view.scale > 1) setDragging(true)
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
    if (pointers.current.size === 0) setDragging(false)
    if (start && !start.pinched && start.view.scale === 1 && event.type === 'pointerup') {
      const x = event.clientX - start.x, y = event.clientY - start.y
      if (items.length > 1 && Math.abs(x) > 50 && Math.abs(x) > Math.abs(y) * 1.5) step(x < 0 ? 1 : -1)
      else if (Math.hypot(x, y) < 6 && !picture.current?.contains(document.elementFromPoint?.(event.clientX, event.clientY) ?? null)) onClose()
    }
    restart()
  }
  const onWheel = (event: WheelEvent) => {
    if (!event.ctrlKey && !event.metaKey) return
    event.preventDefault()
    const factor = event.deltaY < 0 ? 1.15 : 1 / 1.15
    change({ ...view, scale: view.scale * factor })
  }

  return (
    <div ref={dialog} className="lightbox" role="dialog" aria-modal="true" aria-label={title} tabIndex={-1}>
      <div className="lightbox-head">
        <span className="lightbox-title ellipsis" title={title}>{title}</span>
        {items.length > 1 && <span className="lightbox-count" aria-live="polite">{safeIndex + 1} / {items.length}</span>}
        <div className="lightbox-actions">
          {!image.video && <div className="lightbox-zoom">
            <button type="button" className="image-action" onClick={() => change({ ...view, scale: view.scale * 0.8 })} aria-label={s('zoomOut')} title={s('zoomOut') + ' (−)'}>−</button>
            <span className="lightbox-percent">{percent === null ? '' : percent + '%'}</span>
            <button type="button" className="image-action" onClick={() => change({ ...view, scale: view.scale * 1.25 })} aria-label={s('zoomIn')} title={s('zoomIn') + ' (+)'}>+</button>
            <button type="button" className="image-action" aria-pressed={view.scale === 1} onClick={() => change(fitted)} title={s('zoomFit') + ' (0)'}>{s('zoomFit')}</button>
            <button type="button" className="image-action" aria-pressed={view.scale > 1 && percent === 100} onClick={actual} aria-label={s('zoomActual')} title={s('zoomActual') + ' (1)'}>1:1</button>
          </div>}
          <ImageActions key={image.id || safeIndex} image={image} url={url} openURL={fullURL ?? url} original={image.video || preferOriginal ? cached : original} />
          <button type="button" className="icon-button" onClick={onClose} aria-label={s('close')} title={s('close') + ' (Esc)'}>
            <Icon name="close" size={16} />
          </button>
        </div>
      </div>
      <div ref={canvas} className={'lightbox-canvas' + (view.scale > 1 ? ' zoomed' : '') + (dragging ? ' dragging' : '')}
        onPointerDown={onPointerDown} onPointerMove={onPointerMove} onPointerUp={onPointerUp} onPointerCancel={onPointerUp}
        onWheel={onWheel}
        onDoubleClick={() => (view.scale > 1 ? change(fitted) : change({ ...view, scale: Math.max(2, 1 / base()) }))}>
        {image.video ? (current.videoSrc
          ? <StreamedVideo key={image.id} {...current} videoSrc={current.videoSrc} />
          : <LightboxVideo key={image.id} image={image} url={url} original={cached} />) : (
          <img ref={picture} src={fullURL ?? url} alt={title} draggable={false} onLoad={() => setPercent(Math.round(base() * view.scale * 100))}
            onError={() => { if (fullID && fullURL) setFullURLs((all) => ({ ...all, [fullID]: null })) }}
            style={{ transform: `translate(${view.x}px, ${view.y}px) scale(${view.scale})` }} />
        )}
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
            <button key={item.image.id || position} type="button" className={item.image.video ? 'is-video' : undefined} aria-current={position === safeIndex} aria-label={item.image.name || s('attachedPhoto')} onClick={() => onIndex(position)}>
              <img src={item.url} alt="" draggable={false} />
            </button>
          ))}
        </div>
      )}
    </div>
  )
}

export function MessageImages({ images, imageError, onLoad, original, hiddenIndices, onOpen, resolved }: {
  original?: Original
  images?: RemoteImage[] | null
  imageError?: boolean | null
  onLoad?: () => void
  /** Indices already rendered inline in the message's Markdown; omitted from the footer strip (matching macOS). */
  hiddenIndices?: Set<number>
  /** Opens the image at its index in `shown` in a parent-managed gallery lightbox. */
  onOpen?: (index: number) => void
  /** Optional pre-resolved object URLs from `useMessageImageURLs` to avoid creating duplicate blobs. */
  resolved?: { shown: Shown[]; failed: boolean; fail: (url: string) => void }
}) {
  const own = useMessageImageURLs(resolved ? null : images, resolved ? false : imageError)
  const shown = resolved ? resolved.shown : own.shown
  const failed = resolved ? resolved.failed : own.failed
  const failUrl = resolved ? resolved.fail : own.fail
  const [open, setOpen] = useState<number | null>(null)

  useEffect(() => {
    setOpen(null)
  }, [own.signature])

  const fail = (url: string) => { failUrl(url); setOpen(null) }
  const openAt = (index: number) => {
    if (onOpen) onOpen(index)
    else setOpen(index)
  }
  const footerItems = shown
    .map((item, index) => ({ item, index }))
    .filter(({ index }) => !hiddenIndices?.has(index))
  const visible = footerItems.length > GRID_LIMIT ? footerItems.slice(0, GRID_LIMIT) : footerItems

  return (
    <>
      {footerItems.length === 1 && (
        <figure className="message-image">
          <button type="button" className={'message-image-frame' + (footerItems[0].item.image.video ? ' is-video' : '')} onClick={() => openAt(footerItems[0].index)}
            aria-label={s(footerItems[0].item.image.video ? 'playVideo' : 'zoomImage')} title={s(footerItems[0].item.image.video ? 'playVideo' : 'zoomImage')}>
            <img src={footerItems[0].item.url} alt={footerItems[0].item.image.name || s('attachedPhoto')} onLoad={onLoad} onError={() => fail(footerItems[0].item.url)} />
          </button>
          <figcaption className="message-image-bar">
            <span className="message-image-name ellipsis" title={footerItems[0].item.image.name}>{footerItems[0].item.image.name || s('attachedPhoto')}</span>
            <span className="message-image-actions"><ImageActions {...footerItems[0].item} original={original} /></span>
          </figcaption>
        </figure>
      )}
      {footerItems.length > 1 && (
        <div className="message-gallery" role="group" aria-label={s('images') + ': ' + footerItems.length}>
          {visible.map(({ item, index }, position) => {
            const hidden = position === visible.length - 1 ? footerItems.length - visible.length : 0
            return (
              <button key={item.url} type="button" className={item.image.video ? 'is-video' : undefined} onClick={() => openAt(index)} aria-label={(item.image.name || s('attachedPhoto')) + (hidden ? ` +${hidden + 1}` : '')} title={s(item.image.video ? 'playVideo' : 'zoomImage')}>
                <img src={item.url} alt="" onLoad={onLoad} onError={() => fail(item.url)} />
                {hidden > 0 && <span className="message-gallery-more" aria-hidden="true">+{hidden + 1}</span>}
              </button>
            )
          })}
        </div>
      )}
      {failed && <p className="message-note error" role="status">{s('imageUnavailable')}</p>}
      {/* A message is a containing block of its own (`content-visibility`), so a fixed viewer inside it would not cover the window. */}
      {!onOpen && open !== null && shown[open] && createPortal(
        <ImageLightbox items={shown} index={open} onIndex={setOpen} onClose={() => setOpen(null)} original={original} />, document.body)}
    </>
  )
}
