import { useEffect, useId, useMemo, useState, type ReactNode } from 'react'
import { language, locale, t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { APP_NAME } from '../identity'
import { allDeliverables, attentionChatPrefix, autonomyEventChatPrefix, autoReadyChatPrefix, cardChatPrefix, commands, jobChatPrefix } from '../protocol/commands'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { actionBlocker, autonomyEvents, autoReadyItems, doneChats, isStale, progressChats, safeLink, waitingEntries, type WaitingEntry } from '../protocol/overview'
import { chatKey } from '../protocol/receipts'
import { isChatUnread } from '../protocol/snapshot'
import type { RemoteAttentionItem, RemoteAutonomyEvent, RemoteAutoReadyItem, RemoteChat, RemoteCommand, RemoteDevice, RemoteOverview, RemoteOverviewAction, RemoteOverviewCard, RemoteOverviewEvent, RemoteOverviewRoutine, RemoteProject, RemoteWaitingItem } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { ChatView } from './ChatView'
import { ChoiceMenu } from './ComposerMenus'
import { DecisionsModal, type Decision } from './DecisionsModal'
import { DeliveryNotice, Dock } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { formatDateTime } from './format'
import { Icon, type IconName } from './Icon'
import { QuickMessage } from './QuickMessage'
import { store, stored } from './storage'
import { Toolbar } from './Toolbar'
import { narrowQuery, useMediaQuery } from './useMediaQuery'
import { useNow } from './useNow'

interface Props {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  /** The drawer covers the page, so nobody reads the coordinator's chat. */
  covered?: boolean
  onOpen: (chatID: string) => void
}

type Of<Kind extends WaitingEntry['kind']> = Extract<WaitingEntry, { kind: Kind }>
type Progress = 'idle' | 'busy' | 'failed'

const projectKey = 'switchboard.overviewProject'
const doneLimit = 10

/** The landing page: decisions first, then what waits for the user, a project's own blocks, chats in progress and done.
 *  The Overview coordinator's chat is beside it, or behind a switch in a narrow window. */
export function OverviewPage({ engine, state, device, covered = false, onOpen }: Props) {
  const [selectedID, setSelectedID] = useState(() => stored(projectKey))
  const [showingAllDone, setShowingAllDone] = useState(false)
  // Commands this page sent, by the chat column they carry.
  const [sent, setSent] = useState<Record<string, string>>({})
  // The last command of each card. Its chat column names the card's old version, so a changed card still finds it here.
  const [sentCards, setSentCards] = useState<Record<string, { commandID: string; chat: string }>>({})
  const [opening, setOpening] = useState<string | null>(null)
  const [deciding, setDeciding] = useState(false)
  const narrow = useMediaQuery(narrowQuery)
  const [tab, setTab] = useState<'summary' | 'coordinator'>('summary')
  const coordinator = device.snapshot.chats.find((chat) => chat.coordinator === true)

  const projects = useMemo(() => device.snapshot.projects.filter((project) => project.hidden !== true), [device])
  // Only out-of-date data and expiring cards depend on the time.
  const needsTimeTick = useMemo(() => projects.some(({ overview }) =>
    overview != null && (overview.generatedAt != null || (overview.cards ?? []).some((card) => card.expiresAt))), [projects])
  const now = useNow(60_000, needsTimeTick)
  const project = projects.find((value) => value.id === selectedID)
  const projectID = project?.id
  const everything = useMemo(() => waitingEntries(device, now), [device, now])
  const waitingCounts = useMemo(() => {
    const counts = new Map<string, number>()
    for (const { project: owner } of everything) if (owner) counts.set(owner.id, (counts.get(owner.id) ?? 0) + 1)
    return counts
  }, [everything])
  const waiting = useMemo(
    () => (projectID === undefined ? everything : everything.filter((entry) => entry.project?.id === projectID)),
    [everything, projectID],
  )
  const { progress, done } = useMemo(() => {
    const inScope = (entry: { project: RemoteProject | undefined }) => projectID === undefined || entry.project?.id === projectID
    return { progress: progressChats(device).filter(inScope), done: doneChats(device).filter(inScope) }
  }, [device, projectID])
  const events = useMemo(() => autonomyEvents(device, projectID), [device, projectID])
  const deliverables = events.filter(({ event }) => event.kind === 'deliverables')
  const autoReady = useMemo(() => autoReadyItems(device, projectID), [device, projectID])
  const online = state.macs.has(device.id.toLowerCase())
  const lang = language()
  const notices = useMemo(
    () => projects.filter((value) => (projectID === undefined || value.id === projectID) && value.overview)
      .flatMap((value) => overviewNotices(value.overview!, now).map((text) => (projectID !== undefined ? text : `${value.name}: ${text}`))),
    [projects, projectID, now, lang],
  )

  const listedChatIDs = useMemo(() => new Set(device.snapshot.chats.map((chat) => chat.id)), [device])
  const isListed = (id: string) => listedChatIDs.has(id)
  useEffect(() => {
    if (!opening || !isListed(opening)) return
    setOpening(null)
    onOpen(opening)
  }, [device.snapshot.chats, opening, onOpen])

  const select = (id: string) => {
    setSelectedID(id)
    setShowingAllDone(false)
    store(projectKey, id)
  }

  const perform = async (make: (base: { owner: string; device: string; project: string }) => RemoteCommand, projectID: string) => {
    const command = await engine.perform((owner) => make({ owner, device: device.id, project: projectID }))
    if (command) setSent((current) => ({ ...current, [command.chat]: command.id }))
    return command
  }
  const performCard = (card: string, projectID: string, make: Parameters<typeof perform>[0]) => void perform((base) => {
    const command = make(base)
    setSentCards((current) => ({ ...current, [`${projectID}:${card}`]: { commandID: command.id, chat: command.chat } }))
    return command
  }, projectID)
  const progressOf = (chat: string, id = sent[chat]): Progress => {
    if (state.inFlight.has(chatKey(device.id, chat))) return 'busy'
    const command = id ? state.commands.find((value) => value.id === id) : undefined
    if (!command) return 'idle'
    return command.status === 'rejected' || command.status === 'uncertain' ? 'failed' : 'busy'
  }
  const openState = (chat: string): Progress => (isListed(chat) ? 'idle' : progressOf(chat))
  const openOrRestore = async (chat: string, projectID: string) => {
    if (isListed(chat)) onOpen(chat)
    else if (await perform((base) => commands.restore(base, chat), projectID)) setOpening(chat)
  }
  const openButton = (chat: string | null | undefined, canRestore: boolean, projectID: string, label: StringKey) => {
    if (!chat || !(isListed(chat) || canRestore)) return null
    const value = openState(chat)
    return (
      <button type="button" className="button small" disabled={value === 'busy'} onClick={() => void openOrRestore(chat, projectID)}>
        <Icon name="bubbles" size={14} />
        <span>{value === 'busy' ? s('opening') : value === 'failed' ? s('restoreFailed') : s(label)}</span>
      </button>
    )
  }

  const dismissEvent = (eventID: string, projectID: string) => void perform((base) => commands.dismissAutonomyEvent(base, eventID), projectID)
  const dismissButton = (eventID: string, projectID: string, label: StringKey, onDismiss: () => void = () => dismissEvent(eventID, projectID)) => {
    const sentID = sent[autonomyEventChatPrefix + eventID]
    // The Mac took "Clear all"; events that come later can be cleared again.
    const cleared = eventID === allDeliverables && state.commands.some((command) => command.id === sentID && command.status === 'submitted')
    const value = cleared ? 'idle' : progressOf(autonomyEventChatPrefix + eventID)
    return (
      <>
        <button type="button" className="button small" disabled={!online || value === 'busy'} onClick={onDismiss}>
          <span>{value === 'busy' ? s('autonomyEventDismissing') : s(label)}</span>
        </button>
        {value === 'failed' && <span className="attention-error">{s('autonomyEventDismissFailed')}</span>}
      </>
    )
  }

  const cardControls = (card: RemoteOverviewCard, owner: RemoteProject) => {
    const last = sentCards[`${owner.id}:${card.id}`]
    const chat = last?.chat ?? cardChatPrefix + (card.digest ?? '')
    const submitted = last !== undefined && state.commands.some((value) => value.id === last.commandID && value.status === 'submitted')
    const key = chatKey(device.id, chat)
    return {
      key,
      props: {
        card, online, blocked: engine.isBlocked(key),
        // The Mac took it: from here the card's own state tells the rest.
        send: submitted ? 'idle' : progressOf(chat, last?.commandID),
        submittedID: submitted ? last.commandID : null,
        onAction: (digest, action, input) => {
          uiActions.record({ element: UIElementID.overviewCardAction, action: 'submit', category: 'card', project: owner.id, target: `${card.id}:${action}` })
          return performCard(card.id, owner.id, (base) => commands.cardAction(base, card.id, digest, action, input))
        },
        onUnlock: (digest, request) => {
          uiActions.record({ element: UIElementID.overviewCardUnlock, action: 'click', category: 'card', project: owner.id, target: card.id })
          return performCard(card.id, owner.id, (base) => commands.unlockCard(base, digest, request))
        },
        children: openButton(card.run?.chat, true, owner.id, 'openChat'),
      } satisfies Omit<CardProps, 'projectName'>,
    }
  }
  const importantActions = (item: RemoteAttentionItem, owner: RemoteProject) => {
    const value = progressOf(attentionChatPrefix + item.id.toLowerCase())
    return (
      <>
        <button type="button" className="button primary small" disabled={value === 'busy'}
          onClick={() => {
            uiActions.record({ element: UIElementID.overviewAttentionResolve, action: 'dismiss', category: 'card', project: owner.id, chat: item.threadID, target: item.id })
            void perform((base) => commands.resolveAttention(base, item.id), owner.id)
          }}>
          <Icon name="check" size={14} />
          <span>{value === 'busy' ? s('resolving') : s('markResolved')}</span>
        </button>
        {openButton(item.threadID, item.canRestoreChat === true, owner.id, 'openReport')}
        {value === 'failed' && <span className="attention-error">{s('resolveFailed')}</span>}
      </>
    )
  }

  // Notifications only inform; everything else that waits needs the user's decision.
  const decisionEntries = waiting.filter((entry) => !(entry.kind === 'item' && entry.item.kind === 'notice'))
  const listedChat = (id: string | null | undefined) => (id ? device.snapshot.chats.find((chat) => chat.id === id) : undefined)
  const decisionOf = (entry: WaitingEntry): Decision => {
    if (entry.kind === 'card') {
      const { card, project: owner } = entry
      const { key, props } = cardControls(card, owner)
      return {
        key: `card:${owner.id}:${card.id}`, kind: s('projectCards'), title: card.title, detail: card.summary, body: card.body, project: owner.name,
        meta: <>{card.bodyOnMac === true && <span>{s('openOnMac')}</span>}<SiteLink url={card.url} /></>,
        chat: listedChat(card.run?.chat),
        actions: (
          <>
            {card.digest ? <CardActions {...props} digest={card.digest} bodyVisible /> : props.children}
            <DeliveryNotice engine={engine} state={state} keyValue={key} />
          </>
        ),
      }
    }
    if (entry.kind === 'chat') {
      const { chat } = entry
      const asks = chat.approvals.length > 0 || (chat.interactions ?? []).length > 0
      return {
        key: `chat:${chat.id}`, kind: reasonText(entry.state.reason), title: chat.title || s('newChat'), detail: entry.state.summary, project: entry.project?.name, chat,
        actions: (
          <>
            {/* Only the request itself: the chat's handoffs, plan and queue stay in the chat. */}
            {asks && <Dock engine={engine} state={state} device={device} chat={{ ...chat, handoffs: null, handoffPlan: null, queue: null, queueCount: null }}>{null}</Dock>}
            <div className="attention-card-actions">
              <button type="button" className={'button small' + (asks ? '' : ' primary')} onClick={() => onOpen(chat.id)}>
                <Icon name="bubbles" size={14} />
                <span>{s('openChat')}</span>
              </button>
            </div>
          </>
        ),
      }
    }
    if (entry.kind === 'important') {
      const { item, project: owner } = entry
      return {
        key: `important:${item.id}`, kind: kindTitle(item.kind), title: item.text, detail: item.detail, project: owner.name, meta: formatMeta(item, null),
        chat: listedChat(item.threadID), actions: <div className="attention-card-actions">{importantActions(item, owner)}</div>,
      }
    }
    const { item, project: owner } = entry
    const text = waitingItemText(item)
    return {
      key: `item:${owner.id}:${item.id}`, kind: text.kind ?? s('actionRequired'), title: text.title ?? item.title, detail: text.detail, project: owner.name,
      meta: <SiteLink url={item.url} />, chat: listedChat(item.chat),
      actions: <div className="attention-card-actions">{openButton(item.chat, item.canRestoreChat === true, owner.id, 'openChat')}</div>,
    }
  }

  const { cards, chats, important, items } = useMemo(() => ({
    cards: waiting.filter((entry): entry is Of<'card'> => entry.kind === 'card'),
    chats: waiting.filter((entry): entry is Of<'chat'> => entry.kind === 'chat'),
    important: waiting.filter((entry): entry is Of<'important'> => entry.kind === 'important'),
    items: waiting.filter((entry): entry is Of<'item'> => entry.kind === 'item'),
  }), [waiting])
  const itemSection = (kind: string, title: StringKey) => {
    const listed = items.filter((entry) => entry.item.kind === kind)
    return listed.length > 0 && (
      <Group title={s(title)} count={listed.length}>
        {listed.map(({ item, project: owner }) => (
          <WaitingItem key={item.id} item={item} projectName={project ? null : owner.name}>
            {openButton(item.chat, item.canRestoreChat === true, owner.id, 'openChat')}
          </WaitingItem>
        ))}
      </Group>
    )
  }

  const projectLabel = (name: string, count: number) => (count > 0 ? `${name} (${count})` : name)
  const coordinatorChat = coordinator
    ? <ChatView key={coordinator.id} engine={engine} device={device} chatID={coordinator.id} covered={covered || deciding} onOpen={onOpen} />
    : <EmptyState icon="sparkle" title={s('coordinatorMissing')} text={s('coordinatorMissingHint')} />
  const showsSummary = !narrow || tab === 'summary'

  return (
    <section className="page overview-page">
      <div className="overview-main">
        <Toolbar title={s('overview')} subtitle={device.name}>
          <ChoiceMenu label={s('project')} value={project?.id ?? ''} onChange={select} direction="down" triggerClassName="select-trigger"
            options={[{ id: '', label: projectLabel(s('allProjects'), everything.length) },
              ...projects.map((value) => ({ id: value.id, label: projectLabel(value.name, waitingCounts.get(value.id) ?? 0) }))]} />
        </Toolbar>
        {narrow && (
          <div className="overview-tabs segmented" role="group" aria-label={s('overview')}>
            <button type="button" aria-pressed={showsSummary} onClick={() => setTab('summary')}>
              {s('overviewSummary')}
              {decisionEntries.length > 0 && <span className="nav-badge">{decisionEntries.length}</span>}
            </button>
            <button type="button" aria-pressed={!showsSummary} onClick={() => setTab('coordinator')}>
              {s('coordinator')}
              {coordinator && isChatUnread(coordinator, state.readCompletions[chatKey(device.id, coordinator.id)]) && <span className="dot unread" role="img" aria-label={s('unreadResponse')} />}
            </button>
          </div>
        )}
        {showsSummary ? <div className="page-body">
          <div className="attention-page">
            {decisionEntries.length > 0 && (
              <div className="decisions-banner">
                <span className="decisions-banner-icon"><Icon name="warning" size={18} /></span>
                <div className="decisions-banner-text">
                  <strong>{decisionsWaiting(decisionEntries.length)}</strong>
                  <span>{s('decisionsHint')}</span>
                </div>
                <button type="button" className="button primary" onClick={() => setDeciding(true)}>
                  {s('decisionsStart')}
                  <Icon name="chevronRight" size={12} />
                </button>
              </div>
            )}

            {notices.length > 0 && (
              <ul className="overview-notices">
                {notices.map((notice) => <li key={notice}><Icon name="warning" size={14} /><span>{notice}</span></li>)}
              </ul>
            )}

            <Section title={s('waitingForYou')} count={waiting.length}>
              {waiting.length === 0 && (
                <div className="overview-calm">
                  <strong><Icon name="check" size={15} />{s('nothingNeedsYou')}</strong>
                  <p>{s('nothingNeedsYouHint')}</p>
                </div>
              )}
              {itemSection('browser', 'browserHelp')}
              {cards.length > 0 && (
                <Group title={s('projectCards')} count={cards.length}>
                  {cards.map(({ card, project: owner }) => {
                    const { key, props } = cardControls(card, owner)
                    return (
                      <div key={owner.id + card.id}>
                        <ProjectCard {...props} projectName={project ? null : owner.name} />
                        <DeliveryNotice engine={engine} state={state} keyValue={key} />
                      </div>
                    )
                  })}
                </Group>
              )}
              {chats.length > 0 && (
                <Group title={s('chats')} count={chats.length}>
                  {chats.map((entry) => (
                    <ChatRow key={entry.chat.id} chat={entry.chat} tone={entry.state.reason === 'failed' ? 'problem' : 'attention'} summary={entry.state.summary}
                      meta={[reasonText(entry.state.reason), project ? null : entry.project?.name]} onOpen={onOpen} />
                  ))}
                </Group>
              )}
              {itemSection('autonomyEvent', 'autonomyDecisions')}
              {itemSection('pullRequest', 'pullRequests')}
              {important.length > 0 && (
                <Group title={s('importantSection')} count={important.length} lead={s('importantLead')}>
                  {important.map(({ item, project: owner }) => (
                    <article key={item.id} className={'attention-card ' + (item.kind === 'blocker' || item.kind === 'quotaWait' ? item.kind : 'runProblem')}>
                      <Icon name={kindIcon(item.kind)} size={18} className="attention-card-icon" />
                      <div className="attention-card-body">
                        <div className="attention-card-kind">{kindTitle(item.kind)}</div>
                        <div className="attention-card-text">{item.text}</div>
                        {item.detail && <div className="attention-card-detail">{item.detail}</div>}
                        <div className="attention-card-meta">{formatMeta(item, project ? null : owner)}</div>
                        <div className="attention-card-actions">{importantActions(item, owner)}</div>
                      </div>
                    </article>
                  ))}
                </Group>
              )}
              {itemSection('notice', 'notificationsSection')}
            </Section>

            {project?.overview && (
              <>
                {project.overview.metrics && <Metrics metrics={project.overview.metrics} />}
                {(project.overview.events ?? []).length > 0 && (
                  <Section title={s('recentEvents')}>
                    <ul className="overview-block overview-events">{project.overview.events!.map((event) => <EventRow key={event.id} event={event} />)}</ul>
                  </Section>
                )}
                <Section title={s('routines')}>
                  <div className="overview-block overview-routines">
                    {project.overview.routines.length === 0 && <p className="attention-lead">{s('noRoutines')}</p>}
                    {project.overview.routines.map((routine) => {
                      const chat = jobChatPrefix + routine.id.toLowerCase()
                      return (
                        <div key={routine.id}>
                          <RoutineRow routine={routine} online={state.macs.has(device.id.toLowerCase())} start={progressOf(chat)}
                            submitted={state.commands.find((value) => value.id === sent[chat])?.status === 'submitted'}
                            blocked={engine.isBlocked(chatKey(device.id, chat))}
                            onRun={() => {
                              uiActions.record({ element: UIElementID.jobRunNow, action: 'click', category: 'job', project: project.id, target: routine.id })
                              void perform((base) => commands.runJob(base, routine.id), project.id)
                            }}>
                            {openButton(routine.chat, routine.canRestoreChat === true, project.id, 'openChat')}
                          </RoutineRow>
                          <DeliveryNotice engine={engine} state={state} keyValue={chatKey(device.id, chat)} />
                        </div>
                      )
                    })}
                    {project.overview.handlerChat && (
                      <div className="overview-routine">
                        <Icon name="bubbles" size={14} />
                        <div className="attention-waiting-body">
                          <span className="attention-waiting-title"><span className="ellipsis">{s('cardHandler')}</span></span>
                          <span className="overview-summary">{s('cardHandlerHint')}</span>
                        </div>
                        <div className="overview-routine-actions">{openButton(project.overview.handlerChat, true, project.id, 'openChat')}</div>
                      </div>
                    )}
                  </div>
                </Section>
              </>
            )}

            {autoReady.length > 0 && (
              <Section title={s('autoReadySection')} count={autoReady.length}>
                <ul className="overview-block overview-events">
                  {autoReady.map(({ item, project: owner }) => {
                    const chat = autoReadyChatPrefix + item.id
                    const cancelState = progressOf(chat)
                    return (
                      <AutoReadyRow key={item.id} item={item} projectName={project ? null : owner.name}
                        online={online} cancelState={cancelState}
                        onCancel={() => {
                          uiActions.record({ element: UIElementID.overviewAutoReadyCancel, action: 'cancel', category: 'autonomy', friction: 'auto_ready_cancelled', project: owner.id, chat: item.chatID, target: item.id })
                          void perform((base) => commands.cancelAutoReady(base, item.id), owner.id)
                        }}>
                        {openButton(item.chatID, item.canRestoreChat === true, owner.id, 'openChat')}
                      </AutoReadyRow>
                    )
                  })}
                </ul>
              </Section>
            )}

            {events.length > 0 && (
              <Section title={s('autonomyEvents')} count={events.length}>
                {deliverables.length >= 2 && (
                  <div className="attention-card-actions">
                    {/* A project's page clears only the events it lists. */}
                    {dismissButton(allDeliverables, deliverables[0]!.project.id, 'deliverablesClearAll', projectID === undefined ? undefined
                      : () => deliverables.forEach(({ event, project: owner }) => dismissEvent(event.id, owner.id)))}
                  </div>
                )}
                <ul className="overview-block overview-events">
                  {events.map(({ event, project: owner }) => (
                    <AutonomyEventRow key={event.id} event={event} projectName={project ? null : owner.name}>
                      {event.kind === 'deliverables' ? dismissButton(event.id, owner.id, 'dismiss')
                        : openButton(event.chatID, event.canRestoreChat === true, owner.id, 'openChat')}
                    </AutonomyEventRow>
                  ))}
                </ul>
              </Section>
            )}

            {progress.length > 0 && (
              <Section title={s('inProgress')} count={progress.length}>
                <div className="attention-list">
                  {progress.map((entry) => (
                    <ChatRow key={entry.chat.id} chat={entry.chat} tone="running" meta={[reasonText(entry.state.reason), project ? null : entry.project?.name]} onOpen={onOpen} />
                  ))}
                </div>
              </Section>
            )}

            {done.length > 0 && (
              <Section title={s('doneSection')} count={done.length}>
                <div className="attention-list">
                  {(showingAllDone ? done : done.slice(0, doneLimit)).map((entry) => (
                    <ChatRow key={entry.chat.id} chat={entry.chat} tone="done" summary={entry.state.summary}
                      unread={isChatUnread(entry.chat, state.readCompletions[chatKey(device.id, entry.chat.id)])}
                      meta={[project ? null : entry.project?.name, dateText(entry.chat.updated)]} onOpen={onOpen} />
                  ))}
                </div>
                {done.length > doneLimit && (
                  <button type="button" className="button text overview-more" onClick={() => setShowingAllDone(!showingAllDone)}>
                    {showingAllDone ? s('showLess') : t(`Показать все (${done.length})`, `Show all (${done.length})`)}
                  </button>
                )}
              </Section>
            )}
          </div>
        </div> : <div className="overview-coordinator">{coordinatorChat}</div>}
        {narrow && showsSummary && coordinator && (
          <div className="overview-ask">
            <QuickMessage engine={engine} state={state} device={device} chat={coordinator} placeholder={s('askCoordinator')} onOpen={() => setTab('coordinator')} onSent={() => setTab('coordinator')} />
          </div>
        )}
      </div>
      {!narrow && <aside className="overview-coordinator" aria-label={s('coordinator')}>{coordinatorChat}</aside>}
      {deciding && (
        <DecisionsModal engine={engine} state={state} device={device} decisions={decisionEntries.map(decisionOf)} coordinator={coordinator}
          onOpen={onOpen} onClose={() => setDeciding(false)} />
      )}
    </section>
  )
}

function Section({ title, count, children }: { title: string; count?: number; children: ReactNode }) {
  return (
    <section className="attention-section">
      <div className="attention-section-head">
        <h2>{title}</h2>
        {count !== undefined && <span className="attention-count">{count}</span>}
      </div>
      {children}
    </section>
  )
}

function Group({ title, count, lead, children }: { title: string; count: number; lead?: string; children: ReactNode }) {
  return (
    <div className="attention-section">
      <div className="attention-section-head">
        <h3>{title}</h3>
        <span className="attention-count">{count}</span>
      </div>
      {lead && <p className="attention-lead">{lead}</p>}
      <div className="attention-list">{children}</div>
    </div>
  )
}

function ChatRow({ chat, tone, meta, summary, unread = false, onOpen }: {
  chat: RemoteChat
  tone: 'attention' | 'problem' | 'running' | 'done'
  meta: Array<string | null | undefined>
  summary?: string | null
  unread?: boolean
  onOpen: (chatID: string) => void
}) {
  return (
    <button type="button" className={'attention-waiting-row ' + tone} onClick={() => onOpen(chat.id)}>
      {tone === 'running' ? <span className="spinner small" aria-hidden="true" />
        : tone === 'done' ? <Icon name="check" size={14} className="overview-done" />
          : <span className={'dot ' + (tone === 'problem' ? 'bad' : 'attention')} aria-hidden="true" />}
      <span className="attention-waiting-body">
        <span className="attention-waiting-title">
          <span className="ellipsis">{chat.title}</span>
          {unread && <span className="dot unread" role="img" aria-label={s('unreadResponse')} />}
        </span>
        <span className="attention-waiting-meta ellipsis">{meta.filter(Boolean).join(' · ')}</span>
        {summary && <span className="overview-summary">{summary}</span>}
      </span>
      <Icon name="chevronRight" size={14} className="attention-chevron" />
    </button>
  )
}

interface CardProps {
  card: RemoteOverviewCard
  projectName: string | null
  online: boolean
  blocked: boolean
  send: Progress
  /** The card's last command, once the Mac has taken it. */
  submittedID: string | null
  onAction: (digest: string, action: string, input: string | null) => void
  onUnlock: (digest: string, request: string) => void
  children: ReactNode
}

/** A project's card. Its text is the project's own data, shown plain. */
function ProjectCard({ card, projectName, online, blocked, send, submittedID, onAction, onUnlock, children }: CardProps) {
  const [bodyChoice, setBodyChoice] = useState<boolean | null>(null)
  // A button that uses the text without showing it in its own form needs the text on screen.
  const showingBody = bodyChoice ?? (card.actions ?? []).some((action) => action.usesBody === true && action.input?.prefillsBody !== true)
  const setShowingBody = setBodyChoice
  const expires = dateText(card.expiresAt)
  return (
    <article className="attention-card blocker">
      <Icon name={cardIcons[card.kind] ?? 'check'} size={18} className="attention-card-icon" />
      <div className="attention-card-body">
        <div className="attention-card-text">{card.title}</div>
        {card.summary && <div className="attention-card-detail">{card.summary}</div>}
        {card.body && showingBody && <div className="overview-card-body">{card.body}</div>}
        {card.body && (
          <button type="button" className="button text overview-more" aria-expanded={showingBody} onClick={() => setShowingBody(!showingBody)}>
            {showingBody ? s('hideText') : s('showText')}
          </button>
        )}
        {card.bodyOnMac === true && <div className="attention-card-detail">{s('openOnMac')}</div>}
        <div className="attention-card-meta">
          {[projectName, dateText(card.createdAt), expires && t(`до ${expires}`, `until ${expires}`)].filter(Boolean).join(' · ')}
          <SiteLink url={card.url} />
        </div>
        {card.digest && <CardActions card={card} digest={card.digest} bodyVisible={showingBody} online={online} blocked={blocked} send={send} submittedID={submittedID} onAction={onAction} onUnlock={onUnlock}>{children}</CardActions>}
      </div>
    </article>
  )
}

const runTexts: Record<string, StringKey> = { waiting: 'cardWaiting', running: 'cardRunning', failed: 'cardFailed' }
const actionBlockerTexts = { mac: 'cardOnlyMac', noScript: 'cardNoScript', unknown: 'cardUnknownAction', bodyOnMac: 'cardBodyOnMac', bodyHidden: 'cardBodyHidden' } as const

function CardActions({ card, digest, bodyVisible, online, blocked, send, submittedID, onAction, onUnlock, children }: Omit<CardProps, 'projectName'> & { digest: string; bodyVisible: boolean }) {
  // The same card may be open in the list and in the decisions dialog at once.
  const choiceName = useId()
  // The card as it was when the user opened the form or the question: the Mac refuses the action if the card changed since.
  // `tried`: this form was sent. After a refusal the user is asked to look again, so the next try is about the card shown now.
  const [open, setOpen] = useState<{ action: RemoteOverviewAction; digest: string; tried: boolean } | null>(null)
  const [confirming, setConfirming] = useState(false)
  const [input, setInput] = useState('')
  const run = card.run
  const locked = run != null && run.state !== 'failed'
  const unavailable = !online || blocked || send === 'busy'
  const close = () => { setOpen(null); setConfirming(false) }
  // Until the Mac takes the action, the form keeps what the user typed.
  useEffect(() => { if (submittedID || locked) close() }, [submittedID, locked])
  const submit = (action: RemoteOverviewAction, seen: string) => {
    setOpen((current) => current && { ...current, tried: true })
    onAction(seen, action.id, action.input ? (action.input.type === 'choice' && !input ? null : input) : null)
  }
  const start = (action: RemoteOverviewAction) => {
    setInput(action.input?.prefillsBody === true ? card.body ?? '' : '')
    if (!action.input && action.confirm !== true) return submit(action, digest)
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
              onClick={() => (open.action.confirm === true && !confirming ? setConfirming(true) : submit(open.action, open.tried && send === 'failed' ? digest : open.digest))}>
              <span>{open.action.label}</span>
            </button>
            <button type="button" className="button text small" onClick={close}><span>{s('cancel')}</span></button>
          </>
        )}
        {!locked && !open && (card.actions ?? []).map((action) => {
          const blocker = !online ? s('macOffline') : ((reason) => reason && s(actionBlockerTexts[reason]))(actionBlocker(card, action, bodyVisible))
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
      {!locked && !open && (card.actions ?? []).some((action) => actionBlocker(card, action, bodyVisible) === 'mac') && <div className="attention-card-detail">{s('cardOnlyMac')}</div>}
    </>
  )
}

/** The site is part of the link's text, so the user sees where it leads. */
function SiteLink({ url }: { url: string | null | undefined }) {
  const link = safeLink(url)
  if (!link) return null
  return (
    <a className="overview-link" href={link.href} target="_blank" rel="noopener noreferrer" title={link.href}>
      <Icon name="external" size={12} />{link.hostname}
    </a>
  )
}

/** How a waiting item reads: a label, the main line and the details. */
function waitingItemText(item: RemoteWaitingItem): { kind: string | null; title: string | null | undefined; detail: string | null | undefined } {
  switch (item.kind) {
    case 'browser': return {
      kind: item.title, title: item.detail,
      detail: s(item.state === 'uncertain' ? 'browserCloseUncertain' : item.state === 'done' ? 'browserTabDone' : 'browserOnMac'),
    }
    case 'pullRequest': return { kind: item.title, title: pullRequestText(item.state), detail: null }
    case 'autonomyEvent': return { kind: toneText(item.state), title: item.title, detail: item.detail }
    case 'notice': return { kind: null, title: item.title, detail: item.detail }
    default: return { kind: item.title, title: item.title, detail: null }
  }
}

function WaitingItem({ item, projectName, children }: { item: RemoteWaitingItem; projectName: string | null; children: ReactNode }) {
  const pullRequest = item.kind === 'pullRequest'
  const autonomy = item.kind === 'autonomyEvent'
  const text = waitingItemText(item)
  const problem = item.state === 'checksFailed' || item.state === 'conflict' || (autonomy && item.state === 'critical')
  return (
    <article className={'attention-card ' + (item.kind === 'browser' || (autonomy && !problem) ? 'blocker' : problem ? 'runProblem' : 'plain')}>
      <Icon name={item.kind === 'browser' ? 'globe' : pullRequest ? (problem ? 'warning' : 'link') : autonomy ? 'warning' : 'bubbles'} size={18} className="attention-card-icon" />
      <div className="attention-card-body">
        {text.kind && <div className="attention-card-kind">{text.kind}</div>}
        <div className="attention-card-text">{text.title}</div>
        {text.detail && <div className="attention-card-detail">{text.detail}</div>}
        {(projectName || item.url) && <div className="attention-card-meta">{projectName}<SiteLink url={item.url} /></div>}
        <div className="attention-card-actions">{children}</div>
      </div>
    </article>
  )
}

function Metrics({ metrics }: { metrics: NonNullable<RemoteOverview['metrics']> }) {
  return (
    <Section title={metrics.title || s('metrics')}>
      <div className="overview-block overview-metrics">
        <table>
          <thead><tr><td />{metrics.columns.map((column, index) => <th key={index} scope="col">{column}</th>)}</tr></thead>
          <tbody>
            {metrics.rows.map((row, index) => (
              <tr key={index}>
                <th scope="row">{row.label}</th>
                {row.values.map((value, column) => <td key={column}>{value.toLocaleString(locale())}</td>)}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </Section>
  )
}

function EventRow({ event }: { event: RemoteOverviewEvent }) {
  return (
    <li className={event.tone}>
      {event.tone === 'good' ? <Icon name="check" size={13} /> : event.tone === 'problem' ? <Icon name="warning" size={13} /> : <span className="dot off" aria-hidden="true" />}
      <div>
        <div>{event.text}</div>
        <div className="attention-card-meta">{dateText(event.at)}<SiteLink url={event.url} /></div>
      </div>
    </li>
  )
}

const toneTexts: Record<string, StringKey> = { critical: 'autonomyToneCritical', warning: 'autonomyToneWarning', success: 'autonomyToneSuccess' }
function toneText(tone: string | null | undefined): string {
  return s(toneTexts[tone ?? ''] ?? 'autonomyToneInfo')
}

const autoReadyStateTexts: Record<string, StringKey> = {
  queued: 'autoReadyQueued', running: 'autoReadyRunning', finished: 'autoReadyFinished',
}
function AutoReadyRow({ item, projectName, online, cancelState, onCancel, children }: {
  item: RemoteAutoReadyItem
  projectName: string | null
  online: boolean
  cancelState: Progress
  onCancel: () => void
  children: ReactNode
}) {
  const tone = item.state === 'finished' ? 'good' : ''
  const stateLabel = s(autoReadyStateTexts[item.state] ?? 'autoReadyQueued')
  const meta = [stateLabel, projectName, item.branch, dateText(item.at)]
  return (
    <li className={tone}>
      {item.state === 'finished' ? <Icon name="check" size={13} /> : <span className={'dot ' + (item.state === 'running' ? 'ok' : 'off')} aria-hidden="true" />}
      <div>
        <div>{item.title}</div>
        {item.summary && <div className="overview-event-detail">{item.summary}</div>}
        <div className="attention-card-meta">{meta.filter(Boolean).join(' · ')}</div>
        <div className="attention-card-actions">
          {children}
          {item.canCancel && (
            <button type="button" className="button small" disabled={!online || cancelState === 'busy'} onClick={onCancel}>
              <span>{cancelState === 'busy' ? s('autoReadyCancelling') : s('autoReadyCancel')}</span>
            </button>
          )}
          {cancelState === 'failed' && <span className="attention-error">{s('autoReadyCancelFailed')}</span>}
        </div>
      </div>
    </li>
  )
}

function AutonomyEventRow({ event, projectName, children }: { event: RemoteAutonomyEvent; projectName: string | null; children: ReactNode }) {
  const tone = event.resolved === true || event.tone === 'success' ? 'good' : event.tone === 'critical' || event.tone === 'warning' ? 'problem' : ''
  const meta = [event.resolved === true ? s('autonomyResolved') : toneText(event.tone), projectName, dateText(event.at),
    event.occurrences > 1 ? t(`повторялось: ${event.occurrences}`, `seen ${event.occurrences} times`) : null]
  return (
    <li className={tone}>
      {tone === 'good' ? <Icon name="check" size={13} /> : tone === 'problem' ? <Icon name="warning" size={13} /> : <span className="dot off" aria-hidden="true" />}
      <div>
        <div>{event.title}</div>
        {event.detail && <div className="overview-event-detail">{event.detail}</div>}
        <div className="attention-card-meta">{meta.filter(Boolean).join(' · ')}</div>
        <div className="attention-card-actions">{children}</div>
      </div>
    </li>
  )
}

function RoutineRow({ routine, online, start, submitted, blocked, onRun, children }: {
  routine: RemoteOverviewRoutine
  online: boolean
  start: Progress
  /** The Mac took the command; the published run follows. */
  submitted: boolean
  blocked: boolean
  onRun: () => void
  children: ReactNode
}) {
  const status = routine.status
  const at = dateText(routine.at)
  const next = dateText(routine.next)
  const running = status === 'starting' || status === 'running'
  const tone = running ? 'ok' : status === 'waitingForQuota' || status === 'uncertain' ? 'attention'
    : status === 'failed' || status === 'blocked' ? 'bad' : routine.enabled ? 'ok' : 'off'
  // A command to an offline Mac would wait and start the routine at an unexpected time.
  const blocker = !online ? s('macOffline') : routine.blocker ? s(blockerTexts[routine.blocker] ?? 'routineBlocked') : null
  return (
    <div className="overview-routine">
      <span className={'dot ' + tone} aria-hidden="true" />
      <div className="attention-waiting-body">
        <span className="attention-waiting-title"><span className="ellipsis">{routine.name}</span></span>
        <span className="overview-summary">
          {[status ? s(runStatusTexts[status] ?? 'runStatusUnknown') : s('noRunsYet'), at,
            routine.manual ? s('routineManual') : !routine.enabled ? s('routinePaused') : next ? t(`следующий: ${next}`, `next: ${next}`) : s('routineNoNext'),
          ].filter(Boolean).join(' · ')}
        </span>
        {start === 'failed' && <span className="attention-error">{s('routineStartFailed')}</span>}
      </div>
      <div className="overview-routine-actions">
        {children}
        <button type="button" className="button small" disabled={blocker !== null || blocked || (start === 'busy' && !submitted)} title={blocker ?? s('runNowHint')} onClick={onRun}>
          <Icon name="play" size={12} />
          <span>{start === 'busy' && !submitted ? s('starting') : s('runNow')}</span>
        </button>
      </div>
    </div>
  )
}

function decisionsWaiting(count: number): string {
  const form = new Intl.PluralRules('ru').select(count)
  return t(`${count} ${form === 'one' ? 'решение ждёт' : form === 'few' ? 'решения ждут' : 'решений ждут'}`, `${count} ${count === 1 ? 'decision is' : 'decisions are'} waiting`)
}

const cardIcons: Record<string, IconName> = { reply: 'bubbles', browser_assist: 'globe', meeting: 'calendar', task: 'check' }

const reasonTexts: Record<string, StringKey> = {
  approval: 'waitingForApproval', question: 'waitingForAnswer', failed: 'chatFailed', reply: 'waitingForReply',
  running: 'chatWorking', limit: 'waitingForLimit', restart: 'waitingForRestart', queued: 'chatQueued', background: 'waitingForBackground',
}
function reasonText(reason: string | null | undefined): string {
  return s(reasonTexts[reason ?? ''] ?? 'actionRequired')
}

const runStatusTexts: Record<string, StringKey> = {
  starting: 'runStarting', running: 'runRunning', waitingForQuota: 'runWaitingForQuota', completed: 'runCompleted', failed: 'chatFailed',
  interrupted: 'runInterrupted', uncertain: 'runUncertain', blocked: 'runBlocked', skipped: 'runSkipped',
}
const blockerTexts: Record<string, StringKey> = { running: 'routineRunning', quota: 'routineQuota', scheduler: 'routineScheduler', limit: 'routineLimit' }

const pullRequestTexts: Record<string, StringKey> = {
  checksFailed: 'prChecksFailed', checksPassed: 'prChecksPassed', newActivity: 'prNewActivity', conflict: 'prConflict', merged: 'prMerged', closed: 'prClosed',
}
function pullRequestText(kind: string | null | undefined): string {
  return s(pullRequestTexts[kind ?? ''] ?? 'actionRequired')
}

function dateText(iso: string | null | undefined): string | null {
  const value = iso ? Date.parse(iso) : Number.NaN
  return Number.isFinite(value) ? formatDateTime(new Date(value)) : null
}

/** What the user should know about a project's data itself. */
function overviewNotices(overview: RemoteOverview, now: number): string[] {
  const notices: string[] = []
  const file = overview.problemDetail ?? ''
  if (overview.problem) {
    const text = ({
      badPath: t(`Путь к файлу данных должен вести внутрь проекта: ${file}.`, `The data file path must stay inside the project: ${file}.`),
      missing: t(`Файл данных не найден: ${file}.`, `Data file not found: ${file}.`),
      notReadable: t(`Файл данных нельзя прочитать: ${file}.`, `The data file cannot be read: ${file}.`),
      tooLarge: t(`Файл данных больше 256 КБ: ${file}.`, `The data file is larger than 256 KB: ${file}.`),
      unsupportedVersion: t(`Формат данных не поддерживается этой версией ${APP_NAME}.`, `This version of ${APP_NAME} does not support the data format.`),
      missingField: t(`В файле данных нет верного поля ${file}.`, `The data file has no valid ${file} field.`),
    } as Record<string, string>)[overview.problem] ?? t(`Файл данных повреждён: ${file}.`, `The data file is damaged: ${file}.`)
    notices.push(overview.generatedAt ? text + t(' Показаны последние хорошие данные.', ' The last good data is shown.') : text)
  }
  if (isStale(overview, now)) {
    const date = dateText(overview.generatedAt)
    notices.push(t(`Данные устарели: проект обновил их ${date}.`, `Data is out of date: the project updated it on ${date}.`))
  }
  const skipped = (overview.skippedCards ?? 0) + (overview.skippedEvents ?? 0)
  if (skipped > 0) notices.push(t(`Не удалось прочитать карточек и событий: ${skipped}.`, `Cards and events that could not be read: ${skipped}.`))
  if (overview.metricsInvalid) notices.push(t('Не удалось прочитать блок показателей.', 'The metrics block could not be read.'))
  const dropped = (overview.droppedCards ?? 0) + (overview.droppedEvents ?? 0) + (overview.droppedRoutines ?? 0)
  if (dropped > 0) notices.push(t(`Не поместилось сюда, смотри на Mac: ${dropped}.`, `Did not fit here, see the Mac: ${dropped}.`))
  return notices
}

function kindIcon(kind: string): IconName {
  if (kind === 'quotaWait') return 'hourglass'
  if (kind === 'blocker') return 'warning'
  return 'diamond'
}

function kindTitle(kind: string): string {
  if (kind === 'quotaWait') return s('attentionQuotaWait')
  if (kind === 'blocker') return s('attentionBlocker')
  return s('attentionRunProblem')
}

function formatMeta(item: RemoteAttentionItem, project: RemoteProject | null): string {
  const parts = [project?.name, item.jobName]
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
