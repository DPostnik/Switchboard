import { useEffect, useMemo, useState, type ReactNode } from 'react'
import { language, locale, t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { APP_NAME } from '../identity'
import { allDeliverables, allProjectsScope, attentionChatPrefix, autonomyEventChatPrefix, autonomyHandoffPrefix, autoReadyChatPrefix, backlogChatPrefix, cardChatPrefix, chatAnswerPrefix, chatWaitingPrefix, commands, inboxNotePrefix, jobChatPrefix, webChatID } from '../protocol/commands'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import type { LiveHostLoad } from '../protocol/live'
import { activePlans, assistantBriefing, assistantStatus, autonomyEvents, autoReadyItems, backlogCards, backlogItems, doneChats, entryCategory, hasRemoteCapability, isDoneEvent, isHandoffCard, isOpenEvent, isRunBannerCard, isStale, needsUser, needsYouByProject, overviewCategories, planNeedsAttention, progressChats, recentDoneItems, waitingEntries, type ActivePlanEntry, type OverviewCategory, type WaitingEntry } from '../protocol/overview'
import type { MacRestart } from '../protocol/realtime'
import { chatKey } from '../protocol/receipts'
import { findCoordinatorHome, findProject, isChatUnread } from '../protocol/snapshot'
import type { RemoteAssistantBriefingNeedsYouItem, RemoteAttentionItem, RemoteAutonomyEvent, RemoteAutoReadyItem, RemoteBacklogInboxNote, RemoteBacklogActionID, RemoteBacklogCard, RemoteBacklogDeliveryActionID, RemoteChat, RemoteChatState, RemoteCommand, RemoteDevice, RemoteOverview, RemoteOverviewCard, RemoteOverviewEvent, RemoteOverviewRoutine, RemoteProject, RemoteRecentDoneItem } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { AssistantBriefing, ShippedList, type BriefingHost } from './AssistantBriefing'
import { BacklogCardsView } from './BacklogCardsView'
import { ChatView } from './ChatView'
import { ChoiceMenu } from './ComposerMenus'
import { DecisionsModal } from './DecisionsModal'
import { canContinueStoppedChat, DeliveryNotice, Dock } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { HandoffCard, useOpenLaunchedChat } from './HandoffCard'
import { HandoffPlanCard } from './HandoffPlanCard'
import { HostAlertsSection, OverviewReleasePool } from './HostBanners'
import { Icon } from './Icon'
import { blockerTexts, routineTone, runStatusTexts } from './RoutinesPage'
import { AutonomyBanners, autoReadyStateTexts, BacklogActions, BacklogItemCard, backlogMeta, backlogReadinessKey, backlogReadinessText, Calm, categoryTitles, CategoryTile, CountLink, dateText, formatMeta, ItemCard, kindTitle, ProjectCardForm, reasonText, recommendationText, recommendedAnswers, Section, SiteLink, toneText, VerificationTrainStrip, waitingItemText, type AutonomyBannerEntry, type CardProps, type OverviewItem, type Progress } from './OverviewCards'
import { NewConversationButton, NewCoordinatorView, useCoordinatorStart } from './NewCoordinatorView'
import { QuickMessage } from './QuickMessage'
import { store, stored } from './storage'
import { PanelContext, Toolbar } from './Toolbar'
import { narrowQuery, useMediaQuery } from './useMediaQuery'
import { useNow } from './useNow'

interface Props {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  /** The app restart as the workspace knows it. */
  restart?: MacRestart | null
  /** The drawer covers the page, so nobody reads the coordinator's chat. */
  covered?: boolean
  onOpen: (chatID: string) => void
  /** Opens the new chat of a project; its draft may already have a text. */
  onNewChat?: (projectID: string) => void
  /** Opens the Routines page, at one routine with its ID. */
  onRoutines?: (id?: string) => void
}

const projectKey = 'switchboard.overviewProject'
const panelKey = 'switchboard.coordinator'
/** A page that needs the user shows no list with more items than this (the Mac's `OverviewCategoryLayout.pageLimit`). */
const pageLimit = 7
/** Cards on one page of the lists that only inform: full rows of two. */
const listLimit = 8
/** What an open autonomy event asks for; any other kind shows its tone. */
const eventKindTexts: Record<string, StringKey> = { manualLiveRequired: 'autonomyManualLive', batchFailure: 'autonomyBatchFailure' }

/** Codes of `backlog_inbox_reconciler.py`. */
const inboxReasonTexts: Record<string, StringKey> = {
  target_already_closed: 'inboxNoteClosedTarget', unstructured: 'inboxNoteUnstructured', unsupported_mode: 'inboxNoteUnsupportedMode', invalid_payload: 'inboxNoteInvalid',
  ambiguous: 'inboxNoteAmbiguous', unmatched: 'inboxNoteUnmatched', hash_conflict: 'inboxNoteHashConflict', cross_section_refused: 'inboxNoteCrossSection',
  waiting_external_refused: 'inboxNoteWaitingExternal', promotion_refused: 'inboxNotePromotion', lint_failed: 'inboxNoteLintFailed',
}

/** A chat that waits for one of these can be closed without an answer. */
const canSettleReason = (reason: string | null | undefined) => reason === 'reply' || reason === 'failed' || reason === 'coordinatorPaused'

type Base = { owner: string; device: string; project: string }
type ChatEntry = { chat: RemoteChat; state: RemoteChatState; project: RemoteProject | undefined }

/** The landing page: tiles, then the cards of one tile, then a review one card at a time. Beside it is the Overview coordinator's
 *  chat, or the chat of the card the user is at; in a narrow window the coordinator is behind a switch and chats open in full. */
export function OverviewPage({ engine, state, device, restart = null, covered = false, onOpen, onNewChat, onRoutines }: Props) {
  const [selectedID, setSelectedID] = useState(() => stored(projectKey))
  const [page, setPage] = useState<{ category: OverviewCategory; project?: string } | null>(null)
  /** A list with a page of its own. */
  const [list, setList] = useState<'backlog' | 'shipped' | null>(null)
  const [listPage, setListPage] = useState(0)
  const [backlogFilter, setBacklogFilter] = useState<string>('all')
  const [backlogPage, setBacklogPage] = useState(0)
  /** `key`: the card the review starts with. */
  const [review, setReview] = useState<{ category: OverviewCategory; project?: string; key?: string } | null>(null)
  const [reviewChat, setReviewChat] = useState<string | null>(null)
  const [besideID, setBesideID] = useState<string | null>(null)
  const [coordinatorHidden, setCoordinatorHidden] = useState(() => stored(panelKey) === 'hidden')
  // Commands this page sent, by the chat column they carry.
  const [sent, setSent] = useState<Record<string, string>>({})
  // The last command of each card. Its chat column names the card's old version, so a changed card still finds it here.
  const [sentCards, setSentCards] = useState<Record<string, { commandID: string; chat: string }>>({})
  // The version, action, and snapshot revision of a backlog card when its last command was sent.
  const [sentBacklog, setSentBacklog] = useState<Record<string, { digest: string; action: RemoteBacklogActionID | RemoteBacklogDeliveryActionID; revision: number }>>({})
  const [opening, setOpening] = useState<string | null>(null)
  const narrow = useMediaQuery(narrowQuery)
  const [tab, setTab] = useState<'summary' | 'coordinator'>('summary')
  const coordinator = device.snapshot.chats.find((chat) => chat.coordinator === true)
  const canStartCoordinator = findCoordinatorHome(device) !== undefined
  const start = useCoordinatorStart({ engine, state, device, current: coordinator, adopts: true })

  const projects = useMemo(() => device.snapshot.projects.filter((project) => project.hidden !== true), [device])
  const now = useNow(60_000, true)
  const project = projects.find((value) => value.id === selectedID)
  const projectID = project?.id
  const everything = useMemo(() => waitingEntries(device, now), [device, now])
  const allBacklog = useMemo(() => backlogCards(device), [device])
  const hasBacklogCards = hasRemoteCapability(device, 'backlog_cards_v1')
  const showsBacklog = list === 'backlog' && hasBacklogCards
  const backlogCounts = projects.flatMap((value) => (hasBacklogCards && value.backlogSummary && (projectID === undefined || value.id === projectID) ? [value.backlogSummary] : []))
  // A Mac without the cards publishes the first items in the snapshot.
  const scopedBacklogItems = useMemo(() => (hasBacklogCards ? [] : backlogItems(device, projectID)), [device, projectID, hasBacklogCards])
  const backlogStatuses = useMemo(() => {
    const order = ['ready', 'needs_decision', 'raw', 'waiting_external', 'deferred', 'untagged']
    const counts = new Map<string, number>()
    for (const entry of scopedBacklogItems) {
      const key = backlogReadinessKey(entry.item.readiness)
      counts.set(key, (counts.get(key) ?? 0) + 1)
    }
    return order.filter((key) => counts.has(key)).map((key) => ({ key, count: counts.get(key)! }))
  }, [scopedBacklogItems])
  const activeBacklogFilter = backlogFilter === 'all' || backlogStatuses.some((entry) => entry.key === backlogFilter) ? backlogFilter : 'all'
  const visibleBacklogItems = useMemo(
    () => (activeBacklogFilter === 'all' ? scopedBacklogItems : scopedBacklogItems.filter(({ item }) => backlogReadinessKey(item.readiness) === activeBacklogFilter)),
    [scopedBacklogItems, activeBacklogFilter],
  )
  const backlogPages = Math.max(1, Math.ceil(visibleBacklogItems.length / listLimit))
  const currentBacklogPage = Math.min(backlogPage, backlogPages - 1)
  const waitingCounts = useMemo(() => needsYouByProject(device, now), [device, now])
  const briefing = useMemo(() => assistantBriefing(device, projectID), [device, projectID])
  const shipped = list === 'shipped' ? briefing?.shipped : undefined
  const listTitle = showsBacklog ? [s('backlogSection'), project?.name].filter(Boolean).join(' · ')
    : shipped && [s('briefingShipped'), project?.name, shipped.length].filter((part) => part !== undefined).join(' · ')
  /** What waits outside the selected project, also the matters of no project. */
  const waitsElsewhere = briefing && projectID !== undefined ? waitingCounts.total - (waitingCounts.counts.get(projectID) ?? 0) : 0
  const online = state.macs.has(device.id.toLowerCase())
  const hostLoad = online ? state.hostLoad.get(device.id.toLowerCase()) : undefined
  const lang = language()
  const notices = useMemo(
    () => projects.filter((value) => projectID === undefined || value.id === projectID).flatMap((value) => {
      const texts = value.overview ? overviewNotices(value.overview, now) : []
      if (value.backlogCardsOmitted) texts.push(t(`Не поместилось задач бэклога, смотри на Mac: ${value.backlogCardsOmitted}.`, `Backlog items that did not fit here, see the Mac: ${value.backlogCardsOmitted}.`))
      if (value.backlogItemsOmitted && !hasBacklogCards) texts.push(t(`Не поместилось карточек бэклога, смотри на Mac: ${value.backlogItemsOmitted}.`, `More backlog items are on the Mac: ${value.backlogItemsOmitted}.`))
      return texts.map((text) => (projectID !== undefined ? text : `${value.name}: ${text}`))
    }),
    [projects, projectID, now, lang, hasBacklogCards],
  )

  const chatsByID = useMemo(() => new Map(device.snapshot.chats.map((chat) => [chat.id, chat])), [device])
  const isListed = (id: string) => chatsByID.has(id)
  const listedChat = (id: string | null | undefined) => (id ? chatsByID.get(id) : undefined)
  /** Beside the page, so the cards stay in place. The review already shows its chat there, so from it the chat opens in full. */
  const show = (id: string) => {
    if (narrow || review) onOpen(id)
    else setBesideID(id === coordinator?.id ? null : id)
  }
  useEffect(() => {
    if (!opening || !isListed(opening)) return
    setOpening(null)
    show(opening)
  }, [device.snapshot.chats, opening, onOpen])

  // The launched card leaves the page before the new chat is on the list.
  const onLaunch = useOpenLaunchedChat(device, show)

  const showRoutines = (id?: string) => {
    uiActions.record({ element: UIElementID.navJobs, action: 'click', category: 'navigation', project: projectID, target: id })
    onRoutines?.(id)
  }
  const openPage = (category: OverviewCategory, owner?: string) => {
    uiActions.record({ element: UIElementID.overviewCategoryOpen, action: 'open', category: 'navigation', project: owner ?? projectID, target: category })
    uiActions.recordScreenView(needsUser(category) ? UIElementID.screenOverviewNeedsYou : UIElementID.screenOverviewProjects, {
      project: owner ?? projectID,
      target: category,
    })
    setPage({ category, project: owner })
    setListPage(0)
  }
  const openList = (next: 'backlog' | 'shipped') => {
    uiActions.record({ element: UIElementID.overviewCategoryOpen, action: 'open', category: 'navigation', project: projectID, target: next })
    setList(next)
  }
  const showCoordinator = () => {
    setBesideID(null)
    if (narrow) setTab('coordinator')
    else if (coordinatorHidden) hideCoordinator(false)
  }
  const select = (id: string) => {
    uiActions.record({ element: UIElementID.navOverviewProject, action: 'click', category: 'navigation', project: id || undefined, outcome: id ? 'project' : 'all' })
    uiActions.recordScreenView(id ? UIElementID.screenOverviewProject : UIElementID.screenOverviewProjects, { project: id || undefined })
    setSelectedID(id)
    setPage(null)
    setBacklogFilter('all')
    setBacklogPage(0)
    store(projectKey, id)
  }
  const hideCoordinator = (hidden: boolean) => {
    uiActions.record({ element: UIElementID.overviewCoordinatorToggle, action: 'toggle', category: 'navigation', project: projectID, outcome: hidden ? 'hide' : 'show' })
    setCoordinatorHidden(hidden)
    store(panelKey, hidden ? 'hidden' : 'shown')
  }
  const openReview = (next: { category: OverviewCategory; project?: string; key?: string }) => {
    uiActions.record({ element: UIElementID.autonomyDecisionsOpen, action: 'open', category: 'autonomy', project: next.project ?? projectID, target: next.category })
    setReview(next)
  }

  const perform = async (make: (base: Base) => RemoteCommand, projectID: string) => {
    const command = await engine.perform((owner) => make({ owner, device: device.id, project: projectID }))
    if (command) setSent((current) => ({ ...current, [command.chat]: command.id }))
    return command
  }
  const performCard = (card: string, projectID: string, make: (base: Base) => RemoteCommand) => void perform((base) => {
    const command = make(base)
    setSentCards((current) => ({ ...current, [`${projectID}:${card}`]: { commandID: command.id, chat: command.chat } }))
    return command
  }, projectID)
  const commandOf = (chat: string, id = sent[chat]) => (id ? state.commands.find((value) => value.id === id) : undefined)
  const progressOf = (chat: string, id = sent[chat]): Progress => {
    if (state.inFlight.has(chatKey(device.id, chat))) return 'busy'
    const command = commandOf(chat, id)
    if (!command) return 'idle'
    return command.status === 'rejected' || command.status === 'uncertain' ? 'failed' : 'busy'
  }
  const openOrRestore = async (chat: string, projectID: string) => {
    uiActions.record({ element: UIElementID.navChat, action: 'open', category: 'navigation', project: projectID, chat, outcome: 'overview' })
    if (isListed(chat)) show(chat)
    else if (await perform((base) => commands.restore(base, chat), projectID)) setOpening(chat)
  }
  const openButton = (chat: string | null | undefined, canRestore: boolean, projectID: string | undefined, label: StringKey, primary = false) => {
    if (!chat || projectID === undefined || !(isListed(chat) || canRestore)) return null
    const value: Progress = isListed(chat) ? 'idle' : progressOf(chat)
    return (
      <button type="button" className={'button small' + (primary ? ' primary' : '')} disabled={value === 'busy'} onClick={() => void openOrRestore(chat, projectID)}>
        {value === 'busy' ? s('opening') : value === 'failed' ? s('restoreFailed') : s(label)}
      </button>
    )
  }

  const resolveEventButton = (eventID: string, projectID: string) => {
    const value = progressOf(autonomyEventChatPrefix + eventID)
    return (
      <>
        <button type="button" className="button small" disabled={!online || value === 'busy'} onClick={() => {
          uiActions.record({ element: UIElementID.autonomyEventResolve, action: 'dismiss', category: 'autonomy', project: projectID, target: eventID })
          void perform((base) => commands.resolveAutonomyEvent(base, eventID), projectID)
        }}>
          {value === 'busy' ? s('resolving') : s('markResolved')}
        </button>
        {value === 'failed' && <span className="attention-error">{s('autonomyEventResolveFailed')}</span>}
      </>
    )
  }
  const inboxNoteList = (notes: RemoteBacklogInboxNote[], eventID: string, projectID: string) => (
    <ul className="overview-notices">
      {notes.map((note) => {
        const value = progressOf(inboxNotePrefix + note.file), reason = inboxReasonTexts[note.reason]
        return (
          <li key={note.file}>
            <div>
              <button type="button" className="button small" aria-label={`${s('inboxNoteArchive')}: ${note.file}`} disabled={!online || value === 'busy'} onClick={() => {
                uiActions.record({ element: UIElementID.autonomyEventDismiss, action: 'dismiss', category: 'autonomy', project: projectID, target: eventID })
                void perform((base) => commands.archiveInboxNote(base, note.file), projectID)
              }}>
                {value === 'busy' ? s('inboxNoteArchiving') : s('inboxNoteArchive')}
              </button>
            </div>
            <span>
              <strong>{note.title || note.file}</strong>
              <br />{reason ? s(reason) : note.detail || note.reason}
              {note.preview && <><br />{note.preview}</>}
              {value === 'failed' && <><br /><span className="attention-error">{s('inboxNoteArchiveFailed')}</span></>}
            </span>
          </li>
        )
      })}
    </ul>
  )
  const dismissEvent = (eventID: string, projectID: string) => {
    uiActions.record({ element: UIElementID.autonomyEventDismiss, action: 'dismiss', category: 'autonomy', project: projectID, target: eventID })
    void perform((base) => commands.dismissAutonomyEvent(base, eventID), projectID)
  }
  const dismissButton = (eventID: string, projectID: string, label: StringKey, onDismiss: () => void = () => dismissEvent(eventID, projectID)) => {
    // The Mac took "Clear all"; events that come later can be cleared again.
    const cleared = eventID === allDeliverables && commandOf(autonomyEventChatPrefix + eventID)?.status === 'submitted'
    const value = cleared ? 'idle' : progressOf(autonomyEventChatPrefix + eventID)
    return (
      <>
        <button type="button" className="button small" disabled={!online || value === 'busy'} onClick={onDismiss}>
          {value === 'busy' ? s('autonomyEventDismissing') : s(label)}
        </button>
        {value === 'failed' && <span className="attention-error">{s('autonomyEventDismissFailed')}</span>}
      </>
    )
  }

  const cardControls = (card: RemoteOverviewCard, owner: RemoteProject) => {
    const last = sentCards[`${owner.id}:${card.id}`]
    const chat = last?.chat ?? cardChatPrefix + (card.digest ?? '')
    const submitted = last !== undefined && commandOf(chat, last.commandID)?.status === 'submitted'
    const key = chatKey(device.id, chat)
    return {
      key,
      props: {
        card, online, blocked: engine.isBlocked(key),
        // The Mac took it: from here the card's own state tells the rest.
        send: submitted ? 'idle' : progressOf(chat, last?.commandID),
        submittedID: submitted ? last.commandID : null,
        loadBody: engine.fetchOverviewCardBody && ((digest) => engine.fetchOverviewCardBody!(device.id, owner.id, card.id, digest)),
        onAction: (digest, action, input, bodyLoaded) => {
          uiActions.record({ element: UIElementID.overviewCardAction, action: 'submit', category: 'card', project: owner.id, target: `${card.id}:${action}` })
          return performCard(card.id, owner.id, (base) => commands.cardAction(base, card.id, digest, action, input, bodyLoaded))
        },
        onUnlock: (digest, request) => {
          uiActions.record({ element: UIElementID.overviewCardUnlock, action: 'click', category: 'card', project: owner.id, target: card.id })
          return performCard(card.id, owner.id, (base) => commands.unlockCard(base, digest, request))
        },
        children: openButton(card.run?.chat, true, owner.id, 'openChat'),
      } satisfies CardProps,
    }
  }
  const importantActions = (item: RemoteAttentionItem, owner: RemoteProject) => {
    const value = progressOf(attentionChatPrefix + item.id.toLowerCase())
    return (
      <div className="attention-card-actions">
        <button type="button" className="button primary small" disabled={value === 'busy'}
          onClick={() => {
            uiActions.record({ element: UIElementID.overviewAttentionResolve, action: 'dismiss', category: 'card', project: owner.id, chat: item.threadID, target: item.id })
            void perform((base) => commands.resolveAttention(base, item.id), owner.id)
          }}>
          {value === 'busy' ? s('resolving') : s('markResolved')}
        </button>
        {openButton(item.threadID, item.canRestoreChat === true, owner.id, 'openReport')}
        {value === 'failed' && <span className="attention-error">{s('resolveFailed')}</span>}
      </div>
    )
  }
  const performBacklog = (card: Pick<RemoteBacklogCard, 'id' | 'digest'>, ownerID: string, action: RemoteBacklogActionID | RemoteBacklogDeliveryActionID, answers?: number[], input?: string) => {
    uiActions.record({ element: UIElementID.overviewBacklogAction, action: 'submit', category: 'card', project: ownerID, target: action })
    setSentBacklog((current) => ({ ...current, [card.id]: { digest: card.digest, action, revision: device.revision ?? 0 } }))
    return perform((base) => commands.backlogAction(base, card, action, answers, input), ownerID)
  }
  const backlogSend = (card: Pick<RemoteBacklogCard, 'id' | 'digest'>): Progress => {
    const last = sentBacklog[card.id]
    // Another version is another question.
    if (!last || last.digest !== card.digest) return 'idle'
    const chat = backlogChatPrefix + card.id
    if (commandOf(chat)?.status === 'submitted' && (last.action === 'fixMerge' || (device.revision ?? 0) > last.revision)) return 'idle'
    return progressOf(chat)
  }

  const dismissChatButton = (chat: RemoteChat) => {
    const value = progressOf(chatWaitingPrefix + chat.id)
    return (
      <button type="button" className="button small" disabled={!online || value === 'busy'}
        onClick={() => {
          uiActions.record({ element: UIElementID.overviewWaitingDismiss, action: 'dismiss', category: 'card', friction: 'card_dismissed', project: chat.project, chat: chat.id })
          void perform((base) => commands.dismissChatWaiting(base, chat.id, true), chat.project)
        }}>
        {value === 'busy' ? s('dismissingChatWaiting') : s('dismiss')}
      </button>
    )
  }
  const chatItem = ({ chat, state: where, project: owner }: ChatEntry, category: OverviewCategory): OverviewItem => {
    const key = `chat:${chat.id}`
    const asks = needsUser(category) && (chat.approvals.length > 0 || (chat.interactions ?? []).length > 0)
    const question = where.reason === 'reply' ? where.question : null
    const quickOptions = question && !question.reply ? question.options : []
    const canSettle = needsUser(category) && canSettleReason(where.reason)
    const canContinue = canContinueStoppedChat(chat) && !asks && quickOptions.length === 0
    const continueBlocked = canContinue && (!online || engine.isBlocked(chatKey(device.id, chat.id)))
    const dismissProgress = canSettle ? progressOf(chatWaitingPrefix + chat.id) : 'idle'
    const answerProgress = quickOptions.length > 0 ? progressOf(chatAnswerPrefix + chat.id) : 'idle'
    const unread = category === 'done' && isChatUnread(chat, state.readCompletions[chatKey(device.id, chat.id)])
    return {
      key, category, kind: category === 'done' ? s(unread ? 'unreadResponse' : 'doneSection') : reasonText(where.reason), title: chat.title || s('newChat'),
      detail: question ? [question.text, question.context].filter(Boolean).join('\n\n') : where.summary,
      // What it asks, so the card alone says what the answer is about.
      brief: asks ? chat.approvals[0]?.details ?? (chat.interactions?.[0]?.questions[0]?.text || chat.interactions?.[0]?.message) : question ? question.text : null,
      project: owner, chat, at: chat.updated, busy: category === 'working',
      actions: (inReview) => (
        <>
          {/* Only the request itself: the chat's handoffs, plan and queue stay in the chat. */}
          {asks && inReview && <Dock engine={engine} state={state} device={device} chat={{ ...chat, handoffs: null, handoffPlan: null, queue: null, queueCount: null }}>{null}</Dock>}
          {question?.reply && (
            <div className="attention-card-detail">
              {t(
                `Неизвестно, дошёл ли ответ «${question.reply}». Открой чат и проверь: ${APP_NAME} его не повторит.`,
                `It is unknown whether the answer “${question.reply}” arrived. Open the chat and check: ${APP_NAME} will not repeat it.`,
              )}
            </div>
          )}
          {inReview && quickOptions.length > 0 && (
            <div className="attention-card-actions">
              {quickOptions.map((option, index) => (
                <button key={option} type="button" className={'button small' + (index === 0 ? ' primary' : '')}
                  disabled={!online || answerProgress === 'busy'}
                  onClick={() => {
                    uiActions.record({ element: UIElementID.questionSubmit, action: 'submit', category: 'approval', project: chat.project, chat: chat.id, outcome: 'overview_quick' })
                    void perform((base) => commands.answerChatQuestion(base, chat.id, option, question!.checkedAt), chat.project)
                  }}>
                  {option}
                </button>
              ))}
            </div>
          )}
          <div className="attention-card-actions">
            {(asks || quickOptions.length > 0) && !inReview && (
              <button type="button" className="button small primary" onClick={() => openReview({ category, project: page?.project, key })}>{s('answerCard')}</button>
            )}
            {canContinue && (
              <button type="button" className="button small primary" disabled={continueBlocked} title={s('continueStoppedHint')}
                onClick={() => {
                  uiActions.record({ element: UIElementID.chatContinueStopped, action: 'click', category: 'chat', project: chat.project, chat: chat.id, outcome: 'overview' })
                  void perform((base) => commands.send(base, chat.id, s('continueStoppedPrompt'), chat.turn), chat.project)
                }}>
                <Icon name="play" size={11} />
                <span>{s('continueStopped')}</span>
              </button>
            )}
            {openButton(chat.id, false, chat.project, 'openChat', needsUser(category) && !asks && quickOptions.length === 0 && !canContinue)}
            {canSettle && dismissChatButton(chat)}
            {answerProgress === 'busy' && <span className="attention-card-detail">{s('chatAnswerSending')}</span>}
            {answerProgress === 'failed' && <span className="attention-error">{s('chatAnswerFailed')}</span>}
            {dismissProgress === 'failed' && <span className="attention-error">{s('dismissChatWaitingFailed')}</span>}
          </div>
        </>
      ),
    }
  }
  const waitingItem = (entry: WaitingEntry): OverviewItem => {
    const category = entryCategory(entry)
    if (entry.kind === 'chat') return chatItem(entry, category)
    const owner = entry.project
    if (entry.kind === 'card') {
      const { card } = entry
      const { key, props } = cardControls(card, owner)
      const expires = dateText(card.expiresAt)
      return {
        key: `card:${owner.id}:${card.id}`, category, kind: s('projectCard'), title: card.title, detail: card.summary, project: owner, at: card.createdAt, chat: listedChat(card.run?.chat), chatID: card.run?.chat,
        meta: (expires || card.url) && (
          <>{expires && <span>{t(`до ${expires}`, `until ${expires}`)}</span>}<SiteLink url={card.url} /></>
        ),
        actions: () => <><ProjectCardForm {...props} /><DeliveryNotice engine={engine} state={state} keyValue={key} /></>,
      }
    }
    if (entry.kind === 'important') {
      const { item } = entry
      return {
        key: `important:${item.id}`, category, kind: kindTitle(item.kind), title: item.text, detail: item.detail, project: owner, meta: formatMeta(item),
        chat: listedChat(item.threadID), chatID: item.threadID, actions: () => importantActions(item, owner),
      }
    }
    const { item } = entry
    const text = waitingItemText(item)
    // The waiting item has only the tone; the event has the kind.
    const event = item.kind === 'autonomyEvent' ? owner.autonomyEvents?.find((value) => value.id === item.id) : undefined
    const label = eventKindTexts[event?.kind ?? '']
    return {
      key: `item:${owner.id}:${item.id}`, category, kind: label ? s(label) : text.kind ?? s('actionRequired'), title: text.title ?? item.title, detail: text.detail, project: owner,
      meta: event?.inboxNotes?.length ? inboxNoteList(event.inboxNotes, event.id, owner.id) : item.url && <SiteLink url={item.url} />, chat: listedChat(item.chat), chatID: item.chat,
      actions: () => (
        <div className="attention-card-actions">
          {openButton(item.chat, item.canRestoreChat === true, owner.id, 'openChat', true)}
          {item.kind === 'autonomyEvent' && resolveEventButton(item.id, owner.id)}
        </div>
      ),
    }
  }
  const backlogItem = ({ card: published, category, project: owner }: ReturnType<typeof backlogCards>[number]): OverviewItem => {
    const card = { ...published, ...published.texts?.[language()] }
    const key = `backlog:${owner.id}:${card.id}`, commandKey = chatKey(device.id, backlogChatPrefix + card.id)
    const onReview = () => openReview({ category, project: page?.project, key })
    return {
      key, category, kind: card.tag, warns: card.warns === true, selfHealing: card.sourceCode === 'self_healing', banner: isRunBannerCard(card), title: card.title, detail: card.detail, brief: card.questions.map((question) => question.question).join('\n') || null,
      recommendation: recommendationText(card), chips: card.chips, project: owner, chat: listedChat(card.chatID), chatID: card.chatID, busy: card.busy === true || category === 'working',
      meta: backlogMeta(card, onReview), reviewMeta: backlogMeta(card),
      // Only a task of the backlog has a source; runs name none.
      questions: category === 'decisions' ? card.questions : undefined,
      source: category === 'decisions' && !card.id.startsWith('run-') ? { item: card.id, version: card.digest } : undefined,
      actions: (inReview) => (
        <>
          {/* A new version starts with its own recommendations and without the answers to the old one. */}
          <BacklogActions key={card.digest} card={card} review={inReview} unavailable={!online || engine.isBlocked(commandKey)} send={backlogSend(card)}
            onAction={(...click) => void performBacklog(card, owner.id, ...click)} onReview={onReview}>
            {/* The card cuts its text. One with questions opens the review with "Answer" instead. */}
            {!inReview && category === 'decisions' && <button type="button" className="button small" onClick={onReview}>{s('readInFull')}</button>}
            {openButton(card.chatID, card.canRestoreChat === true, owner.id, 'openChat')}
          </BacklogActions>
          <DeliveryNotice engine={engine} state={state} keyValue={commandKey} />
        </>
      ),
    }
  }
  const autoReadyItem = ({ item, project: owner }: { item: RemoteAutoReadyItem; project: RemoteProject }): OverviewItem => {
    const cancelState = progressOf(autoReadyChatPrefix + item.id)
    return {
      key: `auto-ready:${item.id}`, category: 'working', kind: s('autoReadySection'), title: item.title, detail: item.summary, project: owner, at: item.at, chat: listedChat(item.chatID), chatID: item.chatID,
      chips: [s(autoReadyStateTexts[item.state] ?? 'autoReadyQueued'), item.branch ?? ''].filter(Boolean), busy: item.state === 'running',
      actions: () => (
        <div className="attention-card-actions">
          {openButton(item.chatID, item.canRestoreChat === true, owner.id, 'openChat')}
          {item.canCancel && (
            <button type="button" className="button small" disabled={!online || cancelState === 'busy'}
              onClick={() => {
                uiActions.record({ element: UIElementID.overviewAutoReadyCancel, action: 'cancel', category: 'autonomy', friction: 'auto_ready_cancelled', project: owner.id, chat: item.chatID, target: item.id })
                void perform((base) => commands.cancelAutoReady(base, item.id), owner.id)
              }}>
              {cancelState === 'busy' ? s('autoReadyCancelling') : s('autoReadyCancel')}
            </button>
          )}
          {cancelState === 'failed' && <span className="attention-error">{s('autoReadyCancelFailed')}</span>}
        </div>
      ),
    }
  }
  const eventItem = ({ event, project: owner }: { event: RemoteAutonomyEvent; project: RemoteProject }): OverviewItem => ({
    key: `event:${event.id}`, category: 'done', kind: event.resolved === true ? s('autonomyResolved') : toneText(event.tone), title: event.title, detail: event.detail, project: owner, at: event.at,
    chat: listedChat(event.chatID), chatID: event.chatID, meta: event.occurrences > 1 && t(`повторялось: ${event.occurrences}`, `seen ${event.occurrences} times`),
    actions: () => (
      <div className="attention-card-actions">
        {event.kind === 'deliverables' ? dismissButton(event.id, owner.id, 'dismiss') : openButton(event.chatID, event.canRestoreChat === true, owner.id, 'openChat')}
      </div>
    ),
  })

  const recentItem = ({ item, project: owner }: { item: RemoteRecentDoneItem; project: RemoteProject }): OverviewItem => ({
    key: `recent:${item.id}`, category: 'done', kind: s('recentlyResolved'), title: item.title, project: owner, at: item.at, chat: listedChat(item.chatID), chatID: item.chatID,
    actions: () => <div className="attention-card-actions">{openButton(item.chatID, true, owner.id, 'openChat')}</div>,
  })

  const inScope = (entry: { project: RemoteProject | undefined }) => projectID === undefined || entry.project?.id === projectID
  const backlog = allBacklog.filter(inScope)
  const events = autonomyEvents(device, projectID).filter(({ event }) => isDoneEvent(event))
  const deliverables = events.filter(({ event }) => event.kind === 'deliverables')
  const items = [
    ...everything.filter(inScope).map(waitingItem),
    ...backlog.map(backlogItem),
    ...autoReadyItems(device, projectID).map(autoReadyItem),
    ...progressChats(device).filter(inScope).map((entry) => chatItem(entry, 'working')),
    ...[...doneChats(device).filter(inScope).map((entry) => chatItem(entry, 'done')), ...events.map(eventItem), ...recentDoneItems(device, projectID).map(recentItem)]
      .sort((a, b) => (Date.parse(b.at ?? '') || 0) - (Date.parse(a.at ?? '') || 0)),
  ]
  const itemsOf = (category: OverviewCategory, owner?: string) => items.filter((item) => item.category === category && (owner === undefined || item.project?.id === owner))
  const needed = items.filter((item) => needsUser(item.category)).length, waiting = briefing?.needsYouCount ?? needed

  const itemsByKey = new Map(items.filter((item) => needsUser(item.category) && !item.banner).map((item) => [item.key.toLowerCase(), item]))
  /** The card of the same matter. Only a chat's own matter is matched by the chat: other matters merely name the chat that reported them. */
  const reviewItemOf = (need: RemoteAssistantBriefingNeedsYouItem): OverviewItem | undefined => {
    const owner = findProject(device, need.projectID)?.id ?? device.snapshot.projects[0]?.id, local = need.id.slice(need.id.indexOf(':') + 1)
    const keys = [
      `backlog:${owner}:${need.id}`, need.itemKey && `backlog:${owner}:${need.itemKey}`, need.itemKey && `backlog:${owner}:backlog:${need.itemKey}`,
      need.runID && `backlog:${owner}:run-stopped:${need.runID}`, need.runID && `backlog:${owner}:run-ready:${need.runID}`,
      need.cardID && `card:${owner}:${need.cardID}`, `item:${owner}:${local}`, need.kind.startsWith('chat_') && need.chatID && `chat:${need.chatID}`,
    ]
    return keys.flatMap((key) => (key && itemsByKey.get(key.toLowerCase())) || [])[0]
  }
  /** What the review adds to a card from the briefing: the longer text and who would do the work. */
  const briefed = new Map((briefing?.trulyNeedsYou ?? []).flatMap((need) => {
    const item = reviewItemOf(need)
    return item ? [[item.key, {
      fullDetail: (need.detail?.length ?? 0) > (item.detail?.length ?? 0) ? need.detail : undefined,
      planSteps: need.planSteps, affectedFiles: need.kind === 'needs_decision' ? need.files : undefined, workerRoleID: need.workerRoleID,
    } satisfies Partial<OverviewItem>] as const] : []
  }))
  const dismissNeed = (need: RemoteAssistantBriefingNeedsYouItem) => {
    const events = projects.flatMap((value) => (value.autonomyEvents ?? []).map((event) => ({ event, owner: value })))
    const reported = events.find(({ event }) => isOpenEvent(event) && (need.kind === 'inbox_unstructured' ? !!event.inboxNotes?.length : need.id.toLowerCase() === `event:${event.id}`.toLowerCase()))
    if (reported) return resolveEventButton(reported.event.id, reported.owner.id)
    const chat = need.kind.startsWith('chat_') ? listedChat(need.chatID) : undefined
    if (chat && canSettleReason(chat.state?.reason)) {
      return <>{dismissChatButton(chat)}{progressOf(chatWaitingPrefix + chat.id) === 'failed' && <span className="attention-error">{s('dismissChatWaitingFailed')}</span>}</>
    }
    const incident = allBacklog.find(({ card }) => card.id.toLowerCase() === need.id.toLowerCase() && card.actions.includes('dismiss'))
    return incident && (
      <button type="button" className="button small" disabled={!online || backlogSend(incident.card) === 'busy'} onClick={() => void performBacklog(incident.card, incident.project.id, 'dismiss')}>{s('dismiss')}</button>
    )
  }
  const briefingHost: BriefingHost = {
    engine, device, online, now, projectID, progressOf, backlogProgress: backlogSend, dismissNeed, reviewItemOf,
    isSubmitted: (chat) => commandOf(chat)?.status === 'submitted',
    isBlocked: (chat) => engine.isBlocked(chatKey(device.id, chat)),
    delivery: (chat) => <DeliveryNotice engine={engine} state={state} keyValue={chatKey(device.id, chat)} />,
    perform: (make, owner) => void perform(make, owner),
    openChat: (chat, owner, primary) => openButton(chat, true, owner, 'openChat', primary),
    openChatID: (chat, owner) => void openOrRestore(chat, owner),
    inboxNotes: inboxNoteList,
    deliver: (card, owner, action) => void performBacklog(card, owner, action),
    backlogAction: (card, owner, action) => void performBacklog(card, owner, action),
    review: (item) => openReview({ category: item.category, key: item.key }),
    openShipped: () => openList('shipped'),
  }

  const tiles = (user: boolean) => overviewCategories.filter((category) => needsUser(category) === user).map((category) => ({ category, listed: itemsOf(category) })).filter(({ listed }) => listed.length > 0)
  const backlogDecisions = backlogCounts.reduce((sum, value) => sum + value.needsDecision, 0)
  const tileGrid = (
    <div className="overview-tiles">
      {tiles(true).map(({ category, listed }) => (
        <CategoryTile key={category} category={category} count={listed.length} detail={breakdown(shares(listed))} onOpen={() => openPage(category)} />
      ))}
    </div>
  )
  /** The only way to these pages, so they stay reachable without a block of their own. */
  const pageLinks = (
    <nav className="overview-links" aria-label={s('otherLists')}>
      {tiles(false).map(({ category, listed }) => (
        <CountLink key={category} className={`tone-${category}`} title={s(categoryTitles[category])} count={listed.length} onOpen={() => openPage(category)} />
      ))}
      {backlogCounts.length > 0 && (
        <CountLink className="backlog-link" title={s('backlogSection')} count={backlogCounts.reduce((sum, value) => sum + value.total - value.deferred, 0)}
          detail={backlogDecisions > 0 && t(`ждут решения: ${backlogDecisions}`, `need a decision: ${backlogDecisions}`)} onOpen={() => openList('backlog')} />
      )}
    </nav>
  )
  const card = (item: OverviewItem, inGroup = false) => <ItemCard key={item.key} item={item} projectName={project || inGroup ? null : item.project?.name ?? null} now={now} />

  const plans = activePlans(device, projectID)
  const planCard = ({ plan, chat, project: owner }: ActivePlanEntry) => {
    // A chat of another step can be off the list; the Mac restores it.
    const open = (id: string) => void openOrRestore(id, id === chat.id ? chat.project : plan.steps.find((step) => step.chatID === id)?.targetProjectID ?? owner.id)
    const proposals = (chat.handoffs ?? []).filter((value) => value.planID?.toLowerCase() === plan.id.toLowerCase())
    return (
      <div key={plan.id} className="overview-plan">
        {!project && <span className="overview-plan-project">{owner.name}</span>}
        {proposals.map((proposal, index) => (
          <HandoffCard key={proposal.id} engine={engine} state={state} device={device} chat={chat} proposal={proposal} plan={plan} position={index + 1} total={proposals.length} compact
            onOpen={open} onLaunch={onLaunch} />
        ))}
        <HandoffPlanCard engine={engine} device={device} chat={chat} plan={plan} compact onOpen={open} locked={engine.isBlocked(chatKey(device.id, chat.id))} sentCommands={state.commands} lang={lang} />
        <DeliveryNotice engine={engine} state={state} keyValue={chatKey(device.id, chat.id)} />
      </div>
    )
  }
  const shownPlans = project ? plans : plans.filter(({ plan }) => planNeedsAttention(plan))

  const pageProject = page?.project === undefined ? undefined : projects.find((value) => value.id === page.project)
  const pageItems = page ? itemsOf(page.category, page.project) : []
  const pageTitle = page && [s(categoryTitles[page.category]), pageProject?.name].filter(Boolean).join(' · ')
  const toBannerEntry = ({ card: published, project: owner }: ReturnType<typeof backlogCards>[number], showProject: boolean): AutonomyBannerEntry => {
    const localized = { ...published, ...published.texts?.[language()] }
    return {
      id: `${owner.id}:${localized.id}`,
      projectName: showProject ? owner.name : null,
      title: localized.title,
      lines: (localized.detail ?? '').split('\n').map((line) => line.trim()).filter(Boolean),
    }
  }
  const homeBanners = backlog.filter(({ card: item }) => isRunBannerCard(item)).map((entry) => toBannerEntry(entry, !project))
  const trainEntries = projects.filter((value) => projectID === undefined || value.id === projectID)
    .flatMap((value) => (value.verificationTrain ? [{ id: value.id, projectName: project ? null : value.name, train: value.verificationTrain }] : []))
  const bannersForCategory = (category: OverviewCategory, owner?: string): AutonomyBannerEntry[] => {
    const relevant = backlog.filter(({ card: item, project: itemProject }) => {
      if (owner !== undefined && itemProject.id !== owner) return false
      if (category === 'attention') return isRunBannerCard(item)
      if (category === 'working') return item.id.startsWith('run-blocked:')
      if (category === 'merge') return item.id.startsWith('run-notice:')
      return false
    })
    return relevant.map((entry) => toBannerEntry(entry, !project && owner === undefined))
  }
  /** One button for all finished and stuck tasks of the project, or of every project. The agent decides what to merge. */
  const handoffBar = (owner: string | undefined) => {
    const tasks = allBacklog.filter(({ card: item, project: itemProject }) => isHandoffCard(item) && (owner === undefined || itemProject.id === owner))
    const autonomy = device.snapshot.projects.find((value) => value.autonomy != null)?.autonomy
    // An older Mac does not know the command.
    if (tasks.length === 0 || !autonomy) return null
    const scope = owner?.toLowerCase() ?? allProjectsScope, column = autonomyHandoffPrefix + scope, key = chatKey(device.id, column)
    const taken = listedChat(Object.entries(autonomy.triageChats ?? {}).find(([id]) => id.toLowerCase() === scope)?.[1])
    // The Mac took it: the chat follows, and later there can be new tasks.
    const value = commandOf(column)?.status === 'submitted' ? 'idle' : progressOf(column)
    return (
      <div>
        <div className="overview-batch autonomy-handoff">
          <div className="overview-hero-text"><strong>{t(`Готовые и застрявшие задачи: ${tasks.length}`, `Finished and stuck tasks: ${tasks.length}`)}</strong></div>
          {taken ? <button type="button" className="button" onClick={() => void openOrRestore(taken.id, taken.project)}>{s('openChat')}</button> : (
            <button type="button" className="button" disabled={!online || value === 'busy' || engine.isBlocked(key)} onClick={() => void (async () => {
              uiActions.record({ element: UIElementID.overviewAutonomyHandoff, action: 'submit', category: 'autonomy', project: owner, target: String(tasks.length) })
              const command = await perform((base) => commands.handOffAutonomousTasks(base, owner === undefined), tasks[0]!.project.id)
              if (command) setOpening(webChatID(command.id))
            })()}>
              {value === 'busy' && <span className="spinner small" aria-hidden="true" />}
              {s('autonomyHandOff')}
            </button>
          )}
        </div>
        {value === 'failed' && !taken && <span className="attention-error" role="alert">{s('autonomyHandOffFailed')}</span>}
        <DeliveryNotice engine={engine} state={state} keyValue={key} />
      </div>
    )
  }
  const categoryPage = (category: OverviewCategory) => {
    const banners = bannersForCategory(category, page?.project)
    const listed = category === 'attention' ? pageItems.filter((item) => !item.banner) : pageItems
    if (listed.length === 0) return banners.length > 0 ? <AutonomyBanners banners={banners} /> : <Calm title={s('categoryEmpty')} />
    if (!needsUser(category)) {
      const groups = category === 'working' ? shares(listed) : []
      const ordered = groups.length > 0 ? groups.flatMap((group) => group.items) : listed
      const pages = Math.ceil(listed.length / listLimit), at = Math.min(listPage, pages - 1)
      const shown = ordered.slice(at * listLimit, (at + 1) * listLimit)
      return (
        <>
          <AutonomyBanners banners={banners} />
          {category === 'done' && deliverables.length >= 2 && (
            <div className="attention-card-actions">
              {/* A project's page clears only the events it lists. */}
              {dismissButton(allDeliverables, deliverables[0]!.project.id, 'deliverablesClearAll', projectID === undefined ? undefined
                : () => deliverables.forEach(({ event, project: owner }) => dismissEvent(event.id, owner.id)))}
            </div>
          )}
          {groups.length > 0 ? shares(shown).map((group) => (
            <section key={group.project?.id ?? ''} className="attention-section overview-group">
              <div className="attention-section-head">
                <h2>{group.project?.name ?? s('noProject')}</h2>
                <span className="attention-count">{groups.find((value) => value.project?.id === group.project?.id)!.items.length}</span>
                {plans.filter((entry) => entry.project.id === group.project?.id).map(({ plan }) => (
                  <span key={plan.id} className="handoff-plan-pill plan-chip" title={plan.title}>{t(`План ${plan.completedCount}/${plan.totalSteps}`, `Plan ${plan.completedCount}/${plan.totalSteps}`)}</span>
                ))}
              </div>
              <div className="item-grid">{group.items.map((item) => card(item, true))}</div>
            </section>
          )) : <div className="item-grid">{shown.map((item) => card(item))}</div>}
          {pages > 1 && (
            <nav className="overview-pager" aria-label={s('pages')}>
              <button type="button" className="button small" disabled={at === 0} onClick={() => setListPage(at - 1)}>{s('previousPage')}</button>
              <span>{t(`${at + 1} из ${pages}`, `${at + 1} of ${pages}`)}</span>
              <button type="button" className="button small" disabled={at === pages - 1} onClick={() => setListPage(at + 1)}>{s('nextPage')}</button>
            </nav>
          )}
        </>
      )
    }
    if (listed.length <= pageLimit) return <><AutonomyBanners banners={banners} /><div className="item-grid">{listed.map((item) => card(item))}</div></>
    const byProject = shares(listed)
    const batch = backlog.filter((entry) => entry.category === category && entry.card.batch === true && (page?.project === undefined || entry.project.id === page.project) && backlogSend(entry.card) === 'idle' && entry.card.busy !== true)
    return (
      <>
        <AutonomyBanners banners={banners} />
        <div className="overview-hero">
          <span className="overview-stack" aria-hidden="true"><i /><i /><i /></span>
          <div className="overview-hero-text">
            <strong>{t(`Разобрать по одной\u00a0·\u00a0${listed.length}`, `Go through one by one\u00a0·\u00a0${listed.length}`)}</strong>
            <span>{s(narrow ? 'reviewHintNarrow' : 'reviewHint')}</span>
          </div>
          <button type="button" className="button primary" onClick={() => openReview(page!)}>{s('reviewStart')}</button>
        </div>
        {byProject.length > 1 && (
          <Section title={s('orByProject')}>
            <div className="overview-tiles">
              {byProject.filter(({ project: owner }) => owner).map(({ project: owner, items: groupItems }) => (
                <button key={owner!.id} type="button" className="overview-tile quiet" onClick={() => openPage(category, owner!.id)}>
                  <span className="overview-tile-head"><span className="overview-tile-count">{groupItems.length}</span><Icon name="chevronRight" size={14} className="overview-tile-chevron" /></span>
                  <span className="overview-tile-title">{owner!.name}</span>
                  <span className="overview-tile-detail">{groupItems.slice(0, 3).map((item) => item.title).join(', ')}</span>
                </button>
              ))}
            </div>
          </Section>
        )}
        {batch.length > 0 && (
          <Section title={s('canCloseNow')} count={batch.length}>
            <div className="overview-batch">
              <div className="overview-hero-text">
                <strong>{s('batchTitle')}</strong>
                <span>{s('batchHint')}</span>
              </div>
              <button type="button" className="button" disabled={!online} onClick={() => void (async () => {
                uiActions.record({ element: UIElementID.overviewBacklogBatchAccept, action: 'submit', category: 'autonomy', project: page?.project ?? projectID, target: String(batch.length) })
                for (const entry of batch) await performBacklog(entry.card, entry.project.id, 'approve', recommendedAnswers(entry.card))
              })()}>{t(`Принять ${batch.length}`, `Accept ${batch.length}`)}</button>
            </div>
          </Section>
        )}
      </>
    )
  }

  const projectLabel = (name: string, count: number) => (count > 0 ? `${name} (${count})` : name)
  const coordinatorChat = start.composing || (!coordinator && (canStartCoordinator || start.attempt))
    ? <NewCoordinatorView engine={engine} state={state} start={start} existingChat={coordinator} />
    : coordinator
    ? <ChatView key={coordinator.id} engine={engine} device={device} chatID={coordinator.id} covered={covered || (narrow && review !== null)} onOpen={onOpen}
        onNewCoordinator={canStartCoordinator ? start.open : undefined} />
    : <><Toolbar title={s('coordinator')} /><EmptyState icon="sparkle" title={s('coordinatorMissing')} text={s('coordinatorMissingHint')} /></>
  const showsSummary = !narrow || tab === 'summary'
  const besideChat = listedChat(review ? reviewChat : besideID)
  const showsPanel = !narrow && (besideChat !== undefined || !coordinatorHidden)

  return (
    <section className="page overview-page">
      <div className="overview-main">
        <div className="overview-content" inert={(!narrow && review !== null) || undefined}>
          <Toolbar title={listTitle ?? (pageTitle ? `${pageTitle} · ${pageItems.length}` : s('overview'))}
            subtitle={page || listTitle ? null : <>{device.name}{hostLoad && <>{' · '}<span className="overview-host-load" title={formatHostLoadText(hostLoad)}>{formatHostLoadText(hostLoad)}</span></>}</>}
            leading={listTitle ? (
              <button type="button" className="button small overview-back" onClick={() => {
                uiActions.recordBackNavigation({ project: projectID, target: list ?? undefined, outcome: 'to_overview' })
                setList(null)
              }}>
                <Icon name="chevronRight" size={12} className="flipped" />{s('overview')}
              </button>
            ) : page && (
              <button type="button" className="button small overview-back" onClick={() => {
                uiActions.recordBackNavigation({ project: page.project ?? projectID, target: page.category, outcome: page.project === undefined ? 'to_overview' : 'to_category' })
                if (page.project === undefined) {
                  setPage(null)
                  uiActions.recordScreenView(projectID ? UIElementID.screenOverviewProject : UIElementID.screenOverviewProjects, { project: projectID })
                } else {
                  openPage(page.category)
                }
              }}>
                <Icon name="chevronRight" size={12} className="flipped" />{page.project === undefined ? s('overview') : s(categoryTitles[page.category])}
              </button>
            )}>
            {!page && !listTitle && (
              <ChoiceMenu label={s('project')} value={project?.id ?? ''} onChange={select} direction="down" triggerClassName="select-trigger"
                options={[{ id: '', label: projectLabel(s('allProjects'), waitingCounts.total) },
                  ...projects.map((value) => ({ id: value.id, label: projectLabel(value.name, waitingCounts.counts.get(value.id) ?? 0) }))]} />
            )}
            {!page && !listTitle && waitsElsewhere > 0 && (
              <button type="button" className="button small overview-cross-project-badge" title={s('briefingAllProjects')} onClick={() => select('')}>
                {t(`Ещё ждут: ${waitsElsewhere}`, `${waitsElsewhere} more elsewhere`)}
              </button>
            )}
            {/* The coordinator's own toolbar is hidden in a narrow window. */}
            {!showsSummary && coordinator && (start.composing
              ? <button type="button" className="button text" onClick={start.cancel}>{s('cancel')}</button>
              : canStartCoordinator && <NewConversationButton chat={coordinator} onClick={start.open} />)}
            {!narrow && !showsPanel && <button type="button" className="button small" onClick={() => hideCoordinator(false)}>{s('coordinator')}</button>}
          </Toolbar>
          {narrow && (
            <div className="overview-tabs segmented" role="group" aria-label={s('overview')}>
              <button type="button" aria-pressed={showsSummary} onClick={() => {
                if (tab !== 'summary') uiActions.record({ element: UIElementID.navOverviewTabProjects, action: 'click', category: 'navigation', project: projectID })
                setTab('summary')
              }}>
                {s('overviewSummary')}
                {waiting > 0 && <span className="nav-badge">{waiting}</span>}
              </button>
              <button type="button" aria-pressed={!showsSummary} onClick={() => {
                if (tab !== 'coordinator') uiActions.record({ element: UIElementID.navCoordinator, action: 'click', category: 'navigation', project: projectID, chat: coordinator?.id })
                setTab('coordinator')
              }}>
                {s('coordinator')}
                {coordinator && isChatUnread(coordinator, state.readCompletions[chatKey(device.id, coordinator.id)]) && <span className="dot unread" role="img" aria-label={s('unreadResponse')} />}
              </button>
            </div>
          )}
          {showsSummary ? <div key={list} className="page-body">
            <div className="attention-page">
              {showsBacklog ? (
                <BacklogCardsView engine={engine} state={state} device={device} projectID={projectID} onAsked={showCoordinator} />
              ) : briefing && shipped ? (
                <ShippedList items={shipped} windowDays={briefing.windowDays} host={briefingHost} />
              ) : page ? (
                <>
                  {(page.category === 'merge' || page.category === 'attention') && handoffBar(page.project ?? projectID)}
                  {categoryPage(page.category)}
                </>
              ) : (
                <>
                  {notices.length > 0 && (
                    <ul className="overview-notices">
                      {notices.map((notice) => <li key={notice}><Icon name="warning" size={14} /><span>{notice}</span></li>)}
                    </ul>
                  )}
                  {restart === 'pending' && <div className="banner neutral overview-restart-banner" role="status"><Icon name="refresh" /><span>{s('appRestartPending')}</span></div>}
                  <OverviewReleasePool engine={engine} device={device} projectID={projectID} restart={restart} onSelectProject={select}
                    suppressIdleUnpublished={briefing?.trulyNeedsYou.some((need) => need.kind === 'installed_unpublished' && need.confirmDigest)} />
                  <HostAlertsSection engine={engine} device={device} />
                  <AutonomyBanners banners={homeBanners} />
                  {/* The briefing has no page of a category, which holds this bar for all projects. */}
                  {(projectID !== undefined || briefing) && handoffBar(projectID)}
                  <VerificationTrainStrip entries={trainEntries} />
                  {briefing ? <AssistantBriefing key={projectID ?? ''} briefing={briefing} status={assistantStatus(device)} host={briefingHost} />
                    : needed > 0 ? <Section title={s('neededFromYou')} count={needed}>{tileGrid}</Section> : <Calm title={s('nothingNeedsYou')} text={s('nothingNeedsYouHint')} />}
                  {shownPlans.length > 0 && (
                    <Section title={s(project ? 'activePlans' : 'plansToCheck')} count={shownPlans.length}><div className="overview-plans">{shownPlans.map(planCard)}</div></Section>
                  )}
                  {(needed < items.length || backlogCounts.length > 0) && pageLinks}
                  {scopedBacklogItems.length > 0 && (
                    <Section title={s('backlogSection')} count={visibleBacklogItems.length}>
                      {backlogStatuses.length > 1 && (
                        <div className="backlog-filters" role="group" aria-label={s('backlogSection')}>
                          <button type="button" className={'button small backlog-filter' + (activeBacklogFilter === 'all' ? ' active' : '')}
                            aria-pressed={activeBacklogFilter === 'all'}
                            onClick={() => { setBacklogFilter('all'); setBacklogPage(0) }}>
                            {`${s('backlogFilterAll')} · ${scopedBacklogItems.length}`}
                          </button>
                          {backlogStatuses.map(({ key, count }) => (
                            <button key={key} type="button" className={'button small backlog-filter' + (activeBacklogFilter === key ? ' active' : '')}
                              aria-pressed={activeBacklogFilter === key}
                              onClick={() => { setBacklogFilter(key); setBacklogPage(0) }}>
                              {`${backlogReadinessText(key)} · ${count}`}
                            </button>
                          ))}
                        </div>
                      )}
                      <div className="item-grid">
                        {visibleBacklogItems.slice(currentBacklogPage * listLimit, (currentBacklogPage + 1) * listLimit).map(({ item, project: owner }) => (
                          <BacklogItemCard key={`${owner.id}:${item.id}`} item={item} projectName={project ? null : owner.name} />
                        ))}
                      </div>
                      {backlogPages > 1 && (
                        <nav className="overview-pager" aria-label={s('pages')}>
                          <button type="button" className="button small" disabled={currentBacklogPage === 0} onClick={() => setBacklogPage(currentBacklogPage - 1)}>{s('previousPage')}</button>
                          <span>{t(`${currentBacklogPage + 1} из ${backlogPages}`, `${currentBacklogPage + 1} of ${backlogPages}`)}</span>
                          <button type="button" className="button small" disabled={currentBacklogPage === backlogPages - 1} onClick={() => setBacklogPage(currentBacklogPage + 1)}>{s('nextPage')}</button>
                        </nav>
                      )}
                    </Section>
                  )}
                  {project?.overview && (
                    <>
                      {project.overview.metrics && <Metrics metrics={project.overview.metrics} />}
                      {(project.overview.events ?? []).length > 0 && (
                        <Section title={s('recentEvents')}>
                          <ul className="overview-block overview-events">{project.overview.events!.map((event) => <EventRow key={event.id} event={event} />)}</ul>
                        </Section>
                      )}
                      <Section title={s('routines')} action={onRoutines && <button type="button" className="button text small" onClick={() => showRoutines()}>{s('allRoutines')}</button>}>
                        <div className="overview-block overview-routines">
                          {project.overview.routines.length === 0 && <p className="attention-lead">{s('noRoutines')}</p>}
                          {project.overview.routines.map((routine) => {
                            const chat = jobChatPrefix + routine.id.toLowerCase()
                            return (
                              <div key={routine.id}>
                                <RoutineRow routine={routine} online={online} start={progressOf(chat)} submitted={commandOf(chat)?.status === 'submitted'}
                                  onShow={onRoutines && (() => showRoutines(routine.id))}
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
                </>
              )}
            </div>
          </div> : <div className="overview-coordinator">{coordinatorChat}</div>}
          {narrow && showsSummary && coordinator && (
            <div className="overview-ask">
              <QuickMessage engine={engine} state={state} device={device} chat={coordinator} placeholder={s('askCoordinator')} onOpen={() => setTab('coordinator')} onSent={() => setTab('coordinator')} />
            </div>
          )}
        </div>
        {review && (
          <DecisionsModal engine={engine} device={device} online={online} title={s(categoryTitles[review.category])} items={itemsOf(review.category, review.project).filter((item) => !item.banner).map((item) => ({ ...item, ...briefed.get(item.key) }))} first={review.key}
            inline={!narrow} now={now} onChat={setReviewChat} onDiscuss={onNewChat} onClose={() => { setReview(null); setReviewChat(null) }} />
        )}
      </div>
      {showsPanel && (
        <aside className="overview-coordinator" aria-label={besideChat ? besideChat.title : s('coordinator')}>
          <PanelContext.Provider value={besideChat ? {
            keepsFocus: review !== null,
            leading: review ? undefined : (
              <button type="button" className="button small overview-back" onClick={() => setBesideID(null)}>
                <Icon name={coordinatorHidden ? 'close' : 'chevronRight'} size={12} className={coordinatorHidden ? '' : 'flipped'} />{s(coordinatorHidden ? 'close' : 'coordinator')}
              </button>
            ),
            trailing: <button type="button" className="button small" onClick={() => onOpen(besideChat.id)}>{s('expandChat')}</button>,
          } : { keepsFocus: review !== null, trailing: <button type="button" className="button text small" onClick={() => hideCoordinator(true)}>{s('hidePanel')}</button> }}>
            {besideChat ? <ChatView key={besideChat.id} engine={engine} device={device} chatID={besideChat.id} covered={covered} onOpen={onOpen} onNewChat={onNewChat} /> : coordinatorChat}
          </PanelContext.Provider>
        </aside>
      )}
    </section>
  )
}

const heavyJobForms: Partial<Record<Intl.LDMLPluralRule, string>> = { one: 'тяжёлая задача', few: 'тяжёлые задачи' }

/** "Mac online · CPU 70% · memory 42 of 64 GB · build running, 1 heavy job, 1 in queue". */
export function formatHostLoadText(load: LiveHostLoad): string {
  const gigabytes = (bytes: number) => {
    const value = bytes / 1024 ** 3
    return value.toLocaleString(locale(), { maximumFractionDigits: value < 10 ? 1 : 0 })
  }
  const used = gigabytes(load.memoryUsedBytes), total = gigabytes(load.memoryTotalBytes)
  const { heavyJobs, queueCount } = load
  const activity = [
    load.buildRunning && t('идёт сборка', 'build running'),
    heavyJobs > 0 && t(`${heavyJobs} ${heavyJobForms[new Intl.PluralRules('ru').select(heavyJobs)] ?? 'тяжёлых задач'}`, `${heavyJobs} heavy ${heavyJobs === 1 ? 'job' : 'jobs'}`),
    queueCount > 0 && t(`${queueCount} в очереди`, `${queueCount} in queue`),
  ].filter(Boolean).join(', ')
  return [
    t('Mac в сети', 'Mac online'),
    load.cpuPercent != null && `CPU ${Math.round(load.cpuPercent)}%`,
    t(`память ${used} из ${total} ГБ`, `memory ${used} of ${total} GB`),
    activity,
  ].filter(Boolean).join(' · ')
}

/** The items by project, the largest share first. */
function shares(items: readonly OverviewItem[]): Array<{ project: RemoteProject | undefined; items: OverviewItem[] }> {
  const groups = new Map<string, { project: RemoteProject | undefined; items: OverviewItem[] }>()
  for (const item of items) {
    const group = groups.get(item.project?.id ?? '')
    if (group) group.items.push(item)
    else groups.set(item.project?.id ?? '', { project: item.project, items: [item] })
  }
  return [...groups.values()].sort((a, b) => b.items.length - a.items.length)
}

/** "switchboard 8 · acedia 4 · super-wiki 2", and "…" for the projects after the third. */
function breakdown(groups: ReturnType<typeof shares>): string {
  return [...groups.slice(0, 3).map((group) => `${group.project?.name ?? s('noProject')} ${group.items.length}`), ...(groups.length > 3 ? ['…'] : [])].join(' · ')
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

function RoutineRow({ routine, online, start, submitted, blocked, onShow, onRun, children }: {
  routine: RemoteOverviewRoutine
  online: boolean
  start: Progress
  /** The Mac took the command; the published run follows. */
  submitted: boolean
  blocked: boolean
  onShow?: () => void
  onRun: () => void
  children: ReactNode
}) {
  const status = routine.status
  const at = dateText(routine.at)
  const next = dateText(routine.next)
  // A command to an offline Mac would wait and start the routine at an unexpected time.
  const blocker = !online ? s('macOffline') : routine.blocker ? s(blockerTexts[routine.blocker] ?? 'routineBlocked') : null
  return (
    <div className="overview-routine">
      <span className={'dot ' + routineTone(routine)} aria-hidden="true" />
      <div className="attention-waiting-body">
        <span className="attention-waiting-title">{onShow
          ? <button type="button" className="overview-routine-name ellipsis" onClick={onShow}>{routine.name}</button>
          : <span className="ellipsis">{routine.name}</span>}</span>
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

