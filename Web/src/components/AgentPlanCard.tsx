import { memo, useState } from 'react'
import { agentPlanProgress, s, type StringKey } from '../i18n/strings'
import type { RemoteChatPlan } from '../protocol/types'
import { Icon, type IconName } from './Icon'

type StepStatus = 'pending' | 'in_progress' | 'completed' | 'skipped' | 'failed'

const statuses: Record<StepStatus, { icon: IconName; label: StringKey }> = {
  completed: { icon: 'checkCircle', label: 'planStepCompleted' },
  in_progress: { icon: 'circleHalf', label: 'planStepInProgress' },
  pending: { icon: 'circle', label: 'planStepPending' },
  skipped: { icon: 'minusCircle', label: 'planStepSkipped' },
  failed: { icon: 'xCircle', label: 'planStepFailed' },
}

/** A status from a newer host shows as a step still to do. */
const known = (status: string): StepStatus => (Object.hasOwn(statuses, status) ? status as StepStatus : 'pending')

export function PlanChecklist({ plan }: { plan: RemoteChatPlan }) {
  return (
    <>
      {plan.explanation && <p className="agent-plan-explanation">{plan.explanation}</p>}
      <ol className="turn-progress-list">
        {plan.steps.map((step, index) => {
          const status = known(step.status)
          return (
            <li key={index} className={'agent-plan-step ' + status}>
              <Icon name={statuses[status].icon} size={14} label={s(statuses[status].label)} />
              <span className="agent-plan-step-title">{step.title}</span>
            </li>
          )
        })}
      </ol>
    </>
  )
}

/** Chat ID -> open state the user chose; it outlives the card, which unmounts when another chat opens. */
const chosen = new Map<string, boolean>()

/** The chat's latest agent plan as a checklist, like the plan card of the Mac transcript.
 *  `lang` only re-renders the memoized card when the interface language changes. */
export const AgentPlanCard = memo(function AgentPlanCard({ plan, chatID }: { plan: RemoteChatPlan; chatID: string; lang: string }) {
  const [, setToggles] = useState(0)
  const steps = plan.steps.map((step) => ({ title: step.title, status: known(step.status) }))
  const done = steps.filter((step) => step.status === 'completed').length
  const active = steps.find((step) => step.status === 'in_progress')
  const open = chosen.get(chatID) ?? steps.some((step) => step.status !== 'completed' && step.status !== 'skipped')
  const toggle = () => {
    chosen.set(chatID, !open)
    setToggles((value) => value + 1)
  }

  return (
    <section className="agent-plan" aria-label={s('planTitle')}>
      <div className="turn-progress-head">
        <button type="button" className="turn-progress-toggle" aria-expanded={open} title={open ? s('planCollapse') : s('planExpand')} onClick={toggle}>
          <span className="turn-progress-icon" aria-hidden="true"><Icon name="checklist" size={14} /></span>
          <span className="agent-plan-title">{agentPlanProgress(done, steps.length)}</span>
          {!open && active && <span className="agent-plan-active">{active.title}</span>}
          <span className="agent-plan-bar" aria-hidden="true"><span style={{ width: `${(done / steps.length) * 100}%` }} /></span>
          <Icon name="chevronRight" size={14} className={'turn-progress-chevron' + (open ? ' open' : '')} />
        </button>
      </div>
      {open && (
        <div className="turn-progress-body">
          <PlanChecklist plan={plan} />
        </div>
      )}
    </section>
  )
})
