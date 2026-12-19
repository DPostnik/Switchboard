import { useMemo, useState } from 'react'
import { t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { commands } from '../protocol/commands'
import {
  availableHandoffAgents,
  effortMenuOptions,
  effortsForHandoffModel,
  formatHandoffModelSummary,
  handoffCommandModelFields,
  initialHandoffSelection,
  modelMenuOptions,
  modelsForHandoffAgent,
  reconcileHandoffSelection,
  type HandoffModelSelection,
} from '../protocol/handoffModelSelection'
import { chatKey } from '../protocol/receipts'
import { findProject } from '../protocol/snapshot'
import type { RemoteChat, RemoteDevice, RemoteHandoffPlan, RemoteHandoffPlanStep } from '../protocol/types'
import { ChoiceMenu } from './ComposerMenus'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { useNow } from './useNow'

interface Props {
  engine: EngineLike
  device: RemoteDevice
  chat: RemoteChat
  plan: RemoteHandoffPlan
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
}

function localizedPauseReason(reason: string): string {
  const key = pauseReasonKeys[reason]
  return key ? s(key) : reason
}

function localizedStepStatus(status: string): string {
  switch (status) {
    case 'completed': return s('handoffPlanStatusDone')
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

/** Multi-step `/handoff-plan` tracker synced from the Mac with auto-advance review, 5s countdown, and controls. */
export function HandoffPlanCard({ engine, device, chat, plan }: Props) {
  const [open, setOpen] = useState(Boolean(!plan.finished && (plan.countdown || plan.pausedReason)))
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

  const openReview = (mode: 'enable' | 'reapprove') => {
    setSelection(initialHandoffSelection({
      targetProject,
      fallbackProject: sourceProject,
      chat,
      savedAgent: plan.autoAdvanceAgent,
      savedModel: plan.autoAdvanceModel,
      savedEffort: plan.autoAdvanceEffort,
      hasSavedApproval: plan.autoAdvanceEnabled === true,
    }))
    setOpenChatAfterAuto(plan.autoAdvanceOpenChat === true)
    setLastAutoCommandID(null)
    setReviewMode(mode)
  }

  const updateAgent = (nextAgent: string) => {
    setSelection((current) => reconcileHandoffSelection({ ...current, agent: nextAgent }, targetProject, sourceProject, agentOptions))
  }
  const updateModel = (nextModel: string) => {
    setSelection((current) => reconcileHandoffSelection({ ...current, model: nextModel }, targetProject, sourceProject, agentOptions))
  }
  const updateEffort = (nextEffort: string) => {
    setSelection((current) => reconcileHandoffSelection({ ...current, effort: nextEffort }, targetProject, sourceProject, agentOptions))
  }

  const activeAutoSummary = useMemo(() => {
    if (!plan.autoAdvanceEnabled) return null
    return formatHandoffModelSummary({
      agent: (plan.autoAdvanceAgent || reconciledSelection.agent).toLowerCase(),
      model: plan.autoAdvanceModel ?? '',
      effort: plan.autoAdvanceEffort ?? '',
      targetProject,
      fallbackProject: sourceProject,
    })
  }, [plan.autoAdvanceEnabled, plan.autoAdvanceAgent, plan.autoAdvanceModel, plan.autoAdvanceEffort, reconciledSelection.agent, targetProject, sourceProject])

  const lastAutoCommand = lastAutoCommandID
    ? engine.getState().commands.find((item) => item.id === lastAutoCommandID)
    : undefined

  const countdown = plan.countdown ?? null
  const now = useNow(500, countdown !== null)
  const countdownRemaining = (() => {
    if (!countdown) return null
    const fireMs = Date.parse(countdown.fireAt)
    if (Number.isFinite(fireMs)) {
      return Math.max(1, Math.ceil((fireMs - now) / 1000))
    }
    return Math.max(1, countdown.remainingSeconds)
  })()

  const cancelled = plan.cancelled === true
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

  const pausePlan = () => runAction(() => commands.handoffPlanPause(base, chat.id, plan.id))
  const disableAuto = () => runAction(() => commands.handoffPlanAuto(base, chat.id, { planID: plan.id, action: 'disable' }), true)
  const resumeAuto = () => runAction(() => commands.handoffPlanAuto(base, chat.id, {
    planID: plan.id,
    action: 'resume',
    planDigest: plan.planImmutableDigest,
  }), true)
  const confirmReview = () => {
    if (!reviewMode || operatorBlocked || remainingSteps.length === 0) return
    const action = reviewMode
    setReviewMode(null)
    runAction(() => commands.handoffPlanAuto(base, chat.id, {
      planID: plan.id,
      action,
      planDigest: plan.planImmutableDigest,
      agent: reconciledSelection.agent,
      ...handoffCommandModelFields(reconciledSelection),
      openChat: openChatAfterAuto,
    }), true)
  }
  const cancelPlan = () => {
    setConfirmCancel(false)
    runAction(() => commands.handoffPlanCancel(base, chat.id, plan.id))
  }
  const stageNext = (stepID: string) => {
    runAction(() => commands.handoffPlanStageNext(base, chat.id, { planID: plan.id, stepID }))
  }

  return (
    <section className={'handoff-plan' + (open ? ' open' : '')} aria-label={s('handoffPlanTitle')}>
      <div className="handoff-plan-head">
        <button
          type="button"
          className="handoff-plan-toggle"
          aria-expanded={open}
          onClick={() => setOpen((value) => !value)}
        >
          <span className="handoff-plan-title ellipsis">{plan.title}</span>
          <span className="handoff-plan-pill">
            {cancelled ? s('handoffPlanCancelled') : `${plan.completedCount}/${plan.totalSteps}`}
          </span>
          {!cancelled && !finished && plan.autoAdvanceEnabled && (
            <span className={'handoff-plan-pill ' + (plan.pausedReason ? 'warn' : 'good')}>
              {plan.pausedReason ? s('handoffPlanPausedBadge') : s('handoffPlanAutoBadge')}
            </span>
          )}
          <Icon name="chevronRight" size={14} className={'handoff-plan-chevron' + (open ? ' open' : '')} />
        </button>

        {countdown && countdownRemaining != null && (
          <div className="handoff-plan-head-countdown" role="status">
            <span>
              {t(
                `Шаг ${countdown.nextStepPosition} через ${countdownRemaining} с`,
                `Step ${countdown.nextStepPosition} in ${countdownRemaining}s`,
              )}
            </span>
            <button type="button" className="button small" disabled={blocked} onClick={pausePlan}>
              {s('handoffPlanPause')}
            </button>
          </div>
        )}
      </div>

      {open && (
        <div className="handoff-plan-body">
          {plan.documentPath && (
            <div className="handoff-plan-meta">
              {s('handoffPlanSpec')}: <code>{plan.documentPath}</code>
            </div>
          )}

          {countdown && countdownRemaining != null && (
            <div className="handoff-countdown-banner" role="status">
              <div className="handoff-countdown-copy">
                <strong>
                  {t(
                    `Автозапуск шага ${countdown.nextStepPosition}/${countdown.totalSteps} через ${countdownRemaining} с`,
                    `Auto-launching step ${countdown.nextStepPosition}/${countdown.totalSteps} in ${countdownRemaining}s`,
                  )}
                </strong>
                <span>{countdown.targetProjectName} · {countdown.nextStepTitle}</span>
                {countdown.summary && <span className="muted">{countdown.summary}</span>}
                {countdown.nextStepNotes && <span className="muted">{countdown.nextStepNotes}</span>}
              </div>
              <button type="button" className="button small" disabled={blocked} onClick={pausePlan}>
                {s('handoffPlanPause')}
              </button>
            </div>
          )}

          {cancelled ? (
            <p className="handoff-plan-note muted">{s('handoffPlanCancelledNote')}</p>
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
                  <p className="handoff-plan-warn">{localizedPauseReason(plan.pausedReason)}</p>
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
                      const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
                      const stepModelSummary = formatHandoffModelSummary({
                        agent: reconciledSelection.agent,
                        model: reconciledSelection.model,
                        effort: reconciledSelection.effort,
                        targetProject: stepProject,
                        fallbackProject: sourceProject,
                      })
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
                      disabled={blocked || operatorBlocked || remainingSteps.length === 0}
                      onClick={confirmReview}
                    >
                      {reviewMode === 'reapprove' ? s('handoffPlanAutoReapprove') : s('handoffPlanAutoEnable')}
                    </button>
                  </div>
                </div>
              )}
            </div>
          )}

          <div className="handoff-plan-steps">
            {plan.steps.map((step) => (
              <div key={step.id} className={'handoff-plan-step status-' + step.status}>
                <div className="handoff-plan-step-head">
                  <strong>{step.position}. {step.title}</strong>
                  <span className="handoff-plan-step-status">{localizedStepStatus(step.status)}</span>
                </div>
                <div className="handoff-plan-step-meta">
                  <span>{step.targetProjectName}</span>
                  {step.useWorktree && <span className="handoff-plan-pill">worktree</span>}
                  {step.commitSHA && <code>{step.commitSHA}</code>}
                </div>
                {step.summary && <p className="handoff-plan-step-summary">{step.summary}</p>}
                {step.canStageNext && !cancelled && (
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
            ))}
          </div>

          {!cancelled && !finished && (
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
        </div>
      )}
    </section>
  )
}
