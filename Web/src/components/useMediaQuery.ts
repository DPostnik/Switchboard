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

/** Tracks `window.visualViewport` height on mobile browsers so the composer stays above the virtual keyboard. */
export function useVisualViewportHeight(active: boolean): void {
  useEffect(() => {
    const root = document.documentElement
    const viewport = window.visualViewport
    if (!active || !viewport) {
      root.style.removeProperty('--app-height')
      return
    }
    const update = () => {
      root.style.setProperty('--app-height', `${Math.round(viewport.height)}px`)
    }
    update()
    viewport.addEventListener('resize', update)
    viewport.addEventListener('scroll', update)
    return () => {
      viewport.removeEventListener('resize', update)
      viewport.removeEventListener('scroll', update)
      root.style.removeProperty('--app-height')
    }
  }, [active])
}
