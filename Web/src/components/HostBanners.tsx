import { useEffect, useState, type ReactNode } from 'react'
import { t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { commands, flushPoolPrefix, hostHealthDismissPrefix, hostNoticeDismissPrefix, poolFailureDismissPrefix } from '../protocol/commands'
import { confirmManualLiveTarget, type DirectManualLiveKind } from '../protocol/directTransport'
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
import { useEngineSelector } from './useEngineSelector'

type Base = { owner: string; device: string; project: string }

/** What the Mac reports outside the chats: a crash loop of a macOS service, the error and the warning of its window, stopped cloud backups, then the release pool. */
export function HostBanners({ engine, device, restart }: { engine: EngineLike; device: RemoteDevice; restart?: MacRestart | null }) {
  const { projects } = device.snapshot
  const sick = projects.find((project) => project.hostHealthAlert)
  const noticed = projects.find((project) => project.hostNotices)
  const { error, warning } = noticed?.hostNotices ?? {}
  const health = sick?.hostHealthAlert
  const backup = projects.find((project) => project.backupStatus)?.backupStatus
  const backupCode = backup?.remoteEnabled ? backupAttentionCodes.find((code) => code === backup.lastErrorCode) : undefined
  const pooled = projects.find(({ readyPool }) => readyPool && (readyPool.readyCount > 0 || (readyPool.unpublishedCount ?? 0) > 0 || readyPool.phaseCode !== 'idle'))
  return (
    <>
      {sick && health && (
        <HostBanner key={health.id} engine={engine} device={device.id} project={sick.id} column={hostHealthDismissPrefix} about={health.id} tone="problem" title={s('hostHealthTitle')}
          make={(base) => commands.dismissHostHealthAlert(base, health.id)}>
          <HealthDetails alert={health} />
        </HostBanner>
      )}
      {noticed && error && (
        <HostBanner key={'error' + error} engine={engine} device={device.id} project={noticed.id} column={hostNoticeDismissPrefix} about={error} tone="problem" title={s('hostErrorTitle')}
          make={(base) => commands.dismissHostNotice(base, 'error', error)}>
          <span className="host-banner-text">{error}</span>
        </HostBanner>
      )}
      {noticed && warning && (
        <HostBanner key={'warning' + warning} engine={engine} device={device.id} project={noticed.id} column={hostNoticeDismissPrefix} about={warning} tone="attention" title={s('hostWarningTitle')}
          make={(base) => commands.dismissHostNotice(base, 'warning', warning)}>
          <span className="host-banner-text">{warning}</span>
        </HostBanner>
      )}
      {backupCode && (
        <div className="banner host-banner backup-banner problem" role="alert">
          <Icon name="warning" />
          <div className="banner-body">
            <strong>{s('backupAlertTitle')}</strong>
            <span>{s(backupErrorText.get(backupCode)!)}</span>
            <span className="host-banner-text">{s('backupAlertHint')}</span>
          </div>
        </div>
      )}
      {pooled?.readyPool && !(restart && onlyWaitsForRestart(pooled.readyPool)) && <ReleasePoolBanner key={'pool' + device.id + pooled.id} engine={engine} device={device.id} project={pooled.id} pool={pooled.readyPool} />}
    </>
  )
}

/** The restart banner already says all that this pool would. */
const onlyWaitsForRestart = ({ phaseCode, errorCode, canFlush, unpublishedCount }: RemoteReadyPoolSummary) =>
  (unpublishedCount ?? 0) === 0
  && (phaseCode === 'idle' || (phaseCode === 'waiting_for_queue' && errorCode === 'restart_pending') || (phaseCode === 'staged_awaiting_restart' && !canFlush))

const poolPhases = new Map<string, StringKey>([
  ['building', 'poolBuilding'], ['waiting_for_queue', 'poolWaiting'], ['integrating', 'poolIntegrating'], ['staged_awaiting_restart', 'poolStaged'],
  ['soak', 'poolSoak'], ['awaiting_manual_live', 'poolManualLive'], ['reverted', 'poolReverted'], ['failed', 'poolFailed'],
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

interface ManualAction { kind: DirectManualLiveKind; digest: string; label: string }

/** What the user can confirm after a look at the installed build; null when the Mac offers nothing. */
function manualActionOf({ phaseCode, manualLiveConfirmDigest, unpublishedCount, unpublishedConfirmDigest }: RemoteReadyPoolSummary): ManualAction | null {
  if (phaseCode === 'awaiting_manual_live') {
    return manualLiveConfirmDigest ? { kind: 'awaiting_manual_live', digest: manualLiveConfirmDigest, label: s('poolConfirmManualLive') } : null
  }
  const count = unpublishedCount ?? 0
  if (count === 0 || !unpublishedConfirmDigest) return null
  return { kind: 'installed_unpublished', digest: unpublishedConfirmDigest,
    label: count > 1 ? t(`Проверено, опубликовать (${count})`, `Checked, publish (${count})`) : s('poolConfirmManualLive') }
}

/** The parked branches and the step of their batch. "Build batch" restarts the Mac app, so it asks first. */
function ReleasePoolBanner({ engine, device, project, pool }: { engine: EngineLike; device: string; project: string; pool: RemoteReadyPoolSummary }) {
  /** The pool that the user saw when they pressed the button. */
  const [offer, setOffer] = useState<{ digest: string; label: string } | null>(null)
  const [sentDigest, setSentDigest] = useState('')
  const control = useControlCommand(engine, device, flushPoolPrefix + project.toLowerCase(), sentDigest)
  const online = useEngineSelector(engine, (state) => state.macs.has(device.toLowerCase()))
  const { phaseCode, errorCode, readyCount, poolDigest, blockingChatTitle, canFlush, failureID, unpublishedCount } = pool
  const dismissal = useControlCommand(engine, device, poolFailureDismissPrefix + project.toLowerCase(), failureID ?? '')
  const direct = useDirectActions()
  /** The action that the user saw when they pressed the button. */
  const [confirmManual, setConfirmManual] = useState<ManualAction | null>(null)
  /** What the Mac answered to the last confirmation. */
  const [directFeedback, setDirectFeedback] = useState('')
  const manualAction = manualActionOf(pool)
  const hasUnpublished = (unpublishedCount ?? 0) > 0
  const confirmable = direct !== null && manualAction !== null
  const failed = phaseCode === 'failed' || phaseCode === 'reverted'
  const offeredDigest = manualAction?.digest
  // The answer outlives the offer it belongs to: changes that went back to the batch are no longer offered. A new offer or failure makes it old.
  useEffect(() => {
    if (offeredDigest || failed) setDirectFeedback('')
  }, [offeredDigest, failed, errorCode])
  const phase = poolPhases.get(phaseCode)
  const label = phaseCode === 'staged_awaiting_restart' ? s('poolRestartNow')
    : readyCount > 0 ? t(`Собрать пачку (${readyCount})`, `Build batch (${readyCount})`) : null
  const flushable = canFlush && !!poolDigest && label !== null
  const blocked = control.busy || !online || !flushable
  const unavailable = phaseCode === 'idle' && readyCount > 0 && !canFlush && !control.busy
  const changed = offer !== null && offer.digest !== poolDigest
  const tone = phaseCode === 'awaiting_manual_live' ? 'attention' : failed || hasUnpublished ? 'problem' : 'neutral'
  const confirm = () => {
    if (!offer || blocked || changed) return
    uiActions.record({ element: UIElementID.releasePoolFlush, action: 'submit', category: 'autonomy', project })
    setSentDigest(offer.digest)
    setOffer(null)
    setDirectFeedback('')
    void engine.perform((owner) => commands.flushVerificationPool({ owner, device, project }, offer.digest))
  }
  const dismiss = (id: string) => {
    uiActions.record({ element: UIElementID.releasePoolDismiss, action: 'dismiss', category: 'autonomy', project })
    setDirectFeedback('')
    void engine.perform((owner) => commands.dismissPoolFailure({ owner, device, project }, id))
  }
  const openManual = (action: ManualAction) => {
    uiActions.record({ element: UIElementID.releasePoolConfirmManualLive, action: 'open', category: 'autonomy', project })
    setDirectFeedback('')
    setConfirmManual(action)
  }
  return (
    <div className={'banner host-banner pool-banner ' + tone} role="status">
      <Icon name={tone === 'neutral' ? 'tray' : 'warning'} />
      <div className="banner-body">
        <strong>{phase ? s(phase) : unavailable ? t(`В пачке: ${readyCount}`, `Queued in batch: ${readyCount}`)
          : phaseCode === 'idle' && readyCount === 0 && hasUnpublished ? t(`Изменения установлены, но не опубликованы (${unpublishedCount})`, `Changes installed but not published (${unpublishedCount})`)
          : phaseCode === 'idle' ? t(`Готово к выпуску: ${readyCount}`, `Ready to release: ${readyCount}`) : s('poolUnknown')}</strong>
        {errorCode && <span title={errorCode}>{poolErrorText(errorCode)}</span>}
        {unavailable && !errorCode && <span>{s('poolFlushUnavailable')}</span>}
        {blockingChatTitle && <span className="host-banner-text">{t(`Ждёт чат: ${blockingChatTitle}`, `Waits for the chat: ${blockingChatTitle}`)}</span>}
        {control.sent?.status === 'rejected' && sentDigest !== poolDigest && <span>{s('poolChanged')}</span>}
        {direct === null && (phaseCode === 'awaiting_manual_live' || hasUnpublished) && <span className="host-banner-text">{s('poolManualLiveDirectHint')}</span>}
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
        <DirectConfirmDialog action="confirm_manual_live" target={confirmManualLiveTarget(confirmManual.kind, confirmManual.digest)}
          title={confirmManual.label} confirmLabel={confirmManual.label} onClose={() => setConfirmManual(null)}
          onSuccess={(result) => setDirectFeedback(result.message ?? '')} />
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
    <div className={'banner host-banner ' + tone} role="alert">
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
