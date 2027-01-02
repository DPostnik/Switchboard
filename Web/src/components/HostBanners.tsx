import { useCallback, useEffect, useState, type ReactNode } from 'react'
import { t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { commands, flushPoolPrefix, hostHealthDismissPrefix, hostNoticeDismissPrefix, poolFailureDismissPrefix } from '../protocol/commands'
import { confirmManualLiveTarget } from '../protocol/directTransport'
import type { MacRestart } from '../protocol/realtime'
import type { RemoteCommand, RemoteDevice, RemoteHostHealthAlert, RemoteReadyPoolSummary } from '../protocol/types'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { backupAttentionCodes, backupErrorText } from './backupErrors'
import { ControlNotice, useControlCommand } from './ControlNotice'
import { DirectConfirmDialog, useDirectActions } from './DirectActionsContext'
import type { EngineLike } from './engineLike'
import { formatClockTime, formatFullDateTime } from './format'
import { Icon } from './Icon'
import { SheetModal } from './SheetModal'
import { store, stored } from './storage'
import { useEngineSelector } from './useEngineSelector'

type Base = { owner: string; device: string; project: string }

type AlertBase = { severity: 'bad' | 'attention'; projectID: string; title: string }
export type HostAlert = AlertBase & (
  | { kind: 'health'; health: RemoteHostHealthAlert }
  | { kind: 'error' | 'warning'; text: string }
  | { kind: 'backup'; code: string }
)

/** What the Mac reports outside the chats, a crash loop of a macOS service, the error and the warning of its window, then stopped cloud backups. */
export function collectHostAlerts(device: RemoteDevice): HostAlert[] {
  const { projects } = device.snapshot
  const alerts: HostAlert[] = []
  const sick = projects.find((project) => project.hostHealthAlert)
  if (sick?.hostHealthAlert) alerts.push({ kind: 'health', severity: 'bad', projectID: sick.id, title: s('hostHealthTitle'), health: sick.hostHealthAlert })
  const noticed = projects.find((project) => project.hostNotices)
  const { error, warning } = noticed?.hostNotices ?? {}
  if (noticed && error) alerts.push({ kind: 'error', severity: 'bad', projectID: noticed.id, title: s('hostErrorTitle'), text: error })
  if (noticed && warning) alerts.push({ kind: 'warning', severity: 'attention', projectID: noticed.id, title: s('hostWarningTitle'), text: warning })
  const saved = projects.find((project) => project.backupStatus)
  const code = saved?.backupStatus?.remoteEnabled ? backupAttentionCodes.find((value) => value === saved.backupStatus?.lastErrorCode) : undefined
  if (saved && code) alerts.push({ kind: 'backup', severity: 'bad', projectID: saved.id, title: s('backupAlertTitle'), code })
  return alerts
}

export function findActiveReleasePool(device: RemoteDevice): { projectID: string; projectName: string; pool: RemoteReadyPoolSummary } | null {
  for (const { id, name, readyPool: pool } of device.snapshot.projects) {
    if (pool && (pool.readyCount > 0 || (pool.unpublishedCount ?? 0) > 0 || pool.phaseCode !== 'idle')) return { projectID: id, projectName: name, pool }
  }
  return null
}

/** Whether a release pool needs the user; null for its routine steps. */
function poolTone({ phaseCode, canFlush, readyCount, unpublishedCount }: RemoteReadyPoolSummary): 'bad' | 'attention' | null {
  if (phaseCode === 'failed' || phaseCode === 'reverted' || (unpublishedCount ?? 0) > 0) return 'bad'
  return canFlush === true && (readyCount > 0 || phaseCode === 'staged_awaiting_restart') ? 'attention' : null
}

/** The quiet dot of Overview in the sidebar. */
export function overviewHostIndicator(device: RemoteDevice | undefined): { tone: 'bad' | 'attention'; label: string } | null {
  if (!device) return null
  const pooled = findActiveReleasePool(device)
  const tones = [...collectHostAlerts(device).map((alert) => alert.severity), pooled && poolTone(pooled.pool)]
  if (tones.includes('bad')) return { tone: 'bad', label: s('hostAlertsProblemLabel') }
  return tones.includes('attention') ? { tone: 'attention', label: s('hostAlertsAttentionLabel') } : null
}

const alertsOpenKey = 'switchboard.hostAlertsOpen'

/** The alerts of the Mac behind one line of Overview. */
export function HostAlertsSection({ engine, device }: { engine: EngineLike; device: RemoteDevice }) {
  const [open, setOpen] = useState(() => stored(alertsOpenKey) === 'true')
  const alerts = collectHostAlerts(device)
  const worst = alerts.find((alert) => alert.severity === 'bad') ?? alerts[0]
  if (!worst) return null
  const toggle = () => {
    const next = !open
    uiActions.record({ element: UIElementID.hostAlertsToggle, action: 'toggle', category: 'navigation', outcome: next ? 'expand' : 'collapse' })
    store(alertsOpenKey, String(next))
    setOpen(next)
  }
  return (
    <div className="host-alerts-fold">
      <button type="button" className="host-alerts-toggle" aria-expanded={open} onClick={toggle}>
        <span className={'dot ' + worst.severity} aria-hidden="true" />
        <strong>{`${s('hostAlertsTitle')} · ${alerts.length}`}</strong>
        {!open && <span className="host-alerts-preview ellipsis">{worst.title}</span>}
        <Icon name="chevronRight" size={12} className={'chevron' + (open ? ' open' : '')} />
      </button>
      {open && <div className="host-alerts-body">{alerts.map((alert) => <HostAlertBanner key={alertKey(alert)} engine={engine} device={device.id} alert={alert} />)}</div>}
    </div>
  )
}

const alertKey = (alert: HostAlert) => alert.kind + (alert.kind === 'health' ? alert.health.id : alert.kind === 'backup' ? '' : alert.text)

function HostAlertBanner({ engine, device, alert }: { engine: EngineLike; device: string; alert: HostAlert }) {
  const shared = { engine, device, project: alert.projectID, title: alert.title, tone: alert.severity === 'bad' ? 'problem' : 'attention' } as const
  if (alert.kind === 'health') {
    return (
      <HostBanner {...shared} column={hostHealthDismissPrefix} about={alert.health.id} make={(base) => commands.dismissHostHealthAlert(base, alert.health.id)}>
        <HealthDetails alert={alert.health} />
      </HostBanner>
    )
  }
  if (alert.kind === 'backup') {
    return (
      <div className="banner host-banner backup-banner problem" role="status">
        <Icon name="warning" />
        <div className="banner-body">
          <strong>{alert.title}</strong>
          <span>{s(backupErrorText.get(alert.code)!)}</span>
          <span className="host-banner-text">{s('backupAlertHint')}</span>
        </div>
      </div>
    )
  }
  const { kind, text } = alert
  return (
    <HostBanner {...shared} column={hostNoticeDismissPrefix} about={text} make={(base) => commands.dismissHostNotice(base, kind, text)}>
      <span className="host-banner-text">{text}</span>
    </HostBanner>
  )
}

/** The release pool on Overview. On the page of another project only a pool that needs the user shows, as a link to its project. */
export function OverviewReleasePool({ engine, device, projectID, restart, suppressIdleUnpublished = false, onSelectProject }: {
  engine: EngineLike
  device: RemoteDevice
  /** The project Overview is filtered by. */
  projectID: string | undefined
  restart: MacRestart | null
  /** The page already offers to publish the installed changes, so a pool with nothing else to say stays away. */
  suppressIdleUnpublished?: boolean
  onSelectProject: (id: string) => void
}) {
  const pooled = findActiveReleasePool(device)
  if (!pooled || (restart && onlyWaitsForRestart(pooled.pool))) return null
  const { pool, projectID: owner, projectName } = pooled
  if (suppressIdleUnpublished && pool.phaseCode === 'idle' && pool.readyCount === 0 && !pool.errorCode && !pool.failureID) return null
  if (projectID === undefined || projectID === owner) return <ReleasePoolBanner key={'pool' + device.id + owner} engine={engine} device={device.id} project={owner} pool={pool} />
  const tone = poolTone(pool)
  return tone && (
    <button type="button" className="pool-other-project" title={s('poolSwitchProjectHint')} onClick={() => onSelectProject(owner)}>
      <span className={'dot ' + tone} aria-hidden="true" />
      <span className="ellipsis">{`${projectName} · ${poolTitle(pool)}`}</span>
      <Icon name="chevronRight" size={12} className="chevron" />
    </button>
  )
}

/** The restart banner already says all that this pool would. */
const onlyWaitsForRestart = ({ phaseCode, errorCode, canFlush, unpublishedCount }: RemoteReadyPoolSummary) =>
  (unpublishedCount ?? 0) === 0
  && (phaseCode === 'idle' || (phaseCode === 'waiting_for_queue' && errorCode === 'restart_pending') || (phaseCode === 'staged_awaiting_restart' && !canFlush))

const poolPhases = new Map<string, StringKey>([
  ['building', 'poolBuilding'], ['waiting_for_queue', 'poolWaiting'], ['integrating', 'poolIntegrating'], ['staged_awaiting_restart', 'poolStaged'],
  ['soak', 'poolSoak'], ['reverted', 'poolReverted'], ['failed', 'poolFailed'],
])
/** The Mac has the same list in `ReleasePoolText`. */
const poolErrors = new Map<string, StringKey>([
  ['verification_queue_busy', 'poolErrorQueue'], ['remote_unreachable', 'poolErrorRemote'], ['tests_failed', 'poolErrorTests'], ['every_change_failed', 'poolErrorTests'],
  ['build_failed', 'poolErrorBuild'], ['merge_conflict', 'poolErrorConflict'], ['build_conflict', 'poolErrorConflict'], ['unresolved_conflict', 'poolErrorConflict'],
  ['stale_base', 'poolErrorBase'], ['main_keeps_moving', 'poolErrorBase'], ['slot_displaced', 'poolErrorSlot'], ['slot_displaced_exhausted', 'poolErrorSlotExhausted'],
  ['restart_failed', 'poolErrorRestart'], ['not_working', 'poolErrorNotWorking'],
  ['live_check_timed_out', 'poolErrorLiveCheck'], ['push_uncertain', 'poolErrorPush'], ['not_published', 'poolErrorNotPublished'], ['timed_out', 'poolErrorTime'],
  ['restart_pending', 'poolErrorRestartPending'], ['starting_up', 'poolErrorStartingUp'], ['autonomy_paused', 'poolErrorAutonomyPaused'], ['missing_release_access', 'poolErrorMissingAccess'],
])

function poolErrorText(code: string): string {
  const known = poolErrors.get(code.replace(/^reverted_/, ''))
  return known ? s(known) : t(`Код: ${code}`, `Code: ${code}`)
}

/** What the pool does now, in one line. */
function poolTitle({ phaseCode, readyCount, canFlush, unpublishedCount }: RemoteReadyPoolSummary, busy = false): string {
  const phase = poolPhases.get(phaseCode)
  if (phase) return s(phase)
  if (phaseCode !== 'idle') return s('poolUnknown')
  if (readyCount === 0 && (unpublishedCount ?? 0) > 0) return t(`Изменения установлены, но не опубликованы (${unpublishedCount})`, `Changes installed but not published (${unpublishedCount})`)
  return readyCount > 0 && !canFlush && !busy ? t(`В пачке: ${readyCount}`, `Queued in batch: ${readyCount}`) : t(`Готово к выпуску: ${readyCount}`, `Ready to release: ${readyCount}`)
}

interface PoolFeedback {
  /** The pool that the last "Build batch" named. */
  sentDigest: string
  /** What the Mac answered to the last confirmation. */
  directFeedback: string
  /** The offer or failure that the banner showed last; empty when there was none. */
  about: string
}
const noFeedback: PoolFeedback = { sentDigest: '', directFeedback: '', about: '' }
/** Outlives the banner, which goes away with Overview when the user opens a chat. */
const poolFeedback = new Map<string, PoolFeedback>()
export const resetPoolFeedbackForTests = () => poolFeedback.clear()

function usePoolFeedback(device: string, project: string) {
  const key = `${device.toLowerCase()}:${project.toLowerCase()}`
  const [feedback, setFeedback] = useState(() => poolFeedback.get(key) ?? noFeedback)
  const update = useCallback((patch: Partial<PoolFeedback>) => {
    const next = { ...(poolFeedback.get(key) ?? noFeedback), ...patch }
    poolFeedback.set(key, next)
    setFeedback(next)
  }, [key])
  return [feedback, update] as const
}

interface ManualAction { digest: string; label: string }

/** The installed changes that the user can publish; null when the Mac offers nothing. */
function manualActionOf({ unpublishedCount, unpublishedConfirmDigest }: RemoteReadyPoolSummary): ManualAction | null {
  const count = unpublishedCount ?? 0
  if (count === 0 || !unpublishedConfirmDigest) return null
  return { digest: unpublishedConfirmDigest,
    label: count > 1 ? t(`Опубликовать (${count})`, `Publish (${count})`) : s('poolConfirmManualLive') }
}

/** The parked branches and the step of their batch. "Build batch" restarts the Mac app, so it asks first. */
function ReleasePoolBanner({ engine, device, project, pool }: { engine: EngineLike; device: string; project: string; pool: RemoteReadyPoolSummary }) {
  /** The pool that the user saw when they pressed the button. */
  const [offer, setOffer] = useState<{ digest: string; label: string } | null>(null)
  const [{ sentDigest, directFeedback, about }, updateFeedback] = usePoolFeedback(device, project)
  const control = useControlCommand(engine, device, flushPoolPrefix + project.toLowerCase(), sentDigest)
  const online = useEngineSelector(engine, (state) => state.macs.has(device.toLowerCase()))
  const { phaseCode, errorCode, readyCount, poolDigest, blockingChatTitle, canFlush, failureID, unpublishedCount } = pool
  const dismissal = useControlCommand(engine, device, poolFailureDismissPrefix + project.toLowerCase(), failureID ?? '')
  const direct = useDirectActions()
  /** The action that the user saw when they pressed the button. */
  const [confirmManual, setConfirmManual] = useState<ManualAction | null>(null)
  const manualAction = manualActionOf(pool)
  const hasUnpublished = (unpublishedCount ?? 0) > 0
  const confirmable = direct !== null && manualAction !== null
  const failed = phaseCode === 'failed' || phaseCode === 'reverted'
  const shown = manualAction || failed ? JSON.stringify([manualAction?.digest, failed, errorCode]) : ''
  // The answer outlives the offer it belongs to: changes that went back to the batch are no longer offered. A new offer or failure makes it old.
  useEffect(() => {
    if (shown !== about) updateFeedback(shown ? { about: shown, directFeedback: '' } : { about: shown })
  }, [shown, about, updateFeedback])
  const label = phaseCode === 'staged_awaiting_restart' ? s('poolRestartNow')
    : readyCount > 0 ? t(`Собрать пачку (${readyCount})`, `Build batch (${readyCount})`) : null
  const flushable = canFlush && !!poolDigest && label !== null
  const blocked = control.busy || !online || !flushable
  const unavailable = phaseCode === 'idle' && readyCount > 0 && !canFlush && !control.busy
  const changed = offer !== null && offer.digest !== poolDigest
  const tone = failed || hasUnpublished ? 'problem' : 'neutral'
  const confirm = () => {
    if (!offer || blocked || changed) return
    uiActions.record({ element: UIElementID.releasePoolFlush, action: 'submit', category: 'autonomy', project })
    updateFeedback({ sentDigest: offer.digest, directFeedback: '' })
    setOffer(null)
    void engine.perform((owner) => commands.flushVerificationPool({ owner, device, project }, offer.digest))
  }
  const dismiss = (id: string) => {
    uiActions.record({ element: UIElementID.releasePoolDismiss, action: 'dismiss', category: 'autonomy', project })
    updateFeedback({ directFeedback: '' })
    void engine.perform((owner) => commands.dismissPoolFailure({ owner, device, project }, id))
  }
  const openManual = (action: ManualAction) => {
    uiActions.record({ element: UIElementID.releasePoolConfirmManualLive, action: 'open', category: 'autonomy', project })
    updateFeedback({ directFeedback: '' })
    setConfirmManual(action)
  }
  return (
    <div className={'banner host-banner pool-banner ' + tone} role="status">
      <Icon name={tone === 'neutral' ? 'tray' : 'warning'} />
      <div className="banner-body">
        <strong>{poolTitle(pool, control.busy)}</strong>
        {errorCode && <span title={errorCode}>{poolErrorText(errorCode)}</span>}
        {unavailable && !errorCode && <span>{s('poolFlushUnavailable')}</span>}
        {blockingChatTitle && <span className="host-banner-text">{t(`Ждёт чат: ${blockingChatTitle}`, `Waits for the chat: ${blockingChatTitle}`)}</span>}
        {control.sent?.status === 'rejected' && sentDigest !== poolDigest && <span>{s('poolChanged')}</span>}
        {direct === null && hasUnpublished && <span className="host-banner-text">{s('poolManualLiveDirectHint')}</span>}
        {directFeedback && <span className="host-banner-text">{directFeedback}</span>}
        {!online && (flushable || confirmable) && <span className="host-banner-text">{s('macOffline')}</span>}
        <ControlNotice engine={engine} control={control} />
        {failureID && <ControlNotice engine={engine} control={dismissal} />}
      </div>
      {(control.busy || flushable || failureID || confirmable) && (
        <div className="banner-actions">
          {confirmable && (
            <button type="button" className="button primary" disabled={!online || control.busy} title={online ? undefined : s('macOffline')} onClick={() => openManual(manualAction)}>
              {manualAction.label}
            </button>
          )}
          {(control.busy || flushable) && (
            <button type="button" className="button" disabled={blocked} title={online ? undefined : s('macOffline')}
              onClick={() => poolDigest && label && setOffer({ digest: poolDigest, label })}>
              {control.busy && <span className="spinner small" aria-hidden="true" />}
              {control.busy ? s(phaseCode === 'staged_awaiting_restart' ? 'poolRestartingAction' : 'poolBuildingAction') : label}
            </button>
          )}
          {failureID && (
            <button type="button" className="icon-button" disabled={dismissal.busy} onClick={() => dismiss(failureID)} aria-label={s('dismiss')} title={s('dismiss')}>
              {dismissal.busy ? <span className="spinner small" aria-hidden="true" /> : <Icon name="close" size={14} />}
            </button>
          )}
        </div>
      )}
      {offer && (
        <SheetModal title={offer.label} onClose={() => setOffer(null)} footer={
          <>
            <button type="button" className="button" onClick={() => setOffer(null)}>{s('cancel')}</button>
            <button type="button" className="button primary" disabled={blocked || changed} onClick={confirm}>{offer.label}</button>
          </>
        }>
          <p>{s('poolConfirmText')}</p>
          {changed && <p className="status-line bad" role="alert">{s('poolChanged')}</p>}
        </SheetModal>
      )}
      {confirmManual && (
        <DirectConfirmDialog action="confirm_manual_live" target={confirmManualLiveTarget(confirmManual.digest)}
          title={confirmManual.label} confirmLabel={confirmManual.label} onClose={() => setConfirmManual(null)}
          onSuccess={(result) => updateFeedback({ directFeedback: result.message ?? '' })} />
      )}
    </div>
  )
}

function HealthDetails({ alert }: { alert: RemoteHostHealthAlert }) {
  const time = formatClockTime(alert.latestCrashAt)
  return (
    <>
      <span>{t(`Сбоев службы macOS syspolicyd за час: ${alert.crashCount}`, `Crashes of the macOS service syspolicyd within an hour: ${alert.crashCount}`)}</span>
      <span className="host-banner-text">
        {t('Последний отчёт: ', 'Latest report: ')}<code>{alert.latestReportName}</code>
        {time && <time dateTime={alert.latestCrashAt} title={formatFullDateTime(alert.latestCrashAt) ?? undefined}>{` · ${time}`}</time>}
      </span>
      {alert.lastFixture && <span className="host-banner-text">{t('Последняя тестовая программа: ', 'Last test program: ')}<code>{alert.lastFixture}</code></span>}
    </>
  )
}

function HostBanner({ engine, device, project, column, about, tone, title, make, children }: {
  engine: EngineLike
  device: string
  project: string
  /** Prefix of the synthetic chat column. */
  column: string
  about: string
  tone: 'problem' | 'attention'
  title: string
  make: (base: Base) => RemoteCommand
  children: ReactNode
}) {
  const control = useControlCommand(engine, device, column + project.toLowerCase(), about)
  const dismiss = () => {
    uiActions.record({ element: UIElementID.hostNoticeDismiss, action: 'dismiss', category: 'navigation', project })
    void engine.perform((owner) => make({ owner, device, project }))
  }
  return (
    <div className={'banner host-banner ' + tone} role="status">
      <Icon name="warning" />
      <div className="banner-body">
        <strong>{title}</strong>
        {children}
        <ControlNotice engine={engine} control={control} />
      </div>
      <div className="banner-actions">
        <button type="button" className="icon-button" disabled={control.busy} onClick={dismiss} aria-label={s('dismiss')} title={s('dismiss')}>
          {control.busy ? <span className="spinner small" aria-hidden="true" /> : <Icon name="close" size={14} />}
        </button>
      </div>
    </div>
  )
}
