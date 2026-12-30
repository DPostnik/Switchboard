import type { Session } from '@supabase/supabase-js'
import { useCallback, useEffect, useRef, useState } from 'react'
import { DirectConnectedShell, DirectPairScreen, DirectProtocolMismatchScreen, DirectUnreachableScreen } from './components/DirectPairScreen'
import { LanguageToggle } from './components/LanguageToggle'
import { SignIn } from './components/SignIn'
import { useTheme, type ThemeController } from './components/theme'
import { ThemePicker } from './components/ThemePicker'
import { Workspace } from './components/Workspace'
import { connectDirectEvents, detectDirectEnvironment, fetchDirectBootstrap, readDirectCredentials, unpairDirectSession, type DirectBootstrapResult, type DirectEventsStatus } from './direct'
import { language, setLanguage, type Language } from './i18n'
import { s } from './i18n/strings'
import { configProblem, getSupabaseClient } from './supabase'
import { bootTranscriptCache, purgeTranscriptCache, shouldPurgeOnAuthChange } from './sync/transcriptCache'

interface ModeProps {
  lang: Language
  theme: ThemeController
  onToggleLanguage: () => void
}

export default function App() {
  const [lang, setLang] = useState<Language>(language())
  const theme = useTheme()
  const [direct] = useState(() => detectDirectEnvironment() !== null)

  const switchLanguage = () => {
    const next = lang === 'ru' ? 'en' : 'ru'
    setLanguage(next)
    setLang(next)
  }

  const Mode = direct ? DirectApp : CloudApp
  return <Mode lang={lang} theme={theme} onToggleLanguage={switchLanguage} />
}

function CloudApp({ lang, theme, onToggleLanguage: switchLanguage }: ModeProps) {
  const supabase = getSupabaseClient()
  const [session, setSession] = useState<Session | null>(null)
  const [ready, setReady] = useState(false)

  useEffect(() => {
    if (!supabase) return
    let alive = true
    let lastUserID: string | null = null
    void supabase.auth.getSession().then(({ data }) => {
      if (!alive) return
      lastUserID = data.session?.user.id ?? null
      if (!data.session) void bootTranscriptCache(null)
      setSession(data.session)
      setReady(true)
    })
    const { data } = supabase.auth.onAuthStateChange((event, value) => {
      const nextUserID = value?.user.id ?? null
      if (shouldPurgeOnAuthChange(event, lastUserID, nextUserID)) {
        void purgeTranscriptCache(event === 'SIGNED_OUT' ? 'auth-signed-out' : 'auth-user-mismatch')
      }
      lastUserID = nextUserID
      // Only the user identity matters here; token refreshes keep the same workspace.
      setSession((previous) => (previous?.user.id === value?.user.id ? previous ?? value : value))
      setReady(true)
    })
    return () => {
      alive = false
      data.subscription.unsubscribe()
    }
  }, [supabase])

  if (!supabase || configProblem) {
    const message = configProblem === 'url' ? s('configURL') : configProblem === 'secretKey' ? s('configSecretKey') : s('configMissing')
    return (
      <div className="center-screen" key={lang}>
        <div className="card narrow">
          <div className="card-top">
            <h1>{s('appName')}</h1>
            <div className="card-controls">
              <ThemePicker theme={theme} variant="card" />
              <LanguageToggle onToggle={switchLanguage} />
            </div>
          </div>
          <p className="error">{message}</p>
        </div>
      </div>
    )
  }
  if (!ready) return <LoadingScreen key={lang} />
  if (!session) return <SignIn key={lang} client={supabase} theme={theme} onToggleLanguage={switchLanguage} />
  return <Workspace key={session.user.id} lang={lang} client={supabase} owner={session.user.id} theme={theme} onToggleLanguage={switchLanguage} />
}

function LoadingScreen() {
  return <div className="center-screen" role="status"><span className="pulse-dot large" aria-hidden="true" /><span className="sr-only">{s('loading')}</span></div>
}

type DirectState = DirectBootstrapResult | { status: 'loading' }

const initialDirectState = (): DirectState => ({ status: readDirectCredentials() ? 'loading' : 'unauthenticated' })
const isPairHash = () => window.location.hash === '#/pair'

/** The page came from the Mac itself: pairing instead of an account, and no Supabase. */
function DirectApp({ lang, ...screen }: ModeProps) {
  const [state, setState] = useState(initialDirectState)
  const [events, setEvents] = useState<DirectEventsStatus>('connecting')
  const [pairing, setPairing] = useState(isPairHash)
  const latest = useRef(0)

  const refresh = useCallback(async () => {
    const request = ++latest.current
    const result = await fetchDirectBootstrap()
    if (request !== latest.current) return
    // A lost connection shows in the events status; the last known state stays on screen.
    setState((previous) => (result.status === 'error' && previous.status === 'ok' ? previous : result))
  }, [])
  const restart = useCallback(() => {
    setPairing(isPairHash())
    setState(initialDirectState())
    void refresh()
  }, [refresh])

  useEffect(() => { void refresh() }, [refresh])
  useEffect(() => {
    const onHash = () => setPairing(isPairHash())
    window.addEventListener('hashchange', onHash)
    return () => window.removeEventListener('hashchange', onHash)
  }, [])

  const paired = state.status === 'ok'
  useEffect(() => {
    if (!paired) return
    const credentials = readDirectCredentials()
    if (!credentials) {
      restart()
      return
    }
    let lost = false
    const connection = connectDirectEvents({
      originToken: credentials.originToken,
      onStatus: (status) => {
        setEvents(status)
        // A refused upgrade looks like a lost connection, and the Mac may return with another version: bootstrap tells.
        if (lost || status === 'reconnecting') void refresh()
        lost = status === 'reconnecting'
      },
      onRevoked: restart,
    })
    return () => connection.close()
  }, [paired, refresh, restart])

  const signOut = async () => {
    const credentials = readDirectCredentials()
    if (credentials) await unpairDirectSession(credentials.sessionId)
    restart()
  }

  if (state.status === 'protocol_mismatch') return <DirectProtocolMismatchScreen serverVersion={state.serverVersion} {...screen} />
  if (pairing || state.status === 'unauthenticated') {
    return <DirectPairScreen onPaired={restart} onProtocolMismatch={(serverVersion) => { latest.current += 1; setState({ status: 'protocol_mismatch', serverVersion }) }} {...screen} />
  }
  if (state.status === 'loading') return <LoadingScreen key={lang} />
  if (state.status === 'error') return <DirectUnreachableScreen onRetry={restart} {...screen} />
  return <DirectConnectedShell bootstrap={state.bootstrap} events={events} onSignOut={signOut} {...screen} />
}
