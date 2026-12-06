import { useEffect, useState } from 'react'
import { s } from '../i18n/strings'
import type { RemoteImage } from '../protocol/types'

const extensions: Record<string, string> = { 'image/jpeg': 'jpg', 'image/png': 'png', 'image/webp': 'webp', 'image/gif': 'gif' }

/** Only host-delivered raster bytes are displayed. Agent Markdown cannot load arbitrary URLs. */
function imageURL(image: RemoteImage): string | null {
  if (!image || !['image/jpeg', 'image/png', 'image/webp', 'image/gif'].includes(image.mimeType)
    || typeof image.data !== 'string' || image.data.length > 300_000
    || !/^[A-Za-z0-9+/]+={0,2}$/.test(image.data)) return null
  try {
    const bytes = Uint8Array.from(atob(image.data), char => char.charCodeAt(0))
    return URL.createObjectURL(new Blob([bytes], { type: image.mimeType }))
  } catch { return null }
}

function ImagePreview({ image, onLoad, original }: { original?: (id: string) => Promise<Blob>; image: RemoteImage; onLoad?: () => void }) {
  const [url, setURL] = useState<string | null>(null)
  const [loadingOriginal, setLoadingOriginal] = useState(false)
  const [originalError, setOriginalError] = useState(false)
  const [loaded, setLoaded] = useState(false)
  const [failed, setFailed] = useState(false)
  useEffect(() => {
    const value = imageURL(image)
    setURL(value)
    setLoaded(false)
    setFailed(value === null)
    return () => { if (value) URL.revokeObjectURL(value) }
  }, [image.data, image.mimeType])
  if (failed) return <p className="message-note error" role="status">{s('imageUnavailable')}</p>
  return <figure className="message-image">
    {!loaded && <p className="message-note" role="status">{s('loadingImage')}</p>}
    {url && <>
      <a href={url} target="_blank" rel="noopener noreferrer" aria-label={s('openImage')}>
        <img src={url} alt={image.name || s('attachedPhoto')} onLoad={() => { setLoaded(true); onLoad?.() }} onError={() => setFailed(true)} />
      </a>
      {original && /^[a-f0-9]{64}\.(png|jpe?g|webp)$/.test(image.id) && <button type="button" disabled={loadingOriginal} onClick={async () => {
        setLoadingOriginal(true); setOriginalError(false)
        try {
          const object = URL.createObjectURL(await original(image.id))
          const link = document.createElement('a')
          link.href = object; link.download = image.name; link.click()
          setTimeout(() => URL.revokeObjectURL(object), 60_000)
        } catch { setOriginalError(true) } finally { setLoadingOriginal(false) }
      }}>{s(loadingOriginal ? 'loadingImage' : 'downloadOriginal')}</button>}
      {originalError && <p role="alert">{s('imageUnavailable')}</p>}
      {loaded && <figcaption><a href={url} download={'preview.' + (extensions[image.mimeType] ?? 'jpg')}>{s('downloadPreview')}</a></figcaption>}
    </>}
  </figure>
}

export function MessageImages({ images, imageError, onLoad, original }: { original?: (id: string) => Promise<Blob>; images?: RemoteImage[] | null; imageError?: boolean | null; onLoad?: () => void }) {
  return <>
    {Array.isArray(images) && images.slice(0, 16).filter(image => image && typeof image.data === 'string').map((image, index) => <ImagePreview key={image.id || index} image={image} original={original} onLoad={onLoad} />)}
    {imageError && <p className="message-note error" role="status">{s('imageUnavailable')}</p>}
  </>
}
