import { useEffect, useState, type ReactNode } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { chatReferenceLink } from '../protocol/links'
import type { RemoteChat, RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { acceptsMessage, QuickMessage } from './QuickMessage'
import { SheetModal } from './SheetModal'

/** One thing that waits for the user, ready to show on its own. */
export interface Decision {
  key: string
  kind: string
  title: string
  detail?: string | null
  /** The full text the decision is about. */
  body?: string | null
  project?: string
  meta?: ReactNode
  /** The chat the decision belongs to, if it is on the list. */
  chat?: RemoteChat
  actions: ReactNode
}

/** How long the next decision ignores taps, so a tap meant for the previous one cannot answer it. */
export const armDelay = 350

/** Goes through the decisions one at a time. A decision that no longer waits gives way to the next one. */
export function DecisionsModal({ engine, state, device, decisions, coordinator, onOpen, onClose }: {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  decisions: readonly Decision[]
  coordinator: RemoteChat | undefined
  onOpen: (chatID: string) => void
  onClose: () => void
}) {
  // The round keeps its order and length while the list changes under it.
  const [round, setRound] = useState(() => decisions.map((decision) => decision.key))
  const [start, setStart] = useState(0)
  const waiting = new Map(decisions.map((decision) => [decision.key, decision]))
  let position = start
  while (position < round.length && !waiting.has(round[position]!)) position += 1
  const decision = waiting.get(round[position] ?? '')

  if (!decision) {
    return (
      <SheetModal title={s('decisionsTitle')} className="decision-body" onClose={onClose} footer={<>
        {decisions.length > 0 && (
          <button type="button" className="button" onClick={() => { setRound(decisions.map((value) => value.key)); setStart(0) }}>{s('decisionsRepeat')}</button>
        )}
        <button type="button" className="button primary" onClick={onClose}>{s('close')}</button>
      </>}>
        <div className="decision-done" role="status">
          <Icon name="check" size={28} />
          <h2>{decisions.length > 0 ? s('decisionsRoundDone') : s('nothingNeedsYou')}</h2>
          {decisions.length > 0 && <p>{t(`Ещё ждут: ${decisions.length}`, `Still waiting: ${decisions.length}`)}</p>}
        </div>
      </SheetModal>
    )
  }

  const linked = decision.chat
  const target = [linked, coordinator].find((chat) => chat && acceptsMessage(chat)) ?? linked ?? coordinator
  const compose = (text: string) => {
    if (target === linked) return text
    const subject = [decision.title.slice(0, 300), decision.project, linked && chatReferenceLink(linked.id)].filter(Boolean).join(' · ')
    return t(`По решению: ${subject}\n\n${text}`, `About the decision: ${subject}\n\n${text}`)
  }
  return (
    <SheetModal title={t(`Решение ${position + 1} из ${round.length}`, `Decision ${position + 1} of ${round.length}`)} subtitle={decision.project}
      className="decision-body" onClose={onClose}
      footer={target && (
        <QuickMessage key={decision.key} engine={engine} state={state} device={device} chat={target} compose={compose} onOpen={onOpen}
          placeholder={s(target === linked ? 'decisionFollowUp' : 'decisionAskCoordinator')} />
      )}>
      <div className="decision-progress">
        <div className="decision-track" role="progressbar" aria-label={s('decisionsTitle')} aria-valuemin={0} aria-valuemax={round.length} aria-valuenow={position + 1}>
          <span style={{ width: `${((position + 1) / round.length) * 100}%` }} />
        </div>
        <button type="button" className="button text" onClick={() => setStart(position + 1)}>
          {s('skip')}
          <Icon name="chevronRight" size={12} />
        </button>
      </div>
      <DecisionView key={decision.key} decision={decision} />
    </SheetModal>
  )
}

function DecisionView({ decision }: { decision: Decision }) {
  const [armed, setArmed] = useState(false)
  useEffect(() => {
    const timer = window.setTimeout(() => setArmed(true), armDelay)
    return () => window.clearTimeout(timer)
  }, [])
  return (
    <article className="decision">
      <div className="decision-kind">{decision.kind}</div>
      <h2 className="decision-title">{decision.title}</h2>
      {decision.detail && <p className="decision-detail">{decision.detail}</p>}
      {decision.body && <div className="overview-card-body">{decision.body}</div>}
      {decision.meta && <div className="attention-card-meta">{decision.meta}</div>}
      <div className="decision-actions" inert={!armed || undefined}>{decision.actions}</div>
    </article>
  )
}
