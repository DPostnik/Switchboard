import { utf8Length } from './commands'
import { isImageFile } from './photos'

export const maxOriginalBytes = 128 * 1024 * 1024
export const maxPhotoInputBytes = 40 * 1024 * 1024
export const maxPhotoCount = 4

const audioExtensions = new Set(['aac', 'm4a', 'mp3'])
const originalImageExtensions = new Set(['jpg', 'jpeg', 'png', 'webp'])

export type AttachmentErrorKey =
  | 'photoError'
  | 'photoDropHelp'
  | 'originalTooLarge'
  | 'originalNameTooLong'
  | 'oneOriginalOnly'
  | 'audioUnsupported'
  | 'unsupportedFile'
  | 'unsupportedImageOnly'

function extensionOf(name: string): string {
  const dot = name.lastIndexOf('.')
  return dot >= 0 ? name.slice(dot + 1).toLowerCase() : ''
}

export function isOriginalAudioFile(file: Pick<File, 'name' | 'type'>): boolean {
  return audioExtensions.has(extensionOf(file.name))
}

export function isOriginalImageFile(file: Pick<File, 'name' | 'type'>): boolean {
  return originalImageExtensions.has(extensionOf(file.name))
}

export function isSupportedOriginalFile(file: Pick<File, 'name' | 'type'>): boolean {
  return isOriginalAudioFile(file) || isOriginalImageFile(file)
}

/** Client-side preflight matching `uploadAttachment` bounds before queuing. */
export function validateOriginalFile(file: Pick<File, 'name' | 'type' | 'size'>): AttachmentErrorKey | null {
  if (!isSupportedOriginalFile(file)) return 'unsupportedFile'
  if (file.size <= 0 || file.size > maxOriginalBytes) return 'originalTooLarge'
  if (utf8Length(file.name) > 255) return 'originalNameTooLong'
  return null
}

export function acceptAttribute(canPhotos: boolean, canOriginal: boolean): string {
  if (canPhotos && canOriginal) return 'image/*,.aac,.m4a,.mp3'
  if (canPhotos) return 'image/*'
  if (canOriginal) return '.aac,.m4a,.mp3,.jpg,.jpeg,.png,.webp'
  return ''
}

export interface RouteOptions {
  canPhotos: boolean
  canOriginal: boolean
  existingPhotoCount: number
}

export interface RouteResult {
  toPhotos: File[]
  toOriginal: File | null
  error: AttachmentErrorKey | null
}

/** Routes picked, pasted or dropped files into fast compressed photos vs chunked original upload. */
export function routeIncomingFiles(files: readonly File[], options: RouteOptions): RouteResult {
  const { canPhotos, canOriginal, existingPhotoCount } = options
  const toPhotos: File[] = []
  let toOriginal: File | null = null

  for (const file of files) {
    if (isOriginalAudioFile(file)) {
      if (!canOriginal) return { toPhotos: [], toOriginal: null, error: 'audioUnsupported' }
      const problem = validateOriginalFile(file)
      if (problem) return { toPhotos: [], toOriginal: null, error: problem }
      if (toOriginal) return { toPhotos: [], toOriginal: null, error: 'oneOriginalOnly' }
      toOriginal = file
      continue
    }

    if (isImageFile(file)) {
      const needsOriginal = !canPhotos || (file.size > maxPhotoInputBytes && canOriginal && isOriginalImageFile(file))
      if (needsOriginal) {
        if (!canOriginal) return { toPhotos: [], toOriginal: null, error: 'photoError' }
        const problem = validateOriginalFile(file)
        if (problem) return { toPhotos: [], toOriginal: null, error: problem }
        if (toOriginal) return { toPhotos: [], toOriginal: null, error: 'oneOriginalOnly' }
        toOriginal = file
      } else {
        toPhotos.push(file)
      }
      continue
    }

    return { toPhotos: [], toOriginal: null, error: canOriginal ? 'unsupportedFile' : 'unsupportedImageOnly' }
  }

  if (existingPhotoCount + toPhotos.length > maxPhotoCount) {
    return { toPhotos: [], toOriginal: null, error: 'photoError' }
  }

  return { toPhotos, toOriginal, error: null }
}

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return '0 B'
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(bytes < 10 * 1024 ? 1 : 0)} KB`
  return `${(bytes / (1024 * 1024)).toFixed(bytes < 10 * 1024 * 1024 ? 1 : 0)} MB`
}
