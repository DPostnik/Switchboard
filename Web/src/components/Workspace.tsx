import type { SupabaseClient } from '@supabase/supabase-js'
import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from 'react'
import { t, tx, type Language } from '../i18n'
import { projectSettingsChatPrompt, s } from '../i18n/strings'
import type { DirectTailscaleTransport } from '../protocol/directTransport'
import type { RemoteTransport } from '../protocol/transport'
import { useWebPush, type WebPushController } from '../protocol/webPush'
import { outgoingStorageKey } from '../protocol/outgoing'
import { attentionBadgeCount, syncAppBadge, usePwaUpdate } from '../pwa'
import { Engine, type EngineState } from '../sync/engine'
import { chatKey, creationKey } from '../protocol/receipts'
import { newChatProjects } from '../protocol/snapshot'
import { purgeTranscriptCache } from '../sync/transcriptCache'
import { ArchivePage } from './ArchivePage'
import { ChatView } from './ChatView'
import { prefillChatDraft } from './Composer'
import { DirectActionsProvider } from './DirectActionsContext'
import { DirectBridgeProvider } from './DirectBridgeContext'
import type { EngineLike } from './engineLike'
import { EmptyState } from './EmptyState'
import { overviewHostIndicator } from './HostBanners'
import { Icon } from './Icon'
import { LimitsPage } from './LimitsPage'
import { OverviewPage } from './OverviewPage'
import { NewChatForm } from './NewChatForm'
import { ensureRootHistoryEntry, navigateDesktop, navigateToView, parseHash, startDesktopHistory, syncDesktopHistory, type HistoryStack, type View } from './routing'
import { ProjectSettingsPage } from './ProjectSettingsPage'
import { RoutinesPage } from './RoutinesPage'
import { SearchForm } from './SearchForm'
import { SettingsPage } from './SettingsPage'
import { Sidebar } from './Sidebar'
import { clearDrafts, store, stored } from './storage'
import type { ThemeController } from './theme'
import { ShellContext, Toolbar } from './Toolbar'
import { formatRelative } from './format'
import { useEngineSelector, shallowEqual } from './useEngineSelector'
import { narrowQuery, useMediaQuery, useVisualViewportHeight } from './useMediaQuery'
import { useNow } from './useNow'
import { reasonText, reasonTitle, unreachableReason, useReachability, useRestart } from './useReachability'
import { commands } from '../protocol/commands'
import { uiActions, UIElementID } from '../telemetry/uiActions'

export type { View }

interface ScreenProps {
  owner: string
  lang: Language
  theme: ThemeController
  onToggleLanguage: () => void
}

function useRunningEngine(source: SupabaseClient | RemoteTransport, owner: string): Engine {
  const engine = useMemo(() => new Engine(source, owner), [source, owner])
  useEffect(() => {
    engine.start()
    return () => engine.stop()
  }, [engine])
  return engine
}

/** Stops the engine and removes what this browser keeps of the workspace. */
async function forgetWorkspace(engine: Engine): Promise<void> {
  engine.stop()
  try {
    localStorage.removeItem(outgoingStorageKey(engine.owner))
  } catch {
    // Nothing was stored in private mode.
  }
  clearDrafts()
  syncAppBadge(0)
  await purgeTranscriptCache('sign-out')
}

/** The signed-in workspace: one sync engine for the tab. */
export function Workspace({ client, owner, ...screen }: ScreenProps & { client: SupabaseClient }) {
  const engine = useRunningEngine(client, owner)
  const push = useWebPush(client, screen.lang)
  const signOut = async () => {
    await forgetWorkspace(engine)
    await push.unsubscribeOnSignOut()
    await engine.api.signOut()
  }
  return <WorkspaceShell engine={engine} onSignOut={signOut} push={push} {...screen} />
}

/** The same workspace on a page the Mac serves itself. Web Push needs the cloud, so its settings are left out. */
export function DirectWorkspace({ transport, owner, updateAvailable, onSignedOut, ...screen }: ScreenProps & {
  transport: DirectTailscaleTransport
  /** The Mac serves a newer build of this page. */
  updateAvailable: boolean
  onSignedOut: () => void
}) {
  const engine = useRunningEngine(transport, owner)
  const signOut = async () => {
    await forgetWorkspace(engine)
    await transport.signOut()
    onSignedOut()
  }
  return (
    <DirectBridgeProvider transport={transport}>
      <DirectActionsProvider transport={transport}>
        <WorkspaceShell engine={engine} onSignOut={signOut} directUpdate={updateAvailable} {...screen} />
      </DirectActionsProvider>
    </DirectBridgeProvider>
  )
}

/** Large phones in landscape are wider than the drawer layout but still have an on-screen keyboard. */
const phoneLandscapeQuery = '(max-width: 950px) and (max-height: 500px)'

interface ShellProps {
  engine: EngineLike
  lang: Language
  theme: ThemeController
  onToggleLanguage: () => void
  onSignOut: () => void
  push?: WebPushController
  /** Direct mode has no service worker that would find a new build. */
  directUpdate?: boolean
}

/** Sidebar and content, as in the Mac app's main window. */
export function WorkspaceShell({ engine, lang, theme, onToggleLanguage, onSignOut, push, directUpdate = false }: ShellProps) {
  const state = useEngineSelector(engine, (s) => ({
    synced: s.synced,
    connection: s.connection,
    error: s.error,
    devices: s.devices,
    macs: s.macs,
    macOfflineReason: s.macOfflineReason,
    linkFailure: s.linkFailure,
    checkingConnection: s.checkingConnection,
    checkResult: s.checkResult,
  }), shallowEqual)
  const narrow = useMediaQuery(narrowQuery)
  const phoneLandscape = useMediaQuery(phoneLandscapeQuery)
  useVisualViewportHeight(narrow, narrow || phoneLandscape)
  const [sidebarHidden, setSidebarHidden] = useState(() => stored('switchboard.sidebar') === 'hidden')
  const [drawerOpen, setDrawerOpen] = useState(false)
  const narrowRef = useRef(narrow)
  narrowRef.current = narrow
  const sidebarVisible = narrow ? drawerOpen : !sidebarHidden
  const toggleSidebar = useCallback(() => {
    uiActions.record({ element: UIElementID.navSidebarToggle, action: 'toggle', category: 'navigation' })
    if (narrow) setDrawerOpen((value) => !value)
    else setSidebarHidden((value) => {
      store('switchboard.sidebar', value ? 'shown' : 'hidden')
      return !value
    })
  }, [narrow])
  useEffect(() => {
    if (!narrow) setDrawerOpen(false)
  }, [narrow])

  const [view, setViewState] = useState<View>(() => parseHash(location.hash))
  const viewRef = useRef(view)
  viewRef.current = view
  // Only a wide window keeps a history; a narrow one always goes back to the main menu.
  const [stack, setStackState] = useState<HistoryStack | null>(null)
  const stackRef = useRef(stack)
  const setStack = useCallback((next: HistoryStack | null) => {
    stackRef.current = next
    setStackState(next)
  }, [])
  useEffect(() => {
    if (narrow) {
      setStack(null)
      ensureRootHistoryEntry(history, location)
    } else setStack(startDesktopHistory(history, location))
    const changed = (event: Event) => {
      const previous = viewRef.current
      const next = parseHash(location.hash)
      viewRef.current = next
      setViewState(next)
      const before = stackRef.current
      const after = before && syncDesktopHistory(before, history, location)
      if (after !== before) setStack(after)
      if (before && after && after.current > before.current) {
        if (after.top === before.top) uiActions.record({ element: UIElementID.navForward, action: 'click', category: 'navigation' })
      } else if (event.type === 'popstate' && previous.kind !== next.kind) {
        uiActions.recordBackNavigation({ outcome: 'browser_back' })
      }
      if (next.kind !== 'none') setDrawerOpen(false)
      else if (narrowRef.current && previous.kind === 'chat') setDrawerOpen(true)
    }
    window.addEventListener('popstate', changed)
    window.addEventListener('hashchange', changed)
    return () => {
      window.removeEventListener('popstate', changed)
      window.removeEventListener('hashchange', changed)
    }
  }, [narrow, setStack])
  const setView = useCallback((next: View) => {
    if (stackRef.current) setStack(navigateDesktop(next, stackRef.current, history, location))
    else navigateToView(next, history, location)
    viewRef.current = next
    setViewState(next)
    if (next.kind !== 'none') setDrawerOpen(false)
  }, [setStack])

  // Handle notification clicks from the service worker.
  useEffect(() => {
    const sw = typeof navigator !== 'undefined' ? navigator.serviceWorker : undefined
    const onMessage = (event: MessageEvent) => {
      const data = event.data as { type?: unknown; url?: unknown } | null
      if (!data || data.type !== 'switchboard:navigate' || typeof data.url !== 'string') return
      const hashIndex = data.url.indexOf('#')
      const next = hashIndex >= 0 ? parseHash(data.url.slice(hashIndex)) : { kind: 'none' as const }
      setView(next)
    }
    sw?.addEventListener('message', onMessage)
    return () => {
      sw?.removeEventListener('message', onMessage)
    }
  }, [setView])

  // Keep the PWA app badge aligned with synced waiting chats while the window is visible.
  const badgeCount = useMemo(() => attentionBadgeCount(state.devices), [state.devices])
  useEffect(() => {
    if (!state.synced) return
    const sync = () => {
      if (document.visibilityState === 'visible') syncAppBadge(badgeCount)
    }
    document.addEventListener('visibilitychange', sync)
    sync()
    return () => {
      document.removeEventListener('visibilitychange', sync)
    }
  }, [state.synced, badgeCount])

  const pwaUpdate = usePwaUpdate()

  // Escape closes the drawer; it is the only overlay of the workspace. Focus moves into it when it opens.
  useEffect(() => {
    if (!drawerOpen) return
    document.querySelector<HTMLElement>('#sidebar button:not(:disabled)')?.focus()
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== 'Escape') return
      setDrawerOpen(false)
      document.querySelector<HTMLElement>('.toolbar .icon-button')?.focus()
    }
    window.addEventListener('keydown', onKey)
    return () => window.removeEventListener('keydown', onKey)
  }, [drawerOpen])

  const [deviceChoice, setDeviceChoice] = useState(() => stored('switchboard.device'))
  const [projectChoice, setProjectChoiceState] = useState(() => stored('switchboard.project'))
  const device = state.devices.find((value) => value.id === deviceChoice) ?? state.devices[0]

  // Attach best-effort Web UI action batching to the active Mac device and flush on tab hide/pagehide/unmount.
  const telemetryDeviceID = device?.id
  const telemetryProjectID = device?.snapshot.projects.find((p) => p.id === projectChoice && p.canUseWeb !== false)?.id
    ?? device?.snapshot.projects.find((p) => p.canUseWeb !== false)?.id
    ?? device?.snapshot.projects[0]?.id
  useEffect(() => {
    if (!telemetryDeviceID || !telemetryProjectID) {
      uiActions.attach(null)
      return
    }
    const send = (session: string, batch: Parameters<typeof commands.uiActions>[2]) => {
      const make = (owner: string) => commands.uiActions({ owner, device: telemetryDeviceID, project: telemetryProjectID }, session, batch)
      return engine.sendTelemetry ? engine.sendTelemetry(make) : engine.perform(make)
    }
    uiActions.attach(send)
    const onVisibility = () => {
      if (document.visibilityState === 'hidden') uiActions.flush()
    }
    const onPageHide = () => uiActions.flush()
    document.addEventListener('visibilitychange', onVisibility)
    window.addEventListener('pagehide', onPageHide)
    return () => {
      document.removeEventListener('visibilitychange', onVisibility)
      window.removeEventListener('pagehide', onPageHide)
      uiActions.flush()
      uiActions.attach(null)
    }
  }, [engine, telemetryDeviceID, telemetryProjectID])

  // Record screen switches whenever the Web view changes.
  useEffect(() => {
    const screen = view.kind === 'chat'
      ? UIElementID.screenChat
      : view.kind === 'new'
        ? UIElementID.screenNewChat
        : view.kind === 'search'
          ? UIElementID.screenSearch
          : view.kind === 'limits'
            ? UIElementID.screenLimits
            : view.kind === 'settings' || view.kind === 'project-settings'
              ? UIElementID.screenSettings
              : view.kind === 'archive'
                ? UIElementID.screenArchive
                : view.kind === 'routines'
                  ? UIElementID.screenJobs
                : UIElementID.screenOverviewProjects
    uiActions.recordScreenView(screen, {
      project: telemetryProjectID,
      chat: view.kind === 'chat' ? view.id : undefined,
    })
  }, [view, telemetryProjectID])

  const chooseDevice = useCallback((id: string) => {
    store('switchboard.device', id)
    setDeviceChoice(id)
  }, [])
  const chooseProject = useCallback((id: string) => {
    store('switchboard.project', id)
    setProjectChoiceState(id)
  }, [])
  // The selected project preselects the project of a new chat or search.
  const selectedProject = device?.snapshot.projects.some((project) => project.id === projectChoice) ? projectChoice : ''
  const creatable = newChatProjects(device)
  const draftProject = creatable.find(project => project.id === selectedProject) ?? creatable[0]
  const [draftStart, setDraftStart] = useState(0)
  const selectSidebarProject = useCallback((id: string) => {
    if (view.kind === 'new' && id !== draftProject?.id) setDraftStart(value => value + 1)
    chooseProject(id)
  }, [chooseProject, draftProject?.id, view.kind])
  const openChat = useCallback((id: string) => setView({ kind: 'chat', id }), [setView])
  const openRoutines = useCallback((id?: string) => setView({ kind: 'routines', id }), [setView])
  const openNewChat = useCallback((project: string) => {
    chooseProject(project)
    setDraftStart((value) => value + 1)
    setView({ kind: 'new' })
  }, [chooseProject, setView])
  // Settings change through an agent's proposal, so the pages open a chat with the request begun.
  const coordinatorChat = device?.snapshot.chats.find((chat) => chat.coordinator)
  const openSettingsChat = (project: string, prompt: string) => {
    if (!device) return
    prefillChatDraft(creationKey(device.id, project), prompt)
    openNewChat(project)
  }
  const openAppSettingsChat = () => {
    if (device && coordinatorChat) {
      prefillChatDraft(chatKey(device.id, coordinatorChat.id), s('settingsChatPromptApp'))
      openChat(coordinatorChat.id)
    } else if (creatable[0]) openSettingsChat(creatable[0].id, s('settingsChatPromptApp'))
  }
  const openProjectSettingsChat = (id: string) => {
    const project = creatable.find((item) => item.id === id)
    if (project) openSettingsChat(id, projectSettingsChatPrompt(project.name))
  }
  // The language chosen here also becomes the language of the connected Mac.
  // One after another: the engine drops a command while an equal one is on its way.
  const languageSync = useRef<Promise<unknown>>(Promise.resolve())
  const toggleLanguage = () => {
    onToggleLanguage()
    if (!device || !telemetryProjectID || !state.macs.has(device.id.toLowerCase())) return
    const next = lang === 'ru' ? 'en' : 'ru'
    languageSync.current = languageSync.current.then(() =>
      engine.perform((owner) => commands.setLanguage({ owner, device: device.id, project: telemetryProjectID }, next)))
  }
  const closeDrawer = useCallback(() => setDrawerOpen(false), [])
  const reach = useReachability(state, device)
  const restart = useRestart(state, device)
  const reason = unreachableReason(state, device)
  const reasonDetail = reason && reasonText[reason]
  const now = useNow(30_000, reach === 'mac')
  const checked = device && state.checkResult?.device === device.id.toLowerCase() ? state.checkResult.outcome : null
  const seen = reach === 'mac' ? formatRelative(device?.seen, now) : null

  let main
  // Before the sync check: signing out must work without a connection or a Mac.
  if (view.kind === 'settings') main = <SettingsPage engine={engine} lang={lang} theme={theme} push={push} connection={state.connection} reason={reason} error={state.error} device={device} devices={state.devices}
    online={device !== undefined && state.macs.has(device.id.toLowerCase())} onChooseDevice={chooseDevice} onToggleLanguage={toggleLanguage} onSignOut={onSignOut}
    onChangeViaChat={coordinatorChat || creatable.length > 0 ? openAppSettingsChat : undefined} />
  else if (!state.synced) main = <Page title={s('appName')}><EmptyState icon="desktop" title={state.error ? tx(state.error) : s('waitingForData')} busy={!state.error} /></Page>
  else if (!device) main = <Page title={s('appName')}><EmptyState icon="desktop" title={s('noMacs')} /></Page>
  else if (view.kind === 'new') main = <WithEngineState key="new" engine={engine} isEqual={sameFormState}>{(full) => <NewChatForm key={device.id + '|' + draftStart} engine={engine} state={full} device={device} projects={creatable} project={draftProject} onSelectProject={chooseProject} onOpen={openChat} onCancel={() => setView({ kind: 'none' })} />}</WithEngineState>
  else if (view.kind === 'search') main = <WithEngineState key="search" engine={engine} isEqual={sameFormState}>{(full) => <SearchForm engine={engine} state={full} device={device} initialProject={selectedProject} onOpen={openChat} onCancel={() => setView({ kind: 'none' })} />}</WithEngineState>
  else if (view.kind === 'limits') main = <LimitsPage engine={engine} device={device} online={state.macs.has(device.id.toLowerCase())} />
  else if (view.kind === 'project-settings') main = <ProjectSettingsPage key={device.id} engine={engine} device={device} projectID={view.id} online={state.macs.has(device.id.toLowerCase())}
    onConfigureViaChat={creatable.some((project) => project.id.toLowerCase() === view.id.toLowerCase()) ? openProjectSettingsChat : undefined} />
  else if (view.kind === 'archive') main = <WithEngineState key="archive" engine={engine} isEqual={samePageState}>{(full) => <ArchivePage key={device.id} engine={engine} state={full} device={device} chatID={view.id} onOpen={openChat} onShow={(id) => setView({ kind: 'archive', id })} />}</WithEngineState>
  else if (view.kind === 'routines') main = <WithEngineState key="routines" engine={engine} isEqual={samePageState}>{(full) => <RoutinesPage key={device.id} engine={engine} state={full} device={device} routineID={view.id} onOpen={openChat} onShow={openRoutines} />}</WithEngineState>
  else if (view.kind === 'chat') main = <ChatView key={device.id + '|' + view.id} engine={engine} device={device} chatID={view.id} restart={restart} covered={narrow && drawerOpen} onOpen={openChat} onNewChat={openNewChat} />
  else main = <WithEngineState key="overview" engine={engine} isEqual={sameOverviewState}>{(full) => <OverviewPage key={device.id} engine={engine} state={full} device={device} restart={restart} covered={narrow && drawerOpen} onOpen={openChat} onNewChat={openNewChat} onRoutines={openRoutines} />}</WithEngineState>

  const canBack = stack !== null && stack.current > stack.first
  const canForward = stack !== null && stack.current < stack.top
  // The label follows the language.
  const hostAlert = useMemo(() => overviewHostIndicator(device), [device, lang])
  const sidebarAlert = hostAlert?.tone ?? null, sidebarAlertLabel = hostAlert?.label
  const shell = useMemo(() => ({
    sidebarVisible, toggleSidebar, sidebarAlert, sidebarAlertLabel,
    ...(narrow ? {} : { history: { canBack, canForward, back: () => history.back(), forward: () => history.forward() } }),
  }), [sidebarVisible, toggleSidebar, sidebarAlert, sidebarAlertLabel, narrow, canBack, canForward])
  const className = ['app', narrow ? 'narrow' : 'wide', sidebarVisible ? 'sidebar-shown' : 'sidebar-hidden'].join(' ')
  return (
    <ShellContext.Provider value={shell}>
      <div className={className} data-lang={lang}>
        <Sidebar engine={engine} device={device} restart={restart} selectedProject={view.kind === 'new' ? draftProject?.id ?? '' : selectedProject} onSelectProject={selectSidebarProject} view={view} onView={setView}
          narrow={narrow} onCloseDrawer={closeDrawer} hidden={!sidebarVisible} />
        {narrow && <div className="scrim" onClick={closeDrawer} aria-hidden="true" />}
        <main className="main">
          {pwaUpdate.updateAvailable && (
            <div className="banner neutral" role="status">
              <Icon name="sparkle" />
              <div className="banner-body">
                <strong>{s('updateAvailableTitle')}</strong>
                <span>{s('updateAvailableText')}</span>
              </div>
              <div className="banner-actions">
                <button type="button" className="button primary" onClick={pwaUpdate.applyUpdate}>{s('updateReload')}</button>
                <button type="button" className="icon-button" onClick={pwaUpdate.dismissUpdate} aria-label={s('dismiss')} title={s('dismiss')}>
                  <Icon name="close" size={14} />
                </button>
              </div>
            </div>
          )}
          {directUpdate && (
            <div className="banner neutral" role="status">
              <Icon name="sparkle" />
              <div className="banner-body">
                <strong>{s('updateAvailableTitle')}</strong>
                <span>{s('directUpdateText')}</span>
              </div>
              <div className="banner-actions">
                <button type="button" className="button primary" onClick={() => window.location.reload()}>{s('updateReload')}</button>
              </div>
            </div>
          )}
          {reach === 'server' ? (
            <div className="banner problem" role="alert">
              <Icon name="warning" />
              <div className="banner-body">
                <strong>{s(reason ? reasonTitle[reason] : 'serverUnreachableTitle')}</strong>
                <span>{reasonDetail ? s(reasonDetail) : state.error ? tx(state.error) : s('serverUnreachableText')}</span>
              </div>
            </div>
          ) : state.error && state.connection !== 'connected' && state.synced && (
            <div className="banner problem" role="alert">
              <Icon name="warning" />
              <div className="banner-body">
                {reason === 'sessionExpired' && <strong>{s('reasonSessionExpired')}</strong>}
                <span>{tx(state.error)}</span>
              </div>
            </div>
          )}
          {restart === 'restarting' && (
            <div className="banner neutral" role="status">
              <span className="spinner small" aria-hidden="true" />
              <span>{s('appRestarting')}</span>
            </div>
          )}
          {reach === 'checking' && !restart && (
            <div className="banner neutral" role="status">
              <span className="spinner small" aria-hidden="true" />
              <span>{s('checkingConnection')}</span>
            </div>
          )}
          {reach === 'ok' && !restart && checked === 'restored' && (
            <div className="banner neutral" role="status">
              <Icon name="check" />
              <span>{s('macRestored')}</span>
            </div>
          )}
          {reach === 'mac' && !restart && device && (
            <div className="banner attention" role="alert">
              <Icon name="warning" />
              <div className="banner-body">
                <strong>{s(reason ? reasonTitle[reason] : 'macUnreachableTitle')}</strong>
                <span>{s(reasonDetail ?? 'macUnreachableText')}</span>
                {seen && <span>{t(`Последние данные от Mac: ${seen}`, `Last data from the Mac: ${seen}`)}</span>}
                {checked === 'unreachable' && <span>{s('macStillUnreachable')}</span>}
              </div>
              <div className="banner-actions">
                <button type="button" className="button" onClick={() => void engine.checkConnection(device.id)}>{s('checkAgain')}</button>
              </div>
            </div>
          )}
          {main}
        </main>
      </div>
    </ShellContext.Provider>
  )
}

/** What every page with commands reads, directly or through `DeliveryNotice` and `engine.isBlocked`. */
function samePageState(a: EngineState, b: EngineState): boolean {
  return (
    a.devices === b.devices &&
    a.macs === b.macs &&
    a.commands === b.commands &&
    a.receipts === b.receipts &&
    a.outgoing === b.outgoing &&
    a.undelivered === b.undelivered &&
    a.inFlight === b.inFlight &&
    a.chatErrors === b.chatErrors
  )
}

const sameOverviewState = (a: EngineState, b: EngineState) => samePageState(a, b) && a.readCompletions === b.readCompletions && a.hostLoad === b.hostLoad
const sameFormState = (a: EngineState, b: EngineState) => samePageState(a, b) && a.voice === b.voice

/** Passes the engine state on, re-rendering only when `isEqual` reports a change. Give each `isEqual` its own `key`:
 *  the kept state may be outdated in the fields its `isEqual` ignores. */
function WithEngineState({ engine, isEqual, children }: { engine: EngineLike; isEqual: (a: EngineState, b: EngineState) => boolean; children: (state: EngineState) => ReactNode }) {
  const state = useEngineSelector(engine, (value) => value, isEqual)
  return <>{children(state)}</>
}

function Page({ title, subtitle, children }: { title: string; subtitle?: string; children: ReactNode }) {
  return (
    <section className="page">
      <Toolbar title={title} subtitle={subtitle} />
      <div className="page-body">{children}</div>
    </section>
  )
}
