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

/** Tracks `window.visualViewport` height and top offset on mobile browsers so iOS Safari never clips the shell when the keyboard opens. */
export function useVisualViewportHeight(active: boolean): void {
  useEffect(() => {
    const root = document.documentElement
    const viewport = window.visualViewport
    if (!active || !viewport) {
      root.style.removeProperty('--app-height')
      root.style.removeProperty('--app-top')
      return
    }
    const update = () => {
      if (viewport.offsetTop > 0 || window.scrollY > 0) {
        window.scrollTo(0, 0)
      }
      root.style.setProperty('--app-height', `${Math.round(viewport.height)}px`)
      root.style.setProperty('--app-top', `${Math.max(0, Math.round(viewport.offsetTop))}px`)
    }
    update()
    viewport.addEventListener('resize', update)
    viewport.addEventListener('scroll', update)
    window.addEventListener('scroll', update, { passive: true })
    return () => {
      viewport.removeEventListener('resize', update)
      viewport.removeEventListener('scroll', update)
      window.removeEventListener('scroll', update)
      root.style.removeProperty('--app-height')
      root.style.removeProperty('--app-top')
    }
  }, [active])
}
