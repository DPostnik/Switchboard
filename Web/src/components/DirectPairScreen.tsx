import { useState, type FormEvent, type ReactNode } from 'react'
import { DIRECT_PROTOCOL_VERSION, formatPairingCode, isValidPairingCode, pairDirectBrowser, type DirectBootstrap, type DirectEventsStatus } from '../direct'
import { s, type StringKey } from '../i18n/strings'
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
export function DirectUnreachableScreen({ onRetry, ...screen }: ScreenProps & { onRetry: () => void }) {
  return (
    <div className="center-screen">
      <div className="card narrow sign-in">
        <CardTop title={s('macUnreachableTitle')} {...screen} />
        <p className="error" role="alert">{s('directUnreachable')}</p>
        <button type="button" className="button primary wide" onClick={onRetry}>{s('retryQueue')}</button>
      </div>
    </div>
  )
}

const eventsLabels: Record<DirectEventsStatus, StringKey> = {
  connecting: 'directEventsConnecting',
  connected: 'directEventsConnected',
  reconnecting: 'directEventsReconnecting',
}

const bridgeLabels: Record<string, StringKey> = {
  bridge_online: 'directBridgeOnline',
  bridge_unlinked: 'directBridgeUnlinked',
  bridge_offline: 'directBridgeOffline',
  bridge_update_required: 'directBridgeUpdateRequired',
}

/** shortcut: only the connection status, until the Direct transport of Slice 2 opens the workspace here. */
export function DirectConnectedShell({ bootstrap, events, onSignOut, ...screen }: ScreenProps & {
  bootstrap: DirectBootstrap
  events: DirectEventsStatus
  onSignOut: () => Promise<void>
}) {
  const [busy, setBusy] = useState(false)
  const { bridgeState } = bootstrap
  const signOut = () => {
    setBusy(true)
    void onSignOut()
  }
  return (
    <div className="center-screen">
      <div className="card narrow">
        <CardTop title={s('directConnectedTitle')} {...screen} />
        <Fact label="Mac Studio">{bootstrap.environmentId}</Fact>
        <Fact label={s('directEvents')}>
          <span role="status"><span className={'dot ' + (events === 'connected' ? 'ok' : 'wait')} aria-hidden="true" /> {s(eventsLabels[events])}</span>
        </Fact>
        <Fact label="Bridge">{Object.hasOwn(bridgeLabels, bridgeState) ? s(bridgeLabels[bridgeState]!) : bridgeState}</Fact>
        <Fact label={s('directWebBuild')}>{bootstrap.webBuildId ? <span title={bootstrap.webBuildId}>{bootstrap.webBuildId.slice(0, 12)}</span> : s('directUnknown')}</Fact>
        <button type="button" className="button wide" onClick={signOut} disabled={busy}>{s('signOut')}</button>
        <p className="card-footnote">{s('directSignOutHint')}</p>
      </div>
    </div>
  )
}

function Fact({ label, children }: { label: string; children: ReactNode }) {
  return <div className="field"><span>{label}</span><div>{children}</div></div>
}
