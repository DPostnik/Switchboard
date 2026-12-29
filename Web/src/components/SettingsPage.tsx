import { useSyncExternalStore, type ReactNode } from 'react'
import { t, tx, type Bilingual, type Language } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import type { RemoteDevice } from '../protocol/types'
import type { WebPushController } from '../protocol/webPush'
import { isRemarqEnabled, setRemarqEnabled, subscribeRemarq } from '../remarq'
import type { Connection } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { ChoiceMenu } from './ComposerMenus'
import { formatRelative } from './format'
import { Icon } from './Icon'
import { THEMES, type ThemeController } from './theme'
import { Toolbar } from './Toolbar'
import { useNow } from './useNow'
import { VersionInfo } from './VersionInfo'

const connectionText: Record<Connection, StringKey> = {
  connecting: 'connConnecting', syncing: 'connSyncing', connected: 'connConnected', retrying: 'connRetrying',
  offline: 'connOffline', signedOut: 'connSignedOut', failed: 'connFailed', stopped: 'connStopped',
}

/** Each language is named in itself. */
const languages: ReadonlyArray<{ id: Language; title: string }> = [{ id: 'ru', title: 'Русский' }, { id: 'en', title: 'English' }]

interface Props {
  lang: Language
  theme: ThemeController
  push?: WebPushController
  connection: Connection
  error: Bilingual | null
  /** Missing until the first sync, and for an account without a Mac. */
  device: RemoteDevice | undefined
  devices: readonly RemoteDevice[]
  online: boolean
  onChooseDevice: (id: string) => void
  onToggleLanguage: () => void
  onSignOut: () => void
}

export function SettingsPage({ lang, theme, push, connection, error, device, devices, online, onChooseDevice, onToggleLanguage, onSignOut }: Props) {
  const tone = connection === 'connected' ? 'ok' : ['failed', 'signedOut', 'offline'].includes(connection) ? 'bad' : 'wait'
  const remarqOn = useSyncExternalStore(subscribeRemarq, isRemarqEnabled)
  return (
    <section className="page">
      <Toolbar title={s('settings')} />
      <div className="page-body">
        <div className="settings-page">
          <Group title={s('settingsAppearance')}>
            <div className="settings-block">
              <strong id="settings-theme">{s('themeTitle')}</strong>
              <div className="theme-cards" role="group" aria-labelledby="settings-theme">
                {THEMES.map((item) => (
                  <button key={item.id} type="button" className="theme-card" aria-pressed={theme.preference === item.id} title={s(item.summaryKey)}
                    data-dark={item.isDark || undefined} style={{ backgroundColor: item.swatches[1] }} onClick={() => {
                      uiActions.record({ element: UIElementID.settingsThemeSelect, action: 'click', category: 'navigation', target: item.id })
                      theme.setPreference(item.id)
                    }}>
                    <span className="theme-card-dot" style={{ backgroundColor: item.swatches[2] }} aria-hidden="true" />
                    <span>{item.title}</span>
                  </button>
                ))}
              </div>
            </div>
            <Row title={s('themeSystem')} detail={s('themeSystemSummary')}>
              <Switch label={s('themeSystemSummary')} on={theme.preference === 'system'}
                onClick={() => {
                  const next = theme.preference === 'system' ? theme.resolved : 'system'
                  uiActions.record({ element: UIElementID.settingsThemeSelect, action: 'toggle', category: 'navigation', target: next })
                  theme.setPreference(next)
                }} />
            </Row>
            <Row title={s('settingsLanguage')}>
              <div className="segmented" role="group" aria-label={s('settingsLanguage')}>
                {languages.map((item) => (
                  <button key={item.id} type="button" lang={item.id} aria-pressed={item.id === lang} onClick={() => {
                    if (item.id !== lang) {
                      uiActions.record({ element: UIElementID.settingsLanguageToggle, action: 'toggle', category: 'navigation', outcome: item.id })
                      onToggleLanguage()
                    }
                  }}>{item.title}</button>
                ))}
              </div>
            </Row>
          </Group>

          {push && (
            <Group title={s('settingsNotifications')}>
              <Row title={s('pushTitle')} detail={s('pushHint')}>
                <Switch label={s('pushTitle')} on={push.status === 'on'} disabled={push.status === 'busy'} onClick={() => {
                  uiActions.record({ element: UIElementID.settingsPushToggle, action: 'toggle', category: 'navigation', outcome: push.status === 'on' ? 'off' : 'on' })
                  push.toggle()
                }} />
              </Row>
              {push.notice && (
                <div className="settings-note" role="status">
                  <span>{s(push.notice)}</span>
                  <button type="button" className="icon-button small" onClick={push.clearNotice} aria-label={s('close')} title={s('close')}>
                    <Icon name="close" size={14} />
                  </button>
                </div>
              )}
            </Group>
          )}

          <Group title={s('settingsTools')}>
            <Row title={s('remarqTitle')} detail={s('remarqHint')}>
              <Switch label={s('remarqTitle')} on={remarqOn} onClick={() => {
                uiActions.record({ element: UIElementID.settingsRemarqToggle, action: 'toggle', category: 'navigation', outcome: remarqOn ? 'off' : 'on' })
                void setRemarqEnabled(!remarqOn)
              }} />
            </Row>
          </Group>

          <Group title={s('settingsHost')}>
            {device && (
              <Row title={s('host')}>
                <HostStatus device={device} devices={devices} online={online} onChooseDevice={onChooseDevice} />
              </Row>
            )}
            <Row title={s('server')} detail={error ? tx(error) : undefined}>
              <span className="settings-value"><span className={'dot ' + tone} aria-hidden="true" />{s(connectionText[connection])}</span>
            </Row>
            <VersionInfo mac={device?.snapshot.projects.find((project) => project.appVersion)?.appVersion} />
          </Group>

          <Group title={s('account')}>
            <Row title={s('thisBrowser')} detail={s('signOutHint')}>
              <button type="button" className="button settings-sign-out" onClick={onSignOut}>
                <Icon name="signOut" size={14} />
                {s('signOut')}
              </button>
            </Row>
          </Group>
        </div>
      </div>
    </section>
  )
}

/** The Mac this site talks to, with its presence; a picker when the account has several. */
function HostStatus({ device, devices, online, onChooseDevice }: Pick<Props, 'devices' | 'online' | 'onChooseDevice'> & { device: RemoteDevice }) {
  const now = useNow(30_000, !online)
  const seen = online ? null : formatRelative(device.seen, now)
  return (
    <div className="settings-host">
      {devices.length > 1 ? (
        <ChoiceMenu label={s('host')} options={devices.map((value) => ({ id: value.id, label: value.name }))} value={device.id}
          onChange={(id) => {
            if (id !== device.id) uiActions.record({ element: UIElementID.settingsDeviceSelect, action: 'click', category: 'navigation' })
            onChooseDevice(id)
          }} direction="down" triggerClassName="select-trigger" />
      ) : <strong className="ellipsis">{device.name}</strong>}
      <span className="settings-value">
        <span className={'dot ' + (online ? 'ok' : 'off')} aria-hidden="true" />
        {online ? s('macOnline') : s('macOffline')}
        {seen ? t(` · был в сети ${seen}`, ` · last seen ${seen}`) : ''}
      </span>
    </div>
  )
}

function Group({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section className="settings-group">
      <h2>{title}</h2>
      <div className="settings-card">{children}</div>
    </section>
  )
}

function Row({ title, detail, children }: { title: string; detail?: string; children: ReactNode }) {
  return (
    <div className="settings-row">
      <div className="settings-row-text">
        <strong>{title}</strong>
        {detail && <span>{detail}</span>}
      </div>
      {children}
    </div>
  )
}

function Switch({ label, on, disabled = false, onClick }: { label: string; on: boolean; disabled?: boolean; onClick: () => void }) {
  return <button type="button" role="switch" className="switch" aria-checked={on} aria-label={label} disabled={disabled} onClick={onClick} />
}
