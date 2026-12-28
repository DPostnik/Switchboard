import { installPhotoDropGuard } from './components/photoDropGuard'
import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import App from './App'
import { language, setLanguage } from './i18n'
import { registerServiceWorker } from './pwa'
import { startRemarq } from './remarq'
import './styles.css'

setLanguage(language())

installPhotoDropGuard()
registerServiceWorker()
void startRemarq()

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
)
