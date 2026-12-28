import { useEffect, useRef, type KeyboardEvent as ReactKeyboardEvent, type ReactNode } from 'react'
import { createPortal } from 'react-dom'
import { s } from '../i18n/strings'
import { Icon } from './Icon'

const focusable = 'button:not(:disabled), input:not(:disabled), textarea:not(:disabled)'

/** An editor over the page: a bottom sheet on phones, a centered modal on wider windows. */
export function SheetModal({ title, subtitle, className = '', footer, onClose, children }: {
  title: string
  subtitle?: ReactNode
  className?: string
  footer?: ReactNode
  onClose: () => void
  children: ReactNode
}) {
  const panel = useRef<HTMLDivElement>(null)
  const close = useRef(onClose)
  close.current = onClose

  useEffect(() => {
    const previous = document.activeElement
    panel.current?.focus()
    // Bubble phase: an open menu inside the sheet handles Escape first, in the capture phase.
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== 'Escape' || event.defaultPrevented) return
      event.preventDefault()
      close.current()
    }
    window.addEventListener('keydown', onKeyDown)
    return () => {
      window.removeEventListener('keydown', onKeyDown)
      if (previous instanceof HTMLElement) previous.focus()
    }
  }, [])

  const keepFocus = (event: ReactKeyboardEvent<HTMLDivElement>) => {
    // Key events of menus opened from the sheet arrive here through React, from outside the panel.
    if (event.key !== 'Tab' || !event.currentTarget.contains(event.target as Node)) return
    const items = event.currentTarget.querySelectorAll<HTMLElement>(focusable)
    const first = items[0]
    const last = items[items.length - 1]
    const active = document.activeElement
    if (event.shiftKey && (active === first || active === event.currentTarget)) {
      event.preventDefault()
      last?.focus()
    } else if (!event.shiftKey && active === last) {
      event.preventDefault()
      first?.focus()
    }
  }

  return createPortal(
    <div className="modal-sheet-layer">
      <div className="sheet-backdrop" onClick={onClose} aria-hidden="true" />
      <div ref={panel} className="modal-sheet" role="dialog" aria-modal="true" aria-label={title} tabIndex={-1} onKeyDown={keepFocus}>
        <div className="modal-sheet-head">
          <div className="modal-sheet-titles">
            <strong className="ellipsis">{title}</strong>
            {subtitle && <span className="modal-sheet-subtitle">{subtitle}</span>}
          </div>
          <button type="button" className="icon-button" onClick={onClose} aria-label={s('close')} title={s('close')}>
            <Icon name="close" size={16} />
          </button>
        </div>
        <div className={'modal-sheet-body ' + className}>{children}</div>
        {footer && <div className="modal-sheet-footer">{footer}</div>}
      </div>
    </div>,
    document.body,
  )
}
