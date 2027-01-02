import { useCallback, useEffect, useRef, useState, type ReactNode } from 'react'
import { t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { backlogCardPrefix, commands } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import { findProject } from '../protocol/snapshot'
import type { RemoteBacklogCardEntry, RemoteBacklogCardEntryAction, RemoteBacklogCardsFilter, RemoteBacklogCardsPage, RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { ChoiceMenu } from './ComposerMenus'
import { DeliveryNotice } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { backlogEffortText, backlogReadinessChipClass, backlogReadinessText } from './OverviewCards'

const searchDelayMs = 300
/** `RemoteBacklogCardsPage.queryLimit`. */
const queryLimit = 200

type Filter = Required<RemoteBacklogCardsFilter>
type ChoiceKey = 'status' | 'zone' | 'effort' | 'origin' | 'sort'
const choices: { [Key in ChoiceKey]: { label: StringKey; options: Array<[Filter[Key], StringKey]> } } = {
  status: { label: 'backlogStatus', options: [
    ['active', 'backlogStatusActive'], ['all', 'backlogStatusAll'], ['raw', 'backlogStatusRaw'], ['needs_decision', 'backlogStatusNeedsDecision'],
    ['waiting_external', 'backlogStatusWaitingExternal'], ['ready', 'backlogStatusReady'], ['deferred', 'backlogStatusDeferred'], ['untagged', 'backlogStatusUntagged'],
  ] },
  zone: { label: 'backlogZone', options: [['all', 'backlogZoneAll'], ['green', 'backlogZoneGreen'], ['yellow', 'backlogZoneYellow'], ['red', 'backlogZoneRed']] },
  effort: { label: 'backlogEffort', options: [['all', 'backlogEffortAll'], ['light', 'backlogEffortLight'], ['medium', 'backlogEffortMedium'], ['heavy', 'backlogEffortHeavy']] },
  origin: { label: 'backlogOrigin', options: [['all', 'backlogOriginAll'], ['hub', 'backlogSourceHub'], ['local', 'backlogSourceLocal']] },
  sort: { label: 'backlogSort', options: [['priority', 'backlogSortPriority'], ['added_desc', 'backlogSortAdded'], ['file', 'backlogSortFile']] },
}

// Maps, so that a code named like an Object.prototype member is unknown too.
const actionTitles = new Map<string, StringKey>([
  ['approve_ready', 'backlogApprove'], ['defer', 'backlogPostpone'], ['waiting_external', 'backlogWaitingExternal'],
  ['close_duplicate', 'backlogCloseDuplicate'], ['ask_coordinator', 'backlogAskCoordinator'],
] satisfies Array<[RemoteBacklogCardEntryAction, StringKey]>)
const zoneTitles = new Map<string, StringKey>([['green', 'backlogZoneGreen'], ['yellow', 'backlogZoneYellow'], ['red', 'backlogZoneRed']])
/** `AutonomyBacklogRunsView.stateTitle` of the Mac; any other phase belongs to the release pool. */
const phaseTitles = new Map<string, [ru: string, en: string]>([
  ['queued', ['В очереди', 'Queued']], ['queuedCapacityWait', ['В очереди', 'Queued']], ['queuedConflict', ['Ждёт другую задачу', 'Waits for another task']],
  ['queuedQuotaWait', ['Ждёт лимит', 'Waits for the limit']], ['preparing', ['Готовится', 'Preparing']], ['running', ['Работает', 'Working']],
  ['queuedForVerify', ['Ждёт проверки', 'Waits for checks']], ['verifying', ['Проверяется', 'Checking']], ['queuedForEvaluation', ['Ждёт оценки', 'Waits for review']],
  ['evaluating', ['Оценивается', 'In review']], ['branchReady', ['Проверено', 'Verified']], ['branchReadyUnverified', ['Не проверено', 'Unverified']],
  ['awaitingWindow', ['Ждёт окна для перезапуска', 'Waits for a restart window']], ['installing', ['Устанавливается', 'Installing']], ['restartIssued', ['Перезапуск', 'Restarting']],
  ['postRestartSoak', ['Наблюдение после перезапуска', 'Watched after the restart']], ['publishing', ['Публикуется', 'Publishing']], ['published', ['Опубликовано', 'Published']],
  ['publishedClosePending', ['Задача не закрыта', 'Item not closed']], ['mergedByUser', ['Слито', 'Merged']], ['installedUnpublished', ['Установлено, не опубликовано', 'Installed, not published']],
  ['quarantined', ['Остановлено', 'Stopped']], ['cancelled', ['Отменено', 'Cancelled']], ['dismissed', ['Удалено', 'Dismissed']], ['superseded', ['Заменено', 'Replaced']],
])

/** The command of the last click on a card. */
interface Sent { id: string; action: CardAction }
type CardAction = RemoteBacklogCardEntryAction | 'retry_grooming'
type Phase = 'idle' | 'busy' | 'submitted' | 'refused'

/** A card's `id` is unique only in its project. */
const cardKey = (card: RemoteBacklogCardEntry) => `${card.project}:${card.id}`

interface Props {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  /** The project it was opened from; every project without it. */
  projectID?: string
  /** The coordinator got a question about an item. */
  onAsked: () => void
}

/** The Backlog page of Overview: the open items as cards with filters, loaded from the Mac one page at a time. */
export function BacklogCardsView({ engine, state, device, projectID, onAsked }: Props) {
  const online = state.macs.has(device.id.toLowerCase())
  const [text, setText] = useState('')
  // `offsets` are the starts of the pages up to the current one: a page with long cards is shorter, so they cannot be computed.
  const [view, setView] = useState<{ filter: Filter; offsets: number[] }>(() => ({
    filter: { project: projectID ?? '', status: 'active', zone: 'all', effort: 'all', origin: 'all', query: '', sort: 'priority' }, offsets: [0],
  }))
  const change = (part: Partial<Filter>) => setView((current) => ({ filter: { ...current.filter, ...part }, offsets: [0] }))
  const query = text.trim()
  useEffect(() => {
    const timer = setTimeout(() => setView((current) => (current.filter.query === query ? current : { filter: { ...current.filter, query }, offsets: [0] })), searchDelayMs)
    return () => clearTimeout(timer)
  }, [query])

  const [loaded, setLoaded] = useState<{ page: RemoteBacklogCardsPage; view: typeof view } | null>(null)
  const [status, setStatus] = useState<'loading' | 'ready' | 'failed'>('loading')
  const [sent, setSent] = useState<Record<string, Sent>>({})
  /** The Mac's answers this view has acted on, by command. */
  const answered = useRef(new Map<string, Phase>())
  /** Only the answer to the latest request counts. */
  const request = useRef(0)
  const load = useCallback(async () => {
    const id = ++request.current, before = new Map(answered.current)
    setStatus('loading')
    try {
      if (!engine.fetchBacklogCards) throw new Error('unsupported')
      const page = await engine.fetchBacklogCards(device.id, { ...view.filter, offset: view.offsets.at(-1) })
      if (id !== request.current) return
      // The last card of this page is gone.
      if (page.cards.length === 0 && view.offsets.length > 1) return setView({ ...view, offsets: view.offsets.slice(0, -1) })
      setLoaded({ page, view })
      setStatus('ready')
      // This page shows what the Mac did before the request. A refusal stays on its card until the next click.
      setSent((current) => Object.fromEntries(Object.entries(current).filter(([, value]) => before.get(value.id) !== 'submitted')))
    } catch {
      if (id !== request.current) return
      // Cards of an earlier filter must not stand under the new one.
      setLoaded((current) => (current?.view === view ? current : null))
      setStatus('failed')
    }
  }, [engine, device.id, view])
  const counts = JSON.stringify(device.snapshot.projects.map((project) => project.backlogSummary ?? null))
  useEffect(() => {
    if (online) void load()
    return () => { request.current += 1 }
  }, [load, online, counts])

  const phaseOf = (last: Sent | undefined): Phase => {
    if (!last) return 'idle'
    const status = state.commands.find((value) => value.id === last.id)?.status
    return status === 'submitted' ? 'submitted' : status === 'rejected' || status === 'uncertain' ? 'refused' : 'busy'
  }
  useEffect(() => {
    let reloads = false
    for (const [key, last] of Object.entries(sent)) {
      const phase = phaseOf(last)
      if ((phase !== 'submitted' && phase !== 'refused') || answered.current.get(last.id) === phase) continue
      answered.current.set(last.id, phase)
      if (phase === 'submitted' && last.action === 'ask_coordinator') {
        setSent(({ [key]: _, ...rest }) => rest)
        onAsked()
      } else reloads = true // The card changed, or the Mac refused the version on the screen.
    }
    if (reloads && online) void load()
  })

  const act = async (card: RemoteBacklogCardEntry, action: CardAction) => {
    const key = cardKey(card)
    uiActions.record({ element: UIElementID.overviewBacklogAction, action: 'submit', category: 'card', project: card.project, target: action })
    let id = ''
    const command = await engine.perform((owner) => {
      const base = { owner, device: device.id, project: card.project }
      const made = action === 'retry_grooming' ? commands.retryBacklogGrooming(base, card) : commands.backlogCardAction(base, card, action)
      id = made.id
      setSent((current) => ({ ...current, [key]: { id: made.id, action } }))
      return made
    })
    // Not sent, or the delivery is unknown: the notice on the card tells the rest.
    if (!command) setSent((current) => (current[key]?.id === id ? Object.fromEntries(Object.entries(current).filter(([other]) => other !== key)) : current))
  }

  const top = useRef<HTMLDivElement>(null)
  const turn = (offsets: number[]) => {
    setView({ ...view, offsets })
    top.current?.scrollIntoView({ block: 'start' })
  }
  const choice = (key: ChoiceKey) => (
    <ChoiceMenu key={key} label={s(choices[key].label)} value={view.filter[key]} disabled={!online} direction="down" triggerClassName="select-trigger"
      options={choices[key].options.map(([id, label]) => ({ id, label: s(label) }))} onChange={(value) => change({ [key]: value })} />
  )
  const listed = device.snapshot.projects.filter((project) => project.hidden !== true && project.backlogSummary)
  const page = loaded?.page, cards = page?.cards ?? []
  const retry = <button type="button" className="button" onClick={() => void load()}>{s('tryAgain')}</button>

  return (
    <div className="backlog-page" ref={top}>
      <div className="archive-filters" role="group" aria-label={s('backlogFilters')}>
        <div className="sidebar-search archive-search">
          <Icon name="search" size={14} />
          <input type="search" value={text} maxLength={queryLimit} disabled={!online} placeholder={s('backlogSearch')} aria-label={s('backlogSearch')} autoComplete="off" spellCheck={false}
            onChange={(event) => setText(event.target.value)} />
          {text && (
            <button type="button" className="icon-button small" onClick={() => setText('')} aria-label={s('searchClear')} title={s('searchClear')}>
              <Icon name="close" size={12} />
            </button>
          )}
        </div>
        {choice('status')}
        {projectID === undefined && (
          <ChoiceMenu label={s('project')} value={view.filter.project} disabled={!online} direction="down" triggerClassName="select-trigger"
            options={[{ id: '', label: s('allProjects') }, ...listed.map((project) => ({ id: project.id, label: project.name }))]} onChange={(project) => change({ project })} />
        )}
        {(['zone', 'effort', 'origin', 'sort'] as const).map(choice)}
      </div>
      {page && <p className="transcript-note" role="status">{t(`Найдено: ${page.total}`, `Found: ${page.total}`)}</p>}
      {cards.length > 0 && !online && <p className="transcript-note" role="status">{s('backlogOffline')}</p>}
      {cards.length > 0 && online && status === 'failed' && <div className="backlog-failed" role="alert"><span>{s('backlogLoadFailed')}</span>{retry}</div>}
      {cards.length > 0 ? (
        <div className="item-grid" aria-busy={status === 'loading' || undefined}>
          {cards.map((card) => {
            const last = sent[cardKey(card)]
            return (
              <BacklogCard key={cardKey(card)} card={card} projectName={projectID === undefined ? findProject(device, card.project)?.name : undefined} phase={phaseOf(last)} action={last?.action}
                disabled={!online || engine.isBlocked(chatKey(device.id, backlogCardPrefix + card.id))} onAction={(action) => void act(card, action)}>
                <DeliveryNotice engine={engine} state={state} keyValue={chatKey(device.id, backlogCardPrefix + card.id)} />
              </BacklogCard>
            )
          })}
        </div>
      ) : !online ? <EmptyState icon="desktop" title={s('macOffline')} text={s('backlogOffline')} />
        : status === 'failed' ? <EmptyState icon="warning" title={s('backlogLoadFailed')}>{retry}</EmptyState>
          : !page || status === 'loading' ? <EmptyState icon="search" title={s('loading')} busy />
            : <EmptyState icon="search" title={s('backlogNothingFound')} />}
      {page && cards.length > 0 && (view.offsets.length > 1 || page.nextOffset != null) && (
        <nav className="overview-pager" aria-label={s('pages')}>
          <button type="button" className="button small" disabled={!online || status === 'loading' || view.offsets.length === 1} onClick={() => turn(view.offsets.slice(0, -1))}>{s('previousPage')}</button>
          <span>{t(`${page.offset + 1}-${page.offset + cards.length} из ${page.total}`, `${page.offset + 1}-${page.offset + cards.length} of ${page.total}`)}</span>
          <button type="button" className="button small" disabled={!online || status === 'loading' || page.nextOffset == null} onClick={() => turn([...view.offsets, page.nextOffset!])}>{s('nextPage')}</button>
        </nav>
      )}
    </div>
  )
}

function BacklogCard({ card, projectName, phase, action, disabled, onAction, children }: {
  card: RemoteBacklogCardEntry
  projectName: string | undefined
  phase: Phase
  /** The action of the last click. */
  action: CardAction | undefined
  disabled: boolean
  onAction: (action: CardAction) => void
  children: ReactNode
}) {
  const working = phase === 'busy' || phase === 'submitted'
  // A change of a hub item goes to the hub's inbox, so the badge need not wait for the Mac.
  const pending = card.pendingInbox === true || (card.source === 'hub' && working && action !== 'ask_coordinator' && action !== 'retry_grooming')
  const zone = card.zone && zoneTitles.get(card.zone), run = card.phase && phaseTitles.get(card.phase)
  const chips = [
    zone ? s(zone) : card.zone, backlogEffortText(card.effort), card.source === 'hub' ? s('backlogSourceHub') : card.source === 'local' ? s('backlogSourceLocal') : card.source,
    card.added, run ? t(...run) : card.phase && s('backlogInPool'),
  ].filter((value): value is string => Boolean(value))
  const actions = card.actions.filter((value): value is RemoteBacklogCardEntryAction => actionTitles.has(value))
  return (
    <article className="item-card backlog-item-card" aria-label={card.title}>
      <div className="item-chips">
        <span className={backlogReadinessChipClass(card.status)}>{backlogReadinessText(card.status)}</span>
        {pending && <span className="item-chip waiting" title={s('backlogPendingInboxHint')}>{s('backlogPendingInbox')}</span>}
      </div>
      <h3 className="item-title">{card.title}</h3>
      <span className="backlog-source-place">{[projectName, card.section, card.file].filter(Boolean).join(' · ')}</span>
      {card.summary && <p className="item-detail">{card.summary}</p>}
      <div className="item-chips">{chips.map((chip, index) => <span key={index} className="item-chip plain">{chip}</span>)}</div>
      {card.needsAnswer === true && card.status !== 'ready' && <p className="transcript-note">{s('backlogNeedsAnswer')}</p>}
      {card.groomingFailed === true && <p className="transcript-note">{s('backlogGroomingFailed')}</p>}
      <div className="item-foot">
        {children}
        {phase === 'refused' && <span className="attention-error" role="alert">{s('backlogRefused')}</span>}
        {working && <span className="transcript-note" role="status">{s('backlogWorking')}</span>}
        {(actions.length > 0 || card.groomingFailed === true) && (
          <div className="attention-card-actions">
            {card.groomingFailed === true && <button type="button" className="button small" disabled={disabled || working} onClick={() => onAction('retry_grooming')}>{s('backlogRetryGrooming')}</button>}
            {actions.map((value) => (
              <button key={value} type="button" className={'button small' + (value === 'approve_ready' ? ' primary' : '')} disabled={disabled || working} onClick={() => onAction(value)}>
                {s(actionTitles.get(value)!)}
              </button>
            ))}
          </div>
        )}
      </div>
    </article>
  )
}
