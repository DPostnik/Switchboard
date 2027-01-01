import { createContext, useContext, type ReactNode } from 'react'
import { flushSync } from 'react-dom'
import { openInEditor, s } from '../i18n/strings'
import { editorTitle } from '../protocol/remoteEditors'
import { useDirectBridge } from './DirectBridgeContext'
import { Icon } from './Icon'

export interface Shell {
  sidebarVisible: boolean
  toggleSidebar: () => void
  /** What the Mac reports on Overview; the button of a hidden sidebar shows it. */
  sidebarAlert?: 'bad' | 'attention' | null
  sidebarAlertLabel?: string
  /** Back and Forward of a wide window; absent in a narrow one, where the system gesture goes back. */
  history?: { canBack: boolean; canForward: boolean; back: () => void; forward: () => void }
}

export const ShellContext = createContext<Shell>({ sidebarVisible: true, toggleSidebar: () => {} })

/** Controls of the panel that a toolbar stands in; the panel beside the page has no sidebar button of its own.
 *  `keepsFocus`: something else holds the keyboard, so a chat shown in the panel must not take it. */
export const PanelContext = createContext<{ leading?: ReactNode; trailing?: ReactNode; keepsFocus?: boolean } | null>(null)

/** In a wide window it stands in the sidebar's head, and in the toolbar only while the sidebar is hidden. */
export function SidebarToggle() {
  const shell = useContext(ShellContext)
  const toggle = () => {
    if (!shell.history) return shell.toggleSidebar()
    // The pressed button goes away, so the keyboard focus moves to the one that replaces it.
    flushSync(shell.toggleSidebar)
    const buttons = [...document.querySelectorAll<HTMLElement>('[aria-controls="sidebar"]')]
    buttons.find((button) => !button.closest('[inert]'))?.focus()
  }
  const alert = shell.sidebarVisible ? null : shell.sidebarAlert
  const label = alert && shell.sidebarAlertLabel ? `${s('toggleSidebar')} · ${shell.sidebarAlertLabel}` : s('toggleSidebar')
  return (
    <button type="button" className="icon-button sidebar-toggle" onClick={toggle} aria-label={label} title={label}
      aria-expanded={shell.sidebarVisible} aria-controls="sidebar">
      <Icon name="sidebar" size={18} />
      {alert && <span className={'sidebar-toggle-dot dot ' + alert} aria-hidden="true" />}
    </button>
  )
}

/** Direct mode: the chat's folder on the Mac in the file drawer, and in a terminal and the editor of the MacBook. */
export function DirectChatActions({ chatID, onOpenFiles }: { chatID: string; onOpenFiles?: () => void }) {
  const bridge = useDirectBridge()
  if (!bridge) return null
  const editor = openInEditor(editorTitle(bridge.editor))
  return (
    <>
      {onOpenFiles && (
        <button type="button" className="icon-button" aria-haspopup="dialog" onClick={onOpenFiles} aria-label={s('directFiles')} title={s('directFiles')}>
          <Icon name="diff" size={16} />
        </button>
      )}
      <button type="button" className="icon-button" disabled={bridge.busy} onClick={() => void bridge.open(chatID, { kind: 'terminal' })} aria-label={s('openTerminal')} title={s('openTerminal')}>
        <Icon name="terminal" size={16} />
      </button>
      <button type="button" className="icon-button" disabled={bridge.busy} onClick={() => void bridge.open(chatID, { kind: 'editor' })} aria-label={editor} title={editor}>
        <Icon name="code" size={16} />
      </button>
    </>
  )
}

/** The window toolbar of the Mac app: sidebar toggle while it is needed, then the title with the project as subtitle. */
export function Toolbar({ title, subtitle, leading, children }: { title: string; subtitle?: string | null; leading?: ReactNode; children?: ReactNode }) {
  const shell = useContext(ShellContext)
  const panel = useContext(PanelContext)
  return (
    <header className="toolbar">
      {panel ? panel.leading : !(shell.history && shell.sidebarVisible) && <SidebarToggle />}
      {!panel && shell.history && (
        <div className="toolbar-history">
          <button type="button" className="icon-button" disabled={!shell.history.canBack} onClick={shell.history.back} aria-label={s('back')} title={s('back')}>
            <Icon name="chevronRight" size={16} className="flipped" />
          </button>
          <button type="button" className="icon-button" disabled={!shell.history.canForward} onClick={shell.history.forward} aria-label={s('forward')} title={s('forward')}>
            <Icon name="chevronRight" size={16} />
          </button>
        </div>
      )}
      {leading}
      <div className="toolbar-titles">
        <h1 className="toolbar-title ellipsis">{title}</h1>
        {subtitle && <div className="toolbar-subtitle ellipsis">{subtitle}</div>}
      </div>
      {(children || panel?.trailing) && <div className="toolbar-trailing">{children}{panel?.trailing}</div>}
    </header>
  )
}
