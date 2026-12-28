import { useCallback, useEffect, useSyncExternalStore } from 'react'

/** Narrow windows show the sidebar as a drawer over the content, and Overview one pane at a time. */
export const narrowQuery = '(max-width: 900px)'

/** Whether a CSS media query matches, following changes. */
export function useMediaQuery(query: string): boolean {
  const subscribe = useCallback((listener: () => void) => {
    const list = window.matchMedia(query)
    list.addEventListener('change', listener)
    return () => list.removeEventListener('change', listener)
  }, [query])
  const getSnapshot = useCallback(() => window.matchMedia(query).matches, [query])
  return useSyncExternalStore(subscribe, getSnapshot)
}

/** True on touch-first devices where programmatic textarea focus opens the on-screen keyboard. */
export function isCoarsePointer(): boolean {
  return typeof window !== 'undefined' && typeof window.matchMedia === 'function' && window.matchMedia('(pointer: coarse)').matches
}

/** Smallest height loss that counts as the on-screen keyboard; a collapsing URL bar takes less. */
const keyboardMinHeight = 120
const keylessInputTypes = new Set(['button', 'checkbox', 'color', 'file', 'image', 'radio', 'range', 'reset', 'submit'])

/** Whether focus on the element opens the on-screen keyboard. */
export function isEditableElement(element: Element | null): boolean {
  if (element instanceof HTMLInputElement) return !keylessInputTypes.has(element.type)
  return element instanceof HTMLTextAreaElement || (element instanceof HTMLElement && element.isContentEditable)
}

export interface KeyboardState {
  width: number
  /** The tallest viewport seen at this width, i.e. without the keyboard. */
  baselineHeight: number
  open: boolean
}

/** Compares with the tallest viewport, not `innerHeight`: Android Chrome shrinks both (`interactive-widget=resizes-content`). */
export function nextKeyboardState(
  previous: KeyboardState | null,
  { width, height, editable, keyboardHeight }: { width: number; height: number; editable: boolean; keyboardHeight: number },
): KeyboardState {
  const same = previous?.width === width ? previous : null
  const baselineHeight = Math.max(same?.baselineHeight ?? 0, height)
  const covered = baselineHeight - height >= keyboardMinHeight || keyboardHeight > 0
  // The keyboard is still on screen for a moment after the field loses focus.
  return { width, baselineHeight, open: covered && (editable || same?.open === true) }
}

/**
 * Tracks `window.visualViewport` on mobile browsers. `active` pins the fixed shell to the visible area above the keyboard;
 * `trackKeyboard` marks the document while the keyboard is open, so the bottom space collapses.
 */
export function useVisualViewportHeight(active: boolean, trackKeyboard = active): void {
  useEffect(() => {
    const root = document.documentElement
    const viewport = window.visualViewport
    if ((!active && !trackKeyboard) || !viewport) return
    let keyboard: KeyboardState | null = null
    let lastHeight: number | null = null
    let lastTop: number | null = null
    let lastOpen = false
    let raf = 0
    const timers: number[] = []
    const sync = () => {
      if (active) {
        const height = Math.round(viewport.height)
        const top = Math.max(0, Math.round(viewport.offsetTop))
        if (height !== lastHeight) root.style.setProperty('--app-height', `${height}px`)
        if (top !== lastTop) root.style.setProperty('--app-top', `${top}px`)
        lastHeight = height
        lastTop = top
      }
      if (trackKeyboard) {
        const { virtualKeyboard } = navigator as Navigator & { virtualKeyboard?: { boundingRect: DOMRect } }
        // Multiplied by the scale, so zoom (iOS zooms into small fields on focus) does not look like a resize.
        keyboard = nextKeyboardState(keyboard, {
          width: Math.round(viewport.width * viewport.scale),
          height: Math.round(viewport.height * viewport.scale),
          editable: isEditableElement(document.activeElement),
          keyboardHeight: virtualKeyboard?.boundingRect.height ?? 0,
        })
        if (keyboard.open !== lastOpen) {
          if (keyboard.open) root.dataset.keyboardOpen = 'true'
          else delete root.dataset.keyboardOpen
          lastOpen = keyboard.open
        }
      }
    }
    const schedule = () => {
      sync()
      if (raf) window.cancelAnimationFrame(raf)
      raf = window.requestAnimationFrame(() => {
        raf = 0
        sync()
      })
    }
    const onFocusChange = () => {
      schedule()
      for (const delay of [150, 350]) {
        const id = window.setTimeout(sync, delay)
        timers.push(id)
      }
    }
    sync()
    viewport.addEventListener('resize', schedule)
    viewport.addEventListener('scroll', schedule)
    window.addEventListener('resize', schedule)
    window.addEventListener('scroll', schedule, { passive: true })
    window.addEventListener('focusin', onFocusChange)
    window.addEventListener('focusout', onFocusChange)
    return () => {
      if (raf) window.cancelAnimationFrame(raf)
      for (const id of timers) window.clearTimeout(id)
      viewport.removeEventListener('resize', schedule)
      viewport.removeEventListener('scroll', schedule)
      window.removeEventListener('resize', schedule)
      window.removeEventListener('scroll', schedule)
      window.removeEventListener('focusin', onFocusChange)
      window.removeEventListener('focusout', onFocusChange)
      root.style.removeProperty('--app-height')
      root.style.removeProperty('--app-top')
      delete root.dataset.keyboardOpen
    }
  }, [active, trackKeyboard])
}
