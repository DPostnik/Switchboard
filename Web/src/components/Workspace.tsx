import type { SupabaseClient } from '@supabase/supabase-js'
import { useCallback, useEffect, useMemo, useState, type ReactNode } from 'react'
import { t, tx, type Language } from '../i18n'
import { s } from '../i18n/strings'
import { useWebPush, type WebPushController } from '../protocol/webPush'
import { outgoingStorageKey } from '../protocol/outgoing'
import { attentionBadgeCount, syncAppBadge, usePwaUpdate } from '../pwa'
import { Engine, type EngineState } from '../sync/engine'
import { purgeTranscriptCache } from '../sync/transcriptCache'
import { ChatView } from './ChatView'
import { waitingCount } from '../protocol/overview'
import type { EngineLike } from './engineLike'
import { EmptyState } from './EmptyState'
import { Icon } from './Icon'
import { OverviewPage } from './OverviewPage'
import { NewChatForm } from './NewChatForm'
import { ensureRootHistoryEntry, navigateToView, parseHash, type View } from './routing'
import { SearchForm } from './SearchForm'
import { Sidebar } from './Sidebar'
import { store, stored } from './storage'
import type { ThemeController } from './theme'
import { ShellContext, Toolbar } from './Toolbar'
import { formatRelative } from './format'
import { useEngineSelector, shallowEqual } from './useEngineSelector'
import { useMediaQuery, useVisualViewportHeight } from './useMediaQuery'
import { useNow } from './useNow'
import { useReachability, useRestart } from './useReachability'

export type { View }

interface Props {
  client: SupabaseClient
  owner: string
  lang: Language
  theme: ThemeController
  onToggleLanguage: () => void
}

/** The signed-in workspace: one sync engine for the tab. */
export function Workspace({ client, owner, lang, theme, onToggleLanguage }: Props) {
  const engine = useMemo(() => new Engine(client, owner), [client, owner])
  const push = useWebPush(client, lang)
  useEffect(() => {
    engine.start()
    return () => engine.stop()
  }, [engine])

  const signOut = async () => {
    engine.stop()
    try {
      localStorage.removeItem(outgoingStorageKey(owner))
    } catch {
      // Nothing was stored in private mode.
    }
    syncAppBadge(0)
    await purgeTranscriptCache('sign-out')
    await push.unsubscribeOnSignOut()
    // Only this browser's session: the default global scope would also sign out the Mac and the iPhone,
    // which share the owner account.
    await client.auth.signOut({ scope: 'local' })
  }
  return <WorkspaceShell engine={engine} lang={lang} theme={theme} onToggleLanguage={onToggleLanguage} onSignOut={signOut} push={push} />
}

/** Narrow windows show the sidebar as a drawer over the content. */
const narrowQuery = '(max-width: 900px)'
/** Large phones in landscape are wider than the drawer layout but still have an on-screen keyboard. */
const phoneLandscapeQuery = '(max-width: 950px) and (max-height: 500px)'

interface ShellProps {
  engine: EngineLike
  lang: Language
  theme: ThemeController
  onToggleLanguage: () => void
  onSignOut: () => void
  push?: WebPushController
}

/** Sidebar and content, as in the Mac app's main window. */
export function WorkspaceShell({ engine, lang, theme, onToggleLanguage, onSignOut, push }: ShellProps) {
  const state = useEngineSelector(engine, (s) => ({
    synced: s.synced,
    connection: s.connection,
    error: s.error,
    devices: s.devices,
    macs: s.macs,
    checkingConnection: s.checkingConnection,
    checkResult: s.checkResult,
  }), shallowEqual)
  const narrow = useMediaQuery(narrowQuery)
  const phoneLandscape = useMediaQuery(phoneLandscapeQuery)
  useVisualViewportHeight(narrow, narrow || phoneLandscape)
  const [sidebarHidden, setSidebarHidden] = useState(() => stored('switchboard.sidebar') === 'hidden')
  const [drawerOpen, setDrawerOpen] = useState(false)
  const sidebarVisible = narrow ? drawerOpen : !sidebarHidden
  const toggleSidebar = useCallback(() => {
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
  useEffect(() => {
    ensureRootHistoryEntry(history, location)
    const changed = () => {
      const next = parseHash(location.hash)
      setViewState(next)
      if (next.kind !== 'none') setDrawerOpen(false)
    }
    window.addEventListener('popstate', changed)
    window.addEventListener('hashchange', changed)
    return () => {
      window.removeEventListener('popstate', changed)
      window.removeEventListener('hashchange', changed)
    }
  }, [])
  const setView = useCallback((next: View) => {
    navigateToView(next, history, location)
    setViewState(next)
    if (next.kind !== 'none') setDrawerOpen(false)
  }, [])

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
  const chooseDevice = useCallback((id: string) => {
    store('switchboard.device', id)
    setDeviceChoice(id)
    setView({ kind: 'none' })
  }, [setView])
  const chooseProject = useCallback((id: string) => {
    store('switchboard.project', id)
    setProjectChoiceState(id)
  }, [])
  // The selected project preselects the project of a new chat or search.
  const selectedProject = device?.snapshot.projects.some((project) => project.id === projectChoice) ? projectChoice : ''
  const newChatProjects = device?.snapshot.projects.filter(project => project.canUseWeb && project.canCreateChat !== false) ?? []
  const draftProject = newChatProjects.find(project => project.id === selectedProject) ?? newChatProjects[0]
  const [draftStart, setDraftStart] = useState(0)
  const selectSidebarProject = useCallback((id: string) => {
    if (view.kind === 'new' && id !== draftProject?.id) setDraftStart(value => value + 1)
    chooseProject(id)
  }, [chooseProject, draftProject?.id, view.kind])
  const openChat = useCallback((id: string) => setView({ kind: 'chat', id }), [setView])
  const closeDrawer = useCallback(() => setDrawerOpen(false), [])
  const reach = useReachability(state, device)
  const restart = useRestart(state, device)
  const now = useNow(30_000, reach === 'mac')
  const checked = device && state.checkResult?.device === device.id.toLowerCase() ? state.checkResult.outcome : null
  const seen = reach === 'mac' ? formatRelative(device?.seen, now) : null

  let main
  if (!state.synced) main = <Page title={s('appName')}><EmptyState icon="desktop" title={state.error ? tx(state.error) : s('waitingForData')} busy={!state.error} /></Page>
  else if (!device) main = <Page title={s('appName')}><EmptyState icon="desktop" title={s('noMacs')} /></Page>
  else if (view.kind === 'new') main = <WithEngineState key="new" engine={engine} isEqual={sameFormState}>{(full) => <NewChatForm key={device.id + '|' + draftStart} engine={engine} state={full} device={device} projects={newChatProjects} project={draftProject} onOpen={openChat} onCancel={() => setView({ kind: 'none' })} />}</WithEngineState>
  else if (view.kind === 'search') main = <WithEngineState key="search" engine={engine} isEqual={sameFormState}>{(full) => <SearchForm engine={engine} state={full} device={device} initialProject={selectedProject} onOpen={openChat} onCancel={() => setView({ kind: 'none' })} />}</WithEngineState>
  else if (view.kind === 'overview') main = <WithEngineState key="overview" engine={engine} isEqual={sameOverviewState}>{(full) => <OverviewPage engine={engine} state={full} device={device} onOpen={openChat} />}</WithEngineState>
  else if (view.kind === 'chat') main = <ChatView key={device.id + '|' + view.id} engine={engine} device={device} chatID={view.id} covered={narrow && drawerOpen} onOpen={openChat} />
  else {
    const canCreate = device.snapshot.projects.some((project) => project.canUseWeb === true && project.canCreateChat !== false)
    const canSearch = device.snapshot.projects.some((project) => project.canUseWeb === true && project.canSearchChats === true)
    const waiting = waitingCount(device)
    main = (
      <Page title={s('appName')} subtitle={device.name}>
        <EmptyState icon="bubbles" title={s('emptyTitle')} text={s('selectChat')}>
          {waiting > 0 && (
            <button type="button" className="button primary" onClick={() => setView({ kind: 'overview' })}>
              {`${s('overview')} (${waiting})`}
            </button>
          )}
          {narrow && <button type="button" className={waiting > 0 ? 'button' : 'button primary'} onClick={() => setDrawerOpen(true)}>{s('openChats')}</button>}
          {canCreate && <button type="button" className="button" onClick={() => setView({ kind: 'new' })}>{s('newChat')}</button>}
          {canSearch && <button type="button" className="button" onClick={() => setView({ kind: 'search' })}>{s('findInArchive')}</button>}
        </EmptyState>
      </Page>
    )
  }

  const shell = useMemo(() => ({ sidebarVisible, toggleSidebar }), [sidebarVisible, toggleSidebar])
  const className = ['app', narrow ? 'narrow' : 'wide', sidebarVisible ? 'sidebar-shown' : 'sidebar-hidden'].join(' ')
  return (
    <ShellContext.Provider value={shell}>
      <div className={className} data-lang={lang}>
        <Sidebar engine={engine} device={device} selectedProject={view.kind === 'new' ? draftProject?.id ?? '' : selectedProject} onSelectProject={selectSidebarProject} view={view} onView={setView}
          onChooseDevice={chooseDevice} onSignOut={onSignOut} onToggleLanguage={onToggleLanguage} theme={theme} push={push} narrow={narrow} onCloseDrawer={closeDrawer} hidden={!sidebarVisible} />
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
          {reach === 'server' ? (
            <div className="banner problem" role="alert">
              <Icon name="warning" />
              <div className="banner-body">
                <strong>{s('serverUnreachableTitle')}</strong>
                <span>{state.error ? tx(state.error) : s('serverUnreachableText')}</span>
              </div>
            </div>
          ) : state.error && state.connection !== 'connected' && state.synced && (
            <div className="banner problem" role="alert">
              <Icon name="warning" />
              <span>{tx(state.error)}</span>
            </div>
          )}
          {restart && (
            <div className="banner neutral" role="status">
              {restart === 'restarting' ? <span className="spinner small" aria-hidden="true" /> : <Icon name="refresh" />}
              <span>{s(restart === 'restarting' ? 'appRestarting' : 'appRestartPending')}</span>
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
                <strong>{s('macUnreachableTitle')}</strong>
                <span>{s('macUnreachableText')}</span>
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

const sameOverviewState = (a: EngineState, b: EngineState) => samePageState(a, b) && a.readCompletions === b.readCompletions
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
