import { useEffect, useRef, useState } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { chatReferenceLink } from '../protocol/links'
import { creationKey } from '../protocol/receipts'
import { newChatProjects } from '../protocol/snapshot'
import type { RemoteBacklogDetail, RemoteDevice } from '../protocol/types'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { CopyChatLink, ExpandButton, ItemChips, ItemDetails, ItemHead, type OverviewItem } from './OverviewCards'
import { SheetModal } from './SheetModal'
import { readNewChatDraft, writeNewChatDraft } from './storage'

/** How long the next card ignores taps and keys, so one meant for the previous card cannot answer it. */
export const armDelay = 350

/** Goes through the cards one at a time. A card that no longer waits gives way to the next one. `inline`: over the page only,
 *  so the card's chat beside it stays usable. */
export function DecisionsModal({ engine, device, online, title, items, first, inline, now, onChat, onDiscuss, onClose }: {
  engine: EngineLike
  device: RemoteDevice
  online: boolean
  title: string
  items: readonly OverviewItem[]
  /** The card to start with. */
  first?: string
  inline: boolean
  now: number
  /** The chat of the card on screen. */
  onChat: (chatID: string | null) => void
  /** Opens the new chat of the project, whose draft holds the card. */
  onDiscuss?: (projectID: string) => void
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

  const source = useBacklogDetail(engine, device, item, online)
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

  const projects = newChatProjects(device)
  const target = projects.find((project) => project.id === item.project?.id) ?? projects[0]
  const discuss = () => {
    if (!target || !onDiscuss) return
    uiActions.record({ element: UIElementID.autonomyDecisionsDiscuss, action: 'click', category: 'autonomy', project: item.project?.id, chat: item.chat?.id })
    const key = creationKey(device.id, target.id), context = discussionText(item, source.detail), kept = readNewChatDraft(key)
    // The user's own unsent text stays in front of the card.
    if (!kept.includes(context)) writeNewChatDraft(key, [kept.trim(), context].filter(Boolean).join('\n\n'))
    onClose()
    onDiscuss(target.id)
  }
  return (
    <SheetModal title={t(`${title}: ${position + 1} из ${round.length}`, `${title}: ${position + 1} of ${round.length}`)}
      className="decision-body" inline={inline} onClose={close}
      footer={target && onDiscuss && <button type="button" className="button" onClick={discuss}>{s('discussInNewChat')}</button>}>
      <div ref={body} className="decision-round">
        <div className="decision-track" role="progressbar" aria-label={title} aria-valuemin={0} aria-valuemax={round.length} aria-valuenow={position + 1}>
          {round.map((key, index) => <span key={key} className={index === position ? 'current' : index < position ? 'passed' : ''} />)}
        </div>
        <ReviewCard key={item.key} item={item} source={source} now={now} />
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

interface BacklogSourceState {
  state: 'none' | 'loading' | 'failed' | 'loaded'
  detail: RemoteBacklogDetail | null
}

/** The source of the backlog decision on screen. Loaded ones stay while the component that asked is open. */
export function useBacklogDetail(engine: EngineLike, device: RemoteDevice, item: Pick<OverviewItem, 'project' | 'source'> | undefined, online: boolean): BacklogSourceState {
  const [loaded, setLoaded] = useState<Record<string, RemoteBacklogDetail | 'failed'>>({})
  const projectID = item?.project?.id, source = item?.source
  const key = projectID && source ? [projectID, source.item, source.version].join('|') : null
  const known = key ? loaded[key] : undefined
  useEffect(() => {
    if (!key || !projectID || !source || !online || !engine.fetchBacklogDetail || (known && known !== 'failed')) return
    let current = true
    const settle = (value: RemoteBacklogDetail | 'failed') => { if (current) setLoaded((all) => ({ ...all, [key]: value })) }
    engine.fetchBacklogDetail(device.id, projectID, source.item).then(settle, () => settle('failed'))
    return () => { current = false }
    // `known` only stops a second request; a failed one is repeated for the next card or when the Mac comes back.
  }, [engine, device.id, key, online])
  if (!key) return { state: 'none', detail: null }
  if (known && known !== 'failed') return { state: 'loaded', detail: known }
  return { state: known === 'failed' || !online || !engine.fetchBacklogDetail ? 'failed' : 'loading', detail: null }
}

/** The files a backlog task names, protected ones marked. */
function detailFiles(detail: RemoteBacklogDetail): { file: string; isProtected: boolean }[] {
  const guarded = new Set(detail.protectedFiles ?? [])
  return [...new Set([...(detail.predictedFiles ?? []), ...guarded])].map((file) => ({ file, isProtected: guarded.has(file) }))
}

/** Files that the source on screen does not list. */
export function unlistedFiles(files: readonly string[] | null | undefined, detail: RemoteBacklogDetail | null): string[] {
  const listed = new Set(detail ? detailFiles(detail).map(({ file }) => file) : [])
  return (files ?? []).filter((file) => !listed.has(file))
}

export function BacklogSource({ state, detail }: BacklogSourceState) {
  if (state === 'none') return null
  if (state === 'loading') return <p className="attention-card-detail" role="status"><span className="spinner small" aria-hidden="true" /> {s('backlogSourceLoading')}</p>
  if (state === 'failed' || !detail) return <p className="attention-card-detail">{s('backlogSourceFailed')}</p>
  const files = detailFiles(detail), text = detail.sourceText ?? detail.summary, place = [detail.file, detail.section].filter(Boolean).join(' · ')
  // The Mac names only the card when it is no longer a decision.
  if (!text && !place && files.length === 0) return null
  return (
    <section className="backlog-source" aria-label={s('backlogSourceText')}>
      <h3>{s('backlogSourceText')}</h3>
      {place && <div className="backlog-source-place">{place}</div>}
      {text && <div className="overview-card-body">{text}</div>}
      {files.length > 0 && (
        <>
          <h3>{s('backlogPredictedFiles')}</h3>
          <ul className="backlog-files" aria-label={s('backlogPredictedFiles')}>
            {files.map(({ file, isProtected }) => (
              <li key={file} className={isProtected ? 'protected' : undefined}>{file}{isProtected && <span className="item-chip warning">{s('backlogProtectedFile')}</span>}</li>
            ))}
          </ul>
        </>
      )}
      {detail.truncated && <p className="attention-card-detail">{s('backlogSourceCut')}</p>}
    </section>
  )
}

/** What a new chat needs to know about the card. */
function discussionText(item: OverviewItem, detail: RemoteBacklogDetail | null): string {
  const chatID = item.chatID ?? item.chat?.id
  const files = detail ? detailFiles(detail).map(({ file, isProtected }) => `- ${file}${isProtected ? ` (${s('backlogProtectedFile')})` : ''}`) : []
  const source = detail?.sourceText ?? detail?.summary, place = [detail?.file, detail?.section].filter(Boolean).join(' · ')
  return [
    t(`Обсудим решение: ${item.title}`, `Let's discuss the decision: ${item.title}`),
    [item.project && `${s('project')}: ${item.project.name}`, chatID && t(`Чат: ${chatReferenceLink(chatID)}`, `Chat: ${chatReferenceLink(chatID)}`)].filter(Boolean).join('\n'),
    item.detail,
    item.brief !== item.detail && !item.detail?.includes(item.brief ?? '') && item.brief,
    source && `${s('backlogSourceText')}${place && ` (${place})`}:\n${source}`,
    files.length > 0 && `${s('backlogPredictedFiles')}:\n${files.join('\n')}`,
  ].filter(Boolean).join('\n\n')
}

function ReviewCard({ item, source, now }: { item: OverviewItem; source: BacklogSourceState; now: number }) {
  const meta = item.reviewMeta ?? item.meta
  const [open, setOpen] = useState(false)
  const hasPlan = !!item.planSteps?.length
  const expandable = hasPlan || source.state === 'loaded' || Boolean((item.fullDetail && item.fullDetail !== item.detail) || item.affectedFiles?.length || item.workerRoleID)
  const expanded = expandable && open
  const [armed, setArmed] = useState(false)
  useEffect(() => {
    const timer = window.setTimeout(() => setArmed(true), armDelay)
    return () => window.clearTimeout(timer)
  }, [])
  return (
    <article className="decision">
      <ItemHead item={item} projectName={item.project?.name ?? null} now={now} />
      <h2 className="decision-title">{item.title}</h2>
      {!expanded && item.detail && <p className="decision-detail">{item.detail}</p>}
      <ItemChips item={item} />
      {meta && <div className="attention-card-meta">{meta}</div>}
      {expanded ? (
        <div className="decision-expanded">
          <ItemDetails detail={item.fullDetail ?? item.detail} planSteps={item.planSteps} files={unlistedFiles(item.affectedFiles, source.detail)} workerRoleID={item.workerRoleID}>
            <BacklogSource {...source} />
          </ItemDetails>
        </div>
      ) : <BacklogSource {...source} />}
      {expandable && <ExpandButton open={open} label={hasPlan ? 'showFullPlan' : 'expandFullDetails'} onToggle={() => setOpen(!open)} />}
      <div className="decision-actions" inert={!armed || undefined}>{item.actions(true)}</div>
      <CopyChatLink chatID={item.chatID ?? item.chat?.id} />
    </article>
  )
}
