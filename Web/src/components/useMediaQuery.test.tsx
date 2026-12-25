// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { PreviewEngine } from '../preview/PreviewEngine'
import type { ThemeController } from './theme'
import { isEditableElement, useVisualViewportHeight } from './useMediaQuery'
import { WorkspaceShell } from './Workspace'

const noop = () => {}
const theme: ThemeController = { preference: 'system', resolved: 'swiss-zinc', isDark: false, setPreference: noop }
const happyDOM = (window as unknown as { happyDOM: { setURL(url: string): void; setViewport(size: { width: number; height: number }): void } }).happyDOM
const html = document.documentElement

let viewport: EventTarget & { width: number; height: number; offsetTop: number; scale: number }
let host: HTMLElement
let root: Root

/** iOS Safari: only the visual viewport changes. */
function resizeVisual(width: number, height: number, scale = 1) {
  Object.assign(viewport, { width: width / scale, height: height / scale, scale })
  act(() => { viewport.dispatchEvent(new Event('resize')) })
}
/** Android Chrome with `interactive-widget=resizes-content`: the layout viewport changes too. */
function resizeAll(width: number, height: number) {
  Object.assign(viewport, { width, height })
  act(() => happyDOM.setViewport({ width, height }))
  act(() => { viewport.dispatchEvent(new Event('resize')) })
}
const keyboardOpen = () => html.dataset.keyboardOpen === 'true'

beforeEach(() => {
  ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  localStorage.clear()
  setLanguage('en')
  happyDOM.setURL('http://localhost/')
  happyDOM.setViewport({ width: 390, height: 844 })
  viewport = Object.assign(new EventTarget(), { width: 390, height: 844, offsetTop: 0, scale: 1 })
  vi.stubGlobal('visualViewport', viewport)
  host = document.body.appendChild(document.createElement('div'))
  root = createRoot(host)
})
afterEach(() => {
  act(() => root.unmount())
  host.remove()
  vi.unstubAllGlobals()
})

describe('useVisualViewportHeight', () => {
  function Probe({ active, track }: { active: boolean; track?: boolean }) {
    useVisualViewportHeight(active, track)
    return <><textarea /><button /></>
  }
  const render = (active: boolean, track?: boolean) => act(() => root.render(<Probe active={active} track={track} />))
  const focus = (selector: string) => act(() => host.querySelector<HTMLElement>(selector)!.focus())

  it.each([['iOS Safari', resizeVisual], ['Android Chrome', resizeAll]])('marks the keyboard open until it is dismissed: %s', (_, resize) => {
    render(true)
    focus('textarea')
    expect(keyboardOpen()).toBe(false)
    resize(390, 500)
    expect(keyboardOpen()).toBe(true)
    expect(html.style.getPropertyValue('--app-height')).toBe('500px')

    // Focus leaves first; the viewport grows back afterwards.
    act(() => host.querySelector('textarea')!.blur())
    expect(keyboardOpen()).toBe(true)
    resize(390, 844)
    expect(keyboardOpen()).toBe(false)
  })

  it('sees the keyboard through the zoom of a focused field', () => {
    render(true)
    focus('textarea')
    resizeVisual(390, 500, 1.25)
    expect(keyboardOpen()).toBe(true)
    resizeVisual(390, 844, 1.25)
    expect(keyboardOpen()).toBe(false)
  })

  it('starts again from the new height after a rotation', () => {
    render(true)
    focus('textarea')
    resizeVisual(390, 500)
    expect(keyboardOpen()).toBe(true)
    resizeVisual(844, 390)
    expect(keyboardOpen()).toBe(false)
    resizeVisual(844, 200)
    expect(keyboardOpen()).toBe(true)
  })

  it('ignores the URL bar and shrinks without an editable focus', () => {
    render(true)
    focus('textarea')
    resizeVisual(390, 744)
    expect(keyboardOpen()).toBe(false)
    focus('button')
    resizeVisual(390, 500)
    expect(keyboardOpen()).toBe(false)
  })

  it('reads the height of an overlaying virtual keyboard', () => {
    vi.stubGlobal('navigator', { virtualKeyboard: { boundingRect: { height: 300 } } })
    render(true)
    expect(keyboardOpen()).toBe(false)
    focus('textarea')
    expect(keyboardOpen()).toBe(true)
  })

  it('tracks only the keyboard when the shell is not pinned, and cleans up', () => {
    render(false, true)
    focus('textarea')
    resizeVisual(390, 500)
    expect(keyboardOpen()).toBe(true)
    expect(html.style.getPropertyValue('--app-height')).toBe('')
    render(false)
    expect(keyboardOpen()).toBe(false)

    render(true)
    expect(html.style.getPropertyValue('--app-height')).toBe('500px')
    act(() => root.render(null))
    expect(html.style.getPropertyValue('--app-height')).toBe('')
  })
})

it('counts only fields that open the keyboard as editable', () => {
  host.innerHTML = '<input><input type="search"><textarea></textarea><input type="radio"><input type="file"><button></button>'
  expect([...host.children].map(isEditableElement)).toEqual([true, true, true, false, false, false])
  expect(isEditableElement(null)).toBe(false)
})

it('keeps the transcript position while the keyboard opens and closes', async () => {
  const observers = new Set<() => void>()
  vi.stubGlobal('ResizeObserver', class {
    constructor(private callback: () => void) {}
    observe() { observers.add(this.callback) }
    unobserve() {}
    disconnect() { observers.delete(this.callback) }
  })
  const settle = () => act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)) })
  act(() => root.render(<WorkspaceShell engine={new PreviewEngine()} lang="en" theme={theme} onToggleLanguage={noop} onSignOut={noop} />))
  await settle()
  act(() => host.querySelector<HTMLElement>('.chat-row')!.click())
  await settle()

  const scroller = host.querySelector<HTMLElement>('.transcript')!
  const messages = [...scroller.querySelectorAll<HTMLElement>('[data-message-id]')]
  expect(messages.length).toBeGreaterThan(0)
  const rect = (top: number, height: number) => ({ top, bottom: top + height, height }) as DOMRect
  // The transcript takes what the 144 px of toolbar and dock leave.
  Object.defineProperty(scroller, 'clientHeight', { get: () => viewport.height - 144 })
  Object.defineProperty(scroller, 'scrollHeight', { get: () => 4000 })
  scroller.getBoundingClientRect = () => rect(0, scroller.clientHeight)
  const height = 4000 / messages.length
  messages.forEach((message, index) => { message.getBoundingClientRect = () => rect(index * height - scroller.scrollTop, height) })
  const resize = (next: number) => {
    resizeVisual(390, next)
    act(() => observers.forEach((callback) => callback()))
  }
  const scrollTo = (top: number) => {
    scroller.scrollTop = top
    act(() => { scroller.dispatchEvent(new Event('scroll')) })
  }

  scrollTo(1000)
  act(() => host.querySelector<HTMLElement>('.dock textarea')!.focus())
  resize(500)
  expect(keyboardOpen()).toBe(true)
  expect(scroller.scrollTop).toBe(1000)
  resize(844)
  expect(keyboardOpen()).toBe(false)
  expect(scroller.scrollTop).toBe(1000)

  // A reader at the latest message stays there.
  scrollTo(3300)
  resize(500)
  expect(scroller.scrollTop).toBe(3644)
  resize(844)
  expect(scroller.scrollTop).toBe(3300)
})
