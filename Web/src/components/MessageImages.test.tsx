// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { s } from '../i18n/strings'
import type { RemoteImage } from '../protocol/types'
import { lightboxKey, MessageImages } from './MessageImages'

Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true })
const images = (count: number) => Array.from({ length: count }, (_, i) => ({ id: `i${i}`, name: `shot-${i}.png`, mimeType: 'image/png', data: btoa(`image ${i}`) }) as RemoteImage)

let host: HTMLElement
let root: Root
let urls = 0
beforeEach(() => {
  vi.spyOn(URL, 'createObjectURL').mockImplementation(() => `blob:${urls++}`)
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {})
  host = document.body.appendChild(document.createElement('div'))
  root = createRoot(host)
})
afterEach(() => { act(() => root.unmount()); host.remove(); vi.restoreAllMocks() })

const show = (count: number) => act(() => root.render(<MessageImages images={images(count)} />))
const tiles = () => [...host.querySelectorAll<HTMLButtonElement>('.message-gallery button')]
const counter = () => document.querySelector('.lightbox-count')?.textContent
const press = (code: string) => act(() => { window.dispatchEvent(new KeyboardEvent('keydown', { code, key: code, cancelable: true })) })

describe('message images', () => {
  it('shows one image alone and several as a grid that counts the rest', () => {
    show(1)
    expect(host.querySelector('.message-image')).not.toBeNull()
    show(16)
    expect(tiles()).toHaveLength(6)
    expect(host.querySelector('.message-gallery-more')?.textContent).toBe('+11')
  })

  it('steps through the message with the keyboard and closes', () => {
    show(3)
    act(() => tiles()[1].click())
    expect(counter()).toBe('2 / 3')
    expect(document.querySelector('.lightbox')?.parentElement).toBe(document.body)
    press('ArrowRight')
    expect(counter()).toBe('3 / 3')
    press('ArrowRight')
    expect(counter()).toBe('1 / 3')
    press('End')
    expect(counter()).toBe('3 / 3')
    press('Escape')
    expect(document.querySelector('.lightbox')).toBeNull()
  })

  it('keeps the viewer open when a poll delivers the same images again', () => {
    show(3)
    act(() => tiles()[2].click())
    show(3)
    expect(counter()).toBe('3 / 3')
  })

  it('changes the image on a horizontal swipe only', () => {
    show(3)
    act(() => tiles()[0].click())
    const swipe = (x: number, y: number) => act(() => {
      const canvas = document.querySelector('.lightbox-canvas')!
      canvas.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, pointerId: 1, clientX: 200, clientY: 200 }))
      canvas.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, pointerId: 1, clientX: 200 + x, clientY: 200 + y }))
    })
    swipe(-120, 10)
    expect(counter()).toBe('2 / 3')
    swipe(-60, 200)
    expect(counter()).toBe('2 / 3')
    swipe(120, 0)
    expect(counter()).toBe('1 / 3')
  })

  it('reports images that cannot be shown', () => {
    act(() => root.render(<MessageImages images={[{ ...images(1)[0], data: 'not base64!' }]} />))
    expect(host.querySelector('.message-note.error')).not.toBeNull()
  })

  it('leaves browser shortcuts alone and supports macOS parity keys', () => {
    const key = { altKey: false, ctrlKey: false, metaKey: false, shiftKey: false }
    expect(lightboxKey({ ...key, code: 'Digit0' })).toBe('fit')
    expect(lightboxKey({ ...key, code: 'Digit0', metaKey: true })).toBeNull()
    expect(lightboxKey({ ...key, code: 'KeyA' })).toBeNull()
    expect(lightboxKey({ ...key, code: 'Space' })).toBe('close')
    expect(lightboxKey({ ...key, code: 'ArrowLeft', shiftKey: true })).toBe('panLeft')
    expect(lightboxKey({ ...key, code: 'ArrowDown', shiftKey: true })).toBe('panDown')
  })

  it('omits inline-rendered images from the footer strip and delegates open to parent', () => {
    const onOpen = vi.fn()
    act(() => root.render(<MessageImages images={images(3)} hiddenIndices={new Set([0, 2])} onOpen={onOpen} />))
    expect(host.querySelector('.message-image')).not.toBeNull()
    expect(host.querySelector('.message-gallery')).toBeNull()
    act(() => host.querySelector<HTMLButtonElement>('.message-image-frame')!.click())
    expect(onOpen).toHaveBeenCalledWith(1)
    expect(document.querySelector('.lightbox')).toBeNull()
  })
})

describe('videos in the lightbox', () => {
  const id = 'a'.repeat(64) + '.mp4'
  const video = (value = id) => ({ id: value, name: 'demo.mp4', mimeType: 'image/jpeg', data: btoa('poster'), video: true }) as RemoteImage
  const open = async (image: RemoteImage, original?: (id: string) => Promise<Blob>) => {
    await act(async () => root.render(<MessageImages images={[image]} original={original} />))
    const tile = host.querySelector<HTMLButtonElement>('.message-image-frame.is-video')!
    expect(tile.getAttribute('aria-label')).toBe(s('playVideo'))
    await act(async () => tile.click())
  }

  it('asks the Mac for the video by its opaque ID only after a click, plays it and frees it on Escape', async () => {
    const original = vi.fn(async () => new Blob(['video'], { type: 'video/mp4' }))
    await act(async () => root.render(<MessageImages images={[video()]} original={original} />))
    expect(original).not.toHaveBeenCalled()
    await open(video(), original)
    expect(original.mock.calls).toEqual([[id]])
    const player = document.querySelector<HTMLVideoElement>('.lightbox video')!
    expect(player.controls).toBe(true)
    // Zoom does not apply, and the player keeps its own keys.
    expect(document.querySelector('.lightbox-zoom')).toBeNull()
    act(() => player.focus())
    press('Space')
    expect(document.querySelector('.lightbox')).not.toBeNull()
    press('Escape')
    expect(document.querySelector('.lightbox')).toBeNull()
    expect(URL.revokeObjectURL).toHaveBeenCalledWith(player.getAttribute('src'))
  })

  it('offers another try after a failed transfer', async () => {
    const original = vi.fn(async () => new Blob(['video'])).mockRejectedValueOnce(new Error('offline'))
    await open(video(), original)
    expect(document.querySelector('.lightbox-status')?.textContent).toContain(s('videoFailed'))
    await act(async () => document.querySelector<HTMLButtonElement>('.lightbox-status button')!.click())
    expect(document.querySelector('.lightbox video')).not.toBeNull()
    expect(original).toHaveBeenCalledTimes(2)
  })

  it('explains a video the Mac does not send and requests nothing', async () => {
    const original = vi.fn(async () => new Blob())
    await open(video('video-' + 'b'.repeat(64)), original)
    expect(document.querySelector('.lightbox-status')?.textContent).toBe(s('videoNotSent'))
    expect(original).not.toHaveBeenCalled()
  })
})
