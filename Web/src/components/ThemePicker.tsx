import { useEffect, useId, useRef, useState } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { Icon } from './Icon'
import { THEMES, themeMeta, type ThemeController, type ThemePreference } from './theme'

interface Props {
  theme: ThemeController
  variant: 'dock' | 'card'
}

/** Compact theme switcher mirroring the Mac app's SidebarThemeButton popover. */
export function ThemePicker({ theme, variant }: Props) {
  const [open, setOpen] = useState(false)
  const root = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const menuID = useId()

  useEffect(() => {
    if (!open) return
    const onPointerDown = (event: PointerEvent) => {
      if (root.current && !root.current.contains(event.target as Node)) setOpen(false)
    }
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return
      event.preventDefault()
      event.stopPropagation()
      setOpen(false)
      trigger.current?.focus()
    }
    document.addEventListener('pointerdown', onPointerDown)
    window.addEventListener('keydown', onKeyDown, true)
    return () => {
      document.removeEventListener('pointerdown', onPointerDown)
      window.removeEventListener('keydown', onKeyDown, true)
    }
  }, [open])

  const activeName = theme.preference === 'system'
    ? `${s('themeSystem')} (${themeMeta(theme.resolved).title})`
    : themeMeta(theme.resolved).title
  const label = t(`Тема оформления: ${activeName}`, `Appearance: ${activeName}`)

  const pick = (next: ThemePreference) => {
    theme.setPreference(next)
    setOpen(false)
    trigger.current?.focus()
  }

  return (
    <div className={'theme-picker theme-picker-' + variant} ref={root}>
      <button
        ref={trigger}
        type="button"
        className={variant === 'dock' ? 'dock-button icon-only' + (open ? ' active' : '') : 'icon-button' + (open ? ' active' : '')}
        onClick={() => setOpen((value) => !value)}
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuID : undefined}
        aria-label={label}
        title={label}
      >
        <Icon name={theme.isDark ? 'moon' : 'sun'} size={16} />
      </button>
      {open && (
        <div className={'theme-popover theme-popover-' + variant} id={menuID} role="menu" aria-label={s('themeTitle')}>
          <div className="theme-popover-head">{s('themeTitle')}</div>
          <button
            type="button"
            role="menuitemradio"
            aria-checked={theme.preference === 'system'}
            className={'theme-option' + (theme.preference === 'system' ? ' selected' : '')}
            onClick={() => pick('system')}
          >
            <span className="theme-swatches" aria-hidden="true">
              <span className="theme-swatch theme-swatch-system" />
            </span>
            <span className="theme-option-text">
              <span className="theme-option-title">{s('themeSystem')}</span>
              <span className="theme-option-summary">{s('themeSystemSummary')}</span>
            </span>
            {theme.preference === 'system' && <Icon name="check" size={13} className="theme-option-check" />}
          </button>
          <div className="theme-popover-divider" role="separator" />
          {THEMES.map((item) => {
            const selected = theme.preference === item.id
            return (
              <button
                key={item.id}
                type="button"
                role="menuitemradio"
                aria-checked={selected}
                className={'theme-option' + (selected ? ' selected' : '')}
                onClick={() => pick(item.id)}
              >
                <span className="theme-swatches" aria-hidden="true">
                  {item.swatches.map((color, index) => (
                    <span key={index} className="theme-swatch" style={{ backgroundColor: color }} />
                  ))}
                </span>
                <span className="theme-option-text">
                  <span className="theme-option-title">{item.title}</span>
                  <span className="theme-option-summary">{s(item.summaryKey)}</span>
                </span>
                {selected && <Icon name="check" size={13} className="theme-option-check" />}
              </button>
            )
          })}
        </div>
      )}
    </div>
  )
}
