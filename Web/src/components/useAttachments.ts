import { useCallback, useEffect, useRef, useState, type ClipboardEvent } from 'react'
import {
  acceptAttribute,
  isOriginalImageFile,
  maxPhotoCount,
  routeIncomingFiles,
  validateOriginalFile,
  type AttachmentErrorKey,
} from '../protocol/attachments'
import type { AttachmentUpload } from '../protocol/attachment'
import { encodePastedText, largePasteBytes, pastedTextName } from '../protocol/pastedText'
import { isPhotoDrag, photoDropFiles, readPhotoDrop, transferFiles } from '../protocol/photoDrop'
import { preparePhoto } from '../protocol/photos'
import type { RemotePhoto } from '../protocol/types'

export interface DraftPhoto {
  photo: RemotePhoto
  /** Retained in memory so the user can toggle between compressed photo and uncompressed original in one click. */
  file?: File
  name: string
  originalEligible: boolean
}

/** A large paste, sent inside the message text. */
export interface DraftPastedText {
  name: string
  bytes: number
  /** The encoded block; null for the moment its digest takes, while sending waits. */
  block: string | null
}

interface DraftBundle {
  photos: DraftPhoto[]
  original: File | null
  texts: DraftPastedText[]
}

const attachmentDrafts = new Map<string, DraftBundle>()

function readBundle(key: string): DraftBundle {
  return attachmentDrafts.get(key) ?? { photos: [], original: null, texts: [] }
}

/** What waits with the draft of a key; kept for the page only. */
export function attachedToDraft(key: string): { photos: number; texts: number } {
  const bundle = readBundle(key)
  return { photos: bundle.photos.length, texts: bundle.texts.length }
}

/** Follows the numbers of the photos, so that the text can name them. */
export interface PhotoNumbers {
  added: (numbers: number[]) => void
  removed: (number: number) => void
}

export interface AttachmentCapabilities {
  canPhotos: boolean
  canOriginal: boolean
  /** The original may be of any type (`attachmentVersion` 2). */
  canAnyFile?: boolean
}

/** Unified attachment state for Composer and NewChatForm: compressed photos + single chunked original file. */
export function useAttachments(key: string, capabilities: AttachmentCapabilities, isBlocked: () => boolean, numbers?: PhotoNumbers) {
  const { canPhotos, canOriginal } = capabilities
  const canAnyFile = canOriginal && capabilities.canAnyFile === true
  const enabled = canPhotos || canOriginal

  const [state, setState] = useState<{ key: string; bundle: DraftBundle }>(() => ({ key, bundle: readBundle(key) }))
  const bundle = state.key === key ? state.bundle : readBundle(key)
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState<AttachmentErrorKey | null>(null)
  const [dragging, setDragging] = useState(false)
  const [percent, setPercent] = useState<number | null>(null)

  const dragDepth = useRef(0)
  const fileDragActive = useRef(false)
  const busy = useRef(false)
  const picker = useRef<HTMLInputElement>(null)
  const isBlockedRef = useRef(isBlocked)
  isBlockedRef.current = isBlocked
  const numbersRef = useRef(numbers)
  numbersRef.current = numbers

  // A callback captured before a chat switch still writes its own chat's draft, but not the view of the new chat.
  const keyRef = useRef(key)
  keyRef.current = key

  const writeBundle = useCallback((next: DraftBundle) => {
    if (next.photos.length === 0 && !next.original && next.texts.length === 0) attachmentDrafts.delete(key)
    else attachmentDrafts.set(key, next)
    if (keyRef.current === key) setState({ key, bundle: next })
  }, [key])

  useEffect(() => {
    setError(null)
    setPercent(null)
  }, [key])

  const addFiles = useCallback(async (source: File[] | (() => Promise<File[]>)) => {
    if (!enabled || busy.current || isBlockedRef.current()) return
    busy.current = true
    // The numbers belong to the text of this key, also when another chat opens meanwhile.
    const photoNumbers = numbersRef.current
    setLoading(true)
    setError(null)
    try {
      const files = typeof source === 'function' ? await source() : source
      if (!files.length) throw new Error('empty')
      const current = readBundle(key)
      const routed = routeIncomingFiles(files, {
        canPhotos,
        canOriginal,
        canAnyFile,
        existingPhotoCount: current.photos.length,
      })
      if (routed.error) {
        setError(routed.error)
        return
      }
      const addedPhotos: DraftPhoto[] = []
      for (const file of routed.toPhotos) {
        const photo = await preparePhoto(file)
        addedPhotos.push({
          photo,
          file,
          name: file.name || 'photo.jpg',
          originalEligible: canOriginal && isOriginalImageFile(file) && validateOriginalFile(file, canAnyFile) === null,
        })
      }
      const nextOriginal = routed.toOriginal ?? current.original
      if (routed.toOriginal) setPercent(null)
      // Read again: a pasted text may have changed while the photos were prepared.
      writeBundle({ ...readBundle(key), photos: [...current.photos, ...addedPhotos], original: nextOriginal })
      if (addedPhotos.length) photoNumbers?.added(addedPhotos.map((_, index) => current.photos.length + index + 1))
    } catch {
      setError(typeof source === 'function' ? 'photoDropHelp' : 'photoError')
    } finally {
      busy.current = false
      setLoading(false)
    }
  }, [key, enabled, canPhotos, canOriginal, canAnyFile, writeBundle])

  const removePhoto = useCallback((id: string) => {
    const current = readBundle(key)
    const index = current.photos.findIndex((item) => item.photo.id === id)
    if (index < 0) return
    writeBundle({ ...current, photos: current.photos.filter((item) => item.photo.id !== id) })
    numbersRef.current?.removed(index + 1)
    setError(null)
  }, [key, writeBundle])

  const removeOriginal = useCallback(() => {
    const current = readBundle(key)
    writeBundle({ ...current, original: null })
    setPercent(null)
    setError(null)
  }, [key, writeBundle])

  const addPastedText = useCallback((bytes: Uint8Array<ArrayBuffer>) => {
    const current = readBundle(key)
    const name = pastedTextName(current.texts.map((item) => item.name))
    writeBundle({ ...current, texts: [...current.texts, { name, bytes: bytes.length, block: null }] })
    setError(null)
    void encodePastedText(name, bytes).then((block) => {
      const latest = readBundle(key)
      writeBundle({ ...latest, texts: latest.texts.map((item) => (item.name === name ? { ...item, block } : item)) })
    })
  }, [key, writeBundle])

  const removePastedText = useCallback((name: string) => {
    const current = readBundle(key)
    writeBundle({ ...current, texts: current.texts.filter((item) => item.name !== name) })
  }, [key, writeBundle])

  /** Switches a draft photo into uncompressed original upload mode (if supported by the project). */
  const promotePhotoToOriginal = useCallback((id: string) => {
    if (!canOriginal || busy.current || isBlockedRef.current()) return
    const current = readBundle(key)
    const item = current.photos.find((entry) => entry.photo.id === id)
    if (!item?.file || !item.originalEligible) return
    const problem = validateOriginalFile(item.file, canAnyFile)
    if (problem) {
      setError(problem)
      return
    }
    setPercent(null)
    setError(null)
    writeBundle({
      ...current,
      photos: current.photos.filter((entry) => entry.photo.id !== id),
      original: item.file,
    })
    numbersRef.current?.removed(current.photos.indexOf(item) + 1)
  }, [key, canOriginal, canAnyFile, writeBundle])

  /** Switches an original image back to a fast compressed photo when photo attachments are enabled. */
  const demoteOriginalToPhoto = useCallback(async () => {
    if (!canPhotos || busy.current || isBlockedRef.current()) return
    const current = readBundle(key)
    const file = current.original
    if (!file || !isOriginalImageFile(file)) return
    if (current.photos.length >= maxPhotoCount) {
      setError('photoError')
      return
    }
    busy.current = true
    const photoNumbers = numbersRef.current
    setLoading(true)
    setError(null)
    try {
      const photo = await preparePhoto(file)
      setPercent(null)
      writeBundle({
        ...readBundle(key),
        photos: [
          ...current.photos,
          { photo, file, name: file.name, originalEligible: canOriginal && validateOriginalFile(file, canAnyFile) === null },
        ],
        original: null,
      })
      photoNumbers?.added([current.photos.length + 1])
    } catch {
      setError('photoError')
    } finally {
      busy.current = false
      setLoading(false)
    }
  }, [key, canPhotos, canOriginal, canAnyFile, writeBundle])

  const dropTarget = useRef({ enabled, addFiles })
  dropTarget.current = { enabled, addFiles }

  // File drops must not navigate the tab. Only the active writable chat accepts them.
  useEffect(() => {
    const isFiles = (event: DragEvent) => isPhotoDrag(event.dataTransfer) || fileDragActive.current
    const accepts = (event: DragEvent) =>
      event.target instanceof Element
      && Boolean(event.target.closest('.chat'))
      && dropTarget.current.enabled
      && !isBlockedRef.current()
      && !busy.current

    const enter = (event: DragEvent) => {
      if (!isFiles(event)) return
      event.preventDefault()
      fileDragActive.current = true
      dragDepth.current++
      if (accepts(event)) setDragging(true)
    }
    const over = (event: DragEvent) => {
      if (!isFiles(event)) return
      event.preventDefault()
      if (event.dataTransfer) event.dataTransfer.dropEffect = accepts(event) ? 'copy' : 'none'
      setDragging(accepts(event))
    }
    const leave = (event: DragEvent) => {
      if (!isFiles(event)) return
      dragDepth.current = Math.max(0, dragDepth.current - 1)
      if (!dragDepth.current) {
        fileDragActive.current = false
        setDragging(false)
      }
    }
    const drop = (event: DragEvent) => {
      if (!isFiles(event)) return
      event.preventDefault()
      event.stopPropagation()
      fileDragActive.current = false
      dragDepth.current = 0
      setDragging(false)
      if (accepts(event) && event.dataTransfer) {
        const payload = readPhotoDrop(event.dataTransfer)
        void dropTarget.current.addFiles(() => photoDropFiles(payload))
      }
    }
    const end = () => {
      fileDragActive.current = false
      dragDepth.current = 0
      setDragging(false)
    }
    window.addEventListener('dragenter', enter, true)
    window.addEventListener('dragover', over, true)
    window.addEventListener('dragleave', leave, true)
    window.addEventListener('drop', drop, true)
    window.addEventListener('dragend', end)
    window.addEventListener('blur', end)
    return () => {
      window.removeEventListener('dragenter', enter, true)
      window.removeEventListener('dragover', over, true)
      window.removeEventListener('dragleave', leave, true)
      window.removeEventListener('drop', drop, true)
      window.removeEventListener('dragend', end)
      window.removeEventListener('blur', end)
    }
  }, [])

  const onPaste = useCallback((event: ClipboardEvent<HTMLTextAreaElement>) => {
    const files = transferFiles(event.clipboardData)
    if (!files.length) {
      if (Array.from(event.clipboardData.types).includes('Files')) {
        event.preventDefault()
        setError('photoDropHelp')
        return
      }
      // Needs no attachment support: the text travels inside the message.
      const bytes = isBlockedRef.current() ? null : largePasteBytes(event.clipboardData.getData('text/plain'))
      if (bytes) {
        event.preventDefault()
        addPastedText(bytes)
      }
      return
    }
    event.preventDefault()
    if (enabled) void addFiles(files)
  }, [enabled, addFiles, addPastedText])

  const clearError = useCallback(() => setError(null), [])

  const clearSent = (sentPhotos: RemotePhoto[], sentOriginal: File | null, sentTexts: readonly DraftPastedText[]) => {
    const current = readBundle(key)
    const sentIds = new Set(sentPhotos.map((photo) => photo.id))
    const remainingPhotos = current.photos.filter((item) => !sentIds.has(item.photo.id))
    const remainingOriginal = current.original === sentOriginal ? null : current.original
    if (remainingOriginal === null && keyRef.current === key) setPercent(null)
    writeBundle({ photos: remainingPhotos, original: remainingOriginal, texts: current.texts.filter((item) => !sentTexts.includes(item)) })
  }

  const upload: AttachmentUpload | undefined = canOriginal && bundle.original
    ? { file: bundle.original, anyFile: canAnyFile, progress: (fraction: number) => { if (keyRef.current === key) setPercent(Math.round(fraction * 100)) } }
    : undefined

  const photos = bundle.photos.map((item) => item.photo)
  const canPickMore = enabled && (canOriginal || bundle.photos.length < maxPhotoCount)

  return {
    draftPhotos: bundle.photos,
    photos,
    original: bundle.original,
    pastedTexts: bundle.texts,
    pastedBlocks: bundle.texts.flatMap((item) => item.block ?? []),
    percent,
    upload,
    loading: loading || bundle.texts.some((item) => item.block === null),
    error,
    clearError,
    dragging,
    picker,
    accept: acceptAttribute(canPhotos, canOriginal, canAnyFile),
    enabled,
    canPickMore,
    canPhotos,
    canOriginal,
    hasAttachments: bundle.photos.length > 0 || Boolean(bundle.original) || bundle.texts.length > 0,
    addFiles,
    removePhoto,
    removeOriginal,
    removePastedText,
    promotePhotoToOriginal,
    demoteOriginalToPhoto,
    onPaste,
    clearSent,
  }
}

export type AttachmentsState = ReturnType<typeof useAttachments>
