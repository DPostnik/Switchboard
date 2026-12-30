import { describe, expect, it } from 'vitest'
import {
  acceptAttribute,
  formatBytes,
  isOriginalAudioFile,
  isOriginalImageFile,
  maxOriginalBytes,
  maxPhotoInputBytes,
  routeIncomingFiles,
  validateOriginalFile,
} from './attachments'

function fakeFile(name: string, type: string, size = 1024): File {
  const file = new File(['x'], name, { type })
  Object.defineProperty(file, 'size', { value: size })
  return file
}

describe('attachments routing and validation', () => {
  it('computes the accept attribute from capabilities', () => {
    expect(acceptAttribute(true, true)).toBe('image/*,.aac,.m4a,.mp3')
    expect(acceptAttribute(true, false)).toBe('image/*')
    expect(acceptAttribute(false, true)).toBe('.aac,.m4a,.mp3,.jpg,.jpeg,.png,.webp')
    expect(acceptAttribute(false, false)).toBe('')
  })

  it('classifies original audio and image extensions', () => {
    expect(isOriginalAudioFile({ name: 'voice.M4A', type: '' })).toBe(true)
    expect(isOriginalAudioFile({ name: 'clip.mp3', type: 'audio/mpeg' })).toBe(true)
    expect(isOriginalAudioFile({ name: 'note.wav', type: 'audio/wav' })).toBe(false)
    expect(isOriginalImageFile({ name: 'photo.JPG', type: '' })).toBe(true)
    expect(isOriginalImageFile({ name: 'shot.webp', type: 'image/webp' })).toBe(true)
    expect(isOriginalImageFile({ name: 'anim.gif', type: 'image/gif' })).toBe(false)
  })

  it('validates original file size, extension and name length', () => {
    expect(validateOriginalFile(fakeFile('memo.m4a', 'audio/mp4', 1024))).toBeNull()
    expect(validateOriginalFile(fakeFile('empty.m4a', 'audio/mp4', 0))).toBe('originalTooLarge')
    expect(validateOriginalFile(fakeFile('huge.m4a', 'audio/mp4', maxOriginalBytes + 1))).toBe('originalTooLarge')
    expect(validateOriginalFile(fakeFile('a'.repeat(252) + '.mp3', 'audio/mpeg', 100))).toBe('originalNameTooLong')
    expect(validateOriginalFile(fakeFile('doc.pdf', 'application/pdf', 100))).toBe('unsupportedFile')
  })

  it('routes mixed images and audio into separate channels', () => {
    const photo = fakeFile('screen.png', 'image/png', 200_000)
    const audio = fakeFile('meeting.m4a', 'audio/mp4', 5_000_000)
    const result = routeIncomingFiles([photo, audio], { canPhotos: true, canOriginal: true, existingPhotoCount: 0 })
    expect(result.error).toBeNull()
    expect(result.toPhotos).toEqual([photo])
    expect(result.toOriginal).toBe(audio)
  })

  it('falls back to original channel for oversized (>40MB) supported images when capable', () => {
    const hugePng = fakeFile('render.png', 'image/png', maxPhotoInputBytes + 1024)
    const result = routeIncomingFiles([hugePng], { canPhotos: true, canOriginal: true, existingPhotoCount: 0 })
    expect(result.error).toBeNull()
    expect(result.toPhotos).toEqual([])
    expect(result.toOriginal).toBe(hugePng)
  })

  it('rejects audio when the project lacks original attachments', () => {
    const audio = fakeFile('memo.mp3', 'audio/mpeg', 100_000)
    const result = routeIncomingFiles([audio], { canPhotos: true, canOriginal: false, existingPhotoCount: 0 })
    expect(result.error).toBe('audioUnsupported')
  })

  it('rejects multiple original files or more than 4 photos', () => {
    const a1 = fakeFile('a.m4a', 'audio/mp4', 1000)
    const a2 = fakeFile('b.mp3', 'audio/mpeg', 1000)
    expect(routeIncomingFiles([a1, a2], { canPhotos: true, canOriginal: true, existingPhotoCount: 0 }).error).toBe('oneOriginalOnly')

    const photos = [1, 2, 3].map((i) => fakeFile(`p${i}.jpg`, 'image/jpeg', 1000))
    expect(routeIncomingFiles(photos, { canPhotos: true, canOriginal: true, existingPhotoCount: 2 }).error).toBe('photoError')
  })

  it('rejects unsupported file types with capability-specific error', () => {
    const pdf = fakeFile('spec.pdf', 'application/pdf', 1000)
    expect(routeIncomingFiles([pdf], { canPhotos: true, canOriginal: true, existingPhotoCount: 0 }).error).toBe('unsupportedFile')
    expect(routeIncomingFiles([pdf], { canPhotos: true, canOriginal: false, existingPhotoCount: 0 }).error).toBe('unsupportedImageOnly')
  })

  it('takes any ordinary file only with canAnyFile', () => {
    const pdf = fakeFile('spec.pdf', 'application/pdf', 1000)
    const any = { canPhotos: true, canOriginal: true, canAnyFile: true, existingPhotoCount: 0 }
    expect(acceptAttribute(true, true, true)).toBe('')
    expect(acceptAttribute(true, false, true)).toBe('image/*')
    for (const name of ['spec.pdf', 'Makefile', 'архив.tar.gz', 'note.wav']) expect(validateOriginalFile(fakeFile(name, ''), true)).toBeNull()
    expect(routeIncomingFiles([pdf], any)).toEqual({ toPhotos: [], toOriginal: pdf, error: null })
    const photo = fakeFile('p.png', 'image/png')
    expect(routeIncomingFiles([photo, pdf], any)).toEqual({ toPhotos: [photo], toOriginal: pdf, error: null })
    expect(routeIncomingFiles([pdf, fakeFile('b.zip', '')], any).error).toBe('oneOriginalOnly')
    expect(routeIncomingFiles([pdf], { ...any, canOriginal: false }).error).toBe('unsupportedImageOnly')
  })

  it('refuses unsafe names, empty and oversized files with canAnyFile', () => {
    for (const name of ['', '.env', 'a/b.txt', 'a\\b.txt', 'a\nb.txt', 'a\u202Etxt.exe']) {
      expect(validateOriginalFile({ name, type: '', size: 1 }, true), JSON.stringify(name)).toBe('originalNameInvalid')
    }
    expect(validateOriginalFile({ name: 'я'.repeat(128), type: '', size: 1 }, true)).toBe('originalNameTooLong')
    expect(validateOriginalFile({ name: 'a.zip', type: '', size: 0 }, true)).toBe('originalTooLarge')
    expect(validateOriginalFile({ name: 'a.zip', type: '', size: maxOriginalBytes }, true)).toBeNull()
    expect(validateOriginalFile({ name: 'a.zip', type: '', size: maxOriginalBytes + 1 }, true)).toBe('originalTooLarge')
  })

  it('formats byte sizes cleanly', () => {
    expect(formatBytes(512)).toBe('512 B')
    expect(formatBytes(2048)).toBe('2.0 KB')
    expect(formatBytes(25 * 1024)).toBe('25 KB')
    expect(formatBytes(3.5 * 1024 * 1024)).toBe('3.5 MB')
  })
})
