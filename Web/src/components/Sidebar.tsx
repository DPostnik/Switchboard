import { memo, useCallback, useEffect, useMemo, useRef, useState, type CSSProperties, type MouseEvent, type TouchEvent } from 'react'
import { createPortal } from 'react-dom'
import { language, t, tx } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { commands } from '../protocol/commands'
import { chatReferenceLink, chatReferenceText } from '../protocol/links'
import { chatState, waitingCount } from '../protocol/overview'
import { displayPastedTexts } from '../protocol/pastedText'
import { chatKey } from '../protocol/receipts'
import { compareSidebarChats, expiryDate, favoriteChats, findProject, isChatUnread, listedChats } from '../protocol/snapshot'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import type { WebPushController } from '../protocol/webPush'
import type { Connection, EngineState } from '../sync/engine'
import { ChoiceMenu } from './ComposerMenus'
import type { EngineLike } from './engineLike'
import { formatDate, formatRelative } from './format'
import { Icon } from './Icon'
import { pendingCreations } from './selectors'
import { useEngineSelector } from './useEngineSelector'
import { useMediaQuery } from './useMediaQuery'
import { useNow } from './useNow'
import type { View } from './Workspace'
import { store, stored } from './storage'
import type { ThemeController } from './theme'
import { ThemePicker } from './ThemePicker'
import { VersionInfo } from './VersionInfo'

const connectionText: Record<Connection, StringKey> = {
  connecting: 'connConnecting', syncing: 'connSyncing', connected: 'connConnected', retrying: 'connRetrying',
  offline: 'connOffline', signedOut: 'connSignedOut', failed: 'connFailed', stopped: 'connStopped',
}

interface Props {
  engine: EngineLike
  state?: EngineState
  device: RemoteDevice | undefined
  selectedProject: string
  onSelectProject: (id: string) => void
  view: View
  onView: (view: View) => void
  onChooseDevice: (id: string) => void
  onSignOut: () => void
  onToggleLanguage: () => void
  theme: ThemeController
  push?: WebPushController
  narrow: boolean
  onCloseDrawer: () => void
  hidden: boolean
}

function sameSidebarState(a: EngineState, b: EngineState): boolean {
  return (
    a === b || (
      a.synced === b.synced &&
      a.connection === b.connection &&
      a.error === b.error &&
      a.devices === b.devices &&
      a.commands === b.commands &&
      a.own === b.own &&
      a.receipts === b.receipts &&
      a.macs === b.macs &&
      a.lastActive === b.lastActive &&
      a.readCompletions === b.readCompletions
    )
  )
}

const expansionKey = 'switchboard.expanded'
/** Key of the hidden-projects section in the expansion map, beside project IDs. */
const hiddenSectionID = 'hidden-projects'

const noProjects: RemoteProject[] = []
const noChats: RemoteChat[] = []
const noCreations: RemoteCommand[] = []

/** Groups by lowercased project ID: the Mac and the browser may spell it in another letter case. */
function groupByProject<T extends { project: string }>(values: readonly T[]): Map<string, T[]> {
  const groups = new Map<string, T[]>()
  for (const value of values) {
    const id = value.project.toLowerCase()
    const group = groups.get(id)
    if (group) group.push(value)
    else groups.set(id, [value])
  }
  return groups
}

function readExpansion(): Record<string, boolean> {
  try {
    const value = JSON.parse(stored(expansionKey) || '{}') as unknown
    return value && typeof value === 'object' ? value as Record<string, boolean> : {}
  } catch {
    return {}
  }
}

/** The Mac app's sidebar: title, the Mac, page rows, projects with their browser chats, and the bottom dock. */
export const Sidebar = memo(function Sidebar({ engine, state: stateProp, device, selectedProject, onSelectProject, view, onView, onChooseDevice, onSignOut, onToggleLanguage, theme, push, narrow, onCloseDrawer, hidden }: Props) {
  const selectedState = useEngineSelector(engine, (s) => s, sameSidebarState)
  const state = stateProp ?? selectedState
  const [expansion, setExpansion] = useState(readExpansion)
  const [menuTarget, setMenuTarget] = useState<{ chatID: string; x: number; y: number } | null>(null)
  const projects = device?.snapshot.projects ?? noProjects
  const visibleProjects = useMemo(() => projects.filter((project) => project.hidden !== true), [projects])
  const hiddenProjects = useMemo(() => projects.filter((project) => project.hidden === true), [projects])
  const hiddenOpen = expansion[hiddenSectionID] ?? false
  const pending = useMemo(() => (device ? pendingCreations(state, device) : noCreations), [device, state.commands, state.own, state.receipts])
  const canCreate = projects.some((project) => project.canUseWeb === true && project.canCreateChat !== false)
  const canSearch = projects.some((project) => project.canUseWeb === true && project.canSearchChats === true)
  const anyWeb = projects.some((project) => project.canUseWeb === true)
  const chatsByProject = useMemo(() => {
    const groups = groupByProject(listedChats(device))
    for (const group of groups.values()) group.sort(compareSidebarChats)
    return groups
  }, [device])
  const creationsByProject = useMemo(() => groupByProject(pending), [pending])
  const hiddenChats = useMemo(() => hiddenProjects.flatMap((project) => chatsByProject.get(project.id.toLowerCase()) ?? noChats), [hiddenProjects, chatsByProject])
  const hiddenCreations = useMemo(() => hiddenProjects.flatMap((project) => creationsByProject.get(project.id.toLowerCase()) ?? noCreations), [hiddenProjects, creationsByProject])
  const lastActive = useMemo(() => (device ? state.lastActive[device.id] ?? {} : {}), [device, state.lastActive])
  const selectedChat = view.kind === 'chat' ? view.id : null
  const tone = state.connection === 'connected' ? 'ok' : ['failed', 'signedOut', 'offline'].includes(state.connection) ? 'bad' : 'wait'
  const pinnedChats = useMemo(() => favoriteChats(device), [device])
  const waiting = useMemo(() => waitingCount(device), [device])
  const menuChat = menuTarget && device ? device.snapshot.chats.find((chat) => chat.id === menuTarget.chatID) : undefined

  const openChatMenu = useCallback((chat: RemoteChat, point: { x: number; y: number }) => {
    const active = document.activeElement
    if (active instanceof HTMLTextAreaElement || active instanceof HTMLInputElement) active.blur()
    setMenuTarget({ chatID: chat.id, x: point.x, y: point.y })
  }, [])

  const toggleExpansion = useCallback((id: string, open: boolean) => {
    setExpansion((prev) => {
      const next = { ...prev, [id]: !open }
      store(expansionKey, JSON.stringify(next))
      return next
    })
  }, [])

  const toggleProject = useCallback((projectID: string, open: boolean) => {
    toggleExpansion(projectID, open)
    onSelectProject(projectID)
  }, [onSelectProject, toggleExpansion])

  const newChatInProject = useCallback((projectID: string) => {
    onSelectProject(projectID)
    onView({ kind: 'new' })
  }, [onSelectProject, onView])

  const projectGroup = (device: RemoteDevice, project: RemoteProject) => {
    const chats = chatsByProject.get(project.id.toLowerCase()) ?? noChats
    const creations = creationsByProject.get(project.id.toLowerCase()) ?? noCreations
    const has = chats.some(inSidebar) || creations.length > 0
    const open = expansion[project.id] ?? has
    const hasSelected = selectedChat !== null
      && (chats.some((chat) => chat.id === selectedChat) || creations.some((command) => command.chat === selectedChat))
    const selected = selectedProject === project.id
    return (
      <ProjectGroup key={project.id} deviceID={device.id} project={project} chats={chats} creations={creations} open={open}
        selected={selected} highlighted={selected && !selectedChat} selectedChat={hasSelected ? selectedChat : null}
        lastActive={lastActive} readCompletions={state.readCompletions} lang={language()}
        onToggleProject={toggleProject} onNewChatInProject={newChatInProject}
        onView={onView} onOpenMenu={openChatMenu} />
    )
  }

  return (
    <aside className="sidebar" id="sidebar" aria-hidden={hidden || undefined} inert={hidden || undefined}>
      <div className="sidebar-head">
        <div className="sidebar-title">{s('appName')}</div>
        {narrow && (
          <button type="button" className="icon-button" onClick={onCloseDrawer} aria-label={s('closeSidebar')} title={s('closeSidebar')}>
            <Icon name="close" size={16} />
          </button>
        )}
      </div>
      {device && <MacCard state={state} device={device} onChooseDevice={onChooseDevice} />}
      <nav className="sidebar-pages">
        <button type="button" className={'nav-row' + (view.kind === 'overview' ? ' selected' : '')} disabled={!device}
          aria-current={view.kind === 'overview' ? 'page' : undefined} onClick={() => onView({ kind: 'overview' })}>
          <Icon name="tray" />
          <span>{s('overview')}</span>
          {waiting > 0 && <span className="nav-badge" aria-label={t(`Ждёт тебя: ${waiting}`, `Waiting for you: ${waiting}`)}>{waiting}</span>}
        </button>
        <button type="button" className={'nav-row' + (view.kind === 'new' ? ' selected' : '')} disabled={!canCreate}
          aria-current={view.kind === 'new' ? 'page' : undefined} onClick={() => onView({ kind: 'new' })}>
          <Icon name="compose" />
          <span>{s('newChat')}</span>
        </button>
        {canSearch && (
          <button type="button" className={'nav-row' + (view.kind === 'search' ? ' selected' : '')}
            aria-current={view.kind === 'search' ? 'page' : undefined} onClick={() => onView({ kind: 'search' })}>
            <Icon name="search" />
            <span>{s('findInArchive')}</span>
          </button>
        )}
      </nav>
      {!anyWeb && state.synced && device && <p className="sidebar-notice">{s('noWebSupport')}</p>}
      <div className="sidebar-scroll">
        {device && pinnedChats.length > 0 && (
          <>
            <div className="section-header">{s('favorites')}</div>
            <div className="favorites-list">
              {pinnedChats.map((chat) => (
                <ChatRow key={'fav-' + chat.id} chat={chat} unread={isChatUnread(chat, state.readCompletions[chatKey(device.id, chat.id)])} selected={selectedChat === chat.id}
                  active={lastActive[chat.id] ?? chat.updated ?? undefined} onView={onView} onOpenMenu={openChatMenu} />
              ))}
            </div>
          </>
        )}
        {device && visibleProjects.length > 0 && <div className="section-header">{s('projects')}</div>}
        {device && visibleProjects.map((project) => projectGroup(device, project))}
        {device && hiddenProjects.length > 0 && (
          <>
            <button type="button" className="section-header section-toggle" aria-expanded={hiddenOpen} onClick={() => toggleExpansion(hiddenSectionID, hiddenOpen)}>
              <Icon name="chevronRight" size={12} className={'chevron' + (hiddenOpen ? ' open' : '')} />
              <span>{s('hiddenProjects')}</span>
              {!hiddenOpen && <GroupStatus status={groupStatus(hiddenProjects, hiddenChats, hiddenCreations, device.id, state.readCompletions)} />}
            </button>
            {hiddenOpen && hiddenProjects.map((project) => projectGroup(device, project))}
          </>
        )}
      </div>
      {device && menuTarget && menuChat && (
        <ChatContextMenu engine={engine} device={device} chat={menuChat} point={menuTarget} onClose={() => setMenuTarget(null)} />
      )}
      {push?.notice && (
        <div className="sidebar-push-note" role="status">
          <span>{s(push.notice)}</span>
          <button type="button" className="icon-button" onClick={push.clearNotice} aria-label={s('close')} title={s('close')}>
            <Icon name="close" size={14} />
          </button>
        </div>
      )}
      <VersionInfo mac={projects.find((project) => project.appVersion)?.appVersion} />
      <div className="sidebar-dock">
        <ThemePicker theme={theme} variant="dock" />
        <button type="button" className="dock-button" onClick={onToggleLanguage} title={s('languageToggleHint')} aria-label={s('languageToggleHint')}>
          <Icon name="globe" />
          <span>{s('languageToggle')}</span>
        </button>
        {push && (
          <button
            type="button"
            className={'dock-button icon-only' + (push.status === 'on' ? ' active' : '')}
            disabled={push.status === 'busy'}
            aria-pressed={push.status === 'on'}
            onClick={push.toggle}
            title={push.status === 'on' ? s('pushDisable') : s('pushEnable')}
            aria-label={push.status === 'on' ? s('pushDisable') : s('pushEnable')}
          >
            <Icon name={push.status === 'denied' || push.status === 'unsupported' ? 'bellOff' : 'bell'} />
          </button>
        )}
        <button type="button" className="dock-button icon-only" onClick={onSignOut} title={s('signOut')} aria-label={s('signOut')}>
          <Icon name="signOut" />
        </button>
        <span className="dock-status" title={state.error ? tx(state.error) : undefined} role="status">
          <span className={'dot ' + tone} aria-hidden="true" />
          <span className="ellipsis">{s(connectionText[state.connection])}</span>
        </span>
      </div>
    </aside>
  )
})

/** The Mac this site talks to, with its presence; a picker when the account has several. */
function MacCard({ state, device, onChooseDevice }: { state: EngineState; device: RemoteDevice; onChooseDevice: (id: string) => void }) {
  const online = state.macs.has(device.id.toLowerCase())
  const now = useNow(30_000, !online)
  const seen = !online ? formatRelative(device.seen, now) : null
  return (
    <div className="mac-card">
      <Icon name="desktop" className="mac-icon" />
      <div className="mac-text">
        {state.devices.length > 1 ? (
          <ChoiceMenu
            label={s('mac')}
            options={state.devices.map((value) => ({ id: value.id, label: value.name }))}
            value={device.id}
            onChange={onChooseDevice}
            direction="down"
            triggerClassName="mac-picker-trigger"
          />
        ) : (
          <span className="mac-name ellipsis">{device.name}</span>
        )}
        <span className="mac-status ellipsis" aria-label={s('macStatus')}>
          <span className={'dot ' + (online ? 'ok' : 'off')} aria-hidden="true" />
          {online ? s('macOnline') : s('macOffline')}
          {!online && seen ? t(` · был в сети ${seen}`, ` · last seen ${seen}`) : ''}
        </span>
      </div>
    </div>
  )
}

interface GroupStatusValue { waiting: boolean; running: boolean; unread: boolean }

function groupStatus(projects: RemoteProject[], chats: RemoteChat[], creations: RemoteCommand[], deviceID: string,
  readCompletions: Readonly<Record<string, string>>): GroupStatusValue {
  const waiting = chats.some(needsYou) || projects.some((project) => (project.attention?.length ?? 0) > 0)
  const rows = chats.filter(inSidebar)
  const busy = rows.some((chat) => chat.running) || creations.length > 0
  const running = busy || rows.some((chat) => workLabel(chat) !== null)
  const unread = !waiting && !busy && rows.some((chat) => isChatUnread(chat, readCompletions[chatKey(deviceID, chat.id)]))
  return { waiting, running, unread }
}

/** What the chats of a collapsed group are doing. */
function GroupStatus({ status }: { status: GroupStatusValue }) {
  return (
    <>
      {status.waiting && <span className="dot attention" role="img" aria-label={s('actionRequired')} title={s('actionRequired')} />}
      {status.running && <span className="spinner small" role="img" aria-label={s('running')} title={s('running')} />}
      {status.unread && <span className="dot unread" role="img" aria-label={s('unreadResponse')} title={s('unreadResponse')} />}
    </>
  )
}

interface GroupProps {
  deviceID: string
  project: RemoteProject
  chats: RemoteChat[]
  creations: RemoteCommand[]
  open: boolean
  selected: boolean
  /** The selected project while no chat of any project is open. */
  highlighted: boolean
  /** The open chat, only if it belongs to this project. */
  selectedChat: string | null
  lastActive: Readonly<Record<string, string>>
  readCompletions: Readonly<Record<string, string>>
  /** Only re-renders the memoized group when the interface language changes. */
  lang: string
  onNewChatInProject: (projectID: string) => void
  onToggleProject: (projectID: string, open: boolean) => void
  onView: (view: View) => void
  onOpenMenu: (chat: RemoteChat, point: { x: number; y: number }) => void
}

const ProjectGroup = memo(function ProjectGroup({ deviceID, project, chats, creations, open, selected, highlighted, selectedChat, lastActive, readCompletions, onToggleProject, onNewChatInProject, onView, onOpenMenu }: GroupProps) {
  const status = groupStatus([project], chats, creations, deviceID, readCompletions)
  const rows = chats.filter(inSidebar)
  const canCreate = project.canUseWeb === true && project.canCreateChat !== false
  const listID = 'project-chats-' + project.id
  return (
    <div className="project-group">
      <div className={'project-row' + (highlighted ? ' selected' : '')}>
        <button type="button" className="project-toggle" aria-expanded={open} aria-controls={listID} onClick={() => onToggleProject(project.id, open)}>
          <Icon name="chevronRight" size={12} className={'chevron' + (open ? ' open' : '')} />
          <Icon name={selected ? 'folderFill' : 'folder'} className="folder-icon" />
          <span className="project-name ellipsis">{project.name}</span>
          <GroupStatus status={open ? { ...status, running: false, unread: false } : status} />
        </button>
        {canCreate && (
          <button type="button" className="row-tool" onClick={() => onNewChatInProject(project.id)}
            title={t(`Новый чат в проекте ${project.name}`, `New chat in ${project.name}`)} aria-label={t(`Новый чат в проекте ${project.name}`, `New chat in ${project.name}`)}>
            <Icon name="compose" />
          </button>
        )}
      </div>
      <div className={'project-chats-collapse' + (open ? ' open' : '')} id={listID} aria-hidden={!open || undefined} inert={!open || undefined}>
        <div className="project-chats">
          {creations.map((command) => (
            <button type="button" key={command.id} className={'chat-row' + (selectedChat === command.chat ? ' selected' : '')}
              aria-current={selectedChat === command.chat ? 'page' : undefined} onClick={() => onView({ kind: 'chat', id: command.chat })}>
              <span className="chat-row-title">{displayPastedTexts(command.text).split('\n')[0].slice(0, 80) || s('newChat')}</span>
              <span className="spinner small" role="img" aria-label={s('starting')} title={s('starting')} />
            </button>
          ))}
          {rows.map((chat) => (
            <ChatRow key={chat.id} chat={chat} unread={isChatUnread(chat, readCompletions[chatKey(deviceID, chat.id)])} selected={selectedChat === chat.id}
              active={lastActive[chat.id] ?? chat.updated ?? undefined} onView={onView} onOpenMenu={onOpenMenu} />
          ))}
          {rows.length === 0 && creations.length === 0 && <div className="project-empty">{s('noChatsInProject')}</div>}
        </div>
      </div>
    </div>
  )
})

const longPressMs = 450
const longPressMovePx = 10
const mobileSheetQuery = '(max-width: 640px)'

const ChatRow = memo(function ChatRow({ chat, unread, selected, active, onView, onOpenMenu }: {
  chat: RemoteChat
  unread: boolean
  selected: boolean
  active: string | undefined
  onView: (view: View) => void
  onOpenMenu: (chat: RemoteChat, point: { x: number; y: number }) => void
}) {
  const timer = useRef<number | null>(null)
  const start = useRef<{ x: number; y: number } | null>(null)
  const suppressClick = useRef(false)

  const clearTimer = () => {
    if (timer.current !== null) {
      window.clearTimeout(timer.current)
      timer.current = null
    }
  }
  useEffect(() => clearTimer, [])

  const onTouchStart = (event: TouchEvent<HTMLButtonElement>) => {
    suppressClick.current = false
    if (event.touches.length !== 1) {
      clearTimer()
      return
    }
    const touch = event.touches[0]
    start.current = { x: touch.clientX, y: touch.clientY }
    clearTimer()
    timer.current = window.setTimeout(() => {
      timer.current = null
      suppressClick.current = true
      onOpenMenu(chat, { x: touch.clientX, y: touch.clientY })
    }, longPressMs)
  }

  const onTouchMove = (event: TouchEvent<HTMLButtonElement>) => {
    if (timer.current === null || !start.current || event.touches.length !== 1) return
    const touch = event.touches[0]
    if (Math.hypot(touch.clientX - start.current.x, touch.clientY - start.current.y) > longPressMovePx) {
      clearTimer()
    }
  }

  const handleContextMenu = (event: MouseEvent<HTMLButtonElement>) => {
    event.preventDefault()
    clearTimer()
    onOpenMenu(chat, { x: event.clientX, y: event.clientY })
  }

  const handleClick = () => {
    if (suppressClick.current) {
      suppressClick.current = false
      return
    }
    onView({ kind: 'chat', id: chat.id })
  }

  const title = chat.title || s('newChat')
  const work = workLabel(chat)
  const tooltipKey = title + '\0' + (active ?? '')
  const [tooltip, setTooltip] = useState<{ key: string; text: string } | null>(null)
  const refreshTooltip = () => {
    const now = Date.now()
    const expiry = chat.web === true ? expiryDate(active) : null
    const showExpiry = expiry && expiry.getTime() > now
    const meta = [formatRelative(active, now), showExpiry ? t(`в облаке до ${formatDate(expiry)}`, `in the cloud until ${formatDate(expiry)}`) : null].filter(Boolean).join(' · ')
    setTooltip({ key: tooltipKey, text: meta ? title + '\n' + meta : title })
  }
  return (
    <button
      type="button"
      className={'chat-row' + (selected ? ' selected' : '')}
      aria-current={selected ? 'page' : undefined}
      title={tooltip?.key === tooltipKey ? tooltip.text : title}
      onMouseEnter={refreshTooltip}
      onFocus={refreshTooltip}
      onClick={handleClick}
      onContextMenu={handleContextMenu}
      onTouchStart={onTouchStart}
      onTouchMove={onTouchMove}
      onTouchEnd={clearTimer}
      onTouchCancel={clearTimer}
    >
      <span className="chat-row-title">{title}</span>
      {chat.chatSearch === true && <span className="tag">{s('searchBadge')}</span>}
      {chat.pinned === true && <Icon name="pin" size={12} className="chat-row-badge" label={s('pinnedInFavorites')} />}
      {chat.keepActive === true && <Icon name="lock" size={12} className="chat-row-badge" label={s('protectedFromAutoArchive')} />}
      {needsYou(chat) && <span className="dot attention" role="img" aria-label={s('actionRequired')} />}
      {work && <span className="spinner small" role="img" aria-label={work} title={work} />}
      {unread && !selected && !chat.running && !needsYou(chat) && (
        <span className="dot unread" role="img" aria-label={s('unreadResponse')} title={s('unreadResponse')} />
      )}
    </button>
  )
})

function ChatContextMenu({ engine, device, chat, point, onClose }: {
  engine: EngineLike
  device: RemoteDevice
  chat: RemoteChat
  point: { x: number; y: number }
  onClose: () => void
}) {
  const mobile = useMediaQuery(mobileSheetQuery)
  const popover = useRef<HTMLDivElement>(null)
  const closeTimer = useRef<number | null>(null)
  const [copied, setCopied] = useState<'id' | 'ref' | null>(null)
  const project = findProject(device, chat.project)
  const supportsActions = typeof chat.keepActive === 'boolean' || typeof chat.pinned === 'boolean'
  const blocked = engine.isBlocked(chatKey(device.id, chat.id))
  const disabled = !supportsActions || blocked

  useEffect(() => () => {
    if (closeTimer.current !== null) window.clearTimeout(closeTimer.current)
  }, [])

  useEffect(() => {
    const onPointerDown = (event: PointerEvent) => {
      if (popover.current?.contains(event.target as Node)) return
      onClose()
    }
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return
      event.preventDefault()
      event.stopPropagation()
      onClose()
    }
    document.addEventListener('pointerdown', onPointerDown)
    window.addEventListener('keydown', onKeyDown, true)
    return () => {
      document.removeEventListener('pointerdown', onPointerDown)
      window.removeEventListener('keydown', onKeyDown, true)
    }
  }, [onClose])

  const toggleKeepActive = () => {
    if (disabled) return
    const next = chat.keepActive !== true
    void engine.perform((owner) => commands.setKeepActive({ owner, device: device.id, project: chat.project }, chat.id, next))
    onClose()
  }

  const togglePin = () => {
    if (disabled) return
    const next = chat.pinned !== true
    void engine.perform((owner) => commands.setPinned({ owner, device: device.id, project: chat.project }, chat.id, next))
    onClose()
  }

  const toggleIdleTakeoverOptOut = () => {
    if (disabled || typeof chat.disableIdleTakeover !== 'boolean') return
    const next = !chat.disableIdleTakeover
    void engine.perform((owner) => commands.setIdleTakeoverOptOut({ owner, device: device.id, project: chat.project }, chat.id, next))
    onClose()
  }

  const copy = (kind: 'id' | 'ref', text: string) => {
    void navigator.clipboard?.writeText(text).then(() => {
      setCopied(kind)
      if (closeTimer.current !== null) window.clearTimeout(closeTimer.current)
      closeTimer.current = window.setTimeout(onClose, 450)
    }).catch(() => {})
  }

  let desktopStyle: CSSProperties | undefined
  if (!mobile) {
    const margin = 12
    const width = 268
    const estimatedHeight = 270
    const left = Math.max(margin, Math.min(point.x, window.innerWidth - width - margin))
    const top = Math.max(margin, Math.min(point.y, window.innerHeight - estimatedHeight - margin))
    desktopStyle = { position: 'fixed', left, top }
  }

  const title = chat.title || s('newChat')
  const menu = (
    <div
      ref={popover}
      className={mobile ? 'composer-popover composer-sheet' : 'composer-popover chat-context-popover'}
      role="menu"
      aria-label={s('chatActions')}
      style={desktopStyle}
    >
      {mobile ? (
        <div className="sheet-header">
          <span className="sheet-title ellipsis">{title}</span>
          <button type="button" className="icon-button small" onClick={onClose} aria-label={s('cancel')} title={s('cancel')}>
            <Icon name="close" size={14} />
          </button>
        </div>
      ) : (
        <div className="composer-popover-head ellipsis">{title}</div>
      )}
      <div className="composer-popover-list">
        <button
          type="button"
          role="menuitemcheckbox"
          aria-checked={chat.keepActive === true}
          className={'composer-menu-row' + (chat.keepActive === true ? ' selected' : '')}
          disabled={disabled}
          onClick={toggleKeepActive}
        >
          <Icon name="lock" size={14} className="composer-menu-row-icon" />
          <span className="composer-menu-row-text">
            <span className="composer-menu-row-title">{s('keepFromAutoArchive')}</span>
            <span className="composer-menu-row-summary">{s('keepFromAutoArchiveSummary')}</span>
          </span>
          {chat.keepActive === true && <Icon name="check" size={14} className="composer-menu-row-check" />}
        </button>
        <button
          type="button"
          role="menuitemcheckbox"
          aria-checked={chat.pinned === true}
          className={'composer-menu-row' + (chat.pinned === true ? ' selected' : '')}
          disabled={disabled}
          onClick={togglePin}
        >
          <Icon name="pin" size={14} className="composer-menu-row-icon" />
          <span className="composer-menu-row-text">
            <span className="composer-menu-row-title">{chat.pinned === true ? s('unpinFromFavorites') : s('pinToFavorites')}</span>
          </span>
          {chat.pinned === true && <Icon name="check" size={14} className="composer-menu-row-check" />}
        </button>
        {typeof chat.disableIdleTakeover === 'boolean' && (
          <button
            type="button"
            role="menuitemcheckbox"
            aria-checked={chat.disableIdleTakeover}
            className={'composer-menu-row' + (chat.disableIdleTakeover ? ' selected' : '')}
            disabled={disabled}
            onClick={toggleIdleTakeoverOptOut}
          >
            <Icon name="lock" size={14} className="composer-menu-row-icon" />
            <span className="composer-menu-row-text">
              <span className="composer-menu-row-title">{s('dontAnswerForMe')}</span>
              <span className="composer-menu-row-summary">{s('dontAnswerForMeSummary')}</span>
            </span>
            {chat.disableIdleTakeover && <Icon name="check" size={14} className="composer-menu-row-check" />}
          </button>
        )}
        <div className="composer-popover-divider" role="separator" />
        <div className="composer-popover-head">{s('forAgents')}</div>
        <button
          type="button"
          role="menuitem"
          className="composer-menu-row"
          onClick={() => copy('id', chatReferenceLink(chat.id))}
        >
          <Icon name={copied === 'id' ? 'check' : 'link'} size={14} className="composer-menu-row-icon" />
          <span className="composer-menu-row-text">
            <span className="composer-menu-row-title">{copied === 'id' ? s('copied') : s('copyChatID')}</span>
          </span>
        </button>
        <button
          type="button"
          role="menuitem"
          className="composer-menu-row"
          onClick={() => copy('ref', chatReferenceText(chat, project?.name))}
        >
          <Icon name={copied === 'ref' ? 'check' : 'copy'} size={14} className="composer-menu-row-icon" />
          <span className="composer-menu-row-text">
            <span className="composer-menu-row-title">{copied === 'ref' ? s('copied') : s('copyChatReference')}</span>
          </span>
        </button>
      </div>
      {!supportsActions && <div className="composer-note">{s('updateMacForChatActions')}</div>}
    </div>
  )

  return createPortal(
    mobile ? (
      <>
        <div className="sheet-backdrop" onClick={onClose} aria-hidden="true" />
        {menu}
      </>
    ) : menu,
    document.body,
  )
}

function needsYou(chat: RemoteChat): boolean {
  return chatState(chat).section === 'waiting'
}

/** What the chat's agent is doing, or null. Sub-agents and background tasks outlive the turn, so `running` alone misses them. */
function workLabel(chat: RemoteChat): string | null {
  if (chat.running) return s('running')
  return chatState(chat).reason === 'background' ? s('waitingForBackground') : null
}

/** A routine's chat that the project's Overview lists instead of the sidebar. */
function inSidebar(chat: RemoteChat): boolean {
  return chatState(chat).routine !== true
}
