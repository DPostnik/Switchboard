import { installPhotoDropGuard } from './components/photoDropGuard'
import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import App from './App'
import { DIRECT_META_NAME, isDirectMode, probeDevDirectEnvironment } from './direct'
import { language, setLanguage } from './i18n'
import { registerServiceWorker } from './pwa'
import { startRemarq } from './remarq'
import './styles.css'

setLanguage(language())

// The Vite dev server does not add the Direct tag; the built page never waits here.
if (import.meta.env.DEV && !isDirectMode()) {
  const environment = await probeDevDirectEnvironment()
  if (environment) document.head.append(Object.assign(document.createElement('meta'), { name: DIRECT_META_NAME, content: environment.environmentId }))
}

installPhotoDropGuard()
registerServiceWorker()
void startRemarq()

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
)
