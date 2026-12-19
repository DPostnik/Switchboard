import { useMemo, useState } from 'react'
import { t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { commands } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import { agentTitle, findProject, newChatModels } from '../protocol/snapshot'
import type { RemoteChat, RemoteDevice, RemoteHandoffPlan, RemoteHandoffPlanStep } from '../protocol/types'
import { ChoiceMenu, type ChoiceOption } from './ComposerMenus'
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

function availableAgents(device: RemoteDevice, chat: RemoteChat, preferred: string | null | undefined): ChoiceOption[] {
  const seen = new Set<string>()
  const ids: string[] = []
  const project = findProject(device, chat.project)
  for (const model of newChatModels(project)) {
    const tag = (model.agent || 'codex').toLowerCase()
    if (!seen.has(tag)) {
      seen.add(tag)
      ids.push(tag)
    }
  }
  const preferredTag = preferred?.toLowerCase()
  if (preferredTag && !seen.has(preferredTag)) {
    seen.add(preferredTag)
    ids.unshift(preferredTag)
  }
  if (ids.length === 0) ids.push('codex')
  return ids.map((id) => ({ id, label: agentTitle({ agent: id }) }))
}

/** Multi-step `/handoff-plan` tracker synced from the Mac with auto-advance review, 5s countdown, and controls. */
export function HandoffPlanCard({ engine, device, chat, plan }: Props) {
  const [open, setOpen] = useState(Boolean(!plan.finished && (plan.countdown || plan.pausedReason)))
  const [reviewMode, setReviewMode] = useState<'enable' | 'reapprove' | null>(null)
  const [confirmCancel, setConfirmCancel] = useState(false)
  const [acting, setActing] = useState(false)

  const agentOptions = useMemo(
    () => availableAgents(device, chat, plan.autoAdvanceAgent),
    [device, chat, plan.autoAdvanceAgent],
  )
  const [selectedAgent, setSelectedAgent] = useState(() => (plan.autoAdvanceAgent || agentOptions[0]?.id || 'codex').toLowerCase())
  const [openChatAfterAuto, setOpenChatAfterAuto] = useState(plan.autoAdvanceOpenChat === true)

  const activeAgent = agentOptions.some((item) => item.id === selectedAgent) ? selectedAgent : agentOptions[0]?.id ?? 'codex'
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
  const remainingSteps = useMemo<RemoteHandoffPlanStep[]>(
    () => plan.steps.filter((step) => step.status !== 'completed' && step.status !== 'skipped' && step.status !== 'cancelled'),
    [plan.steps],
  )

  const blocked = acting || engine.isBlocked(chatKey(device.id, chat.id))
  const base = { owner: engine.owner, device: device.id, project: chat.project }

  const runAction = (action: () => ReturnType<typeof commands.handoffPlanPause>) => {
    if (blocked) return
    setActing(true)
    void engine.perform(action).finally(() => setActing(false))
  }

  const pausePlan = () => runAction(() => commands.handoffPlanPause(base, chat.id, plan.id))
  const disableAuto = () => runAction(() => commands.handoffPlanAuto(base, chat.id, { planID: plan.id, action: 'disable' }))
  const resumeAuto = () => runAction(() => commands.handoffPlanAuto(base, chat.id, {
    planID: plan.id,
    action: 'resume',
    planDigest: plan.planImmutableDigest,
  }))
  const confirmReview = () => {
    if (!reviewMode || operatorBlocked || remainingSteps.length === 0) return
    const action = reviewMode
    setReviewMode(null)
    runAction(() => commands.handoffPlanAuto(base, chat.id, {
      planID: plan.id,
      action,
      planDigest: plan.planImmutableDigest,
      agent: activeAgent,
      openChat: openChatAfterAuto,
    }))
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
                      onClick={() => setReviewMode('enable')}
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
                      onClick={() => setReviewMode('reapprove')}
                    >
                      {s('handoffPlanAutoReapprove')}
                    </button>
                  ) : plan.pausedIsTransient ? (
                    <button type="button" className="button small primary" disabled={blocked} onClick={resumeAuto}>
                      {s('handoffPlanAutoResume')}
                    </button>
                  ) : null}
                </div>
              )}

              {plan.autoAdvanceEnabled && !plan.pausedReason && (
                <p className="handoff-plan-note muted">{s('handoffPlanAutoActiveHint')}</p>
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
                      value={activeAgent}
                      onChange={setSelectedAgent}
                      disabled={blocked}
                      direction="up"
                    />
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
                    {remainingSteps.map((step) => (
                      <div key={step.id} className="handoff-plan-review-step">
                        <div className="handoff-plan-step-head">
                          <strong>{step.position}. {step.title}</strong>
                          {step.useWorktree && <span className="handoff-plan-pill">worktree</span>}
                        </div>
                        <div className="handoff-plan-step-meta">
                          <span>{step.targetProjectName}</span>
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
                    ))}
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
