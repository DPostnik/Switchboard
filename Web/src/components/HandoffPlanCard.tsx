import { memo, useMemo, useState } from 'react'
import { t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { commands } from '../protocol/commands'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import {
  availableHandoffAgents,
  effortMenuOptions,
  effortsForHandoffModel,
  formatHandoffModelSummary,
  handoffCommandModelFields,
  handoffSelectionIssueText,
  initialHandoffSelection,
  modelMenuOptions,
  modelsForHandoffAgent,
  reconcileHandoffSelection,
  type HandoffModelSelection,
} from '../protocol/handoffModelSelection'
import { chatKey } from '../protocol/receipts'
import { findProject } from '../protocol/snapshot'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteHandoffPlan, RemoteHandoffPlanStep } from '../protocol/types'
import { ChoiceMenu } from './ComposerMenus'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { SheetModal } from './SheetModal'
import { useNow } from './useNow'

interface Props {
  engine: EngineLike
  device: RemoteDevice
  chat: RemoteChat
  plan: RemoteHandoffPlan
  // These only re-render the memoized card when what it reads from the engine or the interface language changes.
  locked?: boolean
  sentCommands?: readonly RemoteCommand[]
  lang?: string
}

const pauseReasonKeys: Record<string, StringKey> = {
  turnFailed: 'handoffPlanPauseTurnFailed',
  turnStopped: 'handoffPlanPauseTurnStopped',
  limitReached: 'handoffPlanPauseLimitReached',
  chatBusy: 'handoffPlanPauseChatBusy',
  pendingApproval: 'handoffPlanPausePendingApproval',
  settingsProposalOpen: 'handoffPlanPauseSettingsProposalOpen',
  restartPending: 'handoffPlanPauseRestartPending',
  missingProposal: 'handoffPlanPauseMissingProposal',
  proposalMismatch: 'handoffPlanPauseProposalMismatch',
  stepDismissed: 'handoffPlanPauseStepDismissed',
  planCancelled: 'handoffPlanPausePlanCancelled',
  planModified: 'handoffPlanPausePlanModified',
  roleChanged: 'handoffPlanPauseRoleChanged',
  boundaryCrossing: 'handoffPlanPauseBoundaryCrossing',
  operatorRoleNotAutoLaunched: 'handoffPlanPauseOperatorBlocked',
  unmergedWorktreeCommits: 'handoffPlanPauseUnmergedWorktree',
  targetUnavailable: 'handoffPlanPauseTargetUnavailable',
  uncertainLaunch: 'handoffPlanPauseUncertainLaunch',
  interruptedLaunch: 'handoffPlanPauseInterruptedLaunch',
  appRestarted: 'handoffPlanPauseAppRestarted',
  userActivityInChat: 'handoffPlanPauseUserActivity',
  userPaused: 'handoffPlanPauseUserPaused',
  stepNotDone: 'handoffPlanPauseStepNotDone',
  coordinatorPaused: 'handoffPlanPauseCoordinator',
  coordinatorMandatePaused: 'handoffPlanPauseCoordinatorMandate',
  coordinatorGuardrailBlocked: 'handoffPlanPauseCoordinatorGuardrail',
  narrowAccessBlocked: 'handoffPlanPauseNarrowAccessBlocked',
  queuedWaiting: 'handoffPlanPauseQueuedWaiting',
  queuedPredecessorFailed: 'handoffPlanPauseQueuedPredecessorFailed',
  queuedExpired: 'handoffPlanPauseQueuedExpired',
  queuedQuotaWait: 'handoffPlanPauseQueuedQuotaWait',
  queuedCapacityWait: 'handoffPlanPauseQueuedCapacityWait',
}

function localizedPauseReason(reason: string): string {
  const key = pauseReasonKeys[reason]
  return key ? s(key) : reason
}

function isNotDone(step: RemoteHandoffPlanStep): boolean {
  return step.status === 'completed' && step.result === 'not_done'
}

function localizedStepStatus(step: RemoteHandoffPlanStep): string {
  switch (step.status) {
    case 'completed': return s(isNotDone(step) ? 'handoffPlanStatusNotDone' : 'handoffPlanStatusDone')
    case 'running': return s('handoffPlanStatusRunning')
    case 'launching': return s('handoffPlanStatusLaunching')
    case 'preparing': return s('handoffPlanStatusPreparing')
    case 'staged': return s('handoffPlanStatusStaged')
    case 'uncertain': return s('handoffPlanStatusUncertain')
    case 'skipped': return s('handoffPlanStatusSkipped')
    case 'cancelled': return s('handoffPlanStatusCancelled')
    default: return s('handoffPlanStatusPending')
  }
}

function hasStepDetails(step: RemoteHandoffPlanStep): boolean {
  return Boolean(step.prompt.trim() || step.acceptanceCriteria?.trim())
}

function activePlanStep(steps: readonly RemoteHandoffPlanStep[]): RemoteHandoffPlanStep | undefined {
  return steps.find((step) => step.status === 'running' || step.status === 'launching' || step.status === 'preparing')
    ?? steps.find((step) => step.status === 'staged' || step.status === 'uncertain')
    ?? steps.find((step) => step.status === 'pending')
}

interface StepReviewDraft {
  agent: string
  model: string
  effort: string
  userEditedModel?: boolean
  roleAddOns: string[]
  hasExplicitAddOns: boolean
  skipVerifyBuild: boolean
}

const HANDOFF_ADD_ONS: readonly { id: 'mail' | 'userChrome'; labelKey: StringKey }[] = [
  { id: 'mail', labelKey: 'handoffAddOnMail' },
  { id: 'userChrome', labelKey: 'handoffAddOnUserChrome' },
]

function canonicalRoleAddOns(ids: Iterable<string>): string[] {
  const set = new Set(ids)
  return HANDOFF_ADD_ONS.map((item) => item.id).filter((id) => set.has(id))
}

function toggleAddOnList(current: string[], id: string, enabled: boolean): string[] {
  const next = new Set(current)
  if (enabled) next.add(id)
  else next.delete(id)
  return canonicalRoleAddOns(next)
}

interface CountdownProps {
  countdown: NonNullable<RemoteHandoffPlan['countdown']>
  disabled: boolean
  onPause: () => void
}

function useCountdownSeconds(countdown: CountdownProps['countdown']): number {
  const now = useNow(500)
  const fireMs = Date.parse(countdown.fireAt)
  return Math.max(1, Number.isFinite(fireMs) ? Math.ceil((fireMs - now) / 1000) : countdown.remainingSeconds)
}

/** Owns its timer, so a tick does not re-render the whole card. */
function CountdownBadge({ countdown }: Pick<CountdownProps, 'countdown'>) {
  const seconds = useCountdownSeconds(countdown)
  return (
    <span className="handoff-plan-head-countdown" role="status">
      {t(
        `Шаг ${countdown.nextStepPosition} через ${seconds} с`,
        `Step ${countdown.nextStepPosition} in ${seconds}s`,
      )}
    </span>
  )
}

function CountdownBanner({ countdown, disabled, onPause }: CountdownProps) {
  const seconds = useCountdownSeconds(countdown)
  return (
    <div className="handoff-countdown-banner" role="status">
      <div className="handoff-countdown-copy">
        <strong>
          {t(
            `Автозапуск шага ${countdown.nextStepPosition}/${countdown.totalSteps} через ${seconds} с`,
            `Auto-launching step ${countdown.nextStepPosition}/${countdown.totalSteps} in ${seconds}s`,
          )}
        </strong>
        <span>{countdown.targetProjectName} · {countdown.nextStepTitle}</span>
        {countdown.summary && <span className="muted">{countdown.summary}</span>}
        {countdown.nextStepNotes && <span className="muted">{countdown.nextStepNotes}</span>}
      </div>
      <button type="button" className="button small" disabled={disabled} onClick={onPause}>
        {s('handoffPlanPause')}
      </button>
    </div>
  )
}

/** Multi-step `/handoff-plan` tracker synced from the Mac: a one-row pill, with the steps and auto-advance review in a sheet. */
export const HandoffPlanCard = memo(function HandoffPlanCard({ engine, device, chat, plan }: Props) {
  const [open, setOpen] = useState(false)
  const [expandedSteps, setExpandedSteps] = useState<Set<string>>(() => new Set())
  const [reviewMode, setReviewMode] = useState<'enable' | 'reapprove' | null>(null)
  const [confirmCancel, setConfirmCancel] = useState(false)
  const [acting, setActing] = useState(false)
  const [lastAutoCommandID, setLastAutoCommandID] = useState<string | null>(null)

  const remainingSteps = useMemo<RemoteHandoffPlanStep[]>(
    () => plan.steps.filter((step) => step.status !== 'completed' && step.status !== 'skipped' && step.status !== 'cancelled'),
    [plan.steps],
  )
  const sourceProject = findProject(device, chat.project)
  const targetProject = findProject(device, remainingSteps[0]?.targetProjectID ?? chat.project) ?? sourceProject

  const agentOptions = useMemo(
    () => availableHandoffAgents(targetProject, sourceProject, plan.autoAdvanceAgent),
    [targetProject, sourceProject, plan.autoAdvanceAgent],
  )
  const [selection, setSelection] = useState<HandoffModelSelection>(() => initialHandoffSelection({
    targetProject,
    fallbackProject: sourceProject,
    chat,
    savedAgent: plan.autoAdvanceAgent,
    savedModel: plan.autoAdvanceModel,
    savedEffort: plan.autoAdvanceEffort,
    hasSavedApproval: plan.autoAdvanceEnabled === true,
  }))
  const [stepDrafts, setStepDrafts] = useState<Record<string, StepReviewDraft>>({})
  const [openChatAfterAuto, setOpenChatAfterAuto] = useState(plan.autoAdvanceOpenChat === true)

  const reconciledSelection = useMemo(
    () => reconcileHandoffSelection(selection, targetProject, sourceProject, agentOptions),
    [selection, targetProject, sourceProject, agentOptions],
  )
  const agentModels = useMemo(
    () => modelsForHandoffAgent(targetProject, sourceProject, reconciledSelection.agent),
    [targetProject, sourceProject, reconciledSelection.agent],
  )
  const modelOptions = useMemo(
    () => modelMenuOptions(targetProject, agentModels),
    [targetProject, agentModels],
  )
  const { efforts, defaultEffort } = useMemo(
    () => effortsForHandoffModel(targetProject, agentModels, reconciledSelection.model),
    [targetProject, agentModels, reconciledSelection.model],
  )
  const effortOptions = useMemo(
    () => effortMenuOptions(efforts, defaultEffort),
    [efforts, defaultEffort],
  )

  const buildInitialDrafts = (baseSelection: HandoffModelSelection): Record<string, StepReviewDraft> => {
    const drafts: Record<string, StepReviewDraft> = {}
    for (const step of remainingSteps) {
      const stepAgent = (step.agent || baseSelection.agent).toLowerCase()
      const hasStepPref = Boolean(
        step.hasModelOverride || step.hasEffortOverride || step.model || step.effort || step.selectionIssue || plan.autoAdvanceEnabled || stepAgent !== baseSelection.agent,
      )
      drafts[step.id.toLowerCase()] = {
        agent: stepAgent,
        model: hasStepPref ? (step.model ?? '') : baseSelection.model,
        effort: hasStepPref ? (step.effort ?? '') : baseSelection.effort,
        roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? step.roleAddOns ?? []),
        hasExplicitAddOns: step.roleAddOns != null,
        skipVerifyBuild: step.skipVerifyBuild === true,
      }
    }
    return drafts
  }

  const openReview = (mode: 'enable' | 'reapprove') => {
    const initial = initialHandoffSelection({
      targetProject,
      fallbackProject: sourceProject,
      chat,
      savedAgent: plan.autoAdvanceAgent,
      savedModel: plan.autoAdvanceModel,
      savedEffort: plan.autoAdvanceEffort,
      hasSavedApproval: plan.autoAdvanceEnabled === true,
    })
    setSelection(initial)
    setStepDrafts(buildInitialDrafts(initial))
    setOpenChatAfterAuto(plan.autoAdvanceOpenChat === true)
    setLastAutoCommandID(null)
    setReviewMode(mode)
  }

  const updateAgent = (nextAgent: string) => {
    setSelection((current) => reconcileHandoffSelection({ ...current, agent: nextAgent }, targetProject, sourceProject, agentOptions))
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = {}
      for (const step of remainingSteps) {
        const key = step.id.toLowerCase()
        const draft = prev[key]
        if (!draft) continue
        const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
        const reconciled = reconcileHandoffSelection({ agent: nextAgent, model: draft.model, effort: draft.effort }, stepProject, sourceProject, agentOptions)
        next[key] = { ...draft, agent: reconciled.agent, model: reconciled.model, effort: reconciled.effort, userEditedModel: true }
      }
      return next
    })
  }
  const updateModel = (nextModel: string) => {
    setSelection((current) => reconcileHandoffSelection({ ...current, model: nextModel }, targetProject, sourceProject, agentOptions))
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = { ...prev }
      for (const step of remainingSteps) {
        const key = step.id.toLowerCase()
        const draft = prev[key] ?? { agent: reconciledSelection.agent, model: '', effort: '', roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []), hasExplicitAddOns: step.roleAddOns != null, skipVerifyBuild: step.skipVerifyBuild === true }
        const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
        const reconciled = reconcileHandoffSelection({ agent: reconciledSelection.agent, model: nextModel, effort: draft.effort }, stepProject, sourceProject, agentOptions)
        next[key] = { ...draft, agent: reconciled.agent, model: reconciled.model, effort: reconciled.effort, userEditedModel: true }
      }
      return next
    })
  }
  const updateEffort = (nextEffort: string) => {
    setSelection((current) => reconcileHandoffSelection({ ...current, effort: nextEffort }, targetProject, sourceProject, agentOptions))
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = { ...prev }
      for (const step of remainingSteps) {
        const key = step.id.toLowerCase()
        const draft = prev[key] ?? { agent: reconciledSelection.agent, model: '', effort: '', roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []), hasExplicitAddOns: step.roleAddOns != null, skipVerifyBuild: step.skipVerifyBuild === true }
        const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
        const reconciled = reconcileHandoffSelection({ agent: draft.agent, model: draft.model, effort: nextEffort }, stepProject, sourceProject, agentOptions)
        next[key] = { ...draft, effort: reconciled.effort, userEditedModel: true }
      }
      return next
    })
  }
  const applyAddOnToAll = (addOnID: string, enabled: boolean) => {
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = { ...prev }
      for (const step of remainingSteps) {
        const key = step.id.toLowerCase()
        const draft = prev[key] ?? { agent: (step.agent || reconciledSelection.agent).toLowerCase(), model: reconciledSelection.model, effort: reconciledSelection.effort, roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []), hasExplicitAddOns: true, skipVerifyBuild: step.skipVerifyBuild === true }
        next[key] = {
          ...draft,
          roleAddOns: toggleAddOnList(draft.roleAddOns, addOnID, enabled),
          hasExplicitAddOns: true,
        }
      }
      return next
    })
  }
  const applySkipVerifyBuildToAll = (skip: boolean) => {
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = { ...prev }
      for (const step of remainingSteps) {
        if (!step.supportsVerifyBuild) continue
        const key = step.id.toLowerCase()
        const draft = prev[key] ?? { agent: (step.agent || reconciledSelection.agent).toLowerCase(), model: reconciledSelection.model, effort: reconciledSelection.effort, roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []), hasExplicitAddOns: step.roleAddOns != null, skipVerifyBuild: skip }
        next[key] = { ...draft, skipVerifyBuild: skip }
      }
      return next
    })
  }

  const activeAutoSummary = useMemo(() => {
    if (!plan.autoAdvanceEnabled) return null
    const first = remainingSteps[0]
    const allSame = remainingSteps.length <= 1 || remainingSteps.every((step) =>
      (step.model ?? '') === (first?.model ?? '')
      && (step.effort ?? '') === (first?.effort ?? '')
      && (step.roleAddOns ?? []).join(',') === (first?.roleAddOns ?? []).join(','),
    )
    if (!allSame) return s('handoffPlanStepPerStepSummary')
    return formatHandoffModelSummary({
      agent: (plan.autoAdvanceAgent || reconciledSelection.agent).toLowerCase(),
      model: plan.autoAdvanceModel ?? '',
      effort: plan.autoAdvanceEffort ?? '',
      targetProject,
      fallbackProject: sourceProject,
    })
  }, [plan.autoAdvanceEnabled, plan.autoAdvanceAgent, plan.autoAdvanceModel, plan.autoAdvanceEffort, remainingSteps, reconciledSelection.agent, targetProject, sourceProject])

  const lastAutoCommand = lastAutoCommandID
    ? engine.getState().commands.find((item) => item.id === lastAutoCommandID)
    : undefined

  const countdown = plan.countdown ?? null

  const cancelled = plan.cancelled === true
  const closed = plan.closed === true
  const withdrawn = cancelled || closed
  const finished = plan.finished === true
  const operatorBlocked = plan.operatorBlocked === true

  const blocked = acting || engine.isBlocked(chatKey(device.id, chat.id))
  const base = { owner: engine.owner, device: device.id, project: chat.project }

  const runAction = (action: () => ReturnType<typeof commands.handoffPlanPause>, trackAutoCommand = false) => {
    if (blocked) return
    setActing(true)
    void engine.perform(action)
      .then((cmd) => {
        if (trackAutoCommand && cmd) setLastAutoCommandID(cmd.id)
      })
      .finally(() => setActing(false))
  }

  const pausePlan = () => {
    uiActions.record({ element: UIElementID.planPause, action: 'click', category: 'plan', project: chat.project, chat: chat.id, target: plan.id })
    runAction(() => commands.handoffPlanPause(base, chat.id, plan.id))
  }
  const disableAuto = () => {
    uiActions.record({ element: UIElementID.planAutoAdvanceToggle, action: 'toggle', category: 'plan', project: chat.project, chat: chat.id, target: plan.id, outcome: 'disable' })
    runAction(() => commands.handoffPlanAuto(base, chat.id, { planID: plan.id, action: 'disable' }), true)
  }
  const resumeAuto = () => {
    uiActions.record({ element: UIElementID.planAutoAdvanceToggle, action: 'toggle', category: 'plan', project: chat.project, chat: chat.id, target: plan.id, outcome: 'resume' })
    runAction(() => commands.handoffPlanAuto(base, chat.id, {
      planID: plan.id,
      action: 'resume',
      planDigest: plan.planImmutableDigest,
    }), true)
  }
  const hasReviewSelectionIssue = remainingSteps.some((step) => {
    const draft = stepDrafts[step.id.toLowerCase()]
    return Boolean(step.selectionIssue && !draft?.userEditedModel)
  })
  const confirmReview = () => {
    if (!reviewMode || operatorBlocked || hasReviewSelectionIssue || remainingSteps.length === 0) return
    const action = reviewMode
    setReviewMode(null)
    const stepSelections = remainingSteps.map((step) => {
      const draft = stepDrafts[step.id.toLowerCase()]
      const modelFields = handoffCommandModelFields({
        model: draft?.model ?? reconciledSelection.model,
        effort: draft?.effort ?? reconciledSelection.effort,
      })
      return {
        stepID: step.id,
        agent: draft?.agent ?? (step.agent || reconciledSelection.agent),
        ...modelFields,
        ...(draft?.hasExplicitAddOns ? { roleAddOns: canonicalRoleAddOns(draft.roleAddOns) } : {}),
        ...(step.supportsVerifyBuild ? { skipVerifyBuild: draft?.skipVerifyBuild ?? (step.skipVerifyBuild === true) } : {}),
      }
    })
    runAction(() => commands.handoffPlanAuto(base, chat.id, {
      planID: plan.id,
      action,
      planDigest: plan.planImmutableDigest,
      agent: reconciledSelection.agent,
      ...handoffCommandModelFields(reconciledSelection),
      stepSelections,
      openChat: openChatAfterAuto,
    }), true)
  }
  const updatePendingStepConfig = (
    step: RemoteHandoffPlanStep,
    patch: { model?: string; effort?: string; roleAddOns?: string[]; skipVerifyBuild?: boolean },
  ) => {
    const payload: Parameters<typeof commands.handoffPlanStepConfig>[2] = {
      planID: plan.id,
      stepID: step.id,
    }
    if (patch.model !== undefined) {
      if (patch.model === '') payload.useDefaultModel = true
      else payload.model = patch.model
    }
    if (patch.effort !== undefined) {
      if (patch.effort === '') payload.useDefaultEffort = true
      else payload.effort = patch.effort
    }
    if (patch.roleAddOns !== undefined) {
      payload.roleAddOns = canonicalRoleAddOns(patch.roleAddOns)
    }
    if (patch.skipVerifyBuild !== undefined) {
      payload.skipVerifyBuild = patch.skipVerifyBuild
    }
    runAction(() => commands.handoffPlanStepConfig(base, chat.id, payload))
  }
  const cancelPlan = () => {
    setConfirmCancel(false)
    uiActions.record({ element: UIElementID.planCancel, action: 'cancel', category: 'plan', friction: 'card_dismissed', project: chat.project, chat: chat.id, target: plan.id })
    runAction(() => commands.handoffPlanCancel(base, chat.id, plan.id))
  }
  const stageNext = (stepID: string) => {
    const step = plan.steps.find((item) => item.id === stepID)
    const isRetry = Boolean(plan.pausedReason || step?.status === 'failed')
    uiActions.record({
      element: isRetry ? UIElementID.planStepRetry : UIElementID.planStepLaunch,
      action: isRetry ? 'retry' : 'click',
      category: 'plan',
      friction: isRetry ? 'manual_plan_retry' : undefined,
      project: chat.project,
      chat: chat.id,
      target: `${plan.id}:${stepID}`,
    })
    runAction(() => commands.handoffPlanStageNext(base, chat.id, { planID: plan.id, stepID }))
  }

  const currentStep = finished ? plan.totalSteps : remainingSteps[0]?.position ?? Math.min(plan.completedCount + 1, plan.totalSteps)
  const activeStep = useMemo(() => (withdrawn || finished ? undefined : activePlanStep(plan.steps)), [plan.steps, withdrawn, finished])
  const expandableStepIDs = useMemo(() => plan.steps.filter(hasStepDetails).map((step) => step.id), [plan.steps])
  const allExpanded = expandableStepIDs.length > 0 && expandableStepIDs.every((id) => expandedSteps.has(id))
  const toggleStepExpanded = (stepID: string) => {
    setExpandedSteps((prev) => {
      const next = new Set(prev)
      if (next.has(stepID)) next.delete(stepID)
      else next.add(stepID)
      return next
    })
  }
  const toggleExpandAll = () => {
    setExpandedSteps(allExpanded ? new Set() : new Set(expandableStepIDs))
  }
  const autoActive = !withdrawn && !finished && plan.autoAdvanceEnabled === true
  const closeSheet = () => {
    setOpen(false)
    setConfirmCancel(false)
  }
  const resumeFromPill = () => {
    if (!plan.pausedRequiresReapproval) {
      resumeAuto()
      return
    }
    openReview('reapprove')
    setOpen(true)
  }

  return (
    <section className="dock-pill handoff-plan" aria-label={s('handoffPlanTitle')}>
      <span className="dock-pill-icon"><Icon name="document" size={16} /></span>
      <div className="dock-pill-text">
        <strong className="ellipsis" title={plan.title}>{plan.title}</strong>
        <div className="dock-pill-meta">
          {countdown ? <CountdownBadge countdown={countdown} /> : (
            <span className="handoff-plan-pill">
              {cancelled ? s('handoffPlanCancelled') : closed ? s('handoffPlanClosed') : t(`Шаг ${currentStep}/${plan.totalSteps}`, `Step ${currentStep}/${plan.totalSteps}`)}
            </span>
          )}
          {finished && !withdrawn && <span className="handoff-plan-pill good">{s('handoffPlanStatusDone')}</span>}
          {autoActive && (
            <span className={'handoff-plan-pill ' + (plan.pausedReason ? 'warn' : 'good')}>
              {plan.pausedReason ? s('handoffPlanPausedBadge') : s('handoffPlanAutoBadge')}
            </span>
          )}
          {!countdown && activeStep && (
            <span className="ellipsis handoff-plan-current-step" title={activeStep.title}>{activeStep.title}</span>
          )}
        </div>
      </div>
      <div className="dock-pill-actions">
        {(countdown || (autoActive && !plan.pausedReason)) && (
          <button type="button" className="button" disabled={blocked} onClick={pausePlan}>{s('handoffPlanPause')}</button>
        )}
        {!countdown && autoActive && plan.pausedReason && (plan.pausedRequiresReapproval || plan.pausedIsTransient) && (
          <button type="button" className="button primary" disabled={blocked || (plan.pausedRequiresReapproval === true && operatorBlocked)} onClick={resumeFromPill}>
            {s('handoffPlanResume')}
          </button>
        )}
        <button type="button" className="button" aria-haspopup="dialog" onClick={() => setOpen(true)}>{s('progressSteps')}</button>
      </div>
      {!open && lastAutoCommand?.status === 'rejected' && (
        <div className="status-line bad" role="alert">{s('handoffPlanAutoRejected')}</div>
      )}

      {open && (
        <SheetModal title={plan.title} subtitle={s('handoffPlanTitle')} className="handoff-plan-body" onClose={closeSheet}>
          {plan.documentPath && (
            <div className="handoff-plan-meta">
              {s('handoffPlanSpec')}: <code>{plan.documentPath}</code>
            </div>
          )}

          {countdown && <CountdownBanner countdown={countdown} disabled={blocked} onPause={pausePlan} />}

          {cancelled ? (
            <p className="handoff-plan-note muted">{s('handoffPlanCancelledNote')}</p>
          ) : closed ? (
            <p className="handoff-plan-note muted">{s('handoffPlanClosedNote')}</p>
          ) : !finished && remainingSteps.length > 0 && (
            <div className="handoff-plan-auto-box">
              <div className="handoff-plan-auto-row">
                <strong>{s('handoffPlanAutoToggle')}</strong>
                <div className="handoff-plan-auto-actions">
                  {!plan.autoAdvanceEnabled ? (
                    <button
                      type="button"
                      className="button small primary"
                      disabled={blocked || operatorBlocked}
                      onClick={() => openReview('enable')}
                    >
                      {s('handoffPlanAutoEnable')}
                    </button>
                  ) : (
                    <>
                      {!plan.pausedReason && (
                        <button type="button" className="button small" disabled={blocked} onClick={pausePlan}>
                          {s('handoffPlanPause')}
                        </button>
                      )}
                      <button type="button" className="button small" disabled={blocked} onClick={disableAuto}>
                        {s('handoffPlanAutoDisable')}
                      </button>
                    </>
                  )}
                </div>
              </div>

              {operatorBlocked && !plan.autoAdvanceEnabled && (
                <p className="handoff-plan-warn">{s('handoffPlanPauseOperatorBlocked')}</p>
              )}

              {plan.autoAdvanceEnabled && plan.pausedReason && (
                <div className="handoff-plan-paused">
                  <p className="handoff-plan-warn">{plan.pausedDetail || localizedPauseReason(plan.pausedReason)}</p>
                  {plan.pausedRequiresReapproval ? (
                    <button
                      type="button"
                      className="button small primary"
                      disabled={blocked || operatorBlocked}
                      onClick={() => openReview('reapprove')}
                    >
                      {s('handoffPlanAutoReapprove')}
                    </button>
                  ) : plan.pausedIsTransient ? (
                    <div className="handoff-plan-auto-actions">
                      <button type="button" className="button small primary" disabled={blocked} onClick={resumeAuto}>
                        {s('handoffPlanAutoResume')}
                      </button>
                      {plan.pausedReason === 'targetUnavailable' && (
                        <button
                          type="button"
                          className="button small"
                          disabled={blocked || operatorBlocked}
                          onClick={() => openReview('reapprove')}
                        >
                          {s('handoffPlanAutoChangeAndResume')}
                        </button>
                      )}
                    </div>
                  ) : null}
                </div>
              )}

              {lastAutoCommand?.status === 'rejected' && (
                <p className="status-line bad" role="alert">{s('handoffPlanAutoRejected')}</p>
              )}

              {plan.autoAdvanceEnabled && !plan.pausedReason && (
                <>
                  {activeAutoSummary && (
                    <p className="handoff-plan-note">
                      <strong>{s('model')}:</strong> {activeAutoSummary}
                    </p>
                  )}
                  <p className="handoff-plan-note muted">{s('handoffPlanAutoActiveHint')}</p>
                </>
              )}

              {reviewMode && (
                <div className="handoff-plan-review" role="region" aria-label={s('handoffPlanAutoReviewTitle')}>
                  <strong>
                    {reviewMode === 'reapprove' ? s('handoffPlanAutoReapproveTitle') : s('handoffPlanAutoReviewTitle')}
                  </strong>
                  <p className="handoff-plan-note muted">{s('handoffPlanAutoReviewHint')}</p>

                  <div className="handoff-plan-review-controls">
                    <ChoiceMenu
                      icon="cpu"
                      label={s('agent')}
                      options={agentOptions}
                      value={reconciledSelection.agent}
                      onChange={updateAgent}
                      disabled={blocked}
                      direction="up"
                    />
                    <ChoiceMenu
                      icon="sparkle"
                      label={s('model')}
                      options={modelOptions}
                      value={reconciledSelection.model}
                      onChange={updateModel}
                      disabled={blocked}
                      direction="up"
                    />
                    {effortOptions.length > 0 && (
                      <ChoiceMenu
                        icon="diamond"
                        label={s('reasoning')}
                        options={effortOptions}
                        value={reconciledSelection.effort}
                        onChange={updateEffort}
                        disabled={blocked}
                        direction="up"
                      />
                    )}
                    {HANDOFF_ADD_ONS.map((addOn) => {
                      const allChecked = remainingSteps.length > 0 && remainingSteps.every((step) =>
                        (stepDrafts[step.id.toLowerCase()]?.roleAddOns ?? step.effectiveRoleAddOns ?? []).includes(addOn.id),
                      )
                      return (
                        <label key={addOn.id} className="handoff-checkbox">
                          <input
                            type="checkbox"
                            checked={allChecked}
                            disabled={blocked}
                            onChange={(event) => applyAddOnToAll(addOn.id, event.target.checked)}
                          />
                          <span>{s(addOn.labelKey)}</span>
                        </label>
                      )
                    })}
                    {remainingSteps.some((step) => step.supportsVerifyBuild) && (
                      <label className="handoff-checkbox">
                        <input
                          type="checkbox"
                          checked={remainingSteps.filter((step) => step.supportsVerifyBuild).every((step) =>
                            stepDrafts[step.id.toLowerCase()]?.skipVerifyBuild ?? (step.skipVerifyBuild === true),
                          )}
                          disabled={blocked}
                          onChange={(event) => applySkipVerifyBuildToAll(event.target.checked)}
                        />
                        <span>{s('skipVerifyBuildAll')}</span>
                      </label>
                    )}
                    <label className="handoff-checkbox">
                      <input
                        type="checkbox"
                        checked={openChatAfterAuto}
                        disabled={blocked}
                        onChange={(event) => setOpenChatAfterAuto(event.target.checked)}
                      />
                      <span>{s('handoffPlanOpenChatAfterAuto')}</span>
                    </label>
                  </div>

                  <div className="handoff-plan-review-list">
                    {remainingSteps.map((step) => {
                      const stepKey = step.id.toLowerCase()
                      const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
                      const draft = stepDrafts[stepKey] ?? {
                        agent: (step.agent || reconciledSelection.agent).toLowerCase(),
                        model: reconciledSelection.model,
                        effort: reconciledSelection.effort,
                        roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []),
                        hasExplicitAddOns: step.roleAddOns != null,
                        skipVerifyBuild: step.skipVerifyBuild === true,
                      }
                      const stepAgentOptions = availableHandoffAgents(stepProject, sourceProject, draft.agent)
                      const stepAgentModels = modelsForHandoffAgent(stepProject, sourceProject, draft.agent)
                      const stepModelOptions = modelMenuOptions(stepProject, stepAgentModels)
                      const stepEffortInfo = effortsForHandoffModel(stepProject, stepAgentModels, draft.model)
                      const stepEffortOptions = effortMenuOptions(stepEffortInfo.efforts, stepEffortInfo.defaultEffort)
                      const stepModelSummary = formatHandoffModelSummary({
                        agent: draft.agent,
                        model: draft.model,
                        effort: draft.effort,
                        targetProject: stepProject,
                        fallbackProject: sourceProject,
                      })
                      const activeStepIssue = !draft.userEditedModel && step.selectionIssue ? step.selectionIssue : null
                      return (
                        <div key={step.id} className="handoff-plan-review-step">
                          <div className="handoff-plan-step-head">
                            <strong>{step.position}. {step.title}</strong>
                            {step.useWorktree && <span className="handoff-plan-pill">worktree</span>}
                          </div>
                          <div className="handoff-plan-step-meta">
                            <span>{step.targetProjectName}</span>
                            <span>· {stepModelSummary}</span>
                            {step.effectiveRoleName && (
                              <span className={step.isOperatorRole ? 'handoff-plan-warn' : undefined}>
                                · {step.effectiveRoleName}
                              </span>
                            )}
                          </div>
                          <div className="handoff-plan-review-controls">
                            <ChoiceMenu
                              icon="cpu"
                              label={s('agent')}
                              options={stepAgentOptions}
                              value={draft.agent}
                              onChange={(nextAgent) => {
                                const reconciled = reconcileHandoffSelection({ agent: nextAgent, model: draft.model, effort: draft.effort }, stepProject, sourceProject, stepAgentOptions)
                                setStepDrafts((prev) => ({
                                  ...prev,
                                  [stepKey]: { ...draft, agent: reconciled.agent, model: reconciled.model, effort: reconciled.effort, userEditedModel: true },
                                }))
                              }}
                              disabled={blocked}
                              direction="up"
                            />
                            <ChoiceMenu
                              icon="sparkle"
                              label={s('model')}
                              options={stepModelOptions}
                              value={draft.model}
                              onChange={(nextModel) => {
                                const reconciled = reconcileHandoffSelection({ agent: draft.agent, model: nextModel, effort: draft.effort }, stepProject, sourceProject, stepAgentOptions)
                                setStepDrafts((prev) => ({
                                  ...prev,
                                  [stepKey]: { ...draft, model: reconciled.model, effort: reconciled.effort, userEditedModel: true },
                                }))
                              }}
                              disabled={blocked}
                              direction="up"
                            />
                            {stepEffortOptions.length > 0 && (
                              <ChoiceMenu
                                icon="diamond"
                                label={s('reasoning')}
                                options={stepEffortOptions}
                                value={draft.effort}
                                onChange={(nextEffort) => {
                                  setStepDrafts((prev) => ({
                                    ...prev,
                                    [stepKey]: { ...draft, effort: nextEffort, userEditedModel: true },
                                  }))
                                }}
                                disabled={blocked}
                                direction="up"
                              />
                            )}
                            {HANDOFF_ADD_ONS.map((addOn) => (
                              <label key={addOn.id} className="handoff-checkbox">
                                <input
                                  type="checkbox"
                                  checked={draft.roleAddOns.includes(addOn.id)}
                                  disabled={blocked}
                                  onChange={(event) => {
                                    setStepDrafts((prev) => ({
                                      ...prev,
                                      [stepKey]: {
                                        ...draft,
                                        roleAddOns: toggleAddOnList(draft.roleAddOns, addOn.id, event.target.checked),
                                        hasExplicitAddOns: true,
                                      },
                                    }))
                                  }}
                                />
                                <span>{s(addOn.labelKey)}</span>
                              </label>
                            ))}
                            {step.supportsVerifyBuild && (
                              <label className="handoff-checkbox">
                                <input
                                  type="checkbox"
                                  checked={draft.skipVerifyBuild}
                                  disabled={blocked}
                                  onChange={(event) => {
                                    setStepDrafts((prev) => ({
                                      ...prev,
                                      [stepKey]: { ...draft, skipVerifyBuild: event.target.checked },
                                    }))
                                  }}
                                />
                                <span>{s('skipVerifyBuild')}</span>
                              </label>
                            )}
                          </div>
                          {activeStepIssue && (
                            <p className="handoff-plan-warn">{handoffSelectionIssueText(activeStepIssue)}</p>
                          )}
                          <pre className="handoff-plan-review-prompt">{step.prompt}</pre>
                          {step.acceptanceCriteria && (
                            <div className="handoff-plan-step-meta">
                              {s('handoffPlanCriteria')}: {step.acceptanceCriteria}
                            </div>
                          )}
                        </div>
                      )
                    })}
                  </div>

                  <div className="handoff-plan-auto-actions">
                    <button type="button" className="button small" onClick={() => setReviewMode(null)}>
                      {s('handoffPlanCancelBack')}
                    </button>
                    <button
                      type="button"
                      className="button small primary"
                      disabled={blocked || operatorBlocked || hasReviewSelectionIssue || remainingSteps.length === 0}
                      onClick={confirmReview}
                    >
                      {reviewMode === 'reapprove' ? s('handoffPlanAutoReapprove') : s('handoffPlanAutoEnable')}
                    </button>
                  </div>
                </div>
              )}
            </div>
          )}

          <div className="handoff-plan-steps-header">
            <div className="handoff-plan-steps-title">
              <strong>{s('handoffPlanStepsHeading')}</strong>
              <span className="muted">
                {t(`${plan.completedCount} из ${plan.totalSteps} готово`, `${plan.completedCount} of ${plan.totalSteps} done`)}
              </span>
            </div>
            {expandableStepIDs.length > 0 && (
              <button type="button" className="button small handoff-plan-expand-all" onClick={toggleExpandAll}>
                {allExpanded ? s('handoffPlanCollapseAll') : s('handoffPlanExpandAll')}
              </button>
            )}
          </div>

          <div className="handoff-plan-steps">
            {plan.steps.map((step) => {
              const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
              const stepAgent = (step.agent || plan.autoAdvanceAgent || reconciledSelection.agent).toLowerCase()
              const stepModels = modelsForHandoffAgent(stepProject, sourceProject, stepAgent)
              const stepModelOpts = modelMenuOptions(stepProject, stepModels)
              const stepModelValue = step.model ?? ''
              const stepEffortInfo = effortsForHandoffModel(stepProject, stepModels, stepModelValue)
              const stepEffortOpts = effortMenuOptions(stepEffortInfo.efforts, stepEffortInfo.defaultEffort)
              const stepEffortValue = step.effort ?? ''
              const stepEffectiveAddOns = canonicalRoleAddOns(step.effectiveRoleAddOns ?? step.roleAddOns ?? [])
              const editablePending = !withdrawn && step.status === 'pending'
              const stepHasDetails = hasStepDetails(step)
              const expanded = stepHasDetails && expandedSteps.has(step.id)
              const detailsID = `handoff-step-details-${plan.id}-${step.id}`
              const isCurrent = activeStep?.id === step.id
              return (
                <div key={step.id} className={'handoff-plan-step status-' + step.status + (isCurrent ? ' current' : '') + (expanded ? ' expanded' : '')}>
                  {stepHasDetails ? (
                    <button
                      type="button"
                      className="handoff-plan-step-head handoff-plan-step-toggle"
                      aria-expanded={expanded}
                      aria-controls={detailsID}
                      onClick={() => toggleStepExpanded(step.id)}
                    >
                      <span className="handoff-plan-step-title">
                        <Icon name="chevronRight" size={13} className={'handoff-plan-step-chevron' + (expanded ? ' chevron-down' : '')} />
                        <strong>{step.position}. {step.title}</strong>
                      </span>
                      <span className={'handoff-plan-step-status' + (isNotDone(step) ? ' not-done' : '')}>{localizedStepStatus(step)}</span>
                    </button>
                  ) : (
                    <div className="handoff-plan-step-head">
                      <strong>{step.position}. {step.title}</strong>
                      <span className={'handoff-plan-step-status' + (isNotDone(step) ? ' not-done' : '')}>{localizedStepStatus(step)}</span>
                    </div>
                  )}
                  <div className="handoff-plan-step-meta">
                    <span>{step.targetProjectName}</span>
                    {step.useWorktree && <span className="handoff-plan-pill">worktree</span>}
                    {step.effectiveRoleName && (
                      <span className={step.isOperatorRole ? 'handoff-plan-warn' : undefined}>
                        · {step.effectiveRoleName}
                      </span>
                    )}
                    {!editablePending && (step.model || step.effort) && (
                      <span>
                        · {formatHandoffModelSummary({
                          agent: stepAgent,
                          model: stepModelValue,
                          effort: stepEffortValue,
                          targetProject: stepProject,
                          fallbackProject: sourceProject,
                        })}
                      </span>
                    )}
                    {!editablePending && stepEffectiveAddOns.map((id) => {
                      const entry = HANDOFF_ADD_ONS.find((item) => item.id === id)
                      return entry ? <span key={id} className="handoff-plan-pill">{s(entry.labelKey)}</span> : null
                    })}
                    {!editablePending && step.skipVerifyBuild && (
                      <span className="handoff-plan-pill">{s('skipVerifyBuild')}</span>
                    )}
                    {step.commitSHA && <code>{step.commitSHA}</code>}
                  </div>
                  {step.selectionIssue && (
                    <p className="handoff-plan-warn">{handoffSelectionIssueText(step.selectionIssue)}</p>
                  )}
                  {step.summary && <p className="handoff-plan-step-summary">{step.summary}</p>}
                  {expanded && (
                    <div id={detailsID} className="handoff-plan-step-details">
                      {step.prompt.trim() && (
                        <div className="handoff-plan-detail-block">
                          <div className="handoff-plan-detail-label">{s('handoffPlanStepPrompt')}</div>
                          <pre className="handoff-plan-step-prompt">{step.prompt}</pre>
                        </div>
                      )}
                      {step.acceptanceCriteria?.trim() && (
                        <div className="handoff-plan-detail-block">
                          <div className="handoff-plan-detail-label">{s('handoffPlanCriteria')}</div>
                          <pre className="handoff-plan-step-criteria">{step.acceptanceCriteria}</pre>
                        </div>
                      )}
                    </div>
                  )}
                  {editablePending && (
                    <div className="handoff-plan-review-controls">
                      <ChoiceMenu
                        icon="sparkle"
                        label={s('model')}
                        options={stepModelOpts}
                        value={stepModelValue}
                        onChange={(nextModel) => updatePendingStepConfig(step, { model: nextModel })}
                        disabled={blocked}
                        direction="up"
                      />
                      {stepEffortOpts.length > 0 && (
                        <ChoiceMenu
                          icon="diamond"
                          label={s('reasoning')}
                          options={stepEffortOpts}
                          value={stepEffortValue}
                          onChange={(nextEffort) => updatePendingStepConfig(step, { effort: nextEffort })}
                          disabled={blocked}
                          direction="up"
                        />
                      )}
                      {HANDOFF_ADD_ONS.map((addOn) => (
                        <label key={addOn.id} className="handoff-checkbox">
                          <input
                            type="checkbox"
                            checked={stepEffectiveAddOns.includes(addOn.id)}
                            disabled={blocked}
                            onChange={(event) => updatePendingStepConfig(step, {
                              roleAddOns: toggleAddOnList(stepEffectiveAddOns, addOn.id, event.target.checked),
                            })}
                          />
                          <span>{s(addOn.labelKey)}</span>
                        </label>
                      ))}
                      {step.supportsVerifyBuild && (
                        <label className="handoff-checkbox">
                          <input
                            type="checkbox"
                            checked={step.skipVerifyBuild === true}
                            disabled={blocked}
                            onChange={(event) => updatePendingStepConfig(step, {
                              skipVerifyBuild: event.target.checked,
                            })}
                          />
                          <span>{s('skipVerifyBuild')}</span>
                        </label>
                      )}
                    </div>
                  )}
                  {step.canStageNext && !withdrawn && (
                    <div className="handoff-plan-step-actions">
                      <button
                        type="button"
                        className="button small"
                        disabled={blocked}
                        onClick={() => stageNext(step.id)}
                      >
                        {t(`Подготовить шаг ${step.position + 1}`, `Stage step ${step.position + 1}`)}
                      </button>
                    </div>
                  )}
                </div>
              )
            })}
          </div>

          {!withdrawn && !finished && (
            <div className="handoff-plan-footer">
              {confirmCancel ? (
                <div className="handoff-plan-auto-actions">
                  <button type="button" className="button small" onClick={() => setConfirmCancel(false)}>
                    {s('handoffPlanCancelBack')}
                  </button>
                  <button type="button" className="button small danger" disabled={blocked} onClick={cancelPlan}>
                    {s('handoffPlanCancelConfirm')}
                  </button>
                </div>
              ) : (
                <button type="button" className="button small" disabled={blocked} onClick={() => setConfirmCancel(true)}>
                  {s('handoffPlanCancel')}
                </button>
              )}
            </div>
          )}
        </SheetModal>
      )}
    </section>
  )
})
