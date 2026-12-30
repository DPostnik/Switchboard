import { useEffect, type RefObject } from 'react'

/** Keyboard behavior of a modal viewer: it takes focus and gives it back, Tab stays inside, Escape closes. */
export function useLightboxFocus(dialog: RefObject<HTMLDivElement | null>, onClose: () => void): void {
  useEffect(() => {
    const before = document.activeElement as HTMLElement | null
    dialog.current?.focus()
    return () => before?.focus?.()
  }, [dialog])
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.preventDefault()
        event.stopPropagation()
        onClose()
      } else if (event.key === 'Tab') {
        const controls = [...dialog.current?.querySelectorAll<HTMLElement>('button, [tabindex="0"]') ?? []]
        const step = event.shiftKey ? -1 : 1
        const current = controls.indexOf(document.activeElement as HTMLElement)
        event.preventDefault()
        controls[current < 0 ? (step > 0 ? 0 : controls.length - 1) : (current + step + controls.length) % controls.length]?.focus()
      }
    }
    window.addEventListener('keydown', onKeyDown, true)
    return () => window.removeEventListener('keydown', onKeyDown, true)
  }, [dialog, onClose])
}
