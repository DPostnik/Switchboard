import type { Session } from '@supabase/supabase-js'
import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { DirectPairScreen, DirectProtocolMismatchScreen, DirectUnreachableScreen } from './components/DirectPairScreen'
import { LanguageToggle } from './components/LanguageToggle'
import { SignIn } from './components/SignIn'
import { useTheme, type ThemeController } from './components/theme'
import { ThemePicker } from './components/ThemePicker'
import { DirectWorkspace, Workspace } from './components/Workspace'
import { detectDirectEnvironment, fetchDirectBootstrap, readDirectCredentials, type DirectBootstrapResult } from './direct'
import { language, setLanguage, type Language } from './i18n'
import { s } from './i18n/strings'
import { DirectTailscaleTransport } from './protocol/directTransport'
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
  const [updateAvailable, setUpdateAvailable] = useState(false)
  const [pairing, setPairing] = useState(isPairHash)
  const latest = useRef(0)

  const refresh = useCallback(async () => {
    const request = ++latest.current
    const result = await fetchDirectBootstrap()
    if (request === latest.current) setState(result)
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

  const mismatch = useCallback((serverVersion: number) => {
    latest.current += 1
    setState({ status: 'protocol_mismatch', serverVersion })
  }, [])
  const bootstrap = state.status === 'ok' ? state.bootstrap : null
  const transport = useMemo(() => bootstrap && new DirectTailscaleTransport({
    bootstrap, onRevoked: restart, onProtocolMismatch: mismatch, onWebBuildChanged: () => setUpdateAvailable(true),
  }), [bootstrap, restart, mismatch])
  // A browser that is not paired keeps no transcripts, however the pairing ended.
  const unpaired = state.status === 'unauthenticated'
  useEffect(() => { if (unpaired) void bootTranscriptCache(null) }, [unpaired])

  if (state.status === 'protocol_mismatch') return <DirectProtocolMismatchScreen serverVersion={state.serverVersion} {...screen} />
  if (pairing || state.status === 'unauthenticated') {
    return <DirectPairScreen onPaired={restart} onProtocolMismatch={mismatch} {...screen} />
  }
  if (state.status === 'loading') return <LoadingScreen key={lang} />
  if (state.status === 'error') return <DirectUnreachableScreen httpStatus={state.httpStatus} onRetry={restart} {...screen} />
  return <DirectWorkspace lang={lang} transport={transport!} owner={`direct:${state.bootstrap.environmentId}`} updateAvailable={updateAvailable} onSignedOut={restart} {...screen} />
}
