import { useState } from 'react'
import { assistantInvestigationBudget, assistantLiveBudget, assistantShadowProgress, s, showMoreLabel, type StringKey } from '../i18n/strings'
import { assistantDecisionPrefix, commands, setAssistantModePrefix } from '../protocol/commands'
import { assistantModeTarget } from '../protocol/directTransport'
import { findProject } from '../protocol/snapshot'
import type { RemoteAssistantBriefingDecisionItem, RemoteAssistantStatus } from '../protocol/types'
import type { BriefingHost, Confirmation } from './AssistantBriefing'
import { ExpandButton } from './OverviewCards'

const modeTexts = new Map<string, StringKey>([['off', 'assistantModeOff'], ['shadow', 'assistantModeShadow'], ['live', 'assistantModeLive']])
/** A newer Mac can send a mode that this page does not know. */
export function assistantModeText(mode: string): string {
  const key = modeTexts.get(mode)
  return key ? s(key) : mode
}

/** The higher modes that the user can turn on now. Each needs the confirmation of the Mac. */
export function assistantEscalations(status: RemoteAssistantStatus): { label: StringKey; target: string }[] {
  if (status.mode !== 'off' && status.mode !== 'shadow') return []
  const live = status.shadowEvaluatedCount >= status.shadowRecommendedTarget ? { label: 'assistantEnableLive' as const, target: assistantModeTarget('live') }
    : status.canEnableEarlyLive ? { label: 'assistantEnableEarlyLive' as const, target: assistantModeTarget('live', true) } : null
  return [...(status.mode === 'off' ? [{ label: 'assistantStartShadow' as const, target: assistantModeTarget('shadow') }] : []), ...(live ? [live] : [])]
}

const ratings: { feedback: string; label: StringKey }[] = [
  { feedback: 'approved', label: 'shadowRateCorrect' }, { feedback: 'rejected', label: 'shadowRateWrong' }, { feedback: 'needs_plan', label: 'shadowRateNeedsPlan' },
]
const actionTexts = new Map<string, StringKey>([
  ['record_briefing', 'assistantActionBriefing'], ['make_reversible_decision_and_enqueue', 'assistantActionDecide'], ['dispatch_bounded_fix', 'assistantActionFix'],
  ['update_backlog_metadata', 'assistantActionBacklog'], ['reply_idle_question', 'assistantActionReply'],
  ['propose_refactor_plan_for_signoff', 'assistantActionPlan'], ['defer_or_escalate', 'assistantActionEscalate'],
])
const pageSize = 8

/** The mode of the assistant above its briefing: what it used, how to turn it off at once, and the judging of its shadow decisions. */
export function ShadowReviewBar({ status, items, host, onConfirm }: {
  status: RemoteAssistantStatus
  items: RemoteAssistantBriefingDecisionItem[]
  host: BriefingHost
  onConfirm: (next: Confirmation) => void
}) {
  const [open, setOpen] = useState(false)
  const [limit, setLimit] = useState(pageSize)
  const { mode, budget } = status, isShadow = mode === 'shadow', isOff = mode === 'off'
  // The mode belongs to the whole app; the command only needs a shared project to travel with.
  const owner = host.projectID ?? host.device.snapshot.projects[0]?.id
  const chat = owner ? setAssistantModePrefix + owner.toLowerCase() : ''
  const progress = host.isSubmitted(chat) ? 'idle' : host.progressOf(chat)
  return (
    <section className={'shadow-review' + (isOff || isShadow ? '' : ' live')} aria-label={s('assistantTitle')}>
      <div className="shadow-review-bar">
        <p className="shadow-review-status">
          <strong>{isShadow ? assistantShadowProgress(status) : `${s('assistantTitle')}: ${assistantModeText(mode)}`}</strong>
          {!isOff && <span>{isShadow ? assistantInvestigationBudget(budget) : assistantLiveBudget(budget)}</span>}
          {!isOff && !isShadow && <span>{s(status.rampRaised ? 'assistantRampRaised' : 'assistantRampInitial')}</span>}
        </p>
        <div className="attention-card-actions">
          {isShadow && <ExpandButton open={open} label="shadowExpand" onToggle={() => setOpen(!open)} />}
          {assistantEscalations(status).map(({ label, target }) => (
            <button key={target} type="button" className="button small" disabled={!host.online} onClick={() => onConfirm({ action: 'set_assistant_mode', target, title: s(label) })}>{s(label)}</button>
          ))}
          {!isOff && (
            <button type="button" className="button small danger" disabled={!host.online || progress === 'busy' || !owner}
              onClick={() => owner && host.perform((base) => commands.setAssistantMode(base, 'off'), owner)}>{s(isShadow ? 'assistantTurnOffShort' : 'assistantTurnOff')}</button>
          )}
          {progress === 'busy' && <span className="attention-card-detail">{s('cardSending')}</span>}
          {progress === 'failed' && <span className="attention-error">{s('briefingActionFailed')}</span>}
        </div>
        {host.delivery(chat)}
      </div>
      {isShadow && open && (items.length > 0 ? (
        <>
          <ul className="shadow-review-items">{items.slice(0, limit).map((item) => <ShadowItem key={item.id} item={item} host={host} />)}</ul>
          {items.length > limit && <button type="button" className="button small briefing-more" onClick={() => setLimit(limit + pageSize)}>{showMoreLabel(Math.min(pageSize, items.length - limit))}</button>}
        </>
      ) : <p className="attention-card-detail">{s('shadowNothingToRate')}</p>)}
    </section>
  )
}

/** One decision that the assistant would have made, and what the user thinks of it. */
function ShadowItem({ item, host }: { item: RemoteAssistantBriefingDecisionItem; host: BriefingHost }) {
  const [open, setOpen] = useState(false)
  const [reason, setReason] = useState(item.overrideReason ?? '')
  const { decisionID } = item, owner = findProject(host.device, item.projectID)?.id
  const chat = assistantDecisionPrefix + (decisionID ?? '').toLowerCase()
  const progress = host.isSubmitted(chat) ? 'idle' : host.progressOf(chat)
  const action = actionTexts.get(item.action)
  return (
    <li aria-label={item.title}>
      <div className="item-head">
        <span className="item-chip plain">{action ? s(action) : item.action}</span>
        <span className="item-source ellipsis">{item.projectName}</span>
      </div>
      <h3 className="item-title">{item.title}</h3>
      {item.rationale && <ExpandButton open={open} label="shadowRationale" onToggle={() => setOpen(!open)} />}
      {open && item.rationale && <p className="expanded-detail">{item.rationale}</p>}
      {decisionID && owner && (
        <>
          <input className="overview-card-input" value={reason} maxLength={2_000} placeholder={s('shadowReason')} aria-label={s('shadowReason')} onChange={(event) => setReason(event.target.value)} />
          <div className="attention-card-actions">
            {ratings.map(({ feedback, label }) => (
              <button key={feedback} type="button" className="button small" aria-pressed={item.userFeedback === feedback} disabled={!host.online || progress === 'busy' || host.isBlocked(chat)}
                onClick={() => host.perform((base) => commands.assistantDecisionFeedback(base, decisionID, feedback, reason.trim() || undefined), owner)}>{s(label)}</button>
            ))}
            {progress === 'busy' && <span className="attention-card-detail">{s('cardSending')}</span>}
            {progress === 'failed' && <span className="attention-error">{s('briefingActionFailed')}</span>}
          </div>
          {host.delivery(chat)}
        </>
      )}
    </li>
  )
}
