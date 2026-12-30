import { useState, type FormEvent, type ReactNode } from 'react'
import { DIRECT_PROTOCOL_VERSION, formatPairingCode, isGatewayError, isValidPairingCode, pairDirectBrowser } from '../direct'
import { s } from '../i18n/strings'
import { LanguageToggle } from './LanguageToggle'
import type { ThemeController } from './theme'
import { ThemePicker } from './ThemePicker'

interface ScreenProps {
  theme: ThemeController
  onToggleLanguage: () => void
}

function CardTop({ title, theme, onToggleLanguage }: ScreenProps & { title: string }) {
  return (
    <div className="card-top">
      <h1>{title}</h1>
      <div className="card-controls">
        <ThemePicker theme={theme} variant="card" />
        <LanguageToggle onToggle={onToggleLanguage} />
      </div>
    </div>
  )
}

export function DirectPairScreen({ onPaired, onProtocolMismatch, ...screen }: ScreenProps & {
  onPaired: () => void
  onProtocolMismatch: (serverVersion: number) => void
}) {
  const [code, setCode] = useState('')
  const [deviceName, setDeviceName] = useState('')
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<'code' | 'network' | null>(null)

  const submit = async (event: FormEvent) => {
    event.preventDefault()
    if (busy) return
    if (!isValidPairingCode(code)) {
      setError('code')
      return
    }
    setBusy(true)
    setError(null)
    const result = await pairDirectBrowser(code, deviceName.trim())
    setBusy(false)
    switch (result.status) {
      case 'ok':
        // The router must not see `#/pair`, and Back must not return to it.
        if (window.location.hash === '#/pair') window.history.replaceState(null, '', window.location.pathname + window.location.search)
        onPaired()
        break
      case 'protocol_mismatch':
        onProtocolMismatch(result.serverVersion)
        break
      case 'invalid_code':
        setError('code')
        break
      case 'error':
        setError('network')
    }
  }

  return (
    <div className="center-screen">
      <form className="card narrow sign-in" onSubmit={submit}>
        <CardTop title={s('directPairTitle')} {...screen} />
        <p className="card-lead">{s('directPairLead')}</p>
        <label className="field">
          <span>{s('directPairCode')}</span>
          <input className="field-input" name="pair-code" type="text" autoComplete="one-time-code" autoCapitalize="characters" autoCorrect="off" spellCheck={false}
            placeholder="XXXX-XXXX" required value={code} onChange={(event) => setCode(formatPairingCode(event.target.value))} disabled={busy} />
        </label>
        <label className="field">
          <span>{s('directDeviceName')}</span>
          <input className="field-input" name="device-name" type="text" autoComplete="off" maxLength={64} placeholder={s('directDeviceNamePlaceholder')}
            value={deviceName} onChange={(event) => setDeviceName(event.target.value)} disabled={busy} />
        </label>
        {error && <p className="error" role="alert">{error === 'code' ? s('directPairInvalid') : s('directUnreachable')}</p>}
        <button type="submit" className="button primary wide" disabled={busy || !code}>{busy ? s('directPairing') : s('directPair')}</button>
        <p className="card-footnote">{s('directPairFootnote')}</p>
      </form>
    </div>
  )
}

/** Blocks the app until the user acts: an automatic reload would loop while the Mac serves an older page. */
export function DirectProtocolMismatchScreen({ serverVersion, onReload = () => window.location.reload(), ...screen }: ScreenProps & {
  serverVersion: number
  onReload?: () => void
}) {
  return (
    <div className="center-screen">
      <div className="card narrow sign-in">
        <CardTop title={s('directMismatchTitle')} {...screen} />
        <p className="error" role="alert">{s('directMismatchText')}</p>
        <Fact label={s('directClientVersion')}>{DIRECT_PROTOCOL_VERSION}</Fact>
        <Fact label={s('directServerVersion')}>{serverVersion}</Fact>
        <button type="button" className="button primary wide" onClick={onReload}>{s('updateReload')}</button>
      </div>
    </div>
  )
}

/** The browser is paired, but the Mac did not answer the first request. */
export function DirectUnreachableScreen({ httpStatus, onRetry, ...screen }: ScreenProps & {
  /** Missing when nothing answered. */
  httpStatus?: number
  onRetry: () => void
}) {
  // Tailscale answers itself when the app behind it does not.
  const noApp = httpStatus !== undefined && isGatewayError(httpStatus)
  return (
    <div className="center-screen">
      <div className="card narrow sign-in">
        <CardTop title={s(noApp ? 'reasonDirectNoApp' : 'macUnreachableTitle')} {...screen} />
        <p className="error" role="alert">{s(noApp ? 'reasonDirectNoAppText' : 'directUnreachable')}</p>
        <button type="button" className="button primary wide" onClick={onRetry}>{s('retryQueue')}</button>
      </div>
    </div>
  )
}

function Fact({ label, children }: { label: string; children: ReactNode }) {
  return <div className="field"><span>{label}</span><div>{children}</div></div>
}
