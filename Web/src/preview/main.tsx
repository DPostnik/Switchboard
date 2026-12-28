import { installPhotoDropGuard } from '../components/photoDropGuard'
// Dev-only entry for `npm run dev` + `/?preview=1`: the workspace on sample data, with no Supabase client and no network.
// The dev server swaps it in for `src/main.tsx` (see vite.config.ts); production builds never reference this file.
import type { SupabaseClient } from '@supabase/supabase-js'
import { StrictMode, useMemo, useState } from 'react'
import { createRoot } from 'react-dom/client'
import { SignIn } from '../components/SignIn'
import { parseThemePreference, useTheme } from '../components/theme'
import { WorkspaceShell } from '../components/Workspace'
import { language, setLanguage, t, type Language } from '../i18n'
import { startRemarq } from '../remarq'
import '../styles.css'
import { PreviewEngine } from './PreviewEngine'

if (!import.meta.env.DEV) throw new Error('The preview runs only on the dev server.')

const params = new URLSearchParams(location.search)
const lang = params.get('lang')
setLanguage(lang === 'ru' || lang === 'en' ? lang : language())
const themeParam = params.get('theme')
const initialTheme = themeParam ? parseThemePreference(themeParam) : null

/** `screen=signin`: the sign-in form with a stub client whose sign-in always fails locally. */
const stubClient = { auth: { signInWithPassword: async () => ({ error: { status: 400 } }) } } as unknown as SupabaseClient

function PreviewApp() {
  const engine = useMemo(() => new PreviewEngine(), [])
  const [current, setCurrent] = useState<Language>(language())
  const theme = useTheme(initialTheme)
  const toggle = () => {
    const next = current === 'ru' ? 'en' : 'ru'
    setLanguage(next)
    setCurrent(next)
  }
  if (params.get('screen') === 'signin') return <SignIn key={current} client={stubClient} theme={theme} onToggleLanguage={toggle} />
  return (
    <WorkspaceShell key={current} engine={engine} lang={current} theme={theme} onToggleLanguage={toggle}
      onSignOut={() => window.alert(t('Предпросмотр: выход не выполняется.', 'Preview: signing out does nothing.'))} />
  )
}

installPhotoDropGuard()
void startRemarq()

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <PreviewApp />
  </StrictMode>,
)
