import { memo, useEffect, useState } from 'react'
import { language } from '../i18n'
import { s } from '../i18n/strings'
import { formatBytes, isOriginalAudioFile, isOriginalImageFile } from '../protocol/attachments'
import { imageMarker } from '../protocol/inlineImages'
import { Icon } from './Icon'
import type { AttachmentsState, DraftPhoto } from './useAttachments'

/** Attachment strip rendered inside the composer card above the text area, mirroring ComposerAttachmentsBar on Mac.
 *  `onInsertPhoto` puts the marker of photo N into the text at the caret. */
export function AttachmentBar({ attachments, disabled, onInsertPhoto }: { attachments: AttachmentsState; disabled: boolean; onInsertPhoto: (number: number) => void }) {
  const { draftPhotos, original, pastedTexts, percent, canPhotos, canOriginal } = attachments
  if (draftPhotos.length === 0 && !original && pastedTexts.length === 0) return null

  return (
    <div className="attachment-bar" role="region" aria-label={s('attachFiles')}>
      {draftPhotos.map((item, index) => (
        <PhotoTile
          key={item.photo.id}
          item={item}
          index={index + 1}
          canPromote={canOriginal && item.originalEligible}
          disabled={disabled || attachments.loading}
          onInsert={onInsertPhoto}
          onPromote={attachments.promotePhotoToOriginal}
          onRemove={attachments.removePhoto}
          lang={language()}
        />
      ))}
      {original && (
        <OriginalTile
          file={original}
          percent={percent}
          canDemote={canPhotos && isOriginalImageFile(original)}
          disabled={disabled || attachments.loading}
          onDemote={attachments.demoteOriginalToPhoto}
          onRemove={attachments.removeOriginal}
          lang={language()}
        />
      )}
      {pastedTexts.map((item, index) => (
        <div key={item.name} className="attachment-file" title={item.name}>
          <span className="attachment-file-icon" aria-hidden="true">
            <Icon name="document" size={16} />
          </span>
          <div className="attachment-file-meta">
            <span className="attachment-file-name ellipsis">{s('pastedText')} {index + 1}</span>
            <span className="attachment-file-size">{formatBytes(item.bytes)}</span>
          </div>
          <button
            type="button"
            className="icon-button small attachment-file-remove"
            disabled={disabled}
            onClick={() => attachments.removePastedText(item.name)}
            aria-label={`${s('removePastedText')} ${index + 1}`}
            title={s('removePastedText')}
          >
            <Icon name="close" size={12} />
          </button>
        </div>
      ))}
    </div>
  )
}

/** `lang` only re-renders the memoized tile when the interface language changes. */
const PhotoTile = memo(function PhotoTile({
  item,
  index,
  canPromote,
  disabled,
  onInsert,
  onPromote,
  onRemove,
}: {
  item: DraftPhoto
  index: number
  canPromote: boolean
  disabled: boolean
  onInsert: (number: number) => void
  onPromote: (id: string) => void
  onRemove: (id: string) => void
  lang: string
}) {
  const [url, setURL] = useState<string | null>(null)
  useEffect(() => {
    try {
      const bytes = Uint8Array.from(atob(item.photo.data), (char) => char.charCodeAt(0))
      const object = URL.createObjectURL(new Blob([bytes], { type: 'image/jpeg' }))
      setURL(object)
      return () => URL.revokeObjectURL(object)
    } catch {
      setURL(null)
      return undefined
    }
  }, [item.photo.data])
  const src = url ?? ('data:image/jpeg;base64,' + item.photo.data)
  return (
    <div className="attachment-photo">
      <a className="attachment-photo-link" href={src} target="_blank" rel="noopener noreferrer" title={item.name} aria-label={s('openImage')}>
        <img src={src} alt={item.name || s('attachedPhoto')} />
      </a>
      <button
        type="button"
        className="attachment-index"
        disabled={disabled}
        // Keeps the focus and the caret in the text field.
        onMouseDown={(event) => event.preventDefault()}
        onClick={() => onInsert(index)}
        title={s('insertPhotoMarker')}
        aria-label={`${s('insertPhotoMarker')}: ${imageMarker(index)}`}
      >
        {index}
      </button>
      {canPromote && (
        <button
          type="button"
          className="attachment-mode-toggle"
          disabled={disabled}
          onClick={() => onPromote(item.photo.id)}
          title={s('sendAsOriginal')}
          aria-label={s('sendAsOriginal')}
        >
          {s('originalBadge')}
        </button>
      )}
      <button
        type="button"
        className="attachment-remove"
        disabled={disabled}
        onClick={() => onRemove(item.photo.id)}
        aria-label={s('removePhoto')}
        title={s('removePhoto')}
      >
        <Icon name="close" size={10} />
      </button>
    </div>
  )
})

const OriginalTile = memo(function OriginalTile({
  file,
  percent,
  canDemote,
  disabled,
  onDemote,
  onRemove,
}: {
  file: File
  percent: number | null
  canDemote: boolean
  disabled: boolean
  onDemote: () => void
  onRemove: () => void
  lang: string
}) {
  const isImage = isOriginalImageFile(file)
  const [previewURL, setPreviewURL] = useState<string | null>(null)
  useEffect(() => {
    if (!isImage) {
      setPreviewURL(null)
      return
    }
    const url = URL.createObjectURL(file)
    setPreviewURL(url)
    return () => URL.revokeObjectURL(url)
  }, [file, isImage])

  if (isImage && previewURL) {
    return (
      <div className="attachment-photo is-original" title={`${file.name} · ${formatBytes(file.size)}`}>
        <a className="attachment-photo-link" href={previewURL} target="_blank" rel="noopener noreferrer" aria-label={s('openImage')}>
          <img src={previewURL} alt={file.name} />
        </a>
        {canDemote ? (
          <button
            type="button"
            className="attachment-mode-toggle active"
            disabled={disabled}
            onClick={onDemote}
            title={s('sendAsCompressed')}
            aria-label={s('sendAsCompressed')}
          >
            {s('originalBadge')}
          </button>
        ) : (
          <span className="attachment-mode-badge">{s('originalBadge')}</span>
        )}
        <button
          type="button"
          className="attachment-remove"
          disabled={disabled}
          onClick={onRemove}
          aria-label={s('removeOriginal')}
          title={s('removeOriginal')}
        >
          <Icon name="close" size={10} />
        </button>
        {percent !== null && (
          <div className="attachment-photo-progress" role="progressbar" aria-label={s('uploadProgress')} aria-valuenow={percent} aria-valuemin={0} aria-valuemax={100}>
            <div className="attachment-progress-fill" style={{ width: `${percent}%` }} />
          </div>
        )}
      </div>
    )
  }

  return (
    <div className="attachment-file" title={`${file.name} · ${formatBytes(file.size)}`}>
      <span className="attachment-file-icon" aria-hidden="true">
        <Icon name={isOriginalAudioFile(file) ? 'audio' : 'document'} size={16} />
      </span>
      <div className="attachment-file-meta">
        <span className="attachment-file-name ellipsis">{file.name}</span>
        <span className="attachment-file-size">
          {percent !== null ? `${percent}% · ${formatBytes(file.size)}` : formatBytes(file.size)}
        </span>
        {percent !== null && (
          <div className="attachment-progress" role="progressbar" aria-label={s('uploadProgress')} aria-valuenow={percent} aria-valuemin={0} aria-valuemax={100}>
            <div className="attachment-progress-fill" style={{ width: `${percent}%` }} />
          </div>
        )}
      </div>
      <button
        type="button"
        className="icon-button small attachment-file-remove"
        disabled={disabled}
        onClick={onRemove}
        aria-label={s('removeOriginal')}
        title={s('removeOriginal')}
      >
        <Icon name="close" size={12} />
      </button>
    </div>
  )
})
