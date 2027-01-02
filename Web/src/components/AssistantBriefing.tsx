import { useEffect, useMemo, useRef, useState, type FormEvent, type ReactNode } from 'react'
import { fetchAssistantVideoToken } from '../direct'
import { t } from '../i18n'
import { s, showMoreLabel, type StringKey } from '../i18n/strings'
import { assistantDismissPrefix, assistantPlanPrefix, assistantRedoPrefix, backlogChatPrefix, commands } from '../protocol/commands'
import { assistantRedoTarget, autonomyTarget, confirmManualLiveTarget, projectActionTarget, type DirectDangerousAction } from '../protocol/directTransport'
import { backlogCards, isOpenEvent, safeLink } from '../protocol/overview'
import { findProject } from '../protocol/snapshot'
import type {
  AssistantBriefingDismissScope, AssistantPlanUserAction, RemoteAssistantBriefing, RemoteAssistantBriefingDecisionItem, RemoteAssistantBriefingNeedsYouItem, RemoteAssistantBriefingShippedItem, RemoteAssistantStatus,
  RemoteBacklogActionID, RemoteBacklogCard, RemoteBacklogDeliveryActionID, RemoteBacklogInboxNote, RemoteCommand, RemoteDevice,
} from '../protocol/types'
import { ActionMenu } from './ComposerMenus'
import { BacklogSource, unlistedFiles, useBacklogDetail } from './DecisionsModal'
import { DirectConfirmDialog, useDirectActions } from './DirectActionsContext'
import type { EngineLike } from './engineLike'
import { formatFullDateTime, formatRelative } from './format'
import { backlogActionLabel, BacklogNote, Calm, CopyChatLink, CountLink, DiscardConfirmation, ExpandButton, FileList, ItemDetails, Section, SiteLink, type OverviewItem, type Progress } from './OverviewCards'
import { ShadowReviewBar } from './ShadowReviewBar'

type Base = { owner: string; device: string; project: string }
type Need = RemoteAssistantBriefingNeedsYouItem

/** What the page around the briefing knows and does: it owns the commands that were sent from Overview. */
export interface BriefingHost {
  engine: EngineLike
  device: RemoteDevice
  online: boolean
  now: number
  /** The project that the page is filtered by. */
  projectID: string | undefined
  /** How the last command of a synthetic chat column went. */
  progressOf: (chat: string) => Progress
  isSubmitted: (chat: string) => boolean
  isBlocked: (chat: string) => boolean
  /** Tells about a command that did not reach the Mac. */
  delivery: (chat: string) => ReactNode
  perform: (make: (base: Base) => RemoteCommand, projectID: string) => void
  /** Opens the chat; one that left the list is restored first. */
  openChat: (chatID: string | null | undefined, projectID: string | undefined, primary?: boolean) => ReactNode
  /** The same for a menu item, which brings its own label. */
  openChatID: (chatID: string, projectID: string) => void
  /** The notes of the backlog inbox, each with its own button. */
  inboxNotes: (notes: RemoteBacklogInboxNote[], eventID: string, projectID: string) => ReactNode
  /** The button that closes the matter without an answer; null when the Mac has no such command for it. */
  dismissNeed: (need: Need) => ReactNode
  backlogProgress: (card: Pick<RemoteBacklogCard, 'id' | 'digest'>) => Progress
  deliver: (card: Pick<RemoteBacklogCard, 'id' | 'digest'>, projectID: string, action: RemoteBacklogDeliveryActionID) => void
  backlogAction: (card: Pick<RemoteBacklogCard, 'id' | 'digest'>, projectID: string, action: RemoteBacklogActionID) => void
  /** The card of the same matter that the one-by-one review can show. */
  reviewItemOf: (need: Need) => OverviewItem | undefined
  review: (item: OverviewItem) => void
  /** Opens the page of `ShippedList`. */
  openShipped: () => void
}

export interface Confirmation { action: DirectDangerousAction; target: string; title: string; danger?: boolean }

const blockLimit = 4, fileLimit = 4, recapLimit = 3

const needKinds = new Map<string, StringKey>([
  ['installed_unpublished', 'needKindUnpublished'], ['watchdog', 'needKindWatchdog'], ['rollback', 'needKindRollback'], ['quarantine', 'needKindQuarantine'],
  ['batch_failure', 'autonomyBatchFailure'], ['orphan_train', 'needKindOrphanTrain'], ['needs_network', 'needKindNetwork'], ['yellow_branch_ready', 'needKindYellow'],
  ['plan_gate', 'needKindPlan'], ['needs_decision', 'needKindDecision'], ['chat_approval', 'needKindApproval'], ['settings_proposal', 'needKindSettings'],
  ['browser_assist', 'needKindBrowser'], ['chat_question', 'waitingForAnswer'], ['inbox_unstructured', 'needKindInbox'], ['pr_alert', 'needKindPullRequest'], ['project_card', 'projectCard'],
])
/** Matters of an autonomous run: the user acts on the run, and its chat is only history. */
const runKinds = new Set(['quarantine', 'needs_network', 'yellow_branch_ready', 'installed_unpublished'])
/** The direct actions on a run with the code in `need.actions` that allows each one. */
const runActions: Array<[RemoteBacklogActionID, string]> = [['takeOver', 'take_over'], ['retry', 'retry'], ['coordinator', 'coordinator'], ['releaseToUser', 'release_to_user']]
const outcomes = new Map<string, StringKey>([
  ['done', 'outcomeDone'], ['finished', 'autoReadyFinished'], ['queued', 'autoReadyQueued'], ['running', 'autoReadyRunning'],
  ['published', 'outcomePublished'], ['publishedClosePending', 'outcomePublished'], ['mergedByUser', 'outcomePublished'], ['branchReady', 'outcomeBranchReady'],
  ['quarantined', 'outcomeStopped'], ['cancelled', 'outcomeStopped'], ['escalated', 'outcomeEscalated'], ['waiting_user_plan', 'outcomeWaitsForPlan'],
])
const redoStates = new Map<string, StringKey>([
  ['redo_reopened', 'redoReopened'], ['redo_queued', 'redoQueued'], ['redo_running', 'redoRunning'], ['redo_shipped', 'redoShipped'], ['redo_failed', 'redoFailed'],
])

// The roles that the Mac gives to the steps of a plan (`AgentRole`).
const workerRoles = new Map<string, StringKey>([['autonomy-backlog-worker-offline', 'workerRoleOffline'], ['autonomy-backlog-worker', 'workerRoleStandard']])

/** The start page of Overview on a Mac with the assistant: first what waits for the user, then what happened without them. */
export function AssistantBriefing({ briefing, status, host }: { briefing: RemoteAssistantBriefing; status?: RemoteAssistantStatus | null; host: BriefingHost }) {
  // The dialog outlives its card: the Mac may drop the matter while the answer is still open.
  const [confirmation, setConfirmation] = useState<Confirmation | null>(null)
  const [result, setResult] = useState('')
  const confirm = (next: Confirmation) => { setResult(''); setConfirmation(next) }
  const { trulyNeedsYou, shipped, decisionsMade, fixedInBackground } = briefing
  const filled = [shipped, decisionsMade, fixedInBackground].filter((items) => items.length > 0).length
  return (
    <div className="assistant-briefing">
      {status && <ShadowReviewBar status={status} items={briefing.shadowReviewItems} host={host} onConfirm={confirm} />}
      {result && <p className="status-line" role="status">{result}</p>}
      {trulyNeedsYou.length > 0 ? (
        <Block title={s('briefingNeedsYou')} items={trulyNeedsYou} render={(need) => <NeedCard key={need.id} need={need} host={host} onConfirm={confirm} />} />
      ) : <Calm title={s('nothingNeedsYou')} text={s('nothingNeedsYouHint')} />}
      {filled > 0 && (
        <div className="briefing-window">
          <span>{windowText(briefing.windowDays)}</span>
          {shipped.length > 0 && <CountLink className="shipped-link" title={s('briefingShipped')} count={shipped.length} onOpen={host.openShipped} />}
          {filled > 1 && <ClearButton scope="allViewed" label="briefingClearAll" host={host} />}
        </div>
      )}
      {decisionsMade.length > 0 && (
        <Block title={s('briefingDecisions')} items={decisionsMade} action={<ClearButton scope="decisionsMade" host={host} />} render={(item) => (
          <DoneCard key={item.id} item={item} detail={item.rationale} host={host} scope="decision" chips={<DecisionState item={item} />}
            action={item.canRedo && item.decisionID && item.redoDigest && <RedoForm item={item} decisionID={item.decisionID} digest={item.redoDigest} host={host} onConfirm={confirm} />} />
        )} />
      )}
      {fixedInBackground.length > 0 && (
        <Block title={s('briefingFixed')} items={fixedInBackground} action={<ClearButton scope="fixedInBackground" host={host} />} render={(item) => (
          <DoneCard key={item.id} item={item} detail={item.detail} host={host} scope="item" />
        )} />
      )}
      {confirmation && (
        <DirectConfirmDialog action={confirmation.action} target={confirmation.target} title={confirmation.title} danger={confirmation.danger} confirmLabel={confirmation.title}
          onClose={() => setConfirmation(null)} onSuccess={(response) => setResult(resultText(response.message))} />
      )}
    </div>
  )
}

const windowText = (days: number) => t(`Последние ${days} дн.`, `Last ${days} days`)

/** The page of everything published in the briefing's window. */
export function ShippedList({ items, windowDays, host }: { items: RemoteAssistantBriefingShippedItem[]; windowDays: number; host: BriefingHost }) {
  if (items.length === 0) return <Calm title={s('categoryEmpty')} />
  return (
    <div className="assistant-briefing">
      <div className="briefing-window"><span>{windowText(windowDays)}</span><ClearButton scope="shipped" host={host} /></div>
      <div className="briefing-grid">
        {items.map((item) => (
          <DoneCard key={item.id} item={item} text={item.summary} detail={item.detail} host={host} scope="item" chips={item.shippedSHA && <code className="item-chip plain">{item.shippedSHA.slice(0, 8)}</code>}>
            <Recap item={item} />
          </DoneCard>
        ))}
      </div>
    </div>
  )
}

/** A redo answers with the code of its state, every other action with a text. */
function resultText(message = ''): string {
  const key = redoStates.get(message)
  return key ? s(key) : message
}

function Block<Item>({ title, items, action, render }: { title: string; items: Item[]; action?: ReactNode; render: (item: Item) => ReactNode }) {
  const [all, setAll] = useState(false)
  const hidden = items.length - blockLimit
  return (
    <Section title={title} count={items.length} action={action} className="briefing-block">
      <div className="briefing-grid">{(all ? items : items.slice(0, blockLimit)).map(render)}</div>
      {hidden > 0 && (
        <button type="button" className="button small briefing-more" aria-expanded={all} onClick={() => setAll(!all)}>
          {all ? s('briefingShowLess') : showMoreLabel(hidden)}
        </button>
      )}
    </Section>
  )
}

/** Closes everything that a block shows, or only what belongs to the project that the page is filtered by. */
function ClearButton({ scope, label = 'briefingClearSeen', host }: { scope: Exclude<AssistantBriefingDismissScope, 'item' | 'decision'>; label?: StringKey; host: BriefingHost }) {
  const chat = assistantDismissPrefix + scope, owner = host.projectID ?? host.device.snapshot.projects[0]?.id
  // The Mac took it; entries that come later can be cleared again.
  const progress = host.isSubmitted(chat) ? 'idle' : host.progressOf(chat)
  return (
    <>
      <button type="button" className="button text small" disabled={!host.online || progress === 'busy' || !owner}
        onClick={() => owner && host.perform((base) => commands.assistantBriefingDismiss(base, scope, { projectOnly: host.projectID !== undefined }), owner)}>
        {s(progress === 'busy' ? 'briefingClearing' : label)}
      </button>
      {progress === 'failed' && <span className="attention-error">{s('briefingActionFailed')}</span>}
    </>
  )
}

function DecisionState({ item }: { item: RemoteAssistantBriefingDecisionItem }) {
  const key = redoStates.get(item.redoState ?? '') ?? outcomes.get(item.outcomeStatus ?? '')
  return key ? <span className="item-chip plain">{s(key)}</span> : null
}

function CardTime({ at, now }: { at: string; now: number }) {
  const text = formatRelative(at, now)
  return text && <time className="item-time" dateTime={at} title={formatFullDateTime(at) ?? undefined}>{text}</time>
}

/** One thing that is already done. Its text is short, so a long one opens in place. */
function DoneCard({ item, text, detail, chips, action, children, scope, host }: {
  item: { id: string; episodeKey: string; projectID: string; projectName: string; title: string; chatID?: string | null; timestamp: string }
  text?: string
  detail?: string | null
  chips?: ReactNode
  action?: ReactNode
  children?: ReactNode
  scope: 'item' | 'decision'
  host: BriefingHost
}) {
  const [open, setOpen] = useState(false)
  const owner = findProject(host.device, item.projectID)?.id
  const progress = host.progressOf(assistantDismissPrefix + (scope === 'decision' ? item.id : item.episodeKey))
  const isLong = detail != null && (detail.length > 160 || detail.split('\n').length > 4)
  return (
    <article className={'item-card briefing-card' + (open ? ' open' : '')} aria-label={item.title}>
      <div className="item-head">{chips}<span className="item-source ellipsis">{item.projectName}</span><CardTime at={item.timestamp} now={host.now} /></div>
      <h3 className="item-title">{item.title}</h3>
      {text && <p className="item-detail">{text}</p>}
      {detail && (open ? <ItemDetails detail={detail} /> : <p className="item-detail">{detail}</p>)}
      {isLong && <ExpandButton open={open} label="expandFullDetails" onToggle={() => setOpen(!open)} />}
      {children}
      <div className="item-foot">
        <div className="attention-card-actions">
          {host.openChat(item.chatID, owner)}
          <button type="button" className="button small" disabled={!host.online || progress === 'busy' || !owner}
            onClick={() => owner && host.perform((base) => commands.assistantBriefingDismiss(base, scope, scope === 'decision' ? { id: item.id } : { episodeKey: item.episodeKey }), owner)}>
            {s(progress === 'busy' ? 'autonomyEventDismissing' : 'dismiss')}
          </button>
          {progress === 'failed' && <span className="attention-error">{s('autonomyEventDismissFailed')}</span>}
          {action}
        </div>
      </div>
      <CopyChatLink chatID={item.chatID} />
    </article>
  )
}

/** What the published change brings. The cloud site gets the text alone: the Mac never sends a video there. */
function Recap({ item }: { item: RemoteAssistantBriefingShippedItem }) {
  const isDirect = useDirectActions() !== null
  const bullets = (item.recapBullets ?? []).slice(0, recapLimit)
  return (
    <>
      {bullets.length > 0 && <ul className="briefing-recap" aria-label={s('briefingRecap')}>{bullets.map((bullet, index) => <li key={index}>{bullet}</li>)}</ul>}
      {item.hasVideoGuide && item.videoGuideID && (isDirect
        ? <VideoGuide key={item.videoGuideID} id={item.videoGuideID} title={item.title} />
        : <p className="briefing-video-hint">{s('briefingVideoDirectOnly')}</p>)}
    </>
  )
}

function VideoGuide({ id, title }: { id: string; title: string }) {
  const [open, setOpen] = useState(false)
  return (
    <div className="briefing-video">
      <button type="button" className="button small" aria-expanded={open} onClick={() => setOpen(!open)}>{s(open ? 'briefingHideVideo' : 'briefingWatchVideo')}</button>
      {open && <VideoGuidePlayer id={id} title={title} />}
    </div>
  )
}

/** The link expires while a paused video stays on the page. Another attempt gets a new one and goes on from the same moment. */
function VideoGuidePlayer({ id, title }: { id: string; title: string }) {
  const [src, setSrc] = useState<string | null>(null)
  const [failed, setFailed] = useState(false)
  const [attempt, setAttempt] = useState(0)
  const time = useRef(0)
  useEffect(() => {
    let closed = false
    setSrc(null)
    setFailed(false)
    fetchAssistantVideoToken(id).then(({ url }) => { if (!closed) setSrc(url) }, () => { if (!closed) setFailed(true) })
    return () => { closed = true }
  }, [id, attempt])
  if (failed) {
    return (
      <>
        <span className="attention-error" role="alert">{s('videoFailed')}</span>
        <button type="button" className="button small" onClick={() => setAttempt(attempt + 1)}>{s('tryAgain')}</button>
      </>
    )
  }
  if (!src) return <span className="attention-card-detail" role="status">{s('loadingVideo')}</span>
  return (
    <video src={src} controls playsInline preload="metadata" aria-label={title}
      onLoadedMetadata={(event) => { if (time.current > 0) event.currentTarget.currentTime = time.current }}
      onTimeUpdate={(event) => { time.current = event.currentTarget.currentTime }}
      onError={() => setFailed(true)} />
  )
}

/** Takes a decision back and says what to do differently. The Mac reverts a published one only after a confirmation. */
function RedoForm({ item, decisionID, digest, host, onConfirm }: {
  item: RemoteAssistantBriefingDecisionItem
  decisionID: string
  digest: string
  host: BriefingHost
  onConfirm: (next: Confirmation) => void
}) {
  const [open, setOpen] = useState(false)
  const [text, setText] = useState('')
  const chat = assistantRedoPrefix + decisionID.toLowerCase(), owner = findProject(host.device, item.projectID)?.id
  const progress = host.isSubmitted(chat) ? 'idle' : host.progressOf(chat), feedback = text.trim()
  const disabled = !host.online || progress === 'busy' || host.isBlocked(chat) || !owner
  const submit = (event: FormEvent) => {
    event.preventDefault()
    if (disabled || !feedback || !owner) return
    if (item.redoRequiresDirect) return onConfirm({ action: 'assistant_redo_decision', target: assistantRedoTarget({ decisionID, expectedDigest: digest, feedback }), title: s('redoAction'), danger: true })
    host.perform((base) => commands.assistantRedoDecision(base, decisionID, feedback, digest), owner)
    setOpen(false)
  }
  return (
    <>
      <button type="button" className="button small" aria-expanded={open} disabled={disabled} onClick={() => setOpen(!open)}>{s('redoAction')}</button>
      {progress === 'busy' && <span className="attention-card-detail">{s('cardSending')}</span>}
      {progress === 'failed' && <span className="attention-error">{s('briefingActionFailed')}</span>}
      {open && (
        <form className="briefing-redo" onSubmit={submit}>
          <input className="overview-card-input" autoFocus value={text} maxLength={2_000} placeholder={s('redoFeedback')} aria-label={s('redoFeedback')} onChange={(event) => setText(event.target.value)} />
          <button type="submit" className="button small primary" disabled={disabled || !feedback}>{s('redoSubmit')}</button>
          <button type="button" className="button text small" onClick={() => { setOpen(false); setText('') }}>{s('cancel')}</button>
        </form>
      )}
      {host.delivery(chat)}
    </>
  )
}

/** One matter that waits for the user. Which buttons it has follows from the `actions` that the Mac allows. */
function NeedCard({ need, host, onConfirm }: { need: Need; host: BriefingHost; onConfirm: (next: Confirmation) => void }) {
  const [open, setOpen] = useState(false)
  const { device, online } = host
  const project = findProject(device, need.projectID), owner = project?.id
  const allows = (action: string) => need.actions.includes(action)
  const isPlan = need.kind === 'plan_gate', isInbox = need.kind === 'inbox_unstructured', isYellow = need.kind === 'yellow_branch_ready'
  const runCardID = need.runID ? ((isYellow ? 'run-ready:' : 'run-stopped:') + need.runID).toLowerCase() : null
  const card = useMemo(() => backlogCards(device, owner).find((entry) => entry.card.id.toLowerCase() === runCardID)?.card, [device, owner, runCardID])
  const isRun = runKinds.has(need.kind), isQuarantine = need.kind === 'quarantine'
  const offers = (action: RemoteBacklogActionID) => card !== undefined && (card.actions.includes(action) || card.secondaryActions?.includes(action) === true)
  // The card version that the user is asked about before it is discarded: a changed card resets it.
  const [confirming, setConfirming] = useState<string | null>(null)
  const runChat = card && backlogChatPrefix + card.id, runProgress = card ? host.backlogProgress(card) : 'idle'
  const runDisabled = !online || card?.busy === true || runProgress === 'busy' || (runChat !== undefined && host.isBlocked(runChat))
  const delivers = owner !== undefined && need.runID != null && (allows('merge_branch') || allows('retry_publish'))
  const act = (action: RemoteBacklogActionID) => { if (card && owner) host.backlogAction(card, owner, action) }
  // A chat that left the list is restored first, which may take a while or fail.
  const history = isRun && need.chatID && !device.snapshot.chats.some((chat) => chat.id === need.chatID) ? host.progressOf(need.chatID) : 'idle'
  const files = need.files?.length ? need.files : card?.matchedFiles ?? []
  const readsSource = allows('decide_item') && need.itemKey != null && project !== undefined
  const source = useBacklogDetail(host.engine, device, open && readsSource ? { project, source: { item: need.itemKey!, version: need.digest ?? need.updatedAt } } : undefined, online)
  const filesTitle: StringKey = isYellow || isQuarantine ? 'backlogMatchedFiles' : 'backlogPredictedFiles'
  const expandable = !isInbox && (isPlan || readsSource || Boolean(need.detail) || files.length > fileLimit)
  const expanded = expandable && open
  const reviewItem = isPlan || isInbox ? undefined : host.reviewItemOf(need)
  const waiting = device.snapshot.projects.flatMap((value) => value.waiting ?? []).find((item) => need.id.toLowerCase().endsWith(':' + item.id.toLowerCase()))
  return (
    <article className={`item-card briefing-card briefing-priority-${Math.min(5, Math.max(0, need.priority))}` + (expanded ? ' open' : '')} aria-label={need.title}>
      <div className="item-head">
        <span className="item-chip briefing-priority">P{need.priority}</span>
        <span className="item-chip">{s(needKinds.get(need.kind) ?? 'actionRequired')}</span>
        <span className="item-source ellipsis">{need.projectName}</span>
        <CardTime at={need.updatedAt} now={host.now} />
      </div>
      <h3 className="item-title">{need.title}</h3>
      {isPlan && need.workerRoleID && (
        <p className="briefing-role"><span className="item-chip plain">{s(workerRoles.get(need.workerRoleID) ?? 'briefingWorkerRole')}</span><code>{need.workerRoleID}</code></p>
      )}
      {need.summary && need.summary !== need.title && <p className={expanded ? 'expanded-detail' : 'item-detail'}>{need.summary}</p>}
      {!expanded && need.detail && need.detail !== need.summary && !isInbox && <p className="item-detail">{need.detail}</p>}
      {!expanded && isYellow && <FileList files={files.slice(0, fileLimit)} title={filesTitle} />}
      {expanded && (
        <ItemDetails detail={need.detail} planSteps={need.planSteps} files={unlistedFiles(files, source.detail)} filesTitle={filesTitle} workerRoleID={need.workerRoleID}>
          <BacklogSource {...source} />
        </ItemDetails>
      )}
      {need.kind === 'browser_assist' && <p className="attention-card-detail">{s('browserOnMac')}</p>}
      {safeLink(card?.diffURL) && <SiteLink url={card!.diffURL} label={s('viewDiff')} />}
      <SiteLink url={waiting?.url} />
      {expandable && <ExpandButton open={open} label={isPlan ? 'briefingFullPlan' : 'expandFullDetails'} onToggle={() => setOpen(!open)} />}
      {isInbox && allows('archive_inbox_note') && <InboxNotes need={need} host={host} />}
      {isRun && card && confirming === card.digest ? (
        <div className="item-foot">
          <DiscardConfirmation disabled={runDisabled} onConfirm={() => { setConfirming(null); act('discard') }} onCancel={() => setConfirming(null)}><BacklogNote card={card} send={runProgress} /></DiscardConfirmation>
        </div>
      ) : <div className="item-foot">
        {isPlan && need.runID && need.digest && owner && <PlanActions need={need} runID={need.runID} digest={need.digest} owner={owner} host={host} />}
        {allows('merge_branch') && owner && need.runID && <DeliveryActions action="deliver" label="briefingMergeYellow" card={card} fallback={need.digest ? { id: 'run-ready:' + need.runID, digest: need.digest } : undefined} owner={owner} host={host} />}
        {allows('retry_publish') && owner && need.runID && <DeliveryActions action="retryPublish" label="briefingRetryPublish" card={card} owner={owner} host={host} />}
        <div className="attention-card-actions">
          {need.confirmDigest && (
            <button type="button" className="button small primary" disabled={!online}
              onClick={() => onConfirm({ action: 'confirm_manual_live', target: confirmManualLiveTarget(need.confirmDigest!), title: s('poolConfirmManualLive') })}>{s('poolConfirmManualLive')}</button>
          )}
          {allows('clear_autonomy_pause') && (
            <button type="button" className="button small primary" disabled={!online}
              onClick={() => onConfirm({ action: 'clear_autonomy_pause', target: autonomyTarget, title: s('autonomyClearPause') })}>{s('autonomyClearPause')}</button>
          )}
          {allows('run_standard_role') && need.projectID && need.runID && (
            <button type="button" className="button small primary" disabled={runDisabled}
              onClick={() => onConfirm({ action: 'run_needs_network_standard', target: projectActionTarget({ project: need.projectID!, value: need.runID! }), title: s('briefingRunStandard') })}>{s('briefingRunStandard')}</button>
          )}
          {allows('cancel_orphan_train') && need.projectID && need.trainID && (
            <button type="button" className="button small danger" disabled={!online}
              onClick={() => onConfirm({ action: 'cancel_orphan_train', target: projectActionTarget({ project: need.projectID!, value: need.trainID! }), title: s('briefingCancelTrain'), danger: true })}>{s('briefingCancelTrain')}</button>
          )}
          {isRun && card && owner && runActions.filter(([action, code]) => offers(action) && (allows(code) || (isQuarantine && action === 'takeOver'))).map(([action]) => (
            <button key={action} type="button" className={'button small' + (isQuarantine && action !== 'releaseToUser' ? ' primary' : '')} disabled={runDisabled} onClick={() => act(action)}>{backlogActionLabel(card, action)}</button>
          ))}
          {reviewItem && (
            <button type="button" className={'button small' + (need.kind === 'needs_decision' ? ' primary' : '')} onClick={() => host.review(reviewItem)}>{s(need.kind === 'needs_decision' ? 'briefingDecide' : 'briefingReview')}</button>
          )}
          {isRun ? (
            <ActionMenu label={s('moreActions')} items={[
              ...(need.chatID && owner ? [{ id: 'agentHistory', label: s('agentHistory'), disabled: history === 'busy', onSelect: () => host.openChatID(need.chatID!, owner) }] : []),
              ...(card && owner && offers('discard') ? [{ id: 'discard', label: backlogActionLabel(card, 'discard'), danger: true, disabled: runDisabled, onSelect: () => setConfirming(card.digest) }] : []),
            ]} />
          ) : host.openChat(need.chatID, owner, need.kind.startsWith('chat_') && !reviewItem)}
          {host.dismissNeed(need)}
          {history !== 'idle' && <span className={history === 'failed' ? 'attention-error' : 'attention-card-detail'}>{s(history === 'failed' ? 'restoreFailed' : 'opening')}</span>}
          {/* The row that merges or publishes tells about the card itself. */}
          {isRun && card && !delivers && <BacklogNote card={card} send={runProgress} />}
        </div>
        {isRun && runChat && host.delivery(runChat)}
      </div>}
      <CopyChatLink chatID={need.chatID} />
    </article>
  )
}

function PlanActions({ need, runID, digest, owner, host }: { need: Need; runID: string; digest: string; owner: string; host: BriefingHost }) {
  const chat = assistantPlanPrefix + runID.toLowerCase(), progress = host.progressOf(chat)
  const disabled = !host.online || progress === 'busy' || host.isBlocked(chat)
  const answer = (action: AssistantPlanUserAction) => host.perform((base) => commands.assistantPlanAction(base, runID, action, digest), owner)
  return (
    <>
      <div className="attention-card-actions">
        {need.actions.includes('approve_plan') && <button type="button" className="button small primary" disabled={disabled} onClick={() => answer('approve')}>{s('briefingApprovePlan')}</button>}
        {need.actions.includes('dismiss_plan') && <button type="button" className="button small" disabled={disabled} onClick={() => answer('dismiss')}>{s('dismiss')}</button>}
        {progress === 'busy' && <span className="attention-card-detail">{s('cardSending')}</span>}
        {progress === 'failed' && <span className="attention-error">{s('briefingActionFailed')}</span>}
      </div>
      {host.delivery(chat)}
    </>
  )
}

/** Merges or publishes the branch of a run. The Mac accepts only the version on its run card. */
function DeliveryActions({ action, label, card, fallback, owner, host }: {
  action: RemoteBacklogDeliveryActionID
  label: StringKey
  card: RemoteBacklogCard | undefined
  /** Names the branch when the snapshot has no run card. */
  fallback?: Pick<RemoteBacklogCard, 'id' | 'digest'>
  owner: string
  host: BriefingHost
}) {
  const target = card ? (card.actions.includes(action) ? card : undefined) : fallback
  const version = target ?? card, progress = version ? host.backlogProgress(version) : 'idle', isWorking = card?.busy === true
  return (
    <div className="attention-card-actions">
      <button type="button" className="button small primary" disabled={!host.online || !target || isWorking || progress === 'busy'} onClick={() => target && host.deliver(target, owner, action)}>{s(label)}</button>
      {!target && !isWorking && <span className="attention-card-detail">{s('briefingMergeUnavailable')}</span>}
      {isWorking ? <span className="attention-card-detail">{s('backlogWorking')}</span> : progress === 'busy' && <span className="attention-card-detail">{s('cardSending')}</span>}
      {card?.error ? <span className="attention-error">{card.error}</span> : progress === 'failed' && <span className="attention-error">{s('backlogRefused')}</span>}
    </div>
  )
}

function InboxNotes({ need, host }: { need: Need; host: BriefingHost }) {
  const { projects } = host.device.snapshot
  const found = projects.flatMap((project) => (project.autonomyEvents ?? []).map((event) => ({ event, project }))).find(({ event }) => isOpenEvent(event) && event.inboxNotes?.length)
  const known = new Map((found?.event.inboxNotes ?? []).map((note) => [note.file, note]))
  const notes = need.files?.length ? need.files.map((file) => known.get(file) ?? { file, reason: '' }) : [...known.values()]
  const owner = findProject(host.device, need.projectID)?.id ?? found?.project.id ?? projects[0]?.id
  return notes.length > 0 && owner ? host.inboxNotes(notes, found?.event.id ?? need.id, owner) : null
}
