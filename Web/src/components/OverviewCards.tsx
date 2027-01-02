import { createContext, useContext, useEffect, useId, useRef, useState, type ReactNode } from 'react'
import { t } from '../i18n'
import { s, trainBatchLabel, type StringKey } from '../i18n/strings'
import { chatReferenceLink } from '../protocol/links'
import { actionBlocker, safeLink, type OverviewCategory } from '../protocol/overview'
import type { RemoteAssistantPlanStep, RemoteAttentionItem, RemoteBacklogActionID, RemoteBacklogCard, RemoteBacklogItem, RemoteBacklogQuestion, RemoteChat, RemoteOverviewAction, RemoteOverviewCard, RemoteOverviewCardBody, RemoteProject, RemoteVerificationTrain, RemoteWaitingItem } from '../protocol/types'
import { overviewCardActionTarget, projectActionTarget } from '../protocol/directTransport'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { ActionMenu } from './ComposerMenus'
import { DirectConfirmDialog, useDirectActions } from './DirectActionsContext'
import { formatDateTime, formatRelative } from './format'
import { Icon } from './Icon'

/** One thing of the Overview page, ready to show as a card or on its own in the review. */
export interface OverviewItem {
  key: string
  category: OverviewCategory
  kind: string
  /** `kind` is a warning. */
  warns?: boolean
  /** The app repairs an incident of its own. */
  selfHealing?: boolean
  title: string
  detail?: string | null
  /** What a card says instead of `detail`. */
  brief?: string | null
  recommendation?: string | null
  chips?: string[]
  project?: RemoteProject
  at?: string | null
  meta?: ReactNode
  /** What the review shows instead of `meta`. */
  reviewMeta?: ReactNode
  /** The chat it belongs to, if it is on the list. */
  chat?: RemoteChat
  /** The chat it belongs to, listed or not: its link can be copied. */
  chatID?: string | null
  /** A backlog decision whose source the Mac sends on demand; `version` changes with the card. */
  source?: { item: string; version: string }
  /** What only the expanded card shows: the whole text where `detail` is cut, the questions, the plan, its files and who works on it. */
  fullDetail?: string | null
  questions?: RemoteBacklogQuestion[]
  planSteps?: RemoteAssistantPlanStep[] | null
  affectedFiles?: string[] | null
  workerRoleID?: string | null
  busy?: boolean
  /** True for project-wide autonomy blocker/notice banners rendered above cards. */
  banner?: boolean
  /** `review`: it stands alone, so it shows its whole form. */
  actions: (review: boolean) => ReactNode
}

export interface AutonomyBannerEntry {
  id: string
  projectName: string | null
  title: string
  lines: string[]
}

/** Prominent warning banners explaining why autonomous backlog tasks cannot start or auto-deliver. */
export function AutonomyBanners({ banners }: { banners: readonly AutonomyBannerEntry[] }) {
  if (banners.length === 0) return null
  return (
    <div className="autonomy-banners" role="status">
      {banners.map((banner) => (
        <div key={banner.id} className="autonomy-banner">
          <div className="autonomy-banner-head">
            <Icon name="warning" size={15} />
            <strong>{[banner.projectName, banner.title].filter(Boolean).join(' · ')}</strong>
          </div>
          {banner.lines.length === 1 ? (
            <p className="autonomy-banner-text">{banner.lines[0]}</p>
          ) : banner.lines.length > 1 ? (
            <ul className="autonomy-banner-list">
              {banner.lines.map((line, index) => <li key={index}>{line}</li>)}
            </ul>
          ) : null}
        </div>
      ))}
    </div>
  )
}

// A Map, so that a state named like an Object.prototype member is unknown too.
const trainStateTexts = new Map<string, StringKey>([
  ['collecting', 'trainStateCollecting'], ['pre_check', 'trainStatePreCheck'], ['running', 'trainStateRunning'],
  ['flake_check', 'trainStateFlakeCheck'], ['isolating', 'trainStateIsolating'], ['base_health_check', 'trainStateBaseHealthCheck'],
  ['recombining', 'trainStateRecombining'], ['infra_requeue', 'trainStateInfraRequeue'], ['awaiting_install', 'trainStateAwaitingInstall'],
  ['awaiting_restart', 'trainStateAwaitingRestart'], ['post_restart_soak', 'trainStatePostRestartSoak'], ['verified', 'trainStateVerified'],
  ['publishing', 'trainStatePublishing'], ['published', 'trainStatePublished'], ['failed', 'trainStateFailed'],
  ['base_broken', 'trainStateBaseBroken'], ['reverted', 'trainStateReverted'], ['escalated', 'trainStateEscalated'], ['cancelled', 'trainStateCancelled'],
  ['batch_conflict', 'verificationBatchConflict'], ['stale', 'verificationStale'], ['legacy_build_running', 'verificationLegacyBuildRunning'],
])
/** A newer Mac can send a state this client does not know. */
export function trainStateText(state: string | null | undefined): string {
  return s(trainStateTexts.get(state ?? '') ?? 'trainStateUnknown')
}

export interface VerificationTrainEntry {
  /** The project. */
  id: string
  projectName: string | null
  train: RemoteVerificationTrain
}

const warningTrainStates = ['failed', 'base_broken', 'reverted', 'escalated']

/** One compact row for each project whose verification queue has something to show. */
export function VerificationTrainStrip({ entries }: { entries: readonly VerificationTrainEntry[] }) {
  // The dialog outlives its row: the Mac may drop the train while the answer is still open.
  const [cancelling, setCancelling] = useState<string | null>(null)
  const strip = entries.length > 0 && (
    <div className="verification-train-strip" role="status">
      {entries.map(({ id, projectName, train }) => {
        const baseOnly = train.taskCount === 0 && train.baseBroken === true
        return (
          <div key={id} className="verification-train-row">
            {projectName && <span className="verification-train-project">{projectName}</span>}
            <strong>{baseOnly ? s('verificationBaseBroken') : trainBatchLabel(train.taskCount)}</strong>
            <span className={'item-chip ' + (warningTrainStates.includes(train.state) ? 'warning' : 'plain')}>{trainStateText(train.state)}</span>
            {!baseOnly && train.baseBroken && train.state !== 'base_broken' && <span className="item-chip warning">{s('verificationBaseBroken')}</span>}
            {!!train.culpritCount && <span className="item-chip plain">{`${s('trainCulprits')}: ${train.culpritCount}`}</span>}
            {!!train.conflictCount && <span className="item-chip plain">{`${s('trainConflicts')}: ${train.conflictCount}`}</span>}
            {train.canCancelOrphanTrain === true && (
              <button type="button" className="button small" onClick={() => setCancelling(projectActionTarget({ project: id, value: train.id }))}>{s('trainCancelOrphan')}</button>
            )}
            {train.detail && <p className="item-detail">{train.detail}</p>}
          </div>
        )
      })}
    </div>
  )
  return (
    <>
      {strip}
      {cancelling !== null && (
        <DirectConfirmDialog action="cancel_orphan_train" target={cancelling} title={s('trainCancelOrphan')} danger confirmLabel={s('trainCancelOrphan')}
          onClose={() => setCancelling(null)} />
      )}
    </>
  )
}

export function Calm({ title, text }: { title: string; text?: string }) {
  return (
    <div className="overview-calm">
      <strong><Icon name="check" size={15} />{title}</strong>
      {text && <p>{text}</p>}
    </div>
  )
}

export function Section({ title, count, action, className, children }: { title: string; count?: number; action?: ReactNode; className?: string; children: ReactNode }) {
  return (
    <section className={'attention-section' + (className ? ' ' + className : '')}>
      <div className="attention-section-head">
        <h2>{title}</h2>
        {count !== undefined && <span className="attention-count">{count}</span>}
        {action}
      </div>
      {children}
    </section>
  )
}

export type Progress = 'idle' | 'busy' | 'failed'

export const categoryTitles: Record<OverviewCategory, StringKey> = {
  questions: 'categoryQuestions', decisions: 'decisionsTitle', attention: 'categoryAttention', merge: 'categoryMerge', notices: 'notificationsSection', working: 'inProgress', done: 'doneSection',
}

export function CategoryTile({ category, count, detail, onOpen }: { category: OverviewCategory; count: number; detail: string; onOpen: () => void }) {
  return (
    <button type="button" className={`overview-tile tone-${category}`} onClick={onOpen}>
      <span className="overview-tile-head">
        <span className="overview-tile-count">{count}</span>
        <Icon name="chevronRight" size={14} className="overview-tile-chevron" />
      </span>
      <span className="overview-tile-title">{s(categoryTitles[category])}</span>
      <span className="overview-tile-detail">{detail}</span>
    </button>
  )
}

/** One line that opens a list on its own page. */
export function CountLink({ title, count, detail, className, onOpen }: { title: string; count: number; detail?: ReactNode; className: string; onOpen: () => void }) {
  return (
    <button type="button" className={`button small overview-page-link ${className}`} onClick={onOpen}>
      <span>{title}</span>
      <span className="attention-count">{count}</span>
      {detail && <span className="overview-page-link-detail">{detail}</span>}
      <Icon name="chevronRight" size={12} />
    </button>
  )
}

/** The line above a title: what it is, where it comes from, when. */
export function ItemHead({ item, projectName, now, children }: { item: OverviewItem; projectName: string | null; now: number; children?: ReactNode }) {
  const chat = item.chat?.title
  const at = formatRelative(item.at, now)
  return (
    <div className={`item-head tone-${item.category}`}>
      <span className={'item-chip' + (item.warns ? ' warning' : '')}>{item.kind}</span>
      {item.busy && <span className="spinner small" role="img" aria-label={s('running')} />}
      <span className="item-source ellipsis">{[projectName, chat === item.title ? null : chat].filter(Boolean).join(' · ')}</span>
      {children ?? (at && <time className="item-time" dateTime={item.at!}>{at}</time>)}
    </div>
  )
}

/** Copies the chat's link for pasting to an agent; it stands in the corner of a card. */
export function CopyChatLink({ chatID }: { chatID: string | null | undefined }) {
  const [copied, setCopied] = useState(false)
  useEffect(() => {
    if (!copied) return
    const timer = window.setTimeout(() => setCopied(false), 1500)
    return () => window.clearTimeout(timer)
  }, [copied])
  if (!chatID) return null
  const label = s(copied ? 'copied' : 'copyChatLink')
  return (
    <button type="button" className="icon-button small copy-chat-link" aria-label={label} title={label}
      onClick={() => void navigator.clipboard?.writeText(chatReferenceLink(chatID)).then(() => setCopied(true)).catch(() => {})}>
      <Icon name={copied ? 'check' : 'link'} size={14} />
    </button>
  )
}

export function ItemChips({ item }: { item: OverviewItem }) {
  if (!item.chips?.length && !item.selfHealing) return null
  return <div className="item-chips">{item.selfHealing && <span className="item-chip warning self-healing">{s('backlogSourceSelfHealing')}</span>}{item.chips?.map((chip) => <span key={chip} className="item-chip plain">{chip}</span>)}</div>
}

/** Opens and closes the rest of a card in place. */
export function ExpandButton({ open, label, onToggle }: { open: boolean; label: StringKey; onToggle: () => void }) {
  return (
    <button type="button" className="button text small expand-details" aria-expanded={open} onClick={onToggle}>
      <Icon name="chevronRight" size={12} className={'chevron' + (open ? ' open' : '')} />{s(open ? 'collapse' : label)}
    </button>
  )
}

export function FileList({ files, title }: { files: readonly string[] | null | undefined; title: StringKey }) {
  return files?.length ? <ul className="backlog-files" aria-label={s(title)}>{files.map((file, index) => <li key={index}>{file}</li>)}</ul> : null
}

/** The expanded part of a card: nothing in it is cut. */
export function ItemDetails({ detail, questions, planSteps, files, filesTitle = 'backlogPredictedFiles', workerRoleID, children }: {
  detail?: string | null
  questions?: readonly RemoteBacklogQuestion[]
  planSteps?: readonly RemoteAssistantPlanStep[] | null
  files?: readonly string[] | null
  filesTitle?: StringKey
  workerRoleID?: string | null
  children?: ReactNode
}) {
  return (
    <div className="briefing-expand-body">
      {detail && <p className="expanded-detail">{detail}</p>}
      {questions?.map((question, index) => (
        <div key={index}>
          <h4>{question.question}</h4>
          {question.options.length > 0 && (
            <ol>{question.options.map((option, value) => <li key={value}>{option}{question.recommended === value && <span className="item-option-mark">{s('recommended')}</span>}</li>)}</ol>
          )}
        </div>
      ))}
      {!!planSteps?.length && (
        <>
          <h4>{s('briefingPlanSteps')}</h4>
          <ol className="briefing-plan-steps">
            {planSteps.map((step, index) => (
              <li key={index}><strong>{step.title}</strong><p>{step.instructions}</p><FileList files={step.files} title="briefingStepFiles" /></li>
            ))}
          </ol>
        </>
      )}
      {!!files?.length && <><h4>{s(filesTitle)}</h4><FileList files={files} title={filesTitle} /></>}
      {workerRoleID && <p>{s('briefingWorkerRole')}: <code>{workerRoleID}</code></p>}
      {children}
    </div>
  )
}

/** The project of the card around a form: the Mac needs it for `run_overview_card_action`. */
const CardProjectContext = createContext<string | null>(null)

export function ItemCard({ item, projectName, now }: { item: OverviewItem; projectName: string | null; now: number }) {
  const [open, setOpen] = useState(false)
  const detail = item.brief ?? item.detail, hasPlan = !!item.planSteps?.length
  const expandable = hasPlan || (item.category === 'decisions' && Boolean(item.fullDetail || item.detail || item.questions?.length || item.affectedFiles?.length))
  const expanded = expandable && open, meta = expanded ? item.reviewMeta ?? item.meta : item.meta
  return (
    <article className="item-card" aria-label={item.title}>
      <ItemHead item={item} projectName={projectName} now={now} />
      <h3 className="item-title">{item.title}</h3>
      {expanded
        ? <ItemDetails detail={item.fullDetail ?? item.detail} questions={item.questions} planSteps={item.planSteps} files={item.affectedFiles} workerRoleID={item.workerRoleID} />
        : detail && <p className="item-detail">{detail}</p>}
      {item.recommendation && <p className="item-recommendation">{t(`Рекомендация: ${item.recommendation}`, `Recommendation: ${item.recommendation}`)}</p>}
      <ItemChips item={item} />
      {meta && <div className="attention-card-meta">{meta}</div>}
      {expandable && <ExpandButton open={open} label={hasPlan ? 'showFullPlan' : 'expandFullDetails'} onToggle={() => setOpen(!open)} />}
      <div className="item-foot"><CardProjectContext.Provider value={item.project?.id ?? null}>{item.actions(false)}</CardProjectContext.Provider></div>
      <CopyChatLink chatID={item.chatID ?? item.chat?.id} />
    </article>
  )
}

const backlogReadinessTexts = new Map<string, StringKey>([
  ['raw', 'backlogStatusRaw'],
  ['needs_decision', 'backlogStatusNeedsDecision'],
  ['waiting_external', 'backlogStatusWaitingExternal'],
  ['ready', 'backlogStatusReady'],
  ['deferred', 'backlogStatusDeferred'],
])

const backlogEffortTexts = new Map<string, StringKey>([
  ['light', 'backlogEffortLight'],
  ['medium', 'backlogEffortMedium'],
  ['heavy', 'backlogEffortHeavy'],
])

export function backlogReadinessKey(readiness: string | null | undefined): string {
  const normalized = readiness?.trim().toLowerCase() ?? ''
  return normalized && backlogReadinessTexts.has(normalized) ? normalized : 'untagged'
}

export function backlogReadinessText(readiness: string | null | undefined): string {
  const key = backlogReadinessKey(readiness)
  return s(backlogReadinessTexts.get(key) ?? 'backlogStatusUntagged')
}

export function backlogEffortText(effort: string | null | undefined): string | null {
  const normalized = effort?.trim().toLowerCase() ?? ''
  if (!normalized) return null
  const key = backlogEffortTexts.get(normalized)
  return key ? s(key) : effort!.trim()
}

export function backlogReadinessChipClass(readiness: string | null | undefined): string {
  switch (backlogReadinessKey(readiness)) {
    case 'ready': return 'item-chip ready'
    case 'needs_decision': return 'item-chip warning'
    case 'waiting_external': return 'item-chip waiting'
    case 'deferred': return 'item-chip muted'
    default: return 'item-chip plain'
  }
}

/** One open structured backlog item rendered as a card on the Overview page. */
export function BacklogItemCard({ item, projectName }: { item: RemoteBacklogItem; projectName: string | null }) {
  const section = item.section?.trim() || null
  const showSection = section && (!projectName || section.toLowerCase() !== projectName.toLowerCase()) ? section : null
  const sourceLabel = [projectName, showSection].filter(Boolean).join(' · ')
  const effort = backlogEffortText(item.effort)
  const originChip = item.source === 'hub' ? s('backlogSourceHub') : item.source === 'local' ? s('backlogSourceLocal') : item.source
  const chips = [effort, originChip, item.pendingClose === true ? s('backlogPendingClose') : null].filter((value): value is string => Boolean(value))
  return (
    <article className="item-card backlog-item-card" aria-label={item.title}>
      <div className="item-head">
        <span className={backlogReadinessChipClass(item.readiness)}>{backlogReadinessText(item.readiness)}</span>
        {sourceLabel && <span className="item-source ellipsis">{sourceLabel}</span>}
      </div>
      <h3 className="item-title">{item.title}</h3>
      {item.details && <p className="item-detail">{item.details}</p>}
      {chips.length > 0 && (
        <div className="item-chips">
          {chips.map((chip) => <span key={chip} className="item-chip plain">{chip}</span>)}
        </div>
      )}
    </article>
  )
}

const hasOptions = (question: RemoteBacklogQuestion) => question.options.length > 0
export const recommendedAnswers = (card: RemoteBacklogCard): number[] => card.questions.map((question) => question.recommended ?? -1)
export function recommendationText(card: RemoteBacklogCard): string | null {
  return card.questions.map((question) => (question.recommended != null ? question.options[question.recommended] : question.recommendation)).filter(Boolean).join('; ') || null
}

// A Map, so that a code named like an Object.prototype member is unknown too.
const backlogReasonTexts = new Map<string, StringKey>([
  ['yellowProtectedPaths', 'backlogReasonYellow'], ['protectedPathsPredicted', 'backlogReasonPredicted'], ['protectedPathViolation', 'backlogReasonViolation'],
  ['rebaseConflict', 'backlogReasonRebaseConflict'], ['yellowBranchesWaitForUser', 'backlogReasonYellowWait'],
  ['staged_train_holds_lane', 'backlogReasonFastLaneDeferred'], ['needs_code_context_missing_files', 'backlogReasonMissingFiles'],
])
export function backlogReasonText(code: string | null | undefined): string | null {
  return code ? s(backlogReasonTexts.get(code) ?? 'backlogReasonUnknown') : null
}

const cardFileLimit = 4
/** Why a backlog card waits, the protected files behind it and the link to its diff. With `onReview` it lists only the first files,
 *  and "+N" opens the review, which lists every file. */
export function backlogMeta(card: RemoteBacklogCard, onReview?: () => void): ReactNode {
  const reason = backlogReasonText(card.reasonCode), files = card.matchedFiles ?? [], shown = onReview ? files.slice(0, cardFileLimit) : files
  if (!reason && files.length === 0 && !safeLink(card.diffURL)) return null
  return (
    <>
      {reason && <span className="backlog-reason">{reason}</span>}
      {files.length > 0 && (
        <ul className="backlog-files" aria-label={s('backlogMatchedFiles')}>
          {shown.map((file, index) => <li key={index}>{file}</li>)}
          {files.length > shown.length && <li>
            <button type="button" className="button text small" aria-label={t(`Показать все файлы: ${files.length}`, `Show all files: ${files.length}`)} onClick={onReview}>+{files.length - shown.length}</button>
          </li>}
        </ul>
      )}
      <SiteLink url={card.diffURL} label={s('viewDiff')} />
    </>
  )
}

const backlogActionTexts: Record<RemoteBacklogActionID, StringKey> = {
  approve: 'backlogApprove',
  coordinator: 'backlogCoordinator',
  postpone: 'backlogPostpone',
  confirm: 'backlogConfirm',
  retry: 'backlogRetry',
  fixMerge: 'backlogFixMerge',
  resume: 'backlogResume',
  stop: 'backlogStop',
  closePending: 'backlogClosePending',
  discard: 'backlogDiscard',
  takeOver: 'backlogTakeOver',
  releaseToUser: 'backlogReleaseToUser',
  dismiss: 'backlogDismiss',
  close: 'backlogClose',
  regroom: 'backlogRegroom',
}

export function backlogActionLabel(card: Pick<RemoteBacklogCard, 'id'>, action: RemoteBacklogActionID): string {
  if (action === 'discard' && card.id.startsWith('run-ready:')) return s('backlogDiscardBranch')
  return s(backlogActionTexts[action])
}

const outcomeTexts = new Map<string, StringKey>([['close', 'backlogClose'], ['defer', 'backlogPostpone'], ['waiting', 'backlogWaitingExternal']])
/** The button of an answer that settles the item instead of starting it. Closing wins, as on the Mac. */
function outcomeLabel(card: RemoteBacklogCard, answers: number[]): string | null {
  const outcomes = card.questions.map((question, index) => question.outcomes?.[answers[index] ?? -1]).filter((code) => code !== undefined && outcomeTexts.has(code))
  const key = outcomeTexts.get(outcomes.find((code) => code === 'close') ?? outcomes[0] ?? '')
  return key ? s(key) : null
}

/** How the last action of a backlog card goes. */
export function BacklogNote({ card, send }: { card: Pick<RemoteBacklogCard, 'busy' | 'error'>; send: Progress }) {
  return (
    <>
      {card.busy === true && <span className="attention-card-detail">{s('backlogWorking')}</span>}
      {send === 'busy' && <span className="attention-card-detail">{s('cardSending')}</span>}
      {send === 'failed' && !card.error && <span className="attention-error">{s('backlogRefused')}</span>}
      {card.error && <span className="attention-error">{card.error}</span>}
    </>
  )
}

/** Asks in place before the checkout of a run is deleted. */
export function DiscardConfirmation({ disabled, onConfirm, onCancel, children }: { disabled: boolean; onConfirm: () => void; onCancel: () => void; children?: ReactNode }) {
  return (
    <>
      <div className="item-confirm" role="status"><strong>{s('backlogDiscardConfirmTitle')}</strong><span>{s('backlogDiscardConfirmMessage')}</span></div>
      <div className="attention-card-actions">
        <button type="button" className="button small danger" disabled={disabled} onClick={onConfirm}>{s('backlogDiscardConfirmButton')}</button>
        <button type="button" className="button text small" onClick={onCancel}>{s('cancel')}</button>
        {children}
      </div>
    </>
  )
}

/** The buttons of a backlog card. A decision with questions is answered in the review, where its options are.
 *  The first action of a run card is the primary one; secondary actions are in the `…` overflow menu. */
export function BacklogActions({ card, review, unavailable, send, onAction, onReview, children }: {
  card: RemoteBacklogCard
  review: boolean
  unavailable: boolean
  send: Progress
  onAction: (action: RemoteBacklogActionID, answers?: number[], input?: string) => void
  onReview: () => void
  children: ReactNode
}) {
  const name = useId()
  const [answers, setAnswers] = useState(() => recommendedAnswers(card))
  const [own, setOwn] = useState('')
  // The card version the user is asked about before it is discarded: a changed card resets it.
  const [confirming, setConfirming] = useState<string | null>(null)
  const actions = card.actions.filter((action): action is RemoteBacklogActionID => action in backlogActionTexts)
  const secondary = (card.secondaryActions ?? []).filter((action): action is RemoteBacklogActionID => action in backlogActionTexts)
  const disabled = unavailable || send === 'busy' || card.busy === true
  const asks = card.questions.length > 0
  const decides = (action: RemoteBacklogActionID) => action === 'approve' || action === 'coordinator'
  const answered = own.trim() !== '' || card.questions.every((question, index) => !hasOptions(question) || (answers[index] ?? -1) >= 0)
  const press = (action: RemoteBacklogActionID) => {
    if (action === 'discard' && confirming !== card.digest) return setConfirming(card.digest)
    setConfirming(null)
    if (decides(action)) onAction(action, answers, own.trim())
    else onAction(action)
  }
  const note = <BacklogNote card={card} send={send} />
  if (!review && asks) {
    return (
      <div className="attention-card-actions">
        <button type="button" className="button small primary" onClick={onReview}>{s('answerCard')}</button>
        {card.batch === true && <button type="button" className="button small" disabled={disabled} onClick={() => onAction('approve', recommendedAnswers(card))}>{s('acceptRecommendation')}</button>}
        {note}
      </div>
    )
  }
  return (
    <>
      {asks && card.questions.map((question, index) => (
        <fieldset key={index} className="item-question">
          <legend>{question.question}</legend>
          {question.options.map((option, value) => (
            <label key={value} className="item-option">
              <input type="radio" name={`${name}-${index}`} checked={answers[index] === value} onChange={() => setAnswers((current) => current.map((answer, at) => (at === index ? value : answer)))} />
              <span className="item-option-number" aria-hidden="true">{value + 1}</span>
              <span className="item-option-text">{option}{question.recommended === value && <span className="item-option-mark">{s('recommended')}</span>}</span>
            </label>
          ))}
          {question.recommendation && <p className="item-recommendation">{t(`Рекомендация: ${question.recommendation}`, `Recommendation: ${question.recommendation}`)}</p>}
        </fieldset>
      ))}
      {review && actions.some(decides) && (
        <textarea className="overview-card-input" rows={2} maxLength={1_000} value={own} placeholder={s('ownAnswer')} aria-label={s('ownAnswer')} onChange={(event) => setOwn(event.target.value)} />
      )}
      {confirming === card.digest ? (
        <DiscardConfirmation disabled={disabled} onConfirm={() => press('discard')} onCancel={() => setConfirming(null)}>{note}</DiscardConfirmation>
      ) : (
        <div className="attention-card-actions">
          {actions.map((action, index) => (
            <button key={action} type="button" className={'button small' + (index === 0 && action !== 'dismiss' ? ' primary' : '')} data-answer={(action === 'approve' && review) || undefined}
              disabled={disabled || (decides(action) && !answered)} onClick={() => press(action)}>
              {(decides(action) && outcomeLabel(card, answers)) || backlogActionLabel(card, action)}
            </button>
          ))}
          {children}
          <ActionMenu label={s('moreActions')} disabled={disabled}
            items={secondary.map((action) => ({ id: action, label: backlogActionLabel(card, action), danger: action === 'discard', disabled, onSelect: () => press(action) }))} />
          {note}
        </div>
      )}
    </>
  )
}

export interface CardProps {
  card: RemoteOverviewCard
  online: boolean
  blocked: boolean
  send: Progress
  /** The card's last command, once the Mac has taken it. */
  submittedID: string | null
  /** `bodyLoaded`: the user saw the whole body that the snapshot left on the Mac. */
  onAction: (digest: string, action: string, input: string | null, bodyLoaded: boolean) => void
  /** Asks the Mac for the body of this version of the card. */
  loadBody?: (digest: string) => Promise<RemoteOverviewCardBody>
  onUnlock: (digest: string, request: string) => void
  children: ReactNode
}

type LoadedBody = { digest: string; state: 'loading' | 'failed' } | { digest: string; state: 'loaded'; body: string; whole: boolean }

/** The body that the snapshot left on the Mac, asked for once per version of the card and again when the Mac comes back. */
function useCardBody({ card, online, loadBody }: CardProps): LoadedBody | null {
  const digest = card.bodyOnMac === true ? card.digest ?? null : null
  const [loaded, setLoaded] = useState<LoadedBody | null>(null)
  const load = useRef(loadBody)
  load.current = loadBody
  const settled = loaded?.state === 'loaded' && loaded.digest === digest
  useEffect(() => {
    if (!digest || settled) return
    if (!online || !load.current) return setLoaded({ digest, state: 'failed' })
    let current = true
    setLoaded({ digest, state: 'loading' })
    load.current(digest).then(
      ({ digest: seen, body, truncated }) => {
        if (current) setLoaded(body && seen === digest ? { digest, state: 'loaded', body, whole: truncated !== true } : { digest, state: 'failed' })
      },
      () => { if (current) setLoaded({ digest, state: 'failed' }) },
    )
    return () => { current = false }
    // `settled` only stops a second request, so a loaded body needs no new run.
  }, [digest, online])
  if (!digest) return null
  return loaded?.digest === digest ? loaded : { digest, state: 'loading' }
}

/** The text and the buttons of a project's card. Its text is the project's own data, shown plain and whole. */
export function ProjectCardForm(props: CardProps) {
  const loaded = useCardBody(props)
  const body = loaded?.state === 'loaded' ? loaded : null
  const card = body ? { ...props.card, body: body.body, bodyOnMac: !body.whole } : props.card
  const onAction: CardProps['onAction'] = (digest, action, input) => props.onAction(digest, action, input, body?.whole === true && body.digest === digest)
  return (
    <>
      {card.body && <div className="overview-card-body">{card.body}</div>}
      {loaded?.state === 'loading' && <div className="attention-card-detail" role="status"><span className="spinner small" aria-hidden="true" /> {s('cardBodyLoading')}</div>}
      {loaded?.state === 'failed' && <div className="attention-card-detail">{s('openOnMac')}</div>}
      {body && !body.whole && <div className="attention-card-detail">{s('cardBodyCut')}</div>}
      {card.digest ? <CardActions {...props} card={card} onAction={onAction} digest={card.digest} /> : props.children}
    </>
  )
}

const runTexts: Record<string, StringKey> = { waiting: 'cardWaiting', running: 'cardRunning', failed: 'cardFailed' }
const actionBlockerTexts = { noScript: 'cardNoScript', unknown: 'cardUnknownAction', bodyOnMac: 'cardBodyOnMac', bodyHidden: 'cardBodyHidden' } as const

function CardActions({ card, digest, online, blocked, send, submittedID, onAction, onUnlock, children }: CardProps & { digest: string }) {
  // The same card may be open on the page and in the review at once.
  const choiceName = useId()
  // The card as it was when the user opened the form or the question: the Mac refuses the action if the card changed since.
  // `tried`: this form was sent. After a refusal the user is asked to look again, so the next try is about the card shown now.
  const [open, setOpen] = useState<{ action: RemoteOverviewAction; digest: string; tried: boolean } | null>(null)
  const [confirming, setConfirming] = useState(false)
  const [input, setInput] = useState('')
  const projectID = useContext(CardProjectContext)
  const hasDirect = useDirectActions() !== null
  /** An action meant for the Mac, waiting for the confirmation that the Mac writes. */
  const [confirmation, setConfirmation] = useState<{ action: RemoteOverviewAction; target: string } | null>(null)
  const blockerOf = (action: RemoteOverviewAction) => actionBlocker(card, action, true, hasDirect && projectID !== null)
  const macOnlyText = s(card.kind === 'browser_assist' ? 'cardOnlyMac' : hasDirect ? 'cardRunFromOverview' : 'cardDirectOrMac')
  const run = card.run
  const locked = run != null && run.state !== 'failed'
  const unavailable = !online || blocked || send === 'busy'
  const close = () => { setOpen(null); setConfirming(false) }
  // Until the Mac takes the action, the form keeps what the user typed.
  useEffect(() => { if (submittedID || locked) close() }, [submittedID, locked])
  const submit = (action: RemoteOverviewAction, seen: string) => {
    setOpen((current) => current && { ...current, tried: true })
    if (action.blocker === 'mac') {
      if (projectID === null) return
      uiActions.record({ element: UIElementID.overviewCardAction, action: 'submit', category: 'card', project: projectID, target: `${card.id}:${action.id}` })
      const field = !action.input ? {} : action.input.type === 'choice' ? (input ? { choiceID: input } : {}) : { inputText: input }
      return setConfirmation({ action, target: overviewCardActionTarget({ projectID, cardID: card.id, actionID: action.id, digest: seen, bodyVisible: card.bodyOnMac !== true, ...field }) })
    }
    onAction(seen, action.id, action.input ? (action.input.type === 'choice' && !input ? null : input) : null, false)
  }
  const start = (action: RemoteOverviewAction) => {
    setInput(action.input?.prefillsBody === true ? card.body ?? '' : '')
    // The Mac's own confirmation replaces the short question here.
    if (!action.input && (action.confirm !== true || action.blocker === 'mac')) return submit(action, digest)
    setConfirming(!action.input)
    setOpen({ action, digest, tried: false })
  }
  const missing = open?.action.input?.required === true && input.trim() === ''
  return (
    <>
      {run && (
        <div className={'overview-card-run' + (run.state === 'failed' ? ' failed' : '')} role="status">
          {run.state === 'waiting' || run.state === 'running' ? <span className="spinner small" aria-hidden="true" /> : <Icon name="warning" size={14} />}
          <div>
            <div>{s(runTexts[run.state] ?? 'cardNotConfirmed')}: {run.label}</div>
            {run.message && <div className="attention-card-detail">{run.message}</div>}
          </div>
        </div>
      )}
      {!locked && open?.action.input && (open.action.input.type === 'choice' ? (
        <fieldset className="overview-card-choice">
          <legend>{open.action.label}</legend>
          {(open.action.input.options ?? []).map((option) => (
            <label key={option.id}><input type="radio" name={choiceName} checked={input === option.id} onChange={() => setInput(option.id)} />{option.label}</label>
          ))}
        </fieldset>
      ) : (
        <textarea className="overview-card-input" aria-label={open.action.label} rows={6} maxLength={4_000} value={input} onChange={(event) => setInput(event.target.value)} />
      ))}
      {!locked && open && confirming && <div className="attention-card-detail">{s('cardConfirm')}</div>}
      <div className="attention-card-actions">
        {!locked && open && (
          <>
            <button type="button" className="button small primary" disabled={unavailable || missing}
              onClick={() => (open.action.confirm === true && open.action.blocker !== 'mac' && !confirming ? setConfirming(true)
                : submit(open.action, open.tried && (send === 'failed' || open.action.blocker === 'mac') ? digest : open.digest))}>
              <span>{open.action.label}</span>
            </button>
            <button type="button" className="button text small" onClick={close}><span>{s('cancel')}</span></button>
          </>
        )}
        {!locked && !open && (card.actions ?? []).map((action) => {
          const blocker = !online ? s('macOffline') : ((reason) => reason && (reason === 'mac' ? macOnlyText : s(actionBlockerTexts[reason])))(blockerOf(action))
          return (
            <button key={action.id} type="button" className={'button small' + (action.style === 'primary' ? ' primary' : '')} disabled={blocker !== null || unavailable}
              title={blocker ?? undefined} onClick={() => start(action)}>
              <span>{action.label}</span>
            </button>
          )
        })}
        {children}
        {run && (run.state === 'waiting' || (locked && run.state !== 'running')) && (
          <button type="button" className="button text small" disabled={unavailable} title={run.state === 'waiting' ? undefined : s('cardUnlockHint')} onClick={() => onUnlock(digest, run.id)}>
            <span>{s(run.state === 'waiting' ? 'cancel' : 'cardUnlock')}</span>
          </button>
        )}
        {send === 'busy' && !locked && <span className="attention-card-detail">{s('cardSending')}</span>}
        {send === 'failed' && <span className="attention-error">{s('cardRefused')}</span>}
      </div>
      {!locked && !open && (card.actions ?? []).some((action) => blockerOf(action) === 'mac') && <div className="attention-card-detail">{macOnlyText}</div>}
      {confirmation && (
        <DirectConfirmDialog action="run_overview_card_action" target={confirmation.target} title={confirmation.action.label} danger={confirmation.action.style === 'destructive'}
          onClose={() => setConfirmation(null)} onSuccess={close} />
      )}
    </>
  )
}

/** The site is part of the link's text, so the user sees where it leads. */
export function SiteLink({ url, label }: { url: string | null | undefined; label?: string }) {
  const link = safeLink(url)
  if (!link) return null
  return (
    <a className="overview-link" href={link.href} target="_blank" rel="noopener noreferrer" title={link.href}>
      <Icon name="external" size={12} />{[label, link.hostname].filter(Boolean).join(' · ')}
    </a>
  )
}

/** How a waiting item reads: a label, the main line and the details. */
export function waitingItemText(item: RemoteWaitingItem): { kind: string | null; title: string | null | undefined; detail: string | null | undefined } {
  switch (item.kind) {
    case 'browser': return {
      kind: item.title, title: item.detail,
      detail: s(item.state === 'uncertain' ? 'browserCloseUncertain' : item.state === 'done' ? 'browserTabDone' : 'browserOnMac'),
    }
    case 'pullRequest': return { kind: 'Pull request', title: item.title, detail: pullRequestText(item.state) }
    case 'autonomyEvent': return { kind: toneText(item.state), title: item.title, detail: item.detail }
    case 'notice': return { kind: null, title: item.title, detail: item.detail }
    default: return { kind: item.title, title: item.title, detail: null }
  }
}

const toneTexts: Record<string, StringKey> = { critical: 'autonomyToneCritical', warning: 'autonomyToneWarning', success: 'autonomyToneSuccess' }
export function toneText(tone: string | null | undefined): string {
  return s(toneTexts[tone ?? ''] ?? 'autonomyToneInfo')
}

export const autoReadyStateTexts: Record<string, StringKey> = {
  queued: 'autoReadyQueued', running: 'autoReadyRunning', finished: 'autoReadyFinished',
}
const reasonTexts: Record<string, StringKey> = {
  approval: 'waitingForApproval', question: 'waitingForAnswer', failed: 'chatFailed', reply: 'waitingForReply',
  browser: 'waitingForBrowser', coordinatorPaused: 'pausedByCoordinator', important: 'waitingImportant',
  running: 'chatWorking', limit: 'waitingForLimit', restart: 'waitingForRestart', queued: 'chatQueued', background: 'waitingForBackground',
}
export function reasonText(reason: string | null | undefined): string {
  return s(reasonTexts[reason ?? ''] ?? 'actionRequired')
}

const pullRequestTexts: Record<string, StringKey> = {
  checksFailed: 'prChecksFailed', checksPassed: 'prChecksPassed', newActivity: 'prNewActivity', conflict: 'prConflict', merged: 'prMerged', closed: 'prClosed',
}
function pullRequestText(kind: string | null | undefined): string {
  return s(pullRequestTexts[kind ?? ''] ?? 'actionRequired')
}

export function dateText(iso: string | null | undefined): string | null {
  const value = iso ? Date.parse(iso) : Number.NaN
  return Number.isFinite(value) ? formatDateTime(new Date(value)) : null
}

export function kindTitle(kind: string): string {
  if (kind === 'quotaWait') return s('attentionQuotaWait')
  if (kind === 'blocker') return s('attentionBlocker')
  return s('attentionRunProblem')
}

export function formatMeta(item: RemoteAttentionItem): string {
  const parts = [item.jobName]
  const created = dateText(item.created)
  if (created) parts.push(t(`впервые ${created}`, `first ${created}`))
  if (item.occurrences > 1) {
    const last = dateText(item.lastSeen)
    parts.push(t(
      `повторялось: ${item.occurrences}${last ? `, последний раз ${last}` : ''}`,
      `seen ${item.occurrences} times${last ? `, last ${last}` : ''}`,
    ))
  }
  return parts.filter(Boolean).join(' · ')
}
