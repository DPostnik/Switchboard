import { useEffect, useRef, useState } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { chatReferenceLink } from '../protocol/links'
import type { RemoteChat, RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { ItemChips, ItemHead, type OverviewItem } from './OverviewCards'
import { acceptsMessage, QuickMessage } from './QuickMessage'
import { SheetModal } from './SheetModal'

/** How long the next card ignores taps and keys, so one meant for the previous card cannot answer it. */
export const armDelay = 350

/** Goes through the cards one at a time. A card that no longer waits gives way to the next one. `inline`: over the page only,
 *  so the card's chat beside it stays usable. */
export function DecisionsModal({ engine, state, device, title, items, first, coordinator, inline, now, onChat, onOpen, onClose }: {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  title: string
  items: readonly OverviewItem[]
  /** The card to start with. */
  first?: string
  coordinator: RemoteChat | undefined
  inline: boolean
  now: number
  /** The chat of the card on screen. */
  onChat: (chatID: string | null) => void
  onOpen: (chatID: string) => void
  onClose: () => void
}) {
  // The round keeps its order and length while the list changes under it.
  const [round, setRound] = useState(() => items.map((item) => item.key))
  const [start, setStart] = useState(() => Math.max(0, items.findIndex((item) => item.key === first)))
  const waiting = new Map(items.map((item) => [item.key, item]))
  let position = start
  while (position < round.length && !waiting.has(round[position]!)) position += 1
  const item = waiting.get(round[position] ?? '')
  const previous = round.findLastIndex((key, index) => index < position && waiting.has(key))
  const body = useRef<HTMLDivElement>(null)

  const chatID = item?.chat?.id ?? null
  useEffect(() => onChat(chatID), [chatID, onChat])

  const close = () => {
    uiActions.record({ element: UIElementID.autonomyDecisionsClose, action: 'close', category: 'autonomy', project: item?.project?.id, chat: item?.chat?.id })
    onClose()
  }

  const step = useRef<(key: string) => boolean>(() => false)
  step.current = (key) => {
    if (key === 'ArrowRight' && item) {
      uiActions.record({ element: UIElementID.autonomyDecisionsStep, action: 'shortcut', category: 'autonomy', project: item.project?.id, chat: item.chat?.id, outcome: 'skip' })
      setStart(position + 1)
    } else if (key === 'ArrowLeft' && previous >= 0) {
      uiActions.record({ element: UIElementID.autonomyDecisionsStep, action: 'shortcut', category: 'autonomy', project: item?.project?.id, chat: item?.chat?.id, outcome: 'back' })
      setStart(previous)
    } else if (key === 'Enter') {
      // Only an answer to a backlog question: a request for access always takes a click.
      const answer = body.current?.querySelector<HTMLButtonElement>('.decision-actions:not([inert]) [data-answer]:not(:disabled)')
      answer?.click()
      return answer != null
    } else return false
    return true
  }
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      const target = event.target as HTMLElement
      if (event.defaultPrevented || event.repeat || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return
      if (target.closest?.('input, textarea, select, [contenteditable], [role="menu"], .chat') || (event.key === 'Enter' && target.closest?.('button, a'))) return
      if (step.current(event.key)) event.preventDefault()
    }
    window.addEventListener('keydown', onKeyDown)
    return () => window.removeEventListener('keydown', onKeyDown)
  }, [])

  if (!item) {
    return (
      <SheetModal title={title} className="decision-body" inline={inline} onClose={close} footer={<>
        {items.length > 0 && (
          <button type="button" className="button" onClick={() => {
            uiActions.record({ element: UIElementID.autonomyDecisionsStep, action: 'click', category: 'autonomy', outcome: 'repeat' })
            setRound(items.map((value) => value.key))
            setStart(0)
          }}>{s('decisionsRepeat')}</button>
        )}
        <button type="button" className="button primary" onClick={close}>{s('close')}</button>
      </>}>
        <div className="decision-done" role="status">
          <Icon name="check" size={28} />
          <h2>{s(items.length > 0 ? 'reviewRoundDone' : 'categoryEmpty')}</h2>
          {items.length > 0 && <p>{t(`Ещё ждут: ${items.length}`, `Still waiting: ${items.length}`)}</p>}
        </div>
      </SheetModal>
    )
  }

  const linked = item.chat
  const target = [linked, coordinator].find((chat) => chat && acceptsMessage(chat)) ?? linked ?? coordinator
  const compose = (text: string) => {
    if (target === linked) return text
    const subject = [item.title.slice(0, 300), item.project?.name, linked && chatReferenceLink(linked.id)].filter(Boolean).join(' · ')
    return t(`По решению: ${subject}\n\n${text}`, `About the decision: ${subject}\n\n${text}`)
  }
  return (
    <SheetModal title={t(`${title}: ${position + 1} из ${round.length}`, `${title}: ${position + 1} of ${round.length}`)}
      className="decision-body" inline={inline} onClose={close}
      footer={target && (
        <QuickMessage key={item.key} engine={engine} state={state} device={device} chat={target} compose={compose} onOpen={onOpen}
          placeholder={s(target === linked ? 'decisionFollowUp' : 'decisionAskCoordinator')} />
      )}>
      <div ref={body} className="decision-round">
        <div className="decision-track" role="progressbar" aria-label={title} aria-valuemin={0} aria-valuemax={round.length} aria-valuenow={position + 1}>
          {round.map((key, index) => <span key={key} className={index === position ? 'current' : index < position ? 'passed' : ''} />)}
        </div>
        <ReviewCard key={item.key} item={item} now={now} />
        <div className="decision-steps">
          <button type="button" className="button text" disabled={previous < 0} onClick={() => {
            uiActions.record({ element: UIElementID.autonomyDecisionsStep, action: 'click', category: 'autonomy', project: item.project?.id, chat: item.chat?.id, outcome: 'back' })
            setStart(previous)
          }}><Icon name="chevronRight" size={12} className="flipped" />{s('back')}</button>
          <button type="button" className="button text" onClick={() => {
            uiActions.record({ element: UIElementID.autonomyDecisionsStep, action: 'click', category: 'autonomy', project: item.project?.id, chat: item.chat?.id, outcome: 'skip' })
            setStart(position + 1)
          }}>{s('skip')}<Icon name="chevronRight" size={12} /></button>
        </div>
      </div>
    </SheetModal>
  )
}

function ReviewCard({ item, now }: { item: OverviewItem; now: number }) {
  const meta = item.reviewMeta ?? item.meta
  const [armed, setArmed] = useState(false)
  useEffect(() => {
    const timer = window.setTimeout(() => setArmed(true), armDelay)
    return () => window.clearTimeout(timer)
  }, [])
  return (
    <article className="decision">
      <ItemHead item={item} projectName={item.project?.name ?? null} now={now} />
      <h2 className="decision-title">{item.title}</h2>
      {item.detail && <p className="decision-detail">{item.detail}</p>}
      <ItemChips item={item} />
      {meta && <div className="attention-card-meta">{meta}</div>}
      <div className="decision-actions" inert={!armed || undefined}>{item.actions(true)}</div>
    </article>
  )
}
