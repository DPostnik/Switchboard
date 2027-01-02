import { memo, useCallback, useContext, useEffect, useMemo, useRef, useState, type CSSProperties, type MouseEvent, type ReactNode, type TouchEvent } from 'react'
import { createPortal } from 'react-dom'
import { language, t } from '../i18n'
import { s } from '../i18n/strings'
import { archiveChatPrefix, chatWaitingPrefix, commands, deleteChatPrefix, projectHiddenPrefix } from '../protocol/commands'
import { chatLinkID, chatReferenceLink } from '../protocol/links'
import { chatState, needsYouCount } from '../protocol/overview'
import { displayPastedTexts } from '../protocol/pastedText'
import type { MacRestart } from '../protocol/realtime'
import { chatKey } from '../protocol/receipts'
import { compareSidebarChats, expiryDate, favoriteChats, findProject, isChatUnread, listedChats, mergeProjectChats } from '../protocol/snapshot'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteGitStatus, RemoteProject, RemoteSidebarChat } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { waitsForRestart } from './ChatRestartIndicator'
import { ChoiceMenu } from './ComposerMenus'
import { AddProjectDialog, DirectConfirmDialog } from './DirectActionsContext'
import type { EngineLike } from './engineLike'
import { DeliveryNotice } from './Dock'
import { commandStatusText, formatClockTime, formatDate, formatFullDateTime, formatRelative } from './format'
import { overviewHostIndicator } from './HostBanners'
import { Icon, type IconName } from './Icon'
import { reasonText } from './OverviewCards'
import { ProviderIcon, providerOf } from './ProviderIcon'
import { latestOwnCommand, pendingCreations } from './selectors'
import { SheetModal } from './SheetModal'
import { useEngineSelector } from './useEngineSelector'
import { useMediaQuery } from './useMediaQuery'
import { useRestart } from './useReachability'
import type { View } from './Workspace'
import { store, stored } from './storage'
import { ShellContext, SidebarToggle } from './Toolbar'

interface Props {
  engine: EngineLike
  state?: EngineState
  device: RemoteDevice | undefined
  /** The app restart as the page knows it; without it the sidebar follows the engine itself. */
  restart?: MacRestart | null
  selectedProject: string
  onSelectProject: (id: string) => void
  view: View
  onView: (view: View) => void
  narrow: boolean
  onCloseDrawer: () => void
  hidden: boolean
}

function sameSidebarState(a: EngineState, b: EngineState): boolean {
  return (
    a === b || (
      a.synced === b.synced &&
      a.macs === b.macs &&
      a.connection === b.connection &&
      a.devices === b.devices &&
      a.commands === b.commands &&
      a.own === b.own &&
      a.receipts === b.receipts &&
      a.settledCreations === b.settledCreations &&
      a.lastActive === b.lastActive &&
      a.readCompletions === b.readCompletions
    )
  )
}

const expansionKey = 'switchboard.expanded'
/** Key of the hidden-projects section in the expansion map, beside project IDs. */
const hiddenSectionID = 'hidden-projects'

/** Key of the section with the projects that have nothing going on. */
const quietSectionID = 'quiet-projects'
/** A project without anything open leaves the active list this long after its last chat. */
const recentActivity = 3 * 86_400_000

/** Lowercased IDs of the projects that stay in the active list, kept in this browser only. */
const pinnedProjectsKey = 'switchboard.pinnedProjects'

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

function readPinnedProjects(): ReadonlySet<string> {
  try {
    const value = JSON.parse(stored(pinnedProjectsKey) || '[]') as unknown
    return new Set(Array.isArray(value) ? value.filter((id): id is string => typeof id === 'string') : [])
  } catch {
    return new Set()
  }
}

const searchLimit = 50

/** Chats on this page whose title, project name or ID contains every word of the query, latest first. Nothing leaves the browser. */
export function findChats(device: RemoteDevice | undefined, query: string): RemoteChat[] {
  const words = (chatLinkID(query) ?? query).toLowerCase().split(/\s+/).filter(Boolean)
  if (!device || words.length === 0) return []
  return listedChats(device)
    .filter((chat) => {
      const text = [chat.title, findProject(device, chat.project)?.name, chat.id].join('\n').toLowerCase()
      return words.every((word) => text.includes(word))
    })
    .sort((a, b) => (Date.parse(b.updated ?? '') || 0) - (Date.parse(a.updated ?? '') || 0))
}

function blurField(): void {
  const active = document.activeElement
  if (active instanceof HTMLTextAreaElement || active instanceof HTMLInputElement) active.blur()
}

function focusField(field: HTMLInputElement | null): void {
  field?.focus()
  field?.select()
}

/** The Mac app's sidebar: Overview, search, projects with their chats, and the other pages. */
export const Sidebar = memo(function Sidebar({ engine, state: stateProp, device, restart: restartProp, selectedProject, onSelectProject, view, onView, narrow, onCloseDrawer, hidden }: Props) {
  const selectedState = useEngineSelector(engine, (s) => s, sameSidebarState)
  const state = stateProp ?? selectedState
  const ownRestart = useRestart(state, device)
  const restart = restartProp === undefined ? ownRestart : restartProp
  const [expansion, setExpansion] = useState(readExpansion)
  const [pinnedProjects, setPinnedProjects] = useState(readPinnedProjects)
  const [menuTarget, setMenuTarget] = useState<({ x: number; y: number } & ({ chat: RemoteChat; paged: boolean } | { projectID: string })) | null>(null)
  const projects = device?.snapshot.projects ?? noProjects
  const visibleProjects = useMemo(() => projects.filter((project) => project.hidden !== true), [projects])
  const hiddenProjects = useMemo(() => projects.filter((project) => project.hidden === true), [projects])
  const hiddenOpen = expansion[hiddenSectionID] ?? false
  const quietOpen = expansion[quietSectionID] ?? false
  const pending = useMemo(() => (device ? pendingCreations(state, device) : noCreations), [device, state.commands, state.own, state.receipts, state.settledCreations])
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
  const onOverview = view.kind === 'overview' || view.kind === 'none'
  const selectedChat = view.kind === 'chat' ? view.id : null
  const [filter, setFilter] = useState('')
  // Only the drawer has the filter; a project that is gone or hidden no longer filters.
  const filtered = narrow ? visibleProjects.find((project) => project.id === filter) : undefined
  const { active: activeProjects, quiet: quietProjects } = useMemo(() => {
    const isActive = (project: RemoteProject) => {
      if (pinnedProjects.has(project.id.toLowerCase())) return true
      const chats = (chatsByProject.get(project.id.toLowerCase()) ?? noChats).filter(inSidebar), creations = creationsByProject.get(project.id.toLowerCase()) ?? noCreations
      const status = groupStatus([project], chats, creations, device?.id ?? '', state.readCompletions)
      return status.waiting || status.running || status.background || status.unread || chats.some((chat) => chat.id === selectedChat || Date.now() - Date.parse(lastActive[chat.id] ?? chat.updated ?? '') < recentActivity)
    }
    const active = visibleProjects.filter(isActive)
    // With nothing going on anywhere, one folded section would leave the list empty.
    return active.length === 0 ? { active: visibleProjects, quiet: noProjects } : { active, quiet: visibleProjects.filter((project) => !active.includes(project)) }
  }, [visibleProjects, chatsByProject, creationsByProject, device?.id, state.readCompletions, lastActive, selectedChat, pinnedProjects])
  const shownProjects = filtered ? [filtered] : activeProjects
  const pinnedChats = useMemo(() => favoriteChats(device).filter((chat) => !filtered || chat.project.toLowerCase() === filtered.id.toLowerCase()), [device, filtered])
  const [query, setQuery] = useState('')
  const searching = query.trim() !== ''
  const found = useMemo(() => findChats(device, query), [device, query])
  const waiting = useMemo(() => needsYouCount(device), [device])
  const lang = language()
  // The label follows the language.
  const hostIndicator = useMemo(() => overviewHostIndicator(device), [device, lang])
  const chatTarget = menuTarget && 'chat' in menuTarget ? menuTarget : null
  // A chat that was loaded on demand is not in the snapshot.
  const menuChat = chatTarget ? device?.snapshot.chats.find((chat) => chat.id === chatTarget.chat.id) ?? (chatTarget.paged ? chatTarget.chat : undefined) : undefined
  const menuProject = menuTarget && 'projectID' in menuTarget ? projects.find((project) => project.id === menuTarget.projectID) : undefined

  const search = useRef<HTMLInputElement>(null)
  /** In a wide window the search field appears only on Cmd+K. */
  const [searchOpen, setSearchOpen] = useState(false)
  const { toggleSidebar } = useContext(ShellContext)
  useEffect(() => {
    if (narrow) return
    const onKeyDown = (event: KeyboardEvent) => {
      // The physical key: other keyboard layouts report another letter.
      if (event.code !== 'KeyK' || !(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey) return
      if (document.querySelector('[aria-modal="true"]')) return
      event.preventDefault()
      uiActions.record({ element: UIElementID.paletteOpen, action: 'shortcut', category: 'palette' })
      setSearchOpen(true)
      if (hidden) toggleSidebar()
      else focusField(search.current)
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [narrow, hidden, toggleSidebar])
  useEffect(() => {
    if (searchOpen && !hidden) focusField(search.current)
  }, [searchOpen, hidden])
  const openFound = useCallback((next: View) => {
    if (next.kind === 'chat') {
      const matched = device?.snapshot.chats.find((chat) => chat.id === next.id)
      uiActions.record({ element: UIElementID.paletteSelect, action: 'submit', category: 'palette', project: matched?.project, chat: next.id })
    }
    setQuery('')
    setSearchOpen(false)
    onView(next)
  }, [device, onView])
  const openChatMenu = useCallback((chat: RemoteChat, point: { x: number; y: number }) => {
    blurField()
    setMenuTarget({ chat, paged: device?.snapshot.chats.some((value) => value.id === chat.id) !== true, x: point.x, y: point.y })
  }, [device?.snapshot.chats])
  const openProjectMenu = useCallback((projectID: string, point: { x: number; y: number }) => {
    blurField()
    setMenuTarget({ projectID, ...point })
  }, [])
  const closeMenu = useCallback(() => setMenuTarget(null), [])
  const [adding, setAdding] = useState(false)

  const toggleExpansion = useCallback((id: string, open: boolean) => {
    uiActions.record({
      element: UIElementID.navSidebarProjectToggle,
      action: 'toggle',
      category: 'navigation',
      project: id === hiddenSectionID || id === quietSectionID ? undefined : id,
      target: id === hiddenSectionID || id === quietSectionID ? id : undefined,
      outcome: open ? 'collapse' : 'expand',
    })
    setExpansion((prev) => {
      const next = { ...prev, [id]: !open }
      store(expansionKey, JSON.stringify(next))
      return next
    })
  }, [])

  const togglePin = useCallback((projectID: string, pinned: boolean) => {
    uiActions.record({ element: UIElementID.navSidebarProjectPin, action: 'toggle', category: 'navigation', project: projectID, outcome: pinned ? 'unpin' : 'pin' })
    setPinnedProjects((prev) => {
      const next = new Set(prev)
      if (pinned) next.delete(projectID.toLowerCase())
      else next.add(projectID.toLowerCase())
      store(pinnedProjectsKey, JSON.stringify([...next]))
      return next
    })
  }, [])

  const chooseFilter = (id: string) => {
    setFilter(id)
    if (!id) return
    onSelectProject(id)
    if (expansion[id] === false) toggleExpansion(id, false)
  }

  const toggleProject = useCallback((projectID: string, open: boolean) => {
    toggleExpansion(projectID, open)
    onSelectProject(projectID)
  }, [onSelectProject, toggleExpansion])

  const newChatInProject = useCallback((projectID: string) => {
    uiActions.record({ element: UIElementID.navNewChat, action: 'click', category: 'navigation', project: projectID, outcome: 'project_row' })
    onSelectProject(projectID)
    onView({ kind: 'new' })
  }, [onSelectProject, onView])

  const projectGroup = (device: RemoteDevice, project: RemoteProject) => {
    const chats = chatsByProject.get(project.id.toLowerCase()) ?? noChats
    const creations = creationsByProject.get(project.id.toLowerCase()) ?? noCreations
    const has = chats.some(inSidebar) || creations.length > 0
    const open = expansion[project.id] ?? has
    const hasSelected = selectedChat !== null
      && (chats.some((chat) => chat.id === selectedChat) || creations.some((command) => command.chat === selectedChat)
        // Only the group knows the chats that it loaded on demand.
        || !device.snapshot.chats.some((chat) => chat.id === selectedChat))
    const selected = selectedProject === project.id
    return (
      <ProjectGroup key={device.id + '|' + project.id} engine={engine} restart={restart} deviceID={device.id} project={project} chats={chats} creations={creations} open={open} pinned={pinnedProjects.has(project.id.toLowerCase())}
        selected={selected} highlighted={selected && !selectedChat} selectedChat={hasSelected ? selectedChat : null}
        lastActive={lastActive} readCompletions={state.readCompletions} lang={language()}
        onToggleProject={toggleProject} onTogglePin={togglePin} onNewChatInProject={newChatInProject}
        onView={onView} onOpenMenu={openChatMenu} onOpenProjectMenu={openProjectMenu} />
    )
  }

  return (
    <aside className="sidebar" id="sidebar" aria-hidden={hidden || undefined} inert={hidden || undefined}>
      <div className="sidebar-head">
        <button type="button" className={'nav-row' + (onOverview ? ' selected' : '')} disabled={!device}
          aria-current={onOverview ? 'page' : undefined} onClick={() => { uiActions.record({ element: UIElementID.navOverview, action: 'click', category: 'navigation' }); onView({ kind: 'overview' }) }}>
          <Icon name="home" />
          <span>{s('overview')}</span>
          <span className="nav-trailing">
            {hostIndicator && <span className={'dot ' + hostIndicator.tone} role="img" aria-label={hostIndicator.label} title={hostIndicator.label} />}
            {waiting > 0 && <span className="nav-badge" aria-label={t(`Ждёт тебя: ${waiting}`, `Waiting for you: ${waiting}`)}>{waiting}</span>}
          </span>
        </button>
        {narrow ? (
          <button type="button" className="icon-button" onClick={onCloseDrawer} aria-label={s('closeSidebar')} title={s('closeSidebar')}>
            <Icon name="close" size={16} />
          </button>
        ) : <SidebarToggle />}
      </div>
      {(narrow || searchOpen) && <div className="sidebar-search">
        <Icon name="search" size={14} />
        <input ref={search} type="search" value={query} placeholder={s('searchChats')} aria-label={s('searchChats')} autoComplete="off" spellCheck={false}
          onChange={(event) => setQuery(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === 'Escape' && query) {
              // The first Escape clears the field; the next one closes the drawer.
              event.preventDefault()
              event.stopPropagation()
              setQuery('')
            } else if (event.key === 'Escape' && !narrow) setSearchOpen(false)
            else if (event.key === 'Enter' && !event.nativeEvent.isComposing && found[0]) openFound({ kind: 'chat', id: found[0].id })
          }} />
        {(query || !narrow) && (
          <button type="button" className="icon-button small" onClick={() => { setQuery(''); if (query) search.current?.focus(); else setSearchOpen(false) }} aria-label={s(query ? 'searchClear' : 'close')} title={s(query ? 'searchClear' : 'close')}>
            <Icon name="close" size={12} />
          </button>
        )}
      </div>}
      {!anyWeb && state.synced && device && <p className="sidebar-notice">{s('noWebSupport')}</p>}
      {searching ? (
        <div className="sidebar-scroll" role="region" aria-label={s('searchResults')}>
          {found.slice(0, searchLimit).map((chat) => (
            <ChatRow key={chat.id} chat={chat} restart={restart} detail={findProject(device!, chat.project)?.name} unread={isChatUnread(chat, state.readCompletions[chatKey(device!.id, chat.id)])}
              selected={selectedChat === chat.id} active={lastActive[chat.id] ?? chat.updated ?? undefined} onView={openFound} onOpenMenu={openChatMenu} />
          ))}
          <p className="sidebar-search-note" role="status">
            {found.length === 0 ? s('searchEmpty') : found.length > searchLimit ? t(`Показаны ${searchLimit} из ${found.length}. Уточни запрос.`, `Showing ${searchLimit} of ${found.length}. Refine the search.`) : ''}
          </p>
        </div>
      ) : <div className="sidebar-scroll">
        {device && pinnedChats.length > 0 && (
          <>
            <div className="section-header">{s('favorites')}</div>
            <div className="favorites-list">
              {pinnedChats.map((chat) => (
                <ChatRow key={'fav-' + chat.id} chat={chat} restart={restart} unread={isChatUnread(chat, state.readCompletions[chatKey(device.id, chat.id)])} selected={selectedChat === chat.id}
                  active={lastActive[chat.id] ?? chat.updated ?? undefined} onView={onView} onOpenMenu={openChatMenu} />
              ))}
            </div>
          </>
        )}
        {device && (
          <div className="section-header sidebar-projects-head">
            <span>{s('projects')}</span>
            {narrow && visibleProjects.length > 1 && (
              <ChoiceMenu icon="folder" label={s('project')} value={filtered?.id ?? ''} onChange={chooseFilter} direction="down" triggerClassName="select-trigger"
                options={[{ id: '', label: s('allProjects') }, ...visibleProjects.map((project) => ({ id: project.id, label: project.name }))]} />
            )}
            <button type="button" className="row-tool" aria-haspopup="dialog" aria-label={s('addProject')} title={s('addProject')} onClick={() => setAdding(true)}>
              <span className="add-project-sign" aria-hidden="true">+</span>
            </button>
          </div>
        )}
        {device && !filtered && quietProjects.length > 0 && <div className="section-subheader">{s('activeProjects')}</div>}
        {device && shownProjects.map((project) => projectGroup(device, project))}
        {device && !filtered && quietProjects.length > 0 && (
          <>
            <button type="button" className="section-subheader section-toggle" aria-expanded={quietOpen} onClick={() => toggleExpansion(quietSectionID, quietOpen)}>
              <Icon name="chevronRight" size={12} className={'chevron' + (quietOpen ? ' open' : '')} />
              <span>{s('otherProjects')}</span>
              <span className="section-count">{quietProjects.length}</span>
            </button>
            {quietOpen && quietProjects.map((project) => projectGroup(device, project))}
          </>
        )}
        {device && !filtered && hiddenProjects.length > 0 && (
          <>
            <button type="button" className="section-subheader section-toggle" aria-expanded={hiddenOpen} onClick={() => toggleExpansion(hiddenSectionID, hiddenOpen)}>
              <Icon name="chevronRight" size={12} className={'chevron' + (hiddenOpen ? ' open' : '')} />
              <span>{s('hiddenProjects')}</span>
              {!hiddenOpen && <GroupStatus status={groupStatus(hiddenProjects, hiddenChats, hiddenCreations, device.id, state.readCompletions)} />}
            </button>
            {hiddenOpen && hiddenProjects.map((project) => projectGroup(device, project))}
          </>
        )}
      </div>}
      {device && menuTarget && menuChat && (
        <ChatContextMenu engine={engine} device={device} chat={menuChat} point={menuTarget} onClose={closeMenu} />
      )}
      {device && menuTarget && menuProject && (
        <ProjectMenu engine={engine} device={device} project={menuProject} point={menuTarget} onView={onView} onClose={closeMenu} />
      )}
      {adding && <AddProjectDialog onClose={() => setAdding(false)} onAdded={(id) => { if (id) onSelectProject(id) }} />}
      <div className="sidebar-footer">
        <button type="button" className={'icon-button' + (view.kind === 'routines' ? ' active' : '')} disabled={!device}
          aria-label={s('routines')} title={s('routines')} aria-current={view.kind === 'routines' ? 'page' : undefined} onClick={() => { uiActions.record({ element: UIElementID.navJobs, action: 'click', category: 'navigation' }); onView({ kind: 'routines' }) }}>
          <Icon name="calendarClock" size={18} />
        </button>
        <button type="button" className={'icon-button' + (view.kind === 'archive' ? ' active' : '')} disabled={!device}
          aria-label={s('archive')} title={s('archive')} aria-current={view.kind === 'archive' ? 'page' : undefined} onClick={() => { uiActions.record({ element: UIElementID.navArchive, action: 'click', category: 'navigation' }); onView({ kind: 'archive' }) }}>
          <Icon name="archiveBox" size={18} />
        </button>
        <button type="button" className={'icon-button' + (view.kind === 'limits' ? ' active' : '')} disabled={!device}
          aria-label={s('limitsNav')} title={s('limitsNav')} aria-current={view.kind === 'limits' ? 'page' : undefined} onClick={() => { uiActions.record({ element: UIElementID.navLimits, action: 'click', category: 'navigation' }); onView({ kind: 'limits' }) }}>
          <Icon name="gauge" size={18} />
        </button>
        <button type="button" className={'icon-button' + (view.kind === 'settings' ? ' active' : '')}
          aria-label={s('settings')} title={s('settings')} aria-current={view.kind === 'settings' ? 'page' : undefined} onClick={() => { uiActions.record({ element: UIElementID.navSettings, action: 'click', category: 'navigation' }); onView({ kind: 'settings' }) }}>
          <Icon name="sliders" size={18} />
        </button>
      </div>
    </aside>
  )
})

interface GroupStatusValue { waiting: boolean; running: boolean; background: boolean; unread: boolean }

function groupStatus(projects: RemoteProject[], chats: RemoteChat[], creations: RemoteCommand[], deviceID: string,
  readCompletions: Readonly<Record<string, string>>): GroupStatusValue {
  const waiting = chats.some(needsYou) || projects.some((project) => (project.attention?.length ?? 0) > 0)
  const rows = chats.filter(inSidebar)
  const busy = rows.some((chat) => chat.running) || creations.length > 0
  const background = rows.some(hasBackground)
  const unread = !waiting && !busy && rows.some((chat) => isChatUnread(chat, readCompletions[chatKey(deviceID, chat.id)]))
  return { waiting, running: busy, background, unread }
}

/** What the chats of a collapsed group are doing. */
function GroupStatus({ status }: { status: GroupStatusValue }) {
  return (
    <>
      {status.waiting && <span className="dot attention" role="img" aria-label={s('actionRequired')} title={s('actionRequired')} />}
      {status.running && <span className="spinner small" role="img" aria-label={s('running')} title={s('running')} />}
      {status.background && <Mark icon="terminal" label={s('projectBackground')} />}
      {status.unread && <span className="dot unread" role="img" aria-label={s('unreadResponse')} title={s('unreadResponse')} />}
    </>
  )
}

/** A small icon with a tooltip that screen readers also read. */
function Mark({ icon, label, tone = '' }: { icon: IconName; label: string; tone?: '' | 'attention' | 'problem' }) {
  return <span className={'row-mark ' + tone} role="img" aria-label={label} title={label}><Icon name={icon} size={13} /></span>
}

function GitBadge({ git }: { git: RemoteGitStatus }) {
  const ahead = git.ahead ?? 0, behind = git.behind ?? 0, changed = git.changed ?? 0
  const label = [
    git.detached ? t(`Коммит без ветки: ${git.branch}`, `Detached commit: ${git.branch}`) : t(`Ветка: ${git.branch}`, `Branch: ${git.branch}`),
    ahead > 0 && t(`Не отправлено коммитов: ${ahead}`, `Commits ahead: ${ahead}`),
    behind > 0 && t(`Не получено коммитов: ${behind}`, `Commits behind: ${behind}`),
    changed > 0 && t(`Изменено файлов: ${changed}`, `Changed files: ${changed}`),
  ].filter(Boolean).join('\n')
  return (
    <span className="git-badge" role="img" aria-label={label} title={label}>
      <Icon name="branch" size={11} />
      <span className="ellipsis">{git.branch}</span>
      {(ahead > 0 || behind > 0) && <span className="git-counts">{[ahead > 0 && `↑${ahead}`, behind > 0 && `↓${behind}`].filter(Boolean).join(' ')}</span>}
    </span>
  )
}

interface ProjectPages { chats: RemoteSidebarChat[]; total: number; nextOffset: number | null }

/** The project's chats that the snapshot leaves out, loaded page by page on demand. */
function useProjectPages(engine: EngineLike, deviceID: string, project: RemoteProject, live: RemoteChat[]) {
  const [pages, setPages] = useState<ProjectPages | null>(null)
  const [status, setStatus] = useState<'ready' | 'loading' | 'failed'>('ready')
  const chats = useMemo(() => mergeProjectChats(live, pages?.chats ?? []), [live, pages])
  /** Only the answer to the latest request counts. */
  const request = useRef(0)
  useEffect(() => () => { request.current += 1 }, [])

  /** Reads the page after `from`, and further pages until `until` chats are read. */
  const read = async (from: ProjectPages | null, until = 0): Promise<ProjectPages> => {
    if (!engine.fetchProjectChats) throw new Error('unsupported')
    let value = from, restarted = false
    for (;;) {
      const offset = value?.nextOffset ?? 0
      const page = await engine.fetchProjectChats(deviceID, project.id, offset)
      if (value && page.total !== value.total && !restarted) {
        // The list changed, so its positions moved: a page read by the old position could miss a chat.
        restarted = true
        until = Math.max(until, offset + 1)
        value = null
        continue
      }
      const known = new Set(value?.chats.map((chat) => chat.id))
      value = { chats: [...value?.chats ?? [], ...page.chats.filter((chat) => !known.has(chat.id))], total: page.total, nextOffset: page.nextOffset ?? null }
      if (value.nextOffset === null || value.nextOffset >= until) return value
    }
  }
  const run = async (load: () => Promise<ProjectPages>, quiet = false) => {
    const id = ++request.current
    if (!quiet) setStatus('loading')
    try {
      const next = await load()
      if (id !== request.current) return
      setPages(next)
      setStatus('ready')
    } catch {
      if (id === request.current && !quiet) setStatus('failed')
    }
  }
  const showMore = () => {
    if (status === 'loading') return
    const shown = new Set(chats.map((chat) => chat.id))
    void run(async () => {
      const next = await read(pages)
      // The first page often has only chats that the snapshot already lists.
      const adds = mergeProjectChats([], next.chats).some((chat) => !shown.has(chat.id) && inSidebar(chat))
      return adds || next.nextOffset === null ? next : read(next)
    })
  }

  // A chat that was created, archived or deleted moves the others and must not stay in the loaded pages.
  const reload = useRef(() => {})
  reload.current = () => {
    if (pages && status !== 'loading' && project.chatCount !== pages.total) void run(() => read(null, pages.nextOffset ?? pages.total), true)
  }
  useEffect(() => reload.current(), [project.chatCount])

  const hasMore = engine.fetchProjectChats !== undefined && (pages ? pages.nextOffset !== null : (project.chatCount ?? 0) > live.length)
  return { chats, hasMore, status, showMore }
}

interface GroupProps {
  engine: EngineLike
  deviceID: string
  restart: MacRestart | null
  project: RemoteProject
  chats: RemoteChat[]
  creations: RemoteCommand[]
  open: boolean
  /** Stays in the active list when nothing is going on in it. */
  pinned: boolean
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
  onTogglePin: (projectID: string, pinned: boolean) => void
  onView: (view: View) => void
  onOpenMenu: (chat: RemoteChat, point: { x: number; y: number }) => void
  onOpenProjectMenu: (projectID: string, point: { x: number; y: number }) => void
}

const ProjectGroup = memo(function ProjectGroup({ engine, restart, deviceID, project, chats, creations, open, pinned, selected, highlighted, selectedChat, lastActive, readCompletions, onToggleProject, onTogglePin, onNewChatInProject, onView, onOpenMenu, onOpenProjectMenu }: GroupProps) {
  const status = groupStatus([project], chats, creations, deviceID, readCompletions)
  const pages = useProjectPages(engine, deviceID, project, chats)
  const rows = pages.chats.filter(inSidebar)
  const live = new Set(chats.map((chat) => chat.id))
  /** Opens a chat that the snapshot lacks: the Mac lists it for the web first. */
  const openPaged = useCallback((view: View) => {
    if (view.kind === 'chat' && !isWaitingForMac(latestOwnCommand(engine.getState(), deviceID, view.id, ['restore']))) {
      void engine.perform((owner) => commands.restore({ owner, device: deviceID, project: project.id }, view.id))
    }
    onView(view)
  }, [engine, deviceID, project.id, onView])
  // An older Mac does not take the command.
  const canHide = project.chatCount != null
  const press = useContextPress((point) => { if (canHide) onOpenProjectMenu(project.id, point) })
  const canCreate = project.canUseWeb === true && project.canCreateChat !== false
  const listID = 'project-chats-' + project.id
  return (
    <div className="project-group">
      <div className={'project-row' + (highlighted ? ' selected' : '')}>
        <button type="button" className="project-toggle" aria-expanded={open} aria-controls={listID}
          {...press.handlers} onClick={() => { if (!press.suppressed()) onToggleProject(project.id, open) }}>
          <Icon name="chevronRight" size={12} className={'chevron' + (open ? ' open' : '')} />
          <Icon name={selected ? 'folderFill' : 'folder'} className="folder-icon" />
          <span className="project-titles">
            <span className="project-name ellipsis" title={project.name}>{project.name}</span>
            {project.git && <GitBadge git={project.git} />}
          </span>
          {project.folderMissing === true && <Mark icon="warning" tone="attention" label={s('projectFolderMissing')} />}
          <GroupStatus status={open ? { ...status, running: false, unread: false } : status} />
        </button>
        {project.hidden !== true && (
          <button type="button" className="row-tool project-pin" aria-pressed={pinned} title={s(pinned ? 'unpinProject' : 'pinProject')}
            aria-label={t(`Закрепить проект ${project.name}`, `Pin ${project.name}`)} onClick={() => onTogglePin(project.id, pinned)}>
            <Icon name="pin" size={14} />
          </button>
        )}
        {canHide && (
          <button type="button" className="row-tool" aria-haspopup="menu" title={s('projectActions')} aria-label={t(`Действия с проектом ${project.name}`, `Actions for ${project.name}`)}
            onClick={(event) => {
              const { left, bottom } = event.currentTarget.getBoundingClientRect()
              onOpenProjectMenu(project.id, { x: left, y: bottom + 4 })
            }}>
            <Icon name="more" />
          </button>
        )}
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
              {command.settings?.options.model && <ProviderIcon provider={providerOf({ id: command.settings.options.model })} size={13} tinted />}
              <span className="chat-row-title">{displayPastedTexts(command.text).split('\n')[0].slice(0, 80) || s('newChat')}</span>
              <span className="spinner small" role="img" aria-label={s('starting')} title={s('starting')} />
            </button>
          ))}
          {rows.map((chat) => (
            <ChatRow key={chat.id} chat={chat} restart={restart} unread={isChatUnread(chat, readCompletions[chatKey(deviceID, chat.id)])} selected={selectedChat === chat.id}
              active={lastActive[chat.id] ?? chat.updated ?? undefined} onView={live.has(chat.id) ? onView : openPaged} onOpenMenu={onOpenMenu} />
          ))}
          {pages.hasMore && (
            <button type="button" className="show-more" disabled={pages.status === 'loading'} aria-busy={pages.status === 'loading' || undefined} onClick={() => {
              uiActions.record({ element: UIElementID.navSidebarShowMore, action: 'click', category: 'navigation', project: project.id })
              pages.showMore()
            }}>
              {s(pages.status === 'loading' ? 'loading' : 'showMoreChats')}
            </button>
          )}
          {pages.status === 'failed' && <div className="project-empty" role="alert">{s('showMoreChatsFailed')}</div>}
          {rows.length === 0 && creations.length === 0 && !pages.hasMore && <div className="project-empty">{s('noChatsInProject')}</div>}
        </div>
      </div>
    </div>
  )
})

const longPressMs = 450
const longPressMovePx = 10
const mobileSheetQuery = '(max-width: 640px)'

/** Opens a menu on a right click or a long press; `suppressed` is true once for the click that ends the press. */
function useContextPress(onOpen: (point: { x: number; y: number }) => void) {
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
      onOpen({ x: touch.clientX, y: touch.clientY })
    }, longPressMs)
  }

  const onTouchMove = (event: TouchEvent<HTMLButtonElement>) => {
    if (timer.current === null || !start.current || event.touches.length !== 1) return
    const touch = event.touches[0]
    if (Math.hypot(touch.clientX - start.current.x, touch.clientY - start.current.y) > longPressMovePx) {
      clearTimer()
    }
  }

  const onContextMenu = (event: MouseEvent<HTMLButtonElement>) => {
    event.preventDefault()
    clearTimer()
    onOpen({ x: event.clientX, y: event.clientY })
  }

  return {
    handlers: { onTouchStart, onTouchMove, onTouchEnd: clearTimer, onTouchCancel: clearTimer, onContextMenu },
    suppressed: () => {
      const value = suppressClick.current
      suppressClick.current = false
      return value
    },
  }
}

const ChatRow = memo(function ChatRow({ chat, restart, detail, unread, selected, active, onView, onOpenMenu }: {
  chat: RemoteChat
  restart: MacRestart | null
  /** Shown after the title, e.g. the project of a found chat. */
  detail?: string
  unread: boolean
  selected: boolean
  active: string | undefined
  onView: (view: View) => void
  onOpenMenu: (chat: RemoteChat, point: { x: number; y: number }) => void
}) {
  const press = useContextPress((point) => onOpenMenu(chat, point))

  const handleClick = () => {
    if (press.suppressed()) return
    uiActions.record({
      element: UIElementID.navChat,
      action: 'click',
      category: 'navigation',
      project: chat.project,
      chat: chat.id,
      outcome: detail ? 'search' : chat.pinned === true ? 'favorite' : 'sidebar',
    })
    onView({ kind: 'chat', id: chat.id })
  }

  const title = chat.title || s('newChat')
  const status = chatStatus(chat, restart)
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
      {...press.handlers}
    >
      <ProviderIcon provider={providerOf({ agent: chat.agent, id: chat.settings?.options.model })} size={13} tinted />
      <span className="chat-row-title">{title}</span>
      {detail && <span className="chat-row-detail ellipsis">{detail}</span>}
      {chat.chatSearch === true && <span className="tag">{s('searchBadge')}</span>}
      {chat.pinned === true && <Icon name="pin" size={12} className="chat-row-badge" label={s('pinnedInFavorites')} />}
      {chat.keepActive === true && <Icon name="lock" size={12} className="chat-row-badge" label={s('protectedFromAutoArchive')} />}
      {status === 'running' ? <span className="spinner small" role="img" aria-label={s('running')} title={s('running')} />
        : status && <Mark icon={status.icon} tone={status.tone} label={status.label} />}
      {status !== 'running' && status?.time && <span className="chat-row-time">{status.time}</span>}
      {unread && !selected && !chat.running && !needsYou(chat) && (
        <span className="dot unread" role="img" aria-label={s('unreadResponse')} title={s('unreadResponse')} />
      )}
    </button>
  )
})

function sameCommandState(a: EngineState, b: EngineState): boolean {
  return a.commands === b.commands && a.own === b.own && a.receipts === b.receipts && a.undelivered === b.undelivered
    && a.inFlight === b.inFlight && a.chatErrors === b.chatErrors
}

const isWaitingForMac = (command: RemoteCommand | undefined): boolean => command?.status === 'pending' || command?.status === 'claimed'
const isFailed = (command: RemoteCommand | undefined): command is RemoteCommand => command?.status === 'rejected' || command?.status === 'uncertain'

/** Asks before a chat is deleted for good, then shows what the Mac did. A command with an unknown outcome is never sent a second time from here. */
export function DeleteChatSheet({ engine, device, chat, onClose, onDeleted }: {
  engine: EngineLike
  device: RemoteDevice
  chat: Pick<RemoteChat, 'id' | 'project' | 'title'>
  onClose: () => void
  onDeleted: () => void
}) {
  const state = useEngineSelector(engine, (value) => value, sameCommandState)
  const column = deleteChatPrefix + chat.id
  const key = chatKey(device.id, column)
  const [sentID, setSentID] = useState<string | null>(null)
  const latest = latestOwnCommand(state, device.id, column)
  // An earlier attempt that ended does not count; one that the Mac still has does.
  const command = isWaitingForMac(latest) || latest?.id === sentID ? latest : undefined
  const busy = state.inFlight.has(key) || isWaitingForMac(command)
  const done = command?.status === 'submitted'
  const failed = command && !busy && !done ? command.status : null
  const deleted = useRef(onDeleted)
  deleted.current = onDeleted
  useEffect(() => { if (done) deleted.current() }, [done])

  const confirm = () => {
    if (busy || engine.isBlocked(key)) return
    void engine.perform((owner) => {
      const value = commands.deleteChat({ owner, device: device.id, project: chat.project }, chat.id, true)
      // Known before the outcome, so a delivery that is confirmed only later still counts as this attempt.
      setSentID(value.id)
      return value
    })
  }

  return (
    <SheetModal title={s('deleteChatTitle')} onClose={onClose} footer={
      <>
        <button type="button" className="button" onClick={onClose}>{s(command ? 'close' : 'cancel')}</button>
        {!failed && (
          <button type="button" className="button danger" disabled={busy || done || engine.isBlocked(key)} onClick={confirm}>
            {busy ? s('deletingChat') : s('deleteChatConfirm')}
          </button>
        )}
      </>
    }>
      <strong className="delete-chat-name">{chat.title || s('newChat')}</strong>
      <p>{s('deleteChatText')}</p>
      {busy && command && <p className="status-line wait" role="status">{commandStatusText(command)}</p>}
      {failed && <p className="status-line bad" role="alert">{s(failed === 'rejected' ? 'deleteChatRejected' : 'deleteChatUncertain')}</p>}
      <DeliveryNotice engine={engine} state={state} keyValue={key} />
    </SheetModal>
  )
}

export const chatMenuWidth = 268
/** Reasons of a waiting chat that the user can settle without an answer (`dismiss_chat_waiting`). */
const settledReasons = ['reply', 'failed', 'coordinatorPaused']

export function ChatContextMenu({ engine, device, chat, point, onClose }: {
  engine: EngineLike
  device: RemoteDevice
  chat: RemoteChat
  point: { x: number; y: number }
  onClose: () => void
}) {
  const closeTimer = useRef<number | null>(null)
  const [copied, setCopied] = useState(false)
  const supportsActions = typeof chat.keepActive === 'boolean' || typeof chat.pinned === 'boolean'
  const blocked = engine.isBlocked(chatKey(device.id, chat.id))
  const disabled = !supportsActions || blocked
  const state = useEngineSelector(engine, (value) => value, sameCommandState)
  const [confirming, setConfirming] = useState(false)
  const archiving = latestOwnCommand(state, device.id, archiveChatPrefix + chat.id)
  const settling = latestOwnCommand(state, device.id, chatWaitingPrefix + chat.id)
  const archiveKey = chatKey(device.id, archiveChatPrefix + chat.id)
  const waitingKey = chatKey(device.id, chatWaitingPrefix + chat.id)
  const { section, reason } = chatState(chat)
  const canDismiss = section === 'waiting' && settledReasons.includes(reason ?? '')
  const canResolve = canDismiss || (section === 'waiting' && reason === 'important')
  const cannotSettle = blocked || engine.isBlocked(waitingKey) || isWaitingForMac(settling)
  const special = chat.coordinator === true || chat.wakeupAudit === true
  // A Mac that reports `canDelete` leaves `canArchive` out for a chat that it never archives.
  const archivable = !special && (chat.canArchive != null || chat.canDelete == null)
  const cannotArchive = blocked || chat.canArchive === false || chat.running || engine.isBlocked(archiveKey) || isWaitingForMac(archiving)
  const cannotDelete = blocked || chat.canDelete === false || chat.running

  useEffect(() => () => {
    if (closeTimer.current !== null) window.clearTimeout(closeTimer.current)
  }, [])

  const toggleKeepActive = () => {
    if (disabled) return
    const next = chat.keepActive !== true
    uiActions.record({ element: UIElementID.chatKeepActiveToggle, action: 'toggle', category: 'chat', project: chat.project, chat: chat.id, outcome: next ? 'on' : 'off' })
    void engine.perform((owner) => commands.setKeepActive({ owner, device: device.id, project: chat.project }, chat.id, next))
    onClose()
  }

  const togglePin = () => {
    if (disabled) return
    const next = chat.pinned !== true
    uiActions.record({ element: UIElementID.chatPinToggle, action: 'toggle', category: 'chat', project: chat.project, chat: chat.id, outcome: next ? 'on' : 'off' })
    void engine.perform((owner) => commands.setPinned({ owner, device: device.id, project: chat.project }, chat.id, next))
    onClose()
  }

  const settle = (resolved: boolean) => {
    if (cannotSettle) return
    uiActions.record({ element: UIElementID.overviewWaitingDismiss, action: 'dismiss', category: 'chat', project: chat.project, chat: chat.id, outcome: resolved ? 'resolved' : 'not_relevant' })
    void engine.perform((owner) => commands.dismissChatWaiting({ owner, device: device.id, project: chat.project }, chat.id, resolved))
    onClose()
  }

  const archive = () => {
    if (cannotArchive) return
    uiActions.record({ element: UIElementID.chatArchive, action: 'click', category: 'chat', project: chat.project, chat: chat.id })
    void engine.perform((owner) => commands.archiveChat({ owner, device: device.id, project: chat.project }, chat.id))
    onClose()
  }

  const copyID = () => {
    uiActions.record({ element: UIElementID.chatCopyRef, action: 'click', category: 'chat', project: chat.project, chat: chat.id, outcome: 'id' })
    void navigator.clipboard?.writeText(chatReferenceLink(chat.id)).then(() => {
      setCopied(true)
      if (closeTimer.current !== null) window.clearTimeout(closeTimer.current)
      closeTimer.current = window.setTimeout(onClose, 450)
    }).catch(() => {})
  }

  if (confirming) return <DeleteChatSheet engine={engine} device={device} chat={chat} onClose={onClose} onDeleted={onClose} />

  return (
    <ContextMenu title={chat.title || s('newChat')} label={s('chatActions')} point={point} height={canResolve ? 424 : 364} onClose={onClose}>
      <div className="composer-popover-list chat-menu-list">
        {canResolve && (
          <button type="button" role="menuitem" className="composer-menu-row" disabled={cannotSettle} onClick={() => settle(true)}>
            <Icon name="checkCircle" size={14} className="composer-menu-row-icon" />
            <span className="composer-menu-row-text"><span className="composer-menu-row-title">{s('markResolved')}</span></span>
          </button>
        )}
        {canDismiss && (
          <button type="button" role="menuitem" className="composer-menu-row" disabled={cannotSettle} onClick={() => settle(false)}>
            <Icon name="minusCircle" size={14} className="composer-menu-row-icon" />
            <span className="composer-menu-row-text"><span className="composer-menu-row-title">{s('markNotRelevant')}</span></span>
          </button>
        )}
        {canResolve && <div className="composer-popover-divider" role="separator" />}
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
        <div className="composer-popover-divider" role="separator" />
        <div className="composer-popover-head">{s('forAgents')}</div>
        <button
          type="button"
          role="menuitem"
          className="composer-menu-row"
          onClick={copyID}
        >
          <Icon name={copied ? 'check' : 'link'} size={14} className="composer-menu-row-icon" />
          <span className="composer-menu-row-text">
            <span className="composer-menu-row-title">{copied ? s('copied') : s('copyChatID')}</span>
          </span>
        </button>
        {!special && (
          <>
            <div className="composer-popover-divider" role="separator" />
            {archivable && (
              <button type="button" role="menuitem" className="composer-menu-row" disabled={cannotArchive} onClick={archive}>
                <Icon name="archive" size={14} className="composer-menu-row-icon" />
                <span className="composer-menu-row-text">
                  <span className="composer-menu-row-title">{s('archiveChat')}</span>
                  {chat.archiveBlockReason && <span className="composer-menu-row-summary">{chat.archiveBlockReason}</span>}
                </span>
              </button>
            )}
            <button type="button" role="menuitem" className="composer-menu-row danger" disabled={cannotDelete} onClick={() => setConfirming(true)}>
              <Icon name="trash" size={14} className="composer-menu-row-icon" />
              <span className="composer-menu-row-text"><span className="composer-menu-row-title">{s('deleteChat')}</span></span>
            </button>
          </>
        )}
      </div>
      {canResolve && isFailed(settling) && <div className="composer-note bad">{s('settleFailed')}: {commandStatusText(settling)}</div>}
      {isFailed(archiving) && <div className="composer-note bad">{s('archiveFailed')}: {commandStatusText(archiving)}</div>}
      <DeliveryNotice engine={engine} state={state} keyValue={waitingKey} />
      <DeliveryNotice engine={engine} state={state} keyValue={archiveKey} />
      {!supportsActions && <div className="composer-note">{s('updateMacForChatActions')}</div>}
    </ContextMenu>
  )
}
/** Opens the settings of a project, hides it from the list or returns it, as on the Mac, and deletes it over the direct connection. */
function ProjectMenu({ engine, device, project, point, onView, onClose }: {
  engine: EngineLike
  device: RemoteDevice
  project: RemoteProject
  point: { x: number; y: number }
  onView: (view: View) => void
  onClose: () => void
}) {
  const state = useEngineSelector(engine, (value) => value, sameCommandState)
  const column = projectHiddenPrefix + project.id.toLowerCase()
  const key = chatKey(device.id, column)
  const latest = latestOwnCommand(state, device.id, column)
  const hidden = project.hidden === true
  const disabled = engine.isBlocked(key) || isWaitingForMac(latest)
  const [deleting, setDeleting] = useState(false)
  const toggle = () => {
    if (disabled) return
    uiActions.record({ element: UIElementID.navSidebarProjectHidden, action: 'toggle', category: 'navigation', project: project.id, outcome: hidden ? 'show' : 'hide' })
    void engine.perform((owner) => commands.setProjectHidden({ owner, device: device.id, project: project.id }, !hidden))
    onClose()
  }
  if (deleting) {
    return <DirectConfirmDialog action="delete_project" target={project.id} title={s('deleteProject')} danger confirmLabel={s('deleteProject')} onClose={onClose} />
  }
  return (
    <ContextMenu title={project.name} label={s('projectActions')} point={point} height={165} onClose={onClose}>
      <div className="composer-popover-list chat-menu-list">
        <button type="button" role="menuitem" className="composer-menu-row" onClick={() => {
          uiActions.record({ element: UIElementID.navSettings, action: 'click', category: 'navigation', project: project.id })
          onView({ kind: 'project-settings', id: project.id })
          onClose()
        }}>
          <Icon name="gear" size={14} className="composer-menu-row-icon" />
          <span className="composer-menu-row-text"><span className="composer-menu-row-title">{s('projectSettings')}</span></span>
        </button>
        <button type="button" role="menuitem" className="composer-menu-row" disabled={disabled} onClick={toggle}>
          <Icon name={hidden ? 'tray' : 'minusCircle'} size={14} className="composer-menu-row-icon" />
          <span className="composer-menu-row-text"><span className="composer-menu-row-title">{s(hidden ? 'showProject' : 'hideProject')}</span></span>
        </button>
        <button type="button" role="menuitem" className="composer-menu-row danger" onClick={() => setDeleting(true)}>
          <Icon name="trash" size={14} className="composer-menu-row-icon" />
          <span className="composer-menu-row-text"><span className="composer-menu-row-title">{s('deleteProject')}</span></span>
        </button>
      </div>
      {isFailed(latest) && <div className="composer-note bad">{s('projectHideFailed')}: {commandStatusText(latest)}</div>}
      <DeliveryNotice engine={engine} state={state} keyValue={key} />
    </ContextMenu>
  )
}

/** A menu at a point of the page, or a sheet on a phone. `height` is an estimate that keeps the menu inside the window. */
function ContextMenu({ title, label, point, height, onClose, children }: {
  title: string
  label: string
  point: { x: number; y: number }
  height: number
  onClose: () => void
  children: ReactNode
}) {
  const mobile = useMediaQuery(mobileSheetQuery)
  const popover = useRef<HTMLDivElement>(null)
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

  let desktopStyle: CSSProperties | undefined
  if (!mobile) {
    const margin = 12
    const left = Math.max(margin, Math.min(point.x, window.innerWidth - chatMenuWidth - margin))
    const top = Math.max(margin, Math.min(point.y, window.innerHeight - height - margin))
    desktopStyle = { position: 'fixed', left, top }
  }
  return createPortal(
    <>
      {mobile && <div className="sheet-backdrop" onClick={onClose} aria-hidden="true" />}
      <div ref={popover} className={mobile ? 'composer-popover composer-sheet' : 'composer-popover chat-context-popover'} role="menu" aria-label={label} style={desktopStyle}>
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
        {children}
      </div>
    </>,
    document.body,
  )
}

function needsYou(chat: RemoteChat): boolean {
  return chatState(chat).section === 'waiting'
}

/** Sub-agents and background tasks outlive the turn, so `running` alone misses them. */
function hasBackground(chat: RemoteChat): boolean {
  return chatState(chat).reason === 'background' || (chat.backgroundTasks ?? []).some((task) => task.status === 'running')
}

const waitingIcons: Record<string, IconName> = {
  approval: 'diamond', question: 'question', browser: 'globe', failed: 'xCircle', coordinatorPaused: 'pause', reply: 'bubbles', important: 'bell',
}

interface ChatStatus { icon: IconName; label: string; tone?: 'attention' | 'problem'; time?: string }

/** The one status of a chat row, in the Mac's order (`ChatState.of`); null for a chat with nothing going on. */
function chatStatus(chat: RemoteChat, restart: MacRestart | null): ChatStatus | 'running' | null {
  const { section, reason, summary } = chatState(chat)
  if (section === 'waiting') {
    return {
      icon: waitingIcons[reason ?? ''] ?? 'warning', tone: reason === 'failed' ? 'problem' : 'attention',
      label: reasonText(reason) + (summary ? '\n' + summary : ''),
    }
  }
  // Nothing runs while the app is away.
  if (restart === 'restarting' && (chat.running || waitsForRestart(chat))) return { icon: 'refresh', tone: 'attention', label: s('appRestarting') }
  if (chat.running) return 'running'
  if (chat.limitContinueAt || reason === 'limit') {
    const time = formatClockTime(chat.limitContinueAt) ?? undefined
    return { icon: 'clock', time, label: time ? t(`Продолжит после сброса лимита: ${time}`, `Continues after the limit resets: ${time}`) : s('waitingForLimit') }
  }
  if (waitsForRestart(chat)) return { icon: 'refresh', tone: 'attention', label: s('waitingForRestart') }
  if (chat.restartInterruptedAt) {
    const time = formatFullDateTime(chat.restartInterruptedAt)
    return { icon: 'warning', tone: 'attention', label: s('chatRestartInterrupted') + (time ? ': ' + time : '') }
  }
  if (reason === 'queued') return { icon: 'hourglass', label: s('chatQueued') }
  return hasBackground(chat) ? { icon: 'terminal', label: s('waitingForBackground') } : null
}

/** A routine's chat that the project's Overview lists instead of the sidebar. */
function inSidebar(chat: RemoteChat): boolean {
  return chatState(chat).routine !== true
}
