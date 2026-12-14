import { useEffect, useState } from 'react'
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

function ImagePreview({ image, onLoad, original }: { original?: (id: string) => Promise<Blob>; image: RemoteImage; onLoad?: () => void }) {
  const [url, setURL] = useState<string | null>(null)
  const [loadingOriginal, setLoadingOriginal] = useState(false)
  const [originalError, setOriginalError] = useState(false)
  const [loaded, setLoaded] = useState(false)
  const [failed, setFailed] = useState(false)
  const [expanded, setExpanded] = useState(false)

  useEffect(() => {
    const value = imageURL(image)
    setURL(value)
    setLoaded(false)
    setFailed(value === null)
    setExpanded(false)
    return () => { if (value) URL.revokeObjectURL(value) }
  }, [image.data, image.mimeType])

  useEffect(() => {
    if (!expanded) return
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return
      event.preventDefault()
      event.stopPropagation()
      setExpanded(false)
    }
    window.addEventListener('keydown', onKeyDown, true)
    return () => window.removeEventListener('keydown', onKeyDown, true)
  }, [expanded])

  if (failed) return <p className="message-note error" role="status">{s('imageUnavailable')}</p>

  const canOriginal = Boolean(original && /^[a-f0-9]{64}\.(png|jpe?g|webp)$/.test(image.id))
  const previewDownload = 'preview.' + (extensions[image.mimeType] ?? 'jpg')
  const downloadOriginal = async () => {
    if (!original || loadingOriginal) return
    setLoadingOriginal(true)
    setOriginalError(false)
    try {
      const object = URL.createObjectURL(await original(image.id))
      const link = document.createElement('a')
      link.href = object
      link.download = image.name
      link.click()
      setTimeout(() => URL.revokeObjectURL(object), 60_000)
    } catch {
      setOriginalError(true)
    } finally {
      setLoadingOriginal(false)
    }
  }

  return (
    <figure className="message-image">
      {!loaded && <p className="message-note" role="status">{s('loadingImage')}</p>}
      {url && (
        <>
          <button
            type="button"
            className="message-image-frame"
            onClick={() => loaded && setExpanded(true)}
            aria-label={s('zoomImage')}
            title={s('zoomImage')}
          >
            <img src={url} alt={image.name || s('attachedPhoto')} onLoad={() => { setLoaded(true); onLoad?.() }} onError={() => setFailed(true)} />
          </button>
          {loaded && (
            <figcaption className="message-image-bar">
              <span className="message-image-name ellipsis" title={image.name}>{image.name || s('attachedPhoto')}</span>
              <span className="message-image-actions">
                <a className="image-action" href={url} target="_blank" rel="noopener noreferrer" title={s('openImage')}>
                  <Icon name="external" size={13} />
                  <span>{s('open')}</span>
                </a>
                <a className="image-action" href={url} download={previewDownload}>
                  <Icon name="download" size={13} />
                  <span>{s('downloadPreview')}</span>
                </a>
                {canOriginal && (
                  <button type="button" className="image-action primary" disabled={loadingOriginal} onClick={() => void downloadOriginal()}>
                    {loadingOriginal ? <span className="spinner small" aria-hidden="true" /> : <Icon name="download" size={13} />}
                    <span>{s(loadingOriginal ? 'loadingImage' : 'downloadOriginal')}</span>
                  </button>
                )}
              </span>
            </figcaption>
          )}
          {originalError && <p className="message-note error" role="alert">{s('imageUnavailable')}</p>}
          {expanded && (
            <div className="lightbox" role="dialog" aria-modal="true" aria-label={image.name || s('attachedPhoto')} onClick={() => setExpanded(false)}>
              <div className="lightbox-panel" onClick={(event) => event.stopPropagation()}>
                <div className="lightbox-head">
                  <span className="lightbox-title ellipsis">{image.name || s('attachedPhoto')}</span>
                  <div className="lightbox-actions">
                    <a className="image-action" href={url} target="_blank" rel="noopener noreferrer" title={s('openImage')}>
                      <Icon name="external" size={13} />
                      <span>{s('open')}</span>
                    </a>
                    <a className="image-action" href={url} download={previewDownload}>
                      <Icon name="download" size={13} />
                      <span>{s('downloadPreview')}</span>
                    </a>
                    {canOriginal && (
                      <button type="button" className="image-action primary" disabled={loadingOriginal} onClick={() => void downloadOriginal()}>
                        {loadingOriginal ? <span className="spinner small" aria-hidden="true" /> : <Icon name="download" size={13} />}
                        <span>{s(loadingOriginal ? 'loadingImage' : 'downloadOriginal')}</span>
                      </button>
                    )}
                    <button type="button" className="icon-button" onClick={() => setExpanded(false)} aria-label={s('close')} title={s('close')}>
                      <Icon name="close" size={16} />
                    </button>
                  </div>
                </div>
                <div className="lightbox-body">
                  <img src={url} alt={image.name || s('attachedPhoto')} />
                </div>
              </div>
            </div>
          )}
        </>
      )}
    </figure>
  )
}

export function MessageImages({ images, imageError, onLoad, original }: { original?: (id: string) => Promise<Blob>; images?: RemoteImage[] | null; imageError?: boolean | null; onLoad?: () => void }) {
  return (
    <>
      {Array.isArray(images) && images.slice(0, 16).filter((image) => image && typeof image.data === 'string').map((image, index) => (
        <ImagePreview key={image.id || index} image={image} original={original} onLoad={onLoad} />
      ))}
      {imageError && <p className="message-note error" role="status">{s('imageUnavailable')}</p>}
    </>
  )
}
