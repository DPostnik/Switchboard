import { useEffect, useId, useState, useSyncExternalStore, type ReactNode } from 'react'
import { t, tx, type Bilingual, type Language } from '../i18n'
import { autoArchiveAfter, bridgeConnectedTo, codingWorkerLimits, s, type StringKey } from '../i18n/strings'
import { formatBytes } from '../protocol/attachments'
import { commands, invalidBackupField, normalizeBackupConfig, type BackupConfigField } from '../protocol/commands'
import { autonomyTarget, watchdogTarget } from '../protocol/directTransport'
import { remoteEditors } from '../protocol/remoteEditors'
import type { BackupProvider, RemoteAppSettingsSummary, RemoteAutonomyState, RemoteBackupConfig, RemoteBackupStatus, RemoteColdOffloadStatus, RemoteCommand, RemoteDevice } from '../protocol/types'
import type { WebPushController } from '../protocol/webPush'
import { isRemarqEnabled, setRemarqEnabled, subscribeRemarq } from '../remarq'
import type { Connection } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { ChoiceMenu, effortLabel } from './ComposerMenus'
import { CopyLine, sshProblem } from './DevServersStrip'
import { backupErrorText, coldSessionErrorText } from './backupErrors'
import { DirectConfirmDialog } from './DirectActionsContext'
import { useDirectBridge, type DirectBridge } from './DirectBridgeContext'
import type { EngineLike } from './engineLike'
import { formatRelative } from './format'
import { Icon } from './Icon'
import { THEMES, type ThemeController } from './theme'
import { Toolbar } from './Toolbar'
import { useNow } from './useNow'
import { reasonTitle, type UnreachableReason } from './useReachability'
import { VersionInfo } from './VersionInfo'

const connectionText: Record<Connection, StringKey> = {
  connecting: 'connConnecting', syncing: 'connSyncing', connected: 'connConnected', retrying: 'connRetrying',
  offline: 'connOffline', signedOut: 'connSignedOut', failed: 'connFailed', stopped: 'connStopped',
}

/** Each language is named in itself. */
const languages: ReadonlyArray<{ id: Language; title: string }> = [{ id: 'ru', title: 'Русский' }, { id: 'en', title: 'English' }]

interface Props {
  /** Without it the page shows the backups but cannot control them. */
  engine?: EngineLike
  lang: Language
  theme: ThemeController
  push?: WebPushController
  connection: Connection
  /** Why the Mac cannot be reached, when it is known. */
  reason?: UnreachableReason | null
  error: Bilingual | null
  /** Missing until the first sync, and for an account without a Mac. */
  device: RemoteDevice | undefined
  devices: readonly RemoteDevice[]
  online: boolean
  onChooseDevice: (id: string) => void
  onToggleLanguage: () => void
  onSignOut: () => void
  /** Opens a chat where an agent proposes the change; absent when no chat can take it. */
  onChangeViaChat?: () => void
}

export function SettingsPage({ engine, lang, theme, push, connection, reason = null, error, device, devices, online, onChooseDevice, onToggleLanguage, onSignOut, onChangeViaChat }: Props) {
  const tone = connection === 'connected' ? 'ok' : ['failed', 'signedOut', 'offline'].includes(connection) ? 'bad' : 'wait'
  const remarqOn = useSyncExternalStore(subscribeRemarq, isRemarqEnabled)
  const bridge = useDirectBridge()
  const signOut = (
    <Row title={s('thisBrowser')} detail={s('signOutHint')}>
      <button type="button" className="button settings-sign-out" onClick={onSignOut}>
        <Icon name="signOut" size={14} />
        {s('signOut')}
      </button>
    </Row>
  )
  const backupStatus = device?.snapshot.projects.find((project) => project.backupStatus != null)?.backupStatus
  const autonomous = device?.snapshot.projects.find((project) => project.autonomy != null)
  const appSettings = device?.snapshot.projects.find((project) => project.appSettings != null)?.appSettings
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

          {appSettings && <AppSettingsSummary settings={appSettings} onChangeViaChat={onChangeViaChat} />}

          {device && autonomous?.autonomy && (
            <Autonomy key={`autonomy:${device.id}`} engine={engine} lang={lang} device={device.id} project={autonomous.id} online={online} autonomy={autonomous.autonomy} />
          )}

          {device && backupStatus && <Backups key={device.id} engine={engine} device={device} online={online} status={backupStatus} />}

          <Group title={s('settingsHost')}>
            {device && (
              <Row title={s('host')}>
                <HostStatus device={device} devices={devices} online={online} reason={reason} onChooseDevice={onChooseDevice} />
              </Row>
            )}
            <Row title={s('server')} detail={error ? tx(error) : undefined}>
              <span className="settings-value"><span className={'dot ' + tone} aria-hidden="true" />{s(connectionText[connection])}</span>
            </Row>
            <VersionInfo mac={device?.snapshot.projects.find((project) => project.appVersion)?.appVersion} />
          </Group>

          {bridge ? <DirectSection bridge={bridge}>{signOut}</DirectSection> : <Group title={s('account')}>{signOut}</Group>}
        </div>
      </div>
    </section>
  )
}

const bridgeText = new Map<string, StringKey>([['bridge_unlinked', 'bridgeUnlinkedNotice'], ['bridge_update_required', 'bridgeUpdateNotice']])
const portSetting = '{"remote.autoForwardPorts": false}'

/** The direct connection to the Mac: the MacBook's editor and bridge. `children` ends the pairing. */
function DirectSection({ bridge, children }: { bridge: DirectBridge; children: ReactNode }) {
  const { linked, sshStatus } = bridge
  return (
    <Group title={s('settingsDirect')}>
      <Row title={s('remoteEditor')} detail={s('remoteEditorHint')}>
        <div className="segmented" role="group" aria-label={s('remoteEditor')}>
          {remoteEditors.map(({ id, title }) => <button key={id} type="button" aria-pressed={id === bridge.editor} onClick={() => bridge.setEditor(id)}>{title}</button>)}
        </div>
      </Row>
      <Row title={s('bridgeName')} detail={linked ? undefined : s('bridgeHint')}>
        <span className="settings-value">
          <span className={'dot ' + (linked ? 'ok' : bridgeText.has(bridge.bridgeState) ? 'wait' : 'off')} aria-hidden="true" />
          {linked ? bridgeConnectedTo(linked.deviceName) : s(bridgeText.get(bridge.bridgeState) ?? 'bridgeOffline')}
        </span>
      </Row>
      <Row title={s('sshCheck')} detail={sshStatus && sshStatus !== 'ok' ? sshProblem(sshStatus) : undefined}>
        <span className="settings-value">
          <span className={'dot ' + (sshStatus === null ? 'off' : sshStatus === 'ok' ? 'ok' : 'bad')} aria-hidden="true" />
          {s(sshStatus === null ? 'sshUnchecked' : sshStatus === 'ok' ? 'sshOK' : 'sshFailed')}
        </span>
      </Row>
      <div className="settings-block">
        <strong>{s('portSetting')}</strong>
        <p className="settings-hint">{s('portSettingHint')}</p>
        <CopyLine text={portSetting} label="copyPortSetting" />
      </div>
      {children}
    </Group>
  )
}

/** The Mac this site talks to, with its presence; a picker when the account has several. */
function HostStatus({ device, devices, online, reason, onChooseDevice }: Pick<Props, 'devices' | 'online' | 'reason' | 'onChooseDevice'> & { device: RemoteDevice }) {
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
        {s(online ? 'macOnline' : reason && reason !== 'supabase' ? reasonTitle[reason] : 'macOffline')}
        {seen ? t(` · был в сети ${seen}`, ` · last seen ${seen}`) : ''}
      </span>
    </div>
  )
}

export function Group({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section className="settings-group">
      <h2>{title}</h2>
      <div className="settings-card">{children}</div>
    </section>
  )
}

export function Row({ title, detail, children }: { title: string; detail?: string; children: ReactNode }) {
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

export function Switch({ label, on, disabled = false, onClick }: { label: string; on: boolean; disabled?: boolean; onClick: () => void }) {
  return <button type="button" role="switch" className="switch" aria-checked={on} aria-label={label} disabled={disabled} onClick={onClick} />
}

/** One read-only setting. `lines` hold the long values; the user changes it through a chat. */
export function SummaryRow({ title, value, lines = [], missing }: SummaryEntry) {
  return (
    <div className="settings-row settings-summary-row">
      <div className="settings-row-text">
        <strong>{title}</strong>
        {lines.map((line, index) => <span key={index}>{line}</span>)}
      </div>
      {value && <span className="settings-value">{value}</span>}
      {missing && <span className="settings-value project-folder-missing"><span className="dot bad" aria-hidden="true" />{missing}</span>}
    </div>
  )
}

export interface SummaryEntry {
  title: string
  value?: string
  lines?: readonly string[]
  /** What is wrong with it on the Mac. */
  missing?: string
}

export const onOff = (on: boolean) => s(on ? 'settingOn' : 'settingOff')
export const modelAndEffort = (model: string | null | undefined, effort: string | null | undefined) =>
  [model, effort && effortLabel(effort)].filter(Boolean).join(' · ')

const selfHealingTexts = new Map<string, StringKey>([['off', 'settingOff'], ['shadow', 'selfHealingShadow'], ['live', 'settingOn']])

/** The app-wide settings that only a chat changes. */
function AppSettingsSummary({ settings, onChangeViaChat }: { settings: RemoteAppSettingsSummary; onChangeViaChat?: () => void }) {
  const { codingWorker, visualTaskRouting, autoArchive, sharedRoots } = settings
  const selfHealing = selfHealingTexts.get(settings.autonomySelfHealing)
  const entries: SummaryEntry[] = [
    { title: s('codingWorker'), value: onOff(codingWorker.enabled), lines: [modelAndEffort(codingWorker.model, codingWorker.effort), codingWorkerLimits(codingWorker.maxTurns, codingWorker.timeoutSeconds)] },
    { title: s('visualTaskRouting'), value: onOff(visualTaskRouting.enabled), lines: [visualTaskRouting.model] },
    { title: s('autoSummaryTitle'), value: onOff(settings.turnProgressAutoSummary) },
    { title: s('semanticMemory'), value: onOff(settings.semanticMemory) },
    { title: s('selfHealing'), value: selfHealing ? s(selfHealing) : settings.autonomySelfHealing },
    { title: s('autoArchive'), value: autoArchive.enabled ? autoArchiveAfter(autoArchive.timeoutMinutes) : s('settingOff') },
    { title: s('sharedRoots'), value: String(settings.sharedRootsCount), lines: sharedRoots?.map(({ path, writable }) => `${path} · ${s(writable ? 'folderReadWrite' : 'folderReadOnly')}`) },
    {
      title: s('backlogHub'), value: s(settings.backlogHubConfigured ? 'backlogHubConfigured' : 'backlogHubNotConfigured'),
      lines: [settings.backlogHubPath, settings.backlogHubFile, settings.backlogHubInbox].filter((line) => line != null),
    },
  ]
  return (
    <Group title={s('settingsAgents')}>
      {entries.map((entry) => <SummaryRow key={entry.title} {...entry} />)}
      {onChangeViaChat && (
        <div className="settings-block">
          <button type="button" className="button settings-via-chat" onClick={onChangeViaChat}><Icon name="pencil" size={14} />{s('changeViaChat')}</button>
        </div>
      )}
    </Group>
  )
}

const watchdogTexts = new Map<string, StringKey>([['not_installed', 'watchdogNotInstalled'], ['current', 'watchdogCurrent'], ['changed', 'watchdogChanged']])
type AutonomyAction = 'enable_autonomy' | 'clear_autonomy_pause' | 'install_watchdog'

/** The coordinator's autonomy and the Watchdog. Off applies at once; everything else needs a confirmation of the Mac. */
function Autonomy({ engine, lang, device, project, online, autonomy }: {
  engine: EngineLike | undefined
  lang: Language
  device: string
  project: string
  online: boolean
  autonomy: RemoteAutonomyState
}) {
  const { enabled, breakerOpen, watchdogStatus, watchdogError } = autonomy
  const turnOff = useMacCommand(engine)
  /** Off was asked for, and the Mac has not published it yet. */
  const [isTurningOff, setTurningOff] = useState(false)
  useEffect(() => setTurningOff(false), [enabled])
  const [dialog, setDialog] = useState<{ action: AutonomyAction; title: string } | null>(null)
  const on = enabled && (!isTurningOff || turnOff.failed)
  const reason = autonomy.pauseReasons?.[lang] ?? autonomy.pauseReason
  const installTitle = s(watchdogStatus === 'not_installed' ? 'watchdogInstall' : 'watchdogUpdate')
  const toggle = () => {
    uiActions.record({ element: UIElementID.settingsAutonomyToggle, action: 'toggle', category: 'autonomy', outcome: on ? 'off' : 'on' })
    if (!on) return setDialog({ action: 'enable_autonomy', title: s('autonomySwitch') })
    setTurningOff(true)
    void turnOff.send((owner) => commands.setAutonomyEnabled({ owner, device, project }, false))
  }
  return (
    <Group title={s('autonomyTitle')}>
      <Row title={s('autonomySwitch')}>
        <Switch label={s('autonomySwitch')} on={on} disabled={!online || turnOff.busy || (on && !engine)} onClick={toggle} />
      </Row>
      {turnOff.failed && <div className="settings-note" role="alert"><span>{s('settingNotChanged')}</span></div>}
      {(reason || breakerOpen) && (
        <Row title={s('autonomyPause')} detail={reason ?? undefined}>
          {breakerOpen && (
            <button type="button" className="button" disabled={!online} onClick={() => setDialog({ action: 'clear_autonomy_pause', title: s('autonomyClearPause') })}>{s('autonomyClearPause')}</button>
          )}
        </Row>
      )}
      <Row title="Watchdog" detail={s(watchdogTexts.get(watchdogStatus) ?? 'watchdogUnknown')}>
        {watchdogStatus !== 'current' && autonomy.watchdogCanInstall && (
          <button type="button" className="button" disabled={!online} onClick={() => setDialog({ action: 'install_watchdog', title: installTitle })}>{installTitle}</button>
        )}
      </Row>
      {watchdogError && <Problem text={watchdogError} />}
      {dialog && (
        <DirectConfirmDialog action={dialog.action} target={dialog.action === 'install_watchdog' ? watchdogTarget : autonomyTarget} title={dialog.title} onClose={() => setDialog(null)} />
      )}
    </Group>
  )
}

/** What the Mac keeps in each place: 5 daily and 2 weekly archives. */
const backupRetention = 7
const installRcloneCommand = 'brew install rclone'
const setCredentialsCommand = '/Applications/Switchboard.app/Contents/MacOS/Switchboard --backup-set-credentials'

const backupRemoteText = new Map<string, StringKey>([
  ['disabled', 'backupRemoteDisabled'], ['not_configured', 'backupRemoteNotConfigured'], ['uploading', 'backupRemoteUploading'],
  ['ok', 'backupRemoteOK'], ['error', 'backupRemoteError'],
])
const backupRemoteTone = new Map([['not_configured', 'wait'], ['uploading', 'wait'], ['ok', 'ok'], ['error', 'bad']])
const backupFieldError: Record<BackupConfigField, StringKey> = {
  endpoint: 'backupErrorEndpoint', bucket: 'backupErrorBucket', region: 'backupErrorRegion', prefix: 'backupErrorPrefix', nightlyHour: 'backupErrorHour',
  googleDriveRootPath: 'backupErrorDriveFolder', remoteRetentionDays: 'backupErrorRetention', coldOffloadInactivityDays: 'coldOffloadDaysError',
}
const backupHours = Array.from({ length: 24 }, (_, hour) => hour)

const noSubscription = () => () => {}

/** Sends one kind of command and follows it until the Mac takes or refuses it. */
function useMacCommand(engine: EngineLike | undefined) {
  const [sending, setSending] = useState(false)
  const [sent, setSent] = useState<string | null>(null)
  const [unsent, setUnsent] = useState(false)
  const status = useSyncExternalStore(engine?.subscribe ?? noSubscription,
    () => (sent ? engine?.getState().commands.find((command) => command.id === sent)?.status : undefined))
  const waiting = status === 'pending' || status === 'claimed'
  return {
    busy: sending || waiting,
    failed: unsent || (status !== undefined && !waiting && status !== 'submitted'),
    send: async (make: (owner: string) => RemoteCommand) => {
      if (!engine) return
      setSending(true)
      setSent(null)
      setUnsent(false)
      try {
        const command = await engine.perform(make)
        setSent(command?.id ?? null)
        setUnsent(!command)
      } finally {
        setSending(false)
      }
    },
  }
}

function Backups({ engine, device, online, status }: { engine: EngineLike | undefined; device: RemoteDevice; online: boolean; status: RemoteBackupStatus }) {
  const project = device.snapshot.projects[0]?.id
  const controllable = status.canControl === true && engine !== undefined && project !== undefined
  return (
    <Group title={s('settingsBackups')}>
      <BackupSummary engine={engine} device={device.id} project={project} enabled={controllable && online} status={status} />
      {status.canControl !== true && <div className="settings-note"><span>{s('backupReadOnly')}</span></div>}
      <BackupSettings engine={engine} device={device.id} project={project} enabled={controllable} online={online} status={status} />
      <BackupKeys status={status} />
    </Group>
  )
}

interface BackupPartProps {
  engine: EngineLike | undefined
  device: string
  /** The first shared project carries the commands. */
  project: string | undefined
  enabled: boolean
  status: RemoteBackupStatus
}

function BackupSummary({ engine, device, project, enabled, status }: BackupPartProps) {
  const now = useNow(30_000)
  const run = useMacCommand(engine)
  const running = status.running || run.busy
  const isDrive = status.remoteProvider === 'google_drive'
  const errorText = backupErrorText.get(status.lastErrorCode ?? '')
  const last = formatRelative(status.lastBackupAt, now)
  const tone = status.lastError || status.lastErrorCode || status.remoteStatus === 'error' ? 'bad' : status.running || !last ? 'wait' : 'ok'
  const tier = status.lastBackupTier === 'daily' ? s('backupTierDaily') : status.lastBackupTier === 'weekly' ? s('backupTierWeekly') : null
  const uploaded = formatRelative(status.lastRemoteUploadAt, now)
  const details = [
    status.lastCompressedBytes != null ? formatBytes(status.lastCompressedBytes) : null,
    t(`на Mac ${status.localCount} / ${backupRetention}`, `${status.localCount} / ${backupRetention} on the Mac`),
  ].filter(Boolean).join(' · ')
  const remoteDetails = [
    uploaded ? t(`загружено ${uploaded}`, `uploaded ${uploaded}`) : null,
    status.remoteCount != null ? isDrive ? t(`в облаке ${status.remoteCount}`, `${status.remoteCount} in the cloud`) : t(`в облаке ${status.remoteCount} / ${backupRetention}`, `${status.remoteCount} / ${backupRetention} in the cloud`) : null,
  ].filter(Boolean).join(' · ')

  const start = () => {
    if (!project) return
    uiActions.record({ element: UIElementID.settingsBackupRun, action: 'click', category: 'navigation', project })
    void run.send((owner) => commands.runBackupNow({ owner, device, project }))
  }

  return (
    <>
      <div className="settings-row backup-summary">
        <div className="settings-row-text">
          <strong>{s('backupLast')}</strong>
          <span className="settings-value">
            <span className={'dot ' + tone} aria-hidden="true" />
            <span role="status">{status.running ? s('backupRunning') : last ? [last, tier].filter(Boolean).join(' · ') : s('backupNever')}</span>
          </span>
          <span>{details}</span>
        </div>
        <button type="button" className="button primary" disabled={!enabled || running || (!status.localEnabled && !status.remoteEnabled)} onClick={start}>
          {running && <span className="spinner small" aria-hidden="true" />}
          {s('backupRunNow')}
        </button>
      </div>
      <Row title={isDrive ? 'Google Drive' : s('backupRemote')} detail={remoteDetails || undefined}>
        <span className="settings-value backup-remote-status">
          <span className={'dot ' + (backupRemoteTone.get(status.remoteStatus) ?? 'off')} aria-hidden="true" />
          {isDrive && status.remoteStatus === 'not_configured' ? s('backupDriveNotConnected') : s(backupRemoteText.get(status.remoteStatus) ?? 'backupRemoteUnknown')}
        </span>
      </Row>
      {(errorText || status.lastError) && <Problem text={errorText ? s(errorText) : status.lastError!} />}
      {run.failed && <Problem text={s('backupRunFailed')} />}
    </>
  )
}

function Problem({ text }: { text: string }) {
  return (
    <div className="settings-note backup-problem" role="alert">
      <Icon name="warning" size={14} />
      <span>{text}</span>
    </div>
  )
}

function BackupSettings({ engine, device, project, enabled, online, status }: BackupPartProps & { online: boolean }) {
  const id = useId()
  const offload = status.coldOffload
  // Only a Mac that knows offloading gets its settings back.
  const stored = normalizeBackupConfig(offload ? { ...status, coldOffloadEnabled: offload.enabled, coldOffloadInactivityDays: offload.inactivityDays } : status)
  const storedKey = JSON.stringify(stored)
  /** Edits that the Mac does not have yet. */
  const [draft, setDraft] = useState<RemoteBackupConfig | null>(null)
  /** What was sent last, until the Mac publishes new settings. */
  const [sentKey, setSentKey] = useState<string | null>(null)
  const save = useMacCommand(engine)
  const config = draft ?? stored
  const key = JSON.stringify(normalizeBackupConfig(config))
  const accepted = !save.failed && sentKey === key
  const dirty = draft !== null && key !== storedKey && !accepted
  const invalid = draft ? invalidBackupField(config) : null
  const locked = !enabled || save.busy
  const isDrive = config.remoteProvider === 'google_drive'
  const remoteTitle = s(isDrive ? 'backupDriveTitle' : 'backupRemoteTitle')

  useEffect(() => {
    setDraft((current) => (current && [storedKey, sentKey].includes(JSON.stringify(normalizeBackupConfig(current))) ? null : current))
    setSentKey(null)
    // Only new settings from the Mac end an edit.
  }, [storedKey])

  const change = (patch: Partial<RemoteBackupConfig>) => setDraft({ ...config, ...patch })
  const submit = () => {
    if (!project || locked || !online || !dirty || invalid) return
    const next = normalizeBackupConfig(config)
    uiActions.record({ element: UIElementID.settingsBackupSave, action: 'submit', category: 'navigation', project })
    setDraft(next)
    setSentKey(JSON.stringify(next))
    void save.send((owner) => commands.configureBackup({ owner, device, project }, next))
  }
  const text = (field: 'endpoint' | 'bucket' | 'region' | 'prefix' | 'googleDriveRootPath', label: StringKey, placeholder: string) => (
    <label className={'field backup-field-' + field}>
      <span>{s(label)}</span>
      <input className="field-input" type={field === 'endpoint' ? 'url' : 'text'} value={config[field] ?? ''} placeholder={placeholder} disabled={locked}
        autoCapitalize="none" autoCorrect="off" autoComplete="off" spellCheck={false}
        aria-invalid={invalid === field} aria-describedby={invalid === field ? id : undefined}
        onChange={(event) => change({ [field]: event.target.value })} />
    </label>
  )

  return (
    <>
      <Row title={s('backupLocalTitle')} detail={s('backupLocalHint')}>
        <Switch label={s('backupLocalTitle')} on={config.localEnabled} disabled={locked} onClick={() => change({ localEnabled: !config.localEnabled })} />
      </Row>
      <Row title={remoteTitle} detail={s('backupRemoteHint')}>
        <Switch label={remoteTitle} on={config.remoteEnabled} disabled={locked} onClick={() => change({ remoteEnabled: !config.remoteEnabled })} />
      </Row>
      <form className="settings-block" noValidate onSubmit={(event) => {
        event.preventDefault()
        submit()
      }}>
        <div className="backup-fields">
          {config.remoteProvider != null && (
            <label className="field backup-field-provider">
              <span>{s('backupProvider')}</span>
              <select className="field-input" value={config.remoteProvider} disabled={locked} onChange={(event) => change({ remoteProvider: event.target.value as BackupProvider })}>
                <option value="google_drive">Google Drive (rclone)</option>
                <option value="s3">S3 / R2</option>
              </select>
            </label>
          )}
          {isDrive ? (
            <>
              {text('googleDriveRootPath', 'backupDriveFolder', 'Switchboard')}
              <label className="field backup-field-remoteRetentionDays">
                <span>{s('backupRetentionDays')}</span>
                <input className="field-input" type="number" inputMode="numeric" min={1} max={3650} disabled={locked} placeholder="14"
                  value={config.remoteRetentionDays || ''} aria-invalid={invalid === 'remoteRetentionDays'} aria-describedby={invalid === 'remoteRetentionDays' ? id : undefined}
                  onChange={(event) => change({ remoteRetentionDays: Number(event.target.value) })} />
              </label>
            </>
          ) : (
            <>
              {text('endpoint', 'backupEndpoint', 'https://<account>.r2.cloudflarestorage.com')}
              {text('bucket', 'backupBucket', 'my-backups')}
              {text('region', 'backupRegion', 'auto')}
              {text('prefix', 'backupPrefix', 'switchboard-backups/')}
            </>
          )}
          <label className="field">
            <span>{s('backupHour')}</span>
            <select className="field-input" value={config.nightlyHour} disabled={locked} onChange={(event) => change({ nightlyHour: Number(event.target.value) })}>
              {backupHours.map((hour) => <option key={hour} value={hour}>{String(hour).padStart(2, '0')}:00</option>)}
            </select>
          </label>
        </div>
        {offload && (
          <ColdOffload engine={engine} device={device} project={project} enabled={enabled && online} offload={offload} allowed={offload.canEnable && isDrive}>
            <div className="cold-offload-line">
              <span>{s('coldOffloadNightly')}</span>
              <Switch label={s('coldOffloadNightly')} on={config.coldOffloadEnabled === true} disabled={locked || !((offload.canEnable && isDrive) || config.coldOffloadEnabled)}
                onClick={() => change({ coldOffloadEnabled: !config.coldOffloadEnabled })} />
            </div>
            <label className="field backup-field-coldOffloadInactivityDays">
              <span>{s('coldOffloadDays')}</span>
              <input className="field-input" type="number" inputMode="numeric" min={1} max={3650} disabled={locked} placeholder="30"
                value={config.coldOffloadInactivityDays || ''} aria-invalid={invalid === 'coldOffloadInactivityDays'} aria-describedby={invalid === 'coldOffloadInactivityDays' ? id : undefined}
                onChange={(event) => change({ coldOffloadInactivityDays: Number(event.target.value) })} />
            </label>
          </ColdOffload>
        )}
        {invalid && <p id={id} className="backup-error" role="alert">{s(backupFieldError[invalid])}</p>}
        {save.failed && <p className="backup-error" role="alert">{s('backupSaveFailed')}</p>}
        <button type="submit" className="button backup-save" disabled={locked || !online || !dirty || invalid !== null}>
          {save.busy && <span className="spinner small" aria-hidden="true" />}
          {save.busy ? s('backupSaving') : s('save')}
        </button>
      </form>
    </>
  )
}

/** `formatBytes` stops at megabytes, and the sessions take gigabytes. */
const formatFreed = (bytes: number) => (bytes >= 1024 ** 3 ? `${(bytes / 1024 ** 3).toFixed(1)} GB` : formatBytes(bytes))

/** Old sessions in Google Drive: the settings (`children`, saved with the backups), the numbers and a run by hand. */
function ColdOffload({ engine, device, project, enabled, offload, allowed, children }: Omit<BackupPartProps, 'status'> & {
  offload: RemoteColdOffloadStatus; allowed: boolean; children: ReactNode
}) {
  const command = useMacCommand(engine)
  const locked = !enabled || command.busy
  const send = (make: typeof commands.runColdOffloadNow) => {
    if (project) void command.send((owner) => make({ owner, device, project }))
  }
  const line = (label: StringKey, value: string | number) => <div className="cold-offload-line"><span>{s(label)}</span><span>{value}</span></div>
  return (
    <div className="cold-offload" role="group" aria-label={s('coldOffloadTitle')}>
      <strong>{s('coldOffloadTitle')}</strong>
      <p>{s('coldOffloadHint')}</p>
      {!allowed && <p className="cold-offload-locked">{s('coldOffloadLocked')}</p>}
      {children}
      {line('coldOffloadCold', offload.coldCount)}
      {line('coldOffloadCandidates', offload.candidateCount)}
      {line('coldOffloadFreed', formatFreed(offload.freedBytes))}
      <div className="cold-offload-actions">
        {offload.running ? (
          <>
            <span className="cold-offload-progress" role="status">
              <span className="spinner small" aria-hidden="true" />
              {s('coldOffloadRunning')}: {offload.completed} / {offload.total}
            </span>
            <button type="button" className="button" disabled={locked} onClick={() => send(commands.cancelColdOffload)}>{s('cancel')}</button>
          </>
        ) : (
          <button type="button" className="button" disabled={locked || !allowed || offload.candidateCount === 0} onClick={() => send(commands.runColdOffloadNow)}>
            {s('coldOffloadRun')} ({offload.candidateCount})
          </button>
        )}
        {offload.skippedCount > 0 && (
          <button type="button" className="button" disabled={locked || offload.running} onClick={() => send(commands.resetSkippedColdSessions)}>
            {s('coldOffloadReset')} ({offload.skippedCount})
          </button>
        )}
      </div>
      {offload.lastErrorCode && <p className="backup-error" role="alert">{s(coldSessionErrorText(offload.lastErrorCode))}</p>}
      {command.failed && <p className="backup-error" role="alert">{s('coldOffloadCommandFailed')}</p>}
    </div>
  )
}

/** Keys and sign-ins are entered on the Mac only; the site knows whether they are there. */
function BackupKeys({ status }: { status: RemoteBackupStatus }) {
  const isDrive = status.remoteProvider === 'google_drive'
  const command = <BackupCommand hint={s('backupKeysHint')} command={setCredentialsCommand} />
  const line = (label: string, on: boolean, yes: StringKey, no: StringKey) => (
    <span className="settings-value">
      <span className={'dot ' + (on ? 'ok' : 'off')} aria-hidden="true" />
      <span>{label}: {s(on ? yes : no)}</span>
    </span>
  )
  return (
    <div className="settings-block backup-keys">
      <strong>{s(isDrive ? 'backupOnMac' : 'backupKeychain')}</strong>
      {isDrive ? (
        <>
          {line('rclone', status.rcloneInstalled === true, 'backupRcloneInstalled', 'backupRcloneMissing')}
          {line('Google Drive', status.googleDriveConfigured === true, 'backupDriveConnected', 'backupDriveDisconnected')}
        </>
      ) : line(s('backupAccessKeys'), status.credentialsConfigured, 'backupKeyStored', 'backupKeyMissing')}
      {line(s('backupEncryptionKey'), status.encryptionKeyConfigured, 'backupEncryptionStored', 'backupEncryptionMissing')}
      {status.keyExportConfirmed != null && line(s('backupRecoveryKey'), status.keyExportConfirmed, 'backupRecoveryConfirmed', 'backupRecoveryMissing')}
      {isDrive ? status.rcloneInstalled === false && <BackupCommand hint={s('backupRcloneHint')} command={installRcloneCommand} />
        : status.credentialsConfigured ? <details><summary>{s('backupKeysReplace')}</summary>{command}</details> : command}
      {(isDrive || status.keyExportConfirmed === false) && <p className="backup-mac-only">{s(isDrive ? 'backupMacOnlyDrive' : 'backupMacOnlyKey')}</p>}
    </div>
  )
}

function BackupCommand({ hint, command }: { hint: string; command: string }) {
  const [copied, setCopied] = useState(false)
  useEffect(() => {
    if (!copied) return
    const timer = setTimeout(() => setCopied(false), 1500)
    return () => clearTimeout(timer)
  }, [copied])
  return (
    <div className="backup-command">
      <p>{hint}</p>
      <div className="backup-command-line">
        <code>{command}</code>
        <button type="button" className="button" aria-label={copied ? s('copied') : s('backupCopyCommand')}
          onClick={() => void navigator.clipboard?.writeText(command).then(() => setCopied(true)).catch(() => {})}>
          <Icon name={copied ? 'check' : 'copy'} size={14} />
          {copied ? s('copied') : s('copy')}
        </button>
      </div>
    </div>
  )
}
