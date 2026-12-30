import { useEffect, useMemo, useRef, useState, type ReactNode } from 'react'
import { t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { commands, jobChatPrefix, jobDeletePrefix, jobQuotaPrefix, jobStopPrefix, jobTogglePrefix } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import { formatInZone, scheduleText } from '../protocol/scheduleRule'
import type { RemoteCommand, RemoteDevice, RemoteProject, RemoteRoutine, RemoteRoutineDetail, RemoteRoutineRun, RemoteSchedulerState } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { effortLabel } from './ComposerMenus'
import { ControlNotice, useControlCommand } from './ControlNotice'
import { DeliveryNotice } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { commandStatusText, formatElapsed } from './format'
import { Icon, type IconName } from './Icon'
import { latestOwnCommand } from './selectors'
import { SheetModal } from './SheetModal'
import { Toolbar } from './Toolbar'
import { useMediaQuery } from './useMediaQuery'

/** Below this width the list and one routine take turns. */
const stackedQuery = '(max-width: 1100px)'
const historyLimit = 10

export const runStatusTexts: Record<string, StringKey> = {
  starting: 'runStarting', running: 'runRunning', waitingForQuota: 'runWaitingForQuota', completed: 'runCompleted', failed: 'chatFailed',
  interrupted: 'runInterrupted', uncertain: 'runUncertain', blocked: 'runBlocked', skipped: 'runSkipped',
}
export const blockerTexts: Record<string, StringKey> = { running: 'routineRunning', quota: 'routineQuota', scheduler: 'routineScheduler', limit: 'routineLimit' }

const isActive = (status: string | null | undefined): boolean => status === 'starting' || status === 'running'
const statusText = (status: string): string => s(runStatusTexts[status] ?? 'runStatusUnknown')

/** The dot of a routine: its active or latest run, then its schedule. */
export function routineTone({ status, enabled }: { status?: string | null; enabled: boolean }): 'ok' | 'attention' | 'bad' | 'off' {
  if (isActive(status)) return 'ok'
  if (status === 'waitingForQuota' || status === 'uncertain') return 'attention'
  if (status === 'failed' || status === 'blocked') return 'bad'
  return enabled ? 'ok' : 'off'
}

function runTone(status: string): string {
  if (isActive(status)) return 'active'
  if (status === 'completed') return 'ok'
  if (status === 'failed' || status === 'blocked') return 'bad'
  return status === 'waitingForQuota' || status === 'uncertain' ? 'attention' : ''
}

export interface RoutineEntry {
  project: RemoteProject
  routine: RemoteRoutine
  /** The Mac sends the whole routine and takes every action on it; an older one only runs it. */
  isComplete: boolean
}

/** Routines of every shared project, the enabled ones first. */
export function deviceRoutines(device: RemoteDevice): RoutineEntry[] {
  const all = device.snapshot.projects.flatMap((project): RoutineEntry[] => (project.routines
    ? project.routines.map((routine) => ({ project, routine, isComplete: true }))
    : (project.overview?.routines ?? []).map((routine) => ({ project, routine: { ...routine, timeZone: '' }, isComplete: false }))))
  return [...all.filter(({ routine }) => routine.enabled), ...all.filter(({ routine }) => !routine.enabled)]
}

type Filter = 'all' | 'active' | 'paused'
const filterTexts: Record<Filter, StringKey> = { all: 'routinesAll', active: 'routinesActive', paused: 'routinesPaused' }
const emptyTexts: Record<Filter, StringKey> = { all: 'routinesEmpty', active: 'routinesNoActive', paused: 'routinesNoPaused' }
const matches = (filter: Filter, { routine }: RoutineEntry): boolean => filter === 'all' || routine.enabled === (filter === 'active')

/** The Mac's routines, and one of them with its instructions and runs. A wide window shows both side by side. */
export function RoutinesPage({ engine, state, device, routineID, onShow, onOpen }: {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  routineID?: string
  /** Shows one routine, or the list without an ID. */
  onShow: (id?: string) => void
  onOpen: (chatID: string) => void
}) {
  const online = state.macs.has(device.id.toLowerCase())
  const isStacked = useMediaQuery(stackedQuery)
  const [filter, setFilter] = useState<Filter>('all')
  const [deleting, setDeleting] = useState<RoutineEntry | null>(null)
  const entries = useMemo(() => deviceRoutines(device), [device])
  const visible = entries.filter((entry) => matches(filter, entry))
  const find = (id: string | undefined) => (id ? entries.find(({ routine }) => routine.id.toLowerCase() === id.toLowerCase()) : undefined)
  // Kept, so that a pause that reorders the list does not change the routine on screen.
  const initial = useRef<string | undefined>(undefined)
  if (!find(initial.current)) initial.current = visible[0]?.routine.id
  const selected = find(routineID ?? (isStacked ? undefined : initial.current))
  const scheduler = device.snapshot.projects.find((project) => project.scheduler)?.scheduler
  const isListShown = !isStacked || !routineID

  return (
    <section className="page routines-page">
      <Toolbar title={s('routines')} subtitle={device.name} leading={!isListShown && (
        <button type="button" className="icon-button" onClick={() => onShow()} aria-label={s('routinesBack')} title={s('routinesBack')}>
          <Icon name="chevronRight" size={16} className="flipped" />
        </button>
      )} />
      {scheduler && !scheduler.ready && <SchedulerBanner scheduler={scheduler} />}
      <div className={'routines-body' + (isStacked ? ' stacked' : '')}>
        {isListShown && (
          <div className="routines-list">
            <div className="segmented" role="group" aria-label={s('routinesFilter')}>
              {(['all', 'active', 'paused'] as const).map((value) => (
                <button key={value} type="button" aria-pressed={filter === value} onClick={() => setFilter(value)}>
                  {s(filterTexts[value])} <span className="routines-count">{entries.filter((entry) => matches(value, entry)).length}</span>
                </button>
              ))}
            </div>
            {visible.length === 0 ? <EmptyState icon="repeat" title={s(emptyTexts[filter])} /> : (
              <ul>
                {visible.map((entry) => (
                  <li key={entry.routine.id}>
                    <RoutineRow entry={entry} isSelected={entry === selected} onClick={() => onShow(entry.routine.id)} />
                  </li>
                ))}
              </ul>
            )}
          </div>
        )}
        {(!isStacked || routineID) && (
          <div className="routines-detail">
            {selected ? (
              <RoutineDetail key={selected.routine.id} engine={engine} state={state} device={device} entry={selected} online={online} isSchedulerReady={scheduler?.ready !== false}
                onOpen={onOpen} onDelete={() => setDeleting(selected)} />
            ) : routineID && <EmptyState icon="repeat" title={s('routineMissing')} />}
          </div>
        )}
      </div>
      {deleting && (
        <DeleteRoutineSheet key={deleting.routine.id} engine={engine} device={device} entry={deleting} online={online} onClose={() => setDeleting(null)}
          onDeleted={() => { setDeleting(null); onShow() }} />
      )}
    </section>
  )
}

const schedulerTexts: Record<string, [title: StringKey, text: StringKey]> = {
  lock_busy: ['schedulerLockTitle', 'schedulerLockText'], storage: ['schedulerStorageTitle', 'schedulerStorageText'],
  stopping: ['schedulerStoppingTitle', 'schedulerStoppingText'], starting: ['schedulerStartingTitle', 'schedulerStartingText'],
}

function SchedulerBanner({ scheduler }: { scheduler: RemoteSchedulerState }) {
  const kind = scheduler.errorKind ?? 'starting'
  const [title, text] = schedulerTexts[kind] ?? (['routineScheduler', 'schedulerUnknownText'] as const)
  return (
    <div className={'banner scheduler-banner ' + (kind === 'starting' || kind === 'stopping' ? 'neutral' : 'problem')} role="status">
      <Icon name={kind === 'starting' ? 'clock' : 'warning'} />
      <div className="banner-body">
        <strong>{s(title)}</strong>
        <span>{s(text)}</span>
        {/* The title already says what `lock_busy` means. */}
        {scheduler.error && kind !== 'lock_busy' && <span className="scheduler-error">{scheduler.error}</span>}
      </div>
    </div>
  )
}

function RoutineRow({ entry: { project, routine }, isSelected, onClick }: { entry: RoutineEntry; isSelected: boolean; onClick: () => void }) {
  const at = formatInZone(routine.at, routine.timeZone), next = formatInZone(routine.next, routine.timeZone)
  return (
    <button type="button" className={'routine-row' + (isSelected ? ' selected' : '')} aria-current={isSelected || undefined} onClick={onClick}>
      <span className={'dot ' + routineTone(routine)} aria-hidden="true" />
      <span className="routine-row-body">
        <span className="routine-row-name">{routine.name}</span>
        <span>{[project.name, scheduleText(routine)].filter(Boolean).join(' · ')}</span>
        <span>{routine.status ? [statusText(routine.status), at].filter(Boolean).join(' · ') : s('noRunsYet')}</span>
        {!routine.manual && <span>{!routine.enabled ? s('routineOff') : next ? nextText(next) : s('routineNoNextRun')}</span>}
      </span>
    </button>
  )
}

const nextText = (date: string): string => t(`Следующий: ${date}`, `Next: ${date}`)

type Load = 'loading' | 'ready' | 'failed'

/** Loads the routine's detail, and again after each change of its run. The last answer stays on screen meanwhile. */
function useRoutineDetail(engine: EngineLike, device: string, { project, routine, isComplete }: RoutineEntry, online: boolean) {
  const [detail, setDetail] = useState<RemoteRoutineDetail | null>(null)
  const [load, setLoad] = useState<Load>('loading')
  const [attempt, setAttempt] = useState(0)
  const version = [routine.status, routine.runID, routine.at, routine.quotaNextCheckAt].join('|')
  useEffect(() => {
    if (!online || !isComplete || !engine.loadRoutineDetail) return
    let isCurrent = true
    setLoad('loading')
    engine.loadRoutineDetail(device, project.id, routine.id).then(
      (value) => { if (isCurrent) { setDetail(value); setLoad('ready') } },
      () => { if (isCurrent) setLoad('failed') },
    )
    return () => { isCurrent = false }
  }, [engine, device, project.id, routine.id, isComplete, online, version, attempt])
  return { detail, load, retry: () => setAttempt((value) => value + 1) }
}

function RoutineDetail({ engine, state, device, entry, online, isSchedulerReady, onOpen, onDelete }: {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  entry: RoutineEntry
  online: boolean
  isSchedulerReady: boolean
  onOpen: (chatID: string) => void
  onDelete: () => void
}) {
  const { project, routine, isComplete } = entry
  const { detail, load, retry } = useRoutineDetail(engine, device.id, entry, online)
  const active = isActive(routine.status)
  const send = (make: (base: Base) => RemoteCommand) => engine.perform((owner) => make({ owner, device: device.id, project: project.id }))
  // A command to an offline Mac would wait and act at an unexpected time.
  const away = !online ? s('macOffline') : !isSchedulerReady ? s('routineScheduler') : null
  const blocker = away ?? (routine.blocker ? s(blockerTexts[routine.blocker] ?? 'routineBlocked') : null)
  const context: DetailContext = { engine, state, device, entry, online, onOpen, send }
  const next = formatInZone(routine.next, routine.timeZone)

  return (
    <div className="routine-detail">
      <header className="routine-head">
        <h2>{routine.name}</h2>
        {routine.status && <StatusPill status={routine.status} />}
      </header>
      <div className="routine-actions">
        <JobButton engine={engine} device={device.id} column={jobChatPrefix + routine.id.toLowerCase()} className="primary" icon="play" label={s('runNow')} busyLabel={s('starting')}
          blocker={blocker} title={s('runNowHint')} onClick={() => {
            uiActions.record({ element: UIElementID.jobRunNow, action: 'click', category: 'job', project: project.id, target: routine.id })
            void send((base) => commands.runJob(base, routine.id))
          }} />
        {isComplete && active && routine.runID && <StopButton key={routine.runID} context={context} runID={routine.runID} hasNotice />}
        {isComplete && !routine.manual && <ScheduleSwitch context={context} blocker={away ?? (active ? s('routineRunning') : null)} />}
        {isComplete && (
          <button type="button" className="icon-button routine-delete" disabled={away !== null || active} onClick={onDelete} aria-haspopup="dialog"
            aria-label={s('routineDelete')} title={away ?? (active ? s('routineRunning') : s('routineDelete'))}>
            <Icon name="trash" size={16} />
          </button>
        )}
        {/* The other blockers show in the status, the quota card and the banners. */}
        {!away && routine.blocker && !['running', 'quota', 'scheduler'].includes(routine.blocker) && <p className="routine-note">{blocker}</p>}
      </div>
      {isComplete && routine.status === 'waitingForQuota' && routine.runID && (
        <QuotaCard key={routine.runID} context={context} runID={routine.runID} away={away} coalesced={detail?.runs.find((run) => run.id === routine.runID)?.coalescedOccurrences ?? 0} />
      )}
      <dl className="routine-summary">
        <Fact label={s('routineSchedule')} value={scheduleText(routine) ?? '—'}
          detail={routine.manual ? null : !routine.enabled ? s('routineOff') : next ? nextText(next) : s('routineNoNextRun')} />
        <Fact label={s('project')} value={project.name} />
        {detail && !detail.notFound && (
          <Fact label={s('agent')} value={detail.engineTitle ?? detail.engine ?? '—'}
            detail={[modelName(project, detail.model), detail.effort && effortLabel(detail.effort)].filter(Boolean).join(' · ')} />
        )}
      </dl>
      {!isComplete ? <p className="routine-note">{s('routinesUpdateMac')}</p> : (
        <>
          {detail && !detail.notFound && <Badges routine={routine} detail={detail} />}
          {detail?.notFound ? <p className="routine-note">{s('routineMissing')}</p> : detail && <LoadedDetail context={context} detail={detail} />}
          {!detail && !online && <p className="routine-note">{s('routineDetailOffline')}</p>}
          {!detail && online && load === 'loading' && <p className="routine-note" role="status">{s('loading')}</p>}
          {online && load === 'failed' && (
            <div className="routine-load-failed" role="alert">
              <span>{s('routineDetailFailed')}</span>
              <button type="button" className="button small" onClick={retry}>{s('tryAgain')}</button>
            </div>
          )}
        </>
      )}
    </div>
  )
}

type Base = { owner: string; device: string; project: string }
interface DetailContext {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  entry: RoutineEntry
  online: boolean
  onOpen: (chatID: string) => void
  send: (make: (base: Base) => RemoteCommand) => Promise<RemoteCommand | null>
}

const modelName = (project: RemoteProject, id: string | null | undefined) =>
  id && ([...(project.newChatModels ?? []), ...(project.models ?? [])].find((model) => model.id === id)?.name ?? id)

function StatusPill({ status }: { status: string }) {
  return <span className={'routine-pill ' + runTone(status)}>{statusText(status)}</span>
}

function Fact({ label, value, detail }: { label: string; value: string; detail?: string | null }) {
  return <div><dt>{label}</dt><dd>{value}</dd>{detail && <dd className="routine-fact-detail">{detail}</dd>}</div>
}

/** Sends one command of a routine and follows it. While its delivery is unknown the button stays off, and the notice below asks the user what to do. */
function JobButton({ engine, device, column, label, busyLabel, blocker, title, icon, className = '', hasNotice = true, onClick }: {
  engine: EngineLike
  device: string
  column: string
  label: string
  busyLabel: string
  /** Why the button does not work now. */
  blocker: string | null
  title?: string
  icon?: IconName
  className?: string
  hasNotice?: boolean
  onClick: () => void
}) {
  const control = useControlCommand(engine, device, column)
  const isOnItsWay = control.busy && (control.state.inFlight.has(control.key) || control.state.receipts.blocking(control.key) === undefined)
  return (
    <>
      <button type="button" className={`button small ${className}`} disabled={blocker !== null || control.busy} title={blocker ?? title} onClick={onClick}>
        {icon && <Icon name={icon} size={12} />}<span>{isOnItsWay ? busyLabel : label}</span>
      </button>
      {hasNotice && <div className="routine-notice"><ControlNotice engine={engine} control={control} /></div>}
    </>
  )
}

function StopButton({ context: { engine, device, entry, online, send }, runID, hasNotice = false }: { context: DetailContext; runID: string; hasNotice?: boolean }) {
  return (
    <JobButton engine={engine} device={device.id} column={jobStopPrefix + runID.toLowerCase()} icon="stop" label={s('stop')} busyLabel={s('routineStopping')}
      blocker={online ? null : s('macOffline')} hasNotice={hasNotice} onClick={() => {
        uiActions.record({ element: UIElementID.jobStop, action: 'click', category: 'job', project: entry.project.id, target: entry.routine.id })
        void send((base) => commands.stopJobRun(base, entry.routine.id, runID))
      }} />
  )
}

function ScheduleSwitch({ context: { engine, device, entry: { project, routine }, send }, blocker }: { context: DetailContext; blocker: string | null }) {
  const control = useControlCommand(engine, device.id, jobTogglePrefix + routine.id.toLowerCase())
  const title = blocker ?? s(routine.enabled ? 'routinePause' : 'routineResume')
  return (
    <>
      <span className="routine-switch">
        <button type="button" role="switch" className="switch" aria-checked={routine.enabled} aria-label={s('routineScheduleSwitch')} title={title}
          disabled={blocker !== null || control.busy} onClick={() => {
            uiActions.record({ element: UIElementID.jobToggle, action: 'toggle', category: 'job', project: project.id, target: routine.id, outcome: routine.enabled ? 'off' : 'on' })
            void send((base) => commands.toggleJob(base, routine.id, !routine.enabled))
          }} />
        <span aria-hidden="true">{s(routine.enabled ? 'routineOn' : 'routineOff')}</span>
      </span>
      <div className="routine-notice"><ControlNotice engine={engine} control={control} /></div>
    </>
  )
}

function QuotaCard({ context: { engine, device, entry: { project, routine }, send }, runID, away, coalesced }: {
  context: DetailContext
  runID: string
  away: string | null
  coalesced: number
}) {
  const reset = formatInZone(routine.quotaResetAt, routine.timeZone), check = formatInZone(routine.quotaNextCheckAt, routine.timeZone)
  const isChecking = routine.quotaChecking === true
  return (
    <section className="routine-quota" aria-label={s('runWaitingForQuota')}>
      <strong>{s('runWaitingForQuota')}</strong>
      <span>{reset ? t(`Восстановление лимита: ${reset}`, `Quota reset: ${reset}`) : s('routineQuotaUnknown')}</span>
      {check && <span>{t(`Следующая проверка: ${check}`, `Next check: ${check}`)}</span>}
      {coalesced > 0 && <span>{t(`Объединено следующих запусков: ${coalesced}`, `Later occurrences coalesced: ${coalesced}`)}</span>}
      <div className="routine-actions">
        <JobButton engine={engine} device={device.id} column={jobQuotaPrefix + runID.toLowerCase()} label={s(isChecking ? 'routineQuotaChecking' : 'routineQuotaCheck')} busyLabel={s('routineQuotaChecking')}
          blocker={away ?? (isChecking ? s('routineQuotaChecking') : null)} onClick={() => {
            uiActions.record({ element: UIElementID.jobQuotaCheck, action: 'click', category: 'job', project: project.id, target: routine.id })
            void send((base) => commands.checkJobQuota(base, routine.id, runID))
          }} />
        <JobButton engine={engine} device={device.id} column={jobStopPrefix + runID.toLowerCase()} label={s('routineQuotaCancel')} busyLabel={s('routineStopping')} blocker={away} onClick={() => {
          uiActions.record({ element: UIElementID.jobStop, action: 'click', category: 'job', project: project.id, target: routine.id, outcome: 'cancel_wait' })
          void send((base) => commands.stopJobRun(base, routine.id, runID))
        }} />
      </div>
    </section>
  )
}

function Badges({ routine, detail }: { routine: RemoteRoutine; detail: RemoteRoutineDetail }) {
  const site = detail.browserSessionImport === '*' ? s('routineAnySite') : detail.browserSessionImport
  const badges: { icon: IconName; text: string; help?: string | null }[] = [
    ...(detail.roleTitle ? [{ icon: 'person' as const, text: detail.roleTitle + (detail.roleAudit ? ` · ${s('routineAudit')}` : '') }] : []),
    ...(detail.hasPrecondition ? [{ icon: 'terminal' as const, text: s('routinePrecondition'), help: detail.preconditionCommand }] : []),
    ...(site ? [{ icon: 'globe' as const, text: t(`Авто-вход: ${site}`, `Sign-in: ${site}`) }] : []),
    ...(detail.keepsChatsFromAutoArchive ? [{ icon: 'archive' as const, text: s('routineArchiveAfterReading') }] : []),
    ...(detail.allowsRemoteConnectors ? [{ icon: 'link' as const, text: s('routineConnectors'), help: s('routineConnectorsHint') }] : []),
    ...(routine.timeZone && routine.timeZone !== Intl.DateTimeFormat().resolvedOptions().timeZone ? [{ icon: 'clock' as const, text: routine.timeZone }] : []),
  ]
  if (!badges.length) return null
  return (
    <ul className="routine-badges">
      {badges.map(({ icon, text, help }) => <li key={icon} title={help ?? undefined}><Icon name={icon} size={12} /><span>{text}</span></li>)}
    </ul>
  )
}

function LoadedDetail({ context, detail }: { context: DetailContext; detail: RemoteRoutineDetail }) {
  const [isWhole, setIsWhole] = useState(false)
  const runs = isWhole ? detail.runs : detail.runs.slice(0, historyLimit)
  return (
    <>
      {detail.prompt && (
        <TextCard className="routine-prompt" title={s('routineInstructions')} text={detail.prompt} isCut={detail.promptTruncated === true} />
      )}
      <section className="routine-history">
        <h3>{s('routineHistory')} {detail.totalRuns > 0 && <span className="routines-count">{detail.totalRuns}</span>}</h3>
        {runs.length === 0 ? <p className="routine-note">{s('noRunsYet')}</p> : (
          <ul>{runs.map((run) => <li key={run.id}>{run.skippedCount ? <SkippedChecks run={run} zone={context.entry.routine.timeZone} /> : <Run context={context} run={run} />}</li>)}</ul>
        )}
        {runs.length < detail.runs.length && (
          <button type="button" className="button small" onClick={() => setIsWhole(true)}>{t(`Показать ещё (${detail.runs.length - runs.length})`, `Show more (${detail.runs.length - runs.length})`)}</button>
        )}
        {detail.hasMoreRuns && runs.length === detail.runs.length && <p className="routine-note">{s('routineOlderRuns')}</p>}
      </section>
    </>
  )
}

function TextCard({ title, text, isCut, isOpen = false, className }: { title: string; text: string; isCut: boolean; isOpen?: boolean; className: string }) {
  return (
    <details className={'routine-text ' + className} open={isOpen}>
      <summary><Icon name="chevronRight" size={12} className="chevron" />{title}</summary>
      <pre>{text}</pre>
      {isCut && <p className="routine-note">{s('cardBodyCut')}</p>}
    </details>
  )
}

function SkippedChecks({ run, zone }: { run: RemoteRoutineRun; zone: string }) {
  const count = run.skippedCount ?? 1, last = formatInZone(run.started, zone), since = formatInZone(run.skippedSince, zone)
  return (
    <div className="routine-run skipped">
      <span>{t(`Нового нет · последняя проверка ${last}`, `Nothing new · last check ${last}`)}</span>
      {count > 1 && <span className="routine-note">{since ? t(`Проверок: ${count}, с ${since}`, `Checks: ${count}, since ${since}`) : t(`Проверок: ${count}`, `Checks: ${count}`)}</span>}
    </div>
  )
}

function Run({ context, run }: { context: DetailContext; run: RemoteRoutineRun }) {
  const seconds = run.finished ? Math.floor((Date.parse(run.finished) - Date.parse(run.started)) / 1000) : Number.NaN
  const stoppedEarly = !run.chat && (run.status === 'failed' || run.status === 'blocked')
  return (
    <article className="routine-run">
      <div className="routine-run-head">
        <span className="routine-run-date">{formatInZone(run.started, context.entry.routine.timeZone)}</span>
        <StatusPill status={run.status} />
        {seconds >= 0 && <span className="routine-note">{formatElapsed(seconds)}</span>}
        <span className="routine-run-actions">
          {isActive(run.status) && <StopButton context={context} runID={run.id} />}
          {run.chat && <OpenChat key={run.chat} context={context} chat={run.chat} canRestore={run.canRestoreChat === true} />}
        </span>
      </div>
      {stoppedEarly && <p className="routine-note">{s('routineNoChat')}</p>}
      {run.status === 'uncertain' && <p className="routine-note attention">{s('routineUncertain')}</p>}
      {run.output && <TextCard className="routine-output" title={s('routineOutput')} text={run.output} isCut={run.outputTruncated === true} isOpen={stoppedEarly} />}
    </article>
  )
}

/** Opens the chat of a run. The Mac first brings back one that it does not list; the chat then opens when it is there. */
function OpenChat({ context: { engine, state, device, entry, online, onOpen, send }, chat, canRestore }: { context: DetailContext; chat: string; canRestore: boolean }) {
  const [requested, setRequested] = useState<string | null>(null)
  const isListed = device.snapshot.chats.some((value) => value.id === chat)
  const key = chatKey(device.id, chat)
  const latest = latestOwnCommand(state, device.id, chat, ['restore'])
  const command = latest?.id === requested ? latest : undefined
  const isFailed = command?.status === 'rejected' || command?.status === 'uncertain'
  const isOpening = requested !== null && !isFailed && (state.inFlight.has(key) || command !== undefined)
  const open = useRef(onOpen)
  open.current = onOpen
  useEffect(() => { if (requested && isListed) open.current(chat) }, [requested, isListed, chat])
  if (!isListed && !canRestore) return null
  return (
    <>
      <button type="button" className="button small" disabled={!isListed && (!online || isOpening || engine.isBlocked(key))} onClick={() => {
        uiActions.record({ element: UIElementID.navChat, action: 'open', category: 'navigation', project: entry.project.id, chat, outcome: 'routines' })
        if (isListed) return onOpen(chat)
        void send((base) => {
          const value = commands.restore(base, chat)
          setRequested(value.id)
          return value
        })
      }}>{s(isOpening ? 'opening' : isFailed ? 'restoreFailed' : 'openChat')}</button>
      {requested && <DeliveryNotice engine={engine} state={state} keyValue={key} />}
    </>
  )
}

/** Asks before a routine is deleted, then shows what the Mac did. A command with an unknown outcome is never sent again from here. */
function DeleteRoutineSheet({ engine, device, entry: { project, routine }, online, onClose, onDeleted }: {
  engine: EngineLike
  device: RemoteDevice
  entry: RoutineEntry
  online: boolean
  onClose: () => void
  onDeleted: () => void
}) {
  const control = useControlCommand(engine, device.id, jobDeletePrefix + routine.id.toLowerCase())
  const [sentID, setSentID] = useState<string | null>(null)
  // A refusal of an earlier attempt does not count.
  const command = control.sent?.id === sentID ? control.sent : undefined
  const isDone = command?.status === 'submitted'
  const deleted = useRef<() => void>(onDeleted)
  deleted.current = onDeleted
  useEffect(() => { if (isDone) deleted.current() }, [isDone])
  const isFailed = command !== undefined && !control.busy && !isDone
  const confirm = () => {
    uiActions.record({ element: UIElementID.jobDelete, action: 'submit', category: 'job', project: project.id, target: routine.id })
    void engine.perform((owner) => {
      const value = commands.deleteJob({ owner, device: device.id, project: project.id }, routine.id)
      setSentID(value.id)
      return value
    })
  }
  const status: ReactNode = isFailed
    ? <p className="status-line bad" role="alert">{s(command.status === 'rejected' ? 'routineDeleteRejected' : 'routineDeleteUncertain')}</p>
    : control.busy && command && <p className="status-line wait" role="status">{commandStatusText(command)}</p>
  return (
    <SheetModal title={s('routineDeleteTitle')} onClose={onClose} footer={
      <>
        <button type="button" className="button" onClick={onClose}>{s(command ? 'close' : 'cancel')}</button>
        {!isFailed && <button type="button" className="button danger" disabled={!online || control.busy || isDone} onClick={confirm}>{s('routineDeleteConfirm')}</button>}
      </>
    }>
      <strong className="delete-chat-name">{routine.name}</strong>
      <p>{s('routineDeleteText')}</p>
      {status}
      <DeliveryNotice engine={engine} state={control.state} keyValue={control.key} />
    </SheetModal>
  )
}
