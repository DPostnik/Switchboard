import { useEffect, useSyncExternalStore } from 'react'

/** Whether a CSS media query matches, following changes. */
export function useMediaQuery(query: string): boolean {
  return useSyncExternalStore(
    (listener) => {
      const list = window.matchMedia(query)
      list.addEventListener('change', listener)
      return () => list.removeEventListener('change', listener)
    },
    () => window.matchMedia(query).matches,
  )
}

/** True on touch-first devices where programmatic textarea focus opens the on-screen keyboard. */
export function isCoarsePointer(): boolean {
  return typeof window !== 'undefined' && typeof window.matchMedia === 'function' && window.matchMedia('(pointer: coarse)').matches
}

/** Tracks `window.visualViewport` height and top offset on mobile browsers so the fixed shell always matches the visible area above the keyboard. */
export function useVisualViewportHeight(active: boolean): void {
  useEffect(() => {
    const root = document.documentElement
    const viewport = window.visualViewport
    if (!active || !viewport) {
      root.style.removeProperty('--app-height')
      root.style.removeProperty('--app-top')
      return
    }
    let raf = 0
    const timers: number[] = []
    const sync = () => {
      root.style.setProperty('--app-height', `${Math.round(viewport.height)}px`)
      root.style.setProperty('--app-top', `${Math.max(0, Math.round(viewport.offsetTop))}px`)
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
    }
  }, [active])
}
