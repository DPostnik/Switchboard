import { Fragment, memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type MouseEvent, type ReactNode } from 'react'
import { createPortal } from 'react-dom'
import { downloadDirectFile, fetchDirectHTMLToken, fetchDirectMediaToken } from '../direct'
import { language, t, tx } from '../i18n'
import { s, sourcesTitle } from '../i18n/strings'
import { commands, retryStuckTurnPrefix, stopCrossReviewPrefix } from '../protocol/commands'
import { chatLinkID, chatReferenceLink, chatReferencePattern, extractChatLinkIDs } from '../protocol/links'
import { classifyFileLink, mentionsFileLink } from '../protocol/fileLinks'
import { mentionsLocalhost, parseLocalhostURL, type LocalhostLookup } from '../protocol/localhostLinks'
import { mergeLive, withLiveActivity, withLiveWork } from '../protocol/live'
import { mergeTranscript, type TranscriptMessage } from '../protocol/messages'
import { canRetry, deliveryPhase, outgoingKey, withOutgoing, type Outgoing } from '../protocol/outgoing'
import { displayPastedTexts } from '../protocol/pastedText'
import { chatKey, creationKey } from '../protocol/receipts'
import type { FilePlace } from '../protocol/remoteEditors'
import { agentTitle, expiryDate, findProject, isChatUnread } from '../protocol/snapshot'
import type { RemoteChat, RemoteCommand, RemoteCompactionMarker, RemoteCrossReview, RemoteCrossReviewStage, RemoteDevice, RemoteMessage, RemoteTurnProgress, RemoteTurnSummary } from '../protocol/types'
import { dismissChatTurnNotifications } from '../pwa'
import { creationListingMs, type EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { Composer, returnToDraft } from './Composer'
import { CompactionDivider, compactionsByMessage } from './ContextIndicator'
import { AgentPlanCard } from './AgentPlanCard'
import { isActivePlan } from '../protocol/overview'
import { DevServersStrip } from './DevServersStrip'
import { useDirectBridge } from './DirectBridgeContext'
import { codeOf, DirectFileDrawer, errorKey } from './DirectFileDrawer'
import { ControlNotice, useControlCommand } from './ControlNotice'
import { DeliveryNotice, Dock, isWorktreeMissing } from './Dock'
import { HandoffLinks } from './HandoffCard'
import type { EngineLike } from './engineLike'
import { commandStatusText, formatClockTime, formatDate, formatElapsed, formatFullDateTime, formatRelative, formatWorked, statusTone } from './format'
import { HandoffPlanCard } from './HandoffPlanCard'
import { Icon } from './Icon'
import { ChatMinimap } from './ChatMinimap'
import {
  captureViewportAnchor,
  computeAnchoredScrollTop,
  computeOpenScrollTop,
  findMessageElement,
  findUnreadAnchorMessageID,
  followsBottom,
  hasMeasuredLayout,
  isNearBottom,
  measureAnchorTop,
  type ViewportScrollAnchor,
} from './chatScroll'
import { mobileSheetQuery } from './ComposerMenus'
import { ImageLightbox, MessageImages, useMessageImageURLs } from './MessageImages'
import { findCoordinatorHome, NewConversationButton, NewCoordinatorView, useCoordinatorStart } from './NewCoordinatorView'
import { MermaidBlock } from './MermaidBlock'
import { hasMermaidFence, splitMarkdownMermaid } from './mermaid'
import { ProviderIcon, providerOf, type ProviderKind } from './ProviderIcon'
import { collectInlineImageIndices, copyText, imageRefHash, renderMarkdown, runMarkdownAction, type ChatLinkRender, type InlineImageLookup } from './markdown'
import { extractWebSources, sourcesThreshold } from './markdownHelpers'
import { chatOutgoing, deliveryText, latestOwnCommand, pendingCreations } from './selectors'
import { ChatContextMenu, chatMenuWidth } from './Sidebar'
import { SheetModal } from './SheetModal'
import { DirectChatActions, Toolbar } from './Toolbar'
import { TurnDetails } from './TurnDetails'
import { useEngineSelector } from './useEngineSelector'
import { useMediaQuery } from './useMediaQuery'
import { useNow } from './useNow'

function jobStage(stage: string): string {
  switch (stage) {
    case 'received': return t('Принято на Mac', 'Received on Mac')
    case 'prepared': return t('Подготовлено', 'Prepared')
    case 'request-started': return t('Запрос расшифровки начат', 'Transcription requested')
    case 'response-saved': return t('Ответ сохранён', 'Response saved')
    case 'markdown-written': return t('Текст сохранён', 'Markdown written')
    case 'encrypted': return t('Зашифровано', 'Encrypted')
    case 'committed': return t('Коммит создан', 'Committed')
    case 'pushed': return t('Отправлено в репозиторий', 'Pushed')
    case 'rename-started': return t('Исправление даты', 'Correcting date')
    default: return t('Обработка', 'Processing')
  }
}

interface Props {
  engine: EngineLike
  state?: EngineState
  device: RemoteDevice
  chatID: string
  covered?: boolean
  onOpen: (id: string) => void
  /** Opens the new chat form for a project. */
  onNewChat?: (project: string) => void
  /** Starts a new coordinator conversation in the page around this chat; without it the chat shows the form itself. */
  onNewCoordinator?: () => void
}

function sameChatViewState(key: string) {
  return (a: EngineState, b: EngineState): boolean =>
    a === b || (
      a.web[key] === b.web[key] &&
      a.live[key] === b.live[key] &&
      a.connection === b.connection &&
      a.error === b.error &&
      a.synced === b.synced &&
      a.devices === b.devices &&
      a.commands === b.commands &&
      a.own === b.own &&
      a.macs === b.macs &&
      a.receipts === b.receipts &&
      a.outgoing === b.outgoing &&
      a.settledCreations === b.settledCreations &&
      a.undelivered === b.undelivered &&
      a.inFlight === b.inFlight &&
      a.chatErrors === b.chatErrors &&
      a.lastActive === b.lastActive &&
      a.readCompletions === b.readCompletions &&
      a.voice === b.voice
    )
}

export function ChatView({ engine, state: stateProp, device, chatID, covered = false, onOpen, onNewChat, onNewCoordinator }: Props) {
  const key = chatKey(device.id, chatID)
  const selectedState = useEngineSelector(engine, (s) => s, sameChatViewState(key))
  const state = stateProp ?? selectedState
  const published = device.snapshot.chats.find((value) => value.id === chatID)
  const live = state.live[key]
  const activity = live?.activity
  const work = live?.work
  const chat = useMemo(() => published && withLiveWork(withLiveActivity(published, activity), work), [published, activity, work])
  const coordinator = chat?.coordinator === true ? chat : undefined
  const start = useCoordinatorStart({ engine, state, device, current: coordinator, adopts: coordinator !== undefined && !onNewCoordinator, onCreated: onOpen })
  // A sidebar row or a link opened a chat that the Mac first has to list for the web.
  const latest = chat ? undefined : latestOwnCommand(state, device.id, chatID)
  const restore = latest?.kind === 'restore' ? latest : undefined
  const restoreStatus = restore?.status
  // The list with the chat follows the command's result; without the chat after that, it was closed again.
  const [listingOver, setListingOver] = useState(false)
  useEffect(() => {
    setListingOver(false)
    if (restoreStatus !== 'submitted') return
    const timer = setTimeout(() => setListingOver(true), creationListingMs)
    return () => clearTimeout(timer)
  }, [restore?.id, restoreStatus])

  if (start.composing) return <NewCoordinatorView engine={engine} state={state} start={start} existingChat={coordinator} />
  if (!chat && (restore ? !(restoreStatus === 'submitted' && listingOver) : state.inFlight.has(key) || state.receipts.blocking(key)?.kind === 'restore')) {
    const failed = restoreStatus === 'rejected' || restoreStatus === 'uncertain'
    return (
      <section className="chat">
        <Toolbar title={s(failed ? 'restoreFailed' : 'openingChat')} subtitle={findProject(device, restore?.project)?.name} />
        <div className="transcript-wrap">
          <div className="transcript">
            <div className="column">
              {failed ? <p className="transcript-note error" role="alert">{s(restoreStatus === 'rejected' ? 'chatLinkUnavailable' : 'restoreFailed')}</p>
                : <div className="working-row" role="status"><span className="pulse-dot" aria-hidden="true" /><span className="working-text">{s('openingChat')}</span></div>}
            </div>
          </div>
        </div>
        <div className="dock"><DeliveryNotice engine={engine} state={state} keyValue={key} /></div>
      </section>
    )
  }
  if (!chat) {
    const outgoingCreation = chatOutgoing(state, key)[0]
    const creation = pendingCreations(state, device).find((command) => command.chat === chatID)
      ?? state.commands.find((command) => command.chat === chatID && command.kind !== 'restore' && state.own.has(command.id))
      ?? (outgoingCreation ? { ...outgoingCreation.command, status: outgoingCreation.status } : undefined)
    const creationAt = outgoingCreation && Number.isFinite(outgoingCreation.sent)
      ? new Date(outgoingCreation.sent).toISOString()
      : undefined
    return (
      <section className="chat">
        <Toolbar title={(creation && displayPastedTexts(creation.text).split('\n')[0].slice(0, 80)) || s('newChat')} subtitle={findProject(device, creation?.project)?.name} />
        <div className="transcript-wrap">
          <div className="transcript">
            <div className="column">
              {creation ? (
                <>
                  <Message message={{ id: creation.id, role: 'user', text: displayPastedTexts(creation.text), truncated: false, full: true, ...(creationAt ? { at: creationAt } : {}) }} />
                  {creation.status === 'rejected' || creation.status === 'uncertain'
                    ? <p className={'status-line ' + statusTone(creation.status)}>{commandStatusText(creation)}</p>
                    : state.settledCreations.has(creation.id) ? <p className="transcript-note">{s('chatNoLongerListed')}</p>
                    : <div className="working-row" role="status"><span className="pulse-dot" aria-hidden="true" /><span className="working-text">{s('chatStarting')}</span></div>}
                </>
              ) : <p className="transcript-note">{s('chatMissing')}</p>}
            </div>
          </div>
        </div>
        <div className="dock">
          <DeliveryNotice engine={engine} state={state} keyValue={creation ? creationKey(device.id, creation.project) : key} />
        </div>
      </section>
    )
  }
  const newCoordinator = coordinator && (onNewCoordinator ?? (findCoordinatorHome(device) ? start.open : undefined))
  return <OpenChat engine={engine} state={state} device={device} chat={chat} covered={covered} onOpen={onOpen} onNewChat={onNewChat} onNewCoordinator={newCoordinator} />
}

/** The agent's display name and provider mark from the chat's model, as the author line of the Mac transcript. */
export function agentIdentity(device: RemoteDevice, chat: Pick<RemoteChat, 'project' | 'agent' | 'settings'>): { name: string; provider: ProviderKind } {
  const project = findProject(device, chat.project)
  const id = chat.settings?.options.model
  const model = id ? [...(project?.models ?? []), ...(project?.newChatModels ?? [])].find((value) => value.id === id) : undefined
  const provider = providerOf({ agent: chat.agent ?? model?.agent, id, name: model?.name })
  if (chat.agent === 'claude' || chat.agent === 'antigravity' || chat.agent === 'gemini' || chat.agent === 'codex') {
    return { name: agentTitle({ agent: chat.agent }), provider }
  }
  return { name: model ? agentTitle(model) : s('agent'), provider }
}

/** Messages of a chat in one snapshot (`MobileRemoteHost`). */
const snapshotMessageLimit = 20
/** Distance from the oldest loaded history at which the next page is requested. */
const historyLoadPx = 160

/** Older messages of the open chat, read from the Mac while the reader scrolls up. */
interface ChatHistory {
  key: string
  /** Oldest first: the loaded pages, and messages that later snapshots left out. */
  messages: RemoteMessage[]
  turnSummaries: RemoteTurnSummary[]
  compactions: RemoteCompactionMarker[]
  /** A page was loaded, so `before` is known; null then means that the chat starts here. */
  started: boolean
  before: string | null
  status: 'idle' | 'loading' | 'failed'
  error: string | null
}

const noHistory: ChatHistory = { key: '', messages: [], turnSummaries: [], compactions: [], started: false, before: null, status: 'idle', error: null }

/** Two ordered lists as one; an item of both keeps its `newer` version. */
function mergeOrdered<Item extends { id: string }>(older: readonly Item[], newer: readonly Item[]): Item[] {
  const places = new Map(newer.map((item, index) => [item.id, index]))
  const result: Item[] = []
  let next = 0
  for (const item of older) {
    const place = places.get(item.id)
    if (place === undefined) result.push(item)
    else if (place >= next) {
      result.push(...newer.slice(next, place + 1))
      next = place + 1
    }
  }
  return [...result, ...newer.slice(next)]
}

/** The transcript with the history around it. A message that is already here only gets its time, and its text if that was a shorter cut. */
function withHistory(stored: TranscriptMessage[], history: readonly RemoteMessage[]): TranscriptMessage[] {
  if (history.length === 0) return stored
  const past = new Map(history.map((message) => [message.id, message]))
  return mergeOrdered(mergeTranscript(null, [...history]), stored.map((message) => {
    const known = past.get(message.id)
    if (!known) return message
    const longer = message.truncated && !message.full && known.text.length > message.text.length
    return {
      ...message,
      ...(longer ? { text: known.text, truncated: known.truncated === true } : {}),
      ...(known.role === 'refusal' ? { role: known.role } : {}),
      at: message.at ?? known.at, duration: message.duration ?? known.duration,
    }
  }))
}

/** Turn summaries by the message they stand at. */
function placeTurnSummaries(history: readonly RemoteTurnSummary[], snapshot: readonly RemoteTurnSummary[], messages: readonly TranscriptMessage[]) {
  const places = new Map(messages.map((message, index) => [message.id, index]))
  const current = new Set(snapshot.map((summary) => summary.id))
  const byMessage = new Map<string, RemoteTurnSummary>()
  for (const summary of [...history, ...snapshot]) {
    const place = places.get(summary.id)
    // A turn moves its summary from the user message to the first answer; the old place is then out of date.
    const moved = summary.after === true && !current.has(summary.id) && place !== undefined && (messages[place + 1]?.role ?? 'user') !== 'user'
    if (!moved) byMessage.set(summary.id, summary)
  }
  const latestPlan = messages.findLast((message) => byMessage.get(message.id)?.planTotal != null)?.id
  return { byMessage, latestPlan: latestPlan ?? (byMessage.get('leading')?.planTotal != null ? 'leading' : null) }
}

function useChatHistory(engine: EngineLike, deviceID: string, chat: RemoteChat, key: string, macOnline: boolean, beforeChange: () => void) {
  const [state, setState] = useState<ChatHistory>(noHistory)
  const history = state.key === key ? state : noHistory
  const latest = useRef({ history, chat, beforeChange })
  latest.current = { history, chat, beforeChange }
  /** Requests of another chat, or from before a reset, do not count any more. */
  const generation = useRef(0)
  const loading = useRef(false)
  const reset = useCallback(() => {
    generation.current += 1
    loading.current = false
    setState(noHistory)
  }, [])
  useEffect(() => {
    reset()
    return () => { generation.current += 1 }
  }, [key, reset])

  // The snapshot holds the last messages only: the ones that a new message pushes out stay in the history.
  const previous = useRef<{ key: string; chat: RemoteChat } | null>(null)
  useEffect(() => {
    const before = previous.current?.key === key ? previous.current.chat : null
    previous.current = { key, chat }
    if (!before || before.messages === chat.messages || before.messages.length === 0 || chat.messages.length === 0) return
    const first = before.messages.findIndex((message) => message.id === chat.messages[0]!.id)
    if (first < 0) {
      // Not a continuation: the chat was rewound, or too much changed at once. A longer snapshot of the same messages is fine.
      const ids = new Set(chat.messages.map((message) => message.id))
      if (!before.messages.every((message) => ids.has(message.id))) reset()
      return
    }
    if (first === 0) return
    const left = before.messages.slice(0, first)
    const ids = new Set(left.map((message) => message.id))
    setState((value) => {
      const base = value.key === key ? value : { ...noHistory, key }
      return {
        ...base,
        messages: mergeOrdered(base.messages, left),
        turnSummaries: mergeOrdered(base.turnSummaries, (before.turnSummaries ?? []).filter((summary) => ids.has(summary.id))),
        compactions: mergeOrdered(base.compactions, (before.compactions ?? []).filter((marker) => marker.afterMessageID != null && ids.has(marker.afterMessageID))),
      }
    })
  }, [key, chat, reset])

  /** Loads the page before the loaded ones; with `untilNew`, pages with known messages only are followed by the next one. */
  const load = useCallback(async (known: ReadonlySet<string>, untilNew: boolean) => {
    if (!engine.fetchChatHistory || loading.current) return
    loading.current = true
    const id = generation.current
    const { history: loaded, chat: open } = latest.current
    let cursor = loaded.started ? loaded.before : open.messages[0]?.id ?? null
    const change = (patch: (value: ChatHistory) => Partial<ChatHistory>) => {
      latest.current.beforeChange()
      setState((value) => {
        const base = value.key === key ? value : { ...noHistory, key }
        return { ...base, ...patch(base) }
      })
    }
    change(() => ({ status: 'loading', error: null }))
    try {
      for (let more = true; more;) {
        let page = await engine.fetchChatHistory(deviceID, open.id, cursor)
        // The Mac does not know this message any more, so the pages start again from the latest one.
        if (id === generation.current && cursor && page.messages.length === 0 && page.total > 0) page = await engine.fetchChatHistory(deviceID, open.id)
        if (id !== generation.current) return
        if (page.notFound || page.unavailable) throw new Error('unavailable')
        const next = page.messages.length > 0 && page.before !== cursor ? page.before ?? null : null
        more = untilNew && next !== null && page.messages.every((message) => known.has(message.id))
        const status = more ? 'loading' as const : 'idle' as const
        change((value) => ({
          messages: mergeOrdered(page.messages, value.messages),
          turnSummaries: mergeOrdered(page.turnSummaries ?? [], value.turnSummaries),
          compactions: mergeOrdered(page.compactions ?? [], value.compactions),
          started: true, before: next, status,
        }))
        cursor = next
      }
    } catch (error) {
      if (id !== generation.current) return
      change(() => ({ status: 'failed', error: error instanceof Error ? error.message : 'failed' }))
    }
    loading.current = false
  }, [engine, deviceID, key])

  useEffect(() => {
    if (macOnline) setState((value) => (value.status === 'failed' && value.error === 'mac_offline' ? { ...value, status: 'idle', error: null } : value))
  }, [macOnline])
  return { history, load }
}

function OpenChat({ engine, state, device, chat, covered, onOpen, onNewChat, onNewCoordinator }: { engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat; covered: boolean; onOpen: (id: string) => void; onNewChat?: (project: string) => void; onNewCoordinator?: () => void }) {
  // Only a published chat: the Mac does not answer for any other.
  useEffect(() => {
    engine.watch(device.id, chat.id)
    return () => engine.watch(null, null)
  }, [engine, device.id, chat.id])
  const bridge = useDirectBridge()
  const project = findProject(device, chat.project)
  const key = chatKey(device.id, chat.id)
  const web = state.web[key]
  const texts = state.live[key]
  const macOnline = state.macs.has(device.id.toLowerCase())
  // `scrollHeight` before the history above the reader changes.
  const heightBefore = useRef<number | null>(null)
  const { history, load: loadHistory } = useChatHistory(engine, device.id, chat, key, macOnline, () => { heightBefore.current = scroller.current?.scrollHeight ?? null })
  const stored = useMemo(() => withHistory(mergeTranscript(web?.messages, chat.messages), history.messages), [web?.messages, chat.messages, history.messages])
  const published = useMemo(() => mergeLive(stored, texts, chat.running), [stored, texts, chat.running])
  const { outgoing, receipts, undelivered, inFlight } = state
  const messages = useMemo(
    () => withOutgoing(published, outgoing.filter((item) => outgoingKey(item) === key), chat, (item) => deliveryPhase(item, { receipts, undelivered, inFlight })),
    [published, outgoing, receipts, undelivered, inFlight, chat, key],
  )
  // Without a count from the web table, the page has the snapshot's last messages only.
  const complete = chat.totalMessages != null ? stored.length >= chat.totalMessages
    : chat.webMessages != null ? stored.length >= chat.webMessages && stored.length < 500 : stored.length < snapshotMessageLimit
  const compactions = useMemo(
    () => compactionsByMessage(mergeOrdered(history.compactions, chat.compactions ?? []), messages.map((message) => message.id), complete),
    [history.compactions, chat.compactions, messages, complete],
  )
  const turns = useMemo(() => placeTurnSummaries(history.turnSummaries, chat.turnSummaries ?? [], messages), [history.turnSummaries, chat.turnSummaries, messages])
  // An older host does not count the messages and does not answer for them.
  const canLoadHistory = engine.fetchChatHistory !== undefined && chat.totalMessages != null
  /** Messages that are not here; without them, pages may still bring times and turn details of the cloud's messages. */
  const missingEarlier = canLoadHistory && !complete && (!history.started || history.before !== null)
  const hasEarlier = canLoadHistory && (history.started ? history.before !== null
    : missingEarlier || (chat.messages.length > 0 && stored[0]?.id !== chat.messages[0]!.id))
  const lastActive = state.lastActive[device.id]?.[chat.id] ?? chat.updated ?? undefined
  const expiry = chat.web === true ? expiryDate(lastActive) : null
  const showExpiry = expiry && expiry.getTime() > Date.now()
  const detail = [
    lastActive ? formatRelative(lastActive) : null,
    showExpiry ? t(`в облаке до ${formatDate(expiry)}`, `in the cloud until ${formatDate(expiry)}`) : null,
  ].filter(Boolean).join(' · ')
  const { name: author, provider: authorProvider } = agentIdentity(device, chat)

  // Archive-search answers and inline chat references: restore unlisted/archived chats on demand.
  const [restoring, setRestoring] = useState<Record<string, { commandID: string; chat: string }>>({})
  // The chat to open once its restore puts it on the list; `from` is the chat whose link asked for it.
  const [opening, setOpening] = useState<{ id: string; from: string } | null>(null)
  // Links may spell a chat ID in another letter case; everything else uses the listed ID.
  const listedID = (id: string) => device.snapshot.chats.find((value) => value.id.toLowerCase() === id.toLowerCase())?.id
  useEffect(() => {
    if (!opening) return
    const entry = restoring[opening.id.toLowerCase()]
    const status = entry ? state.commands.find((command) => command.id === entry.commandID)?.status : undefined
    const left = opening.from !== chat.id
    const listed = listedID(opening.id)
    const failed = status === 'rejected' || status === 'uncertain'
    if (!left && !listed && !failed) return
    setOpening(null)
    if (!left && listed) onOpen(listed)
  }, [chat.id, device.snapshot.chats, onOpen, opening, restoring, state.commands])
  const restoreStatus = (lower: string) => {
    const entry = restoring[lower]
    return entry ? state.commands.find((command) => command.id === entry.commandID)?.status : undefined
  }
  const unlisted = Object.entries(restoring).filter(([, entry]) => listedID(entry.chat) === undefined)
  // Other chats: a chat reference opens its chat or restores an archived one on demand.
  // Keyed by the ID list and active restore statuses, so unrelated snapshot or streaming updates do not re-render messages.
  const listedIDs = device.snapshot.chats.map((value) => value.id).join('\n')
  const restoreStatusKey = Object.entries(restoring)
    .map(([lower, entry]) => {
      const status = state.commands.find((command) => command.id === entry.commandID)?.status ?? 'pending'
      if (status === 'rejected') return `${lower}:rejected`
      if (status === 'uncertain') return `${lower}:uncertain`
      const busy = state.inFlight.has(chatKey(device.id, entry.chat)) || !['rejected', 'uncertain'].includes(status)
      return `${lower}:${busy ? 'busy' : 'idle'}`
    })
    .join('\n')
  const openLinks = useMemo<ChatLinkRender>(() => {
    const listed = new Set(listedIDs.toLowerCase().split('\n'))
    const statuses = new Map(
      restoreStatusKey ? restoreStatusKey.split('\n').map((row) => {
        const split = row.lastIndexOf(':')
        return [row.slice(0, split), row.slice(split + 1)] as const
      }) : [],
    )
    return {
      inline: true,
      label: (id) => {
        const lower = id.toLowerCase()
        if (listed.has(lower)) return s('open')
        const status = statuses.get(lower)
        if (status === 'busy') return s('opening')
        if (status === 'uncertain') return s('restoreFailed')
        return s('open')
      },
      disabled: (id) => !listed.has(id.toLowerCase()) && statuses.get(id.toLowerCase()) === 'rejected',
      busy: (id) => !listed.has(id.toLowerCase()) && statuses.get(id.toLowerCase()) === 'busy',
    }
  }, [listedIDs, restoreStatusKey])
  const searchLinks = useMemo<ChatLinkRender | null>(() => {
    if (chat.chatSearch !== true) return null
    const restoreCommand = (id: string): RemoteCommand | undefined => {
      const entry = restoring[id.toLowerCase()]
      return entry ? state.commands.find((command) => command.id === entry.commandID) : undefined
    }
    const isListedChat = (id: string) => listedID(id) !== undefined
    const isInFlight = (id: string) => state.inFlight.has(chatKey(device.id, restoring[id.toLowerCase()]?.chat ?? id))
    return {
      label: (id) => {
        if (isListedChat(id)) return s('open')
        if (isInFlight(id)) return s('opening')
        const command = restoreCommand(id)
        if (command?.status === 'rejected' || command?.status === 'uncertain') return s('restoreFailed')
        if (command) return s('opening')
        return s('openInBrowser')
      },
      disabled: (id) => !isListedChat(id) && (isInFlight(id) || (restoreCommand(id) !== undefined && !['rejected', 'uncertain'].includes(restoreCommand(id)!.status))),
    }
  }, [chat.chatSearch, device.id, device.snapshot.chats, restoring, state.commands, state.inFlight])
  const linkRender = searchLinks ?? openLinks

  const restore = async (id: string) => {
    const listed = listedID(id)
    if (listed) {
      onOpen(listed)
      return
    }
    const lower = id.toLowerCase()
    const existing = restoring[lower]
    const existingCommand = existing ? state.commands.find((command) => command.id === existing.commandID) : undefined
    if (state.inFlight.has(chatKey(device.id, existing?.chat ?? id))
        || (existingCommand !== undefined && !['rejected', 'uncertain'].includes(existingCommand.status))) {
      return
    }
    setRestoring((value) => ({ ...value, [lower]: value[lower] ?? { commandID: '', chat: id } }))
    const command = await engine.perform((owner) => commands.restore({ owner, device: device.id, project: chat.project }, id))
    if (!command) return
    setRestoring((value) => ({ ...value, [lower]: { commandID: command.id, chat: id } }))
    setOpening({ id, from: chat.id })
  }
  // Chat-level image gallery lightbox: messages with >1 image step through their own images;
  // messages with 1 image step through all images in the chat (matching macOS NativeTranscript.gallery).
  const [lightbox, setLightbox] = useState<{ scope: 'message' | 'chat'; messageId: string; index: number } | null>(null)
  const [diagram, setDiagram] = useState<string | null>(null)
  /** Direct mode: the open file drawer. It names its chat, so another chat never asks for this one's file. */
  const [files, setFiles] = useState<{ chat: string; file?: FilePlace; fileOnly?: boolean } | null>(null)
  const [fileNotice, setFileNotice] = useState<{ chat: string; path: string; error?: string; url?: string } | null>(null)
  const previewFile = useCallback((file: FilePlace) => setFiles({ chat: chat.id, file }), [chat.id])
  useEffect(() => { setLightbox(null); setDiagram(null); setFiles(null); setFileNotice(null) }, [chat.id])
  const messagesRef = useRef(messages)
  messagesRef.current = messages
  const openImage = useCallback((messageId: string, index: number) => {
    const list = messagesRef.current
    const target = list.find((m) => m.id === messageId)
    const own = (target?.images ?? []).filter((img) => img && typeof img.data === 'string')
    if (own.length === 0) return
    if (own.length > 1) {
      setLightbox({ scope: 'message', messageId, index: Math.min(Math.max(0, index), own.length - 1) })
      return
    }
    const all: NonNullable<TranscriptMessage['images']> = []
    const seen = new Set<string>()
    for (const m of list) {
      for (const img of m.images ?? []) {
        if (!img || typeof img.data !== 'string' || seen.has(img.id)) continue
        seen.add(img.id)
        all.push(img)
      }
    }
    const pos = all.findIndex((img) => img.id === own[0].id)
    setLightbox({ scope: 'chat', messageId, index: pos >= 0 ? pos : 0 })
  }, [])
  const lightboxImages = useMemo(() => {
    if (!lightbox) return null
    if (lightbox.scope === 'message') {
      const target = messages.find((m) => m.id === lightbox.messageId)
      const own = (target?.images ?? []).filter((img) => img && typeof img.data === 'string')
      return own.length > 0 ? own : null
    }
    const all: NonNullable<TranscriptMessage['images']> = []
    const seen = new Set<string>()
    for (const m of messages) {
      for (const img of m.images ?? []) {
        if (!img || typeof img.data !== 'string' || seen.has(img.id)) continue
        seen.add(img.id)
        all.push(img)
      }
    }
    return all.length > 0 ? all : null
  }, [lightbox, messages])

  const openFileLink = async (file: FilePlace) => {
    const { path } = file, kind = classifyFileLink(path)
    setFileNotice(null)
    if (kind !== 'pdf' && kind !== 'html' && kind !== 'office') return setFiles({ chat: chat.id, file, fileOnly: true })
    // A browser lets only the click itself open a tab, not the answer that comes later.
    const tab = kind === 'office' ? null : window.open('', '_blank')
    if (tab) tab.opener = null
    try {
      if (kind === 'office') return await downloadDirectFile(chat.id, path)
      const { url } = await (kind === 'pdf' ? fetchDirectMediaToken : fetchDirectHTMLToken)(chat.id, path)
      if (tab) tab.location.replace(new URL(url, location.href).href)
      else setFileNotice({ chat: chat.id, path, url })
    } catch (error) {
      tab?.close()
      setFileNotice({ chat: chat.id, path, error: codeOf(error) })
    }
  }

  const onTranscriptClick = (event: MouseEvent<HTMLDivElement>) => {
    if (runMarkdownAction(event, messagesRef.current, setDiagram)) return
    const target = event.target as HTMLElement
    const inlineImage = target.closest('button[data-inline-image]') as HTMLButtonElement | null
    if (inlineImage) {
      event.preventDefault()
      const messageID = inlineImage.closest<HTMLElement>('[data-message-id]')?.dataset.messageId
      const index = Number(inlineImage.dataset.inlineImage)
      if (messageID && Number.isInteger(index) && index >= 0) openImage(messageID, index)
      return
    }
    const copyPath = target.closest<HTMLButtonElement>('button[data-copy-file-path]')
    if (copyPath) {
      event.preventDefault()
      void copyText(copyPath.dataset.copyFilePath ?? '', copyPath)
      return
    }
    const fileLink = target.closest<HTMLElement>('button[data-file-path]')
    if (fileLink) {
      event.preventDefault()
      const { filePath = '', fileLine, fileCol } = fileLink.dataset
      void openFileLink({ path: filePath, ...(fileLine ? { line: Number(fileLine) } : {}), ...(fileCol ? { col: Number(fileCol) } : {}) })
      return
    }
    const page = target.closest<HTMLElement>('button[data-bridge-open]')
    if (page) {
      event.preventDefault()
      const url = parseLocalhostURL(page.dataset.bridgeOpen ?? '')
      if (url) void bridge?.open(chat.id, { kind: 'preview', url })
      return
    }
    const button = target.closest('button[data-restore]') as HTMLButtonElement | null
    if (!button) return
    event.preventDefault()
    const id = button.dataset.restore
    if (id) void restore(id)
  }

  const restoreErrors = Object.values(restoring).flatMap((entry) => {
    const error = state.chatErrors[chatKey(device.id, entry.chat)]
    return error ? [tx(error)] : []
  })
  const loading = web?.loading && !web.messages && (chat.webMessages ?? 0) > chat.messages.length
  const [visible, setVisible] = useState(() => typeof document === 'undefined' || document.visibilityState === 'visible')
  useEffect(() => {
    const onVisibility = () => setVisible(document.visibilityState === 'visible')
    document.addEventListener('visibilitychange', onVisibility)
    return () => document.removeEventListener('visibilitychange', onVisibility)
  }, [])
  const unreadCompletionID = chat.unread === true ? chat.unreadCompletionID ?? null : null
  const acknowledgedCompletionID = state.readCompletions[key] ?? null
  const chatCurrentlyUnread = isChatUnread(chat, acknowledgedCompletionID)

  // Follow the transcript while the reader is at the bottom, and land on unread or latest on open.
  const scroller = useRef<HTMLDivElement>(null)
  const column = useRef<HTMLDivElement>(null)
  const lastChatKey = useRef(key)
  const openUnread = useRef(chatCurrentlyUnread)
  const userScrolled = useRef(false)
  const atBottom = useRef(true)
  // Set by our own scroll until its event arrives; one event consumes it.
  const programmaticTop = useRef<number | null>(null)
  const lastTop = useRef<number | null>(null)
  const viewportAnchor = useRef<ViewportScrollAnchor | null>(null)
  const awayRef = useRef(false)
  const [away, setAway] = useState(false)
  const updateAway = useCallback((next: boolean) => {
    if (awayRef.current === next) return
    awayRef.current = next
    setAway(next)
  }, [])

  if (lastChatKey.current !== key) {
    lastChatKey.current = key
    openUnread.current = chatCurrentlyUnread
    userScrolled.current = false
    atBottom.current = true
    programmaticTop.current = null
    lastTop.current = null
    viewportAnchor.current = null
  }
  if (!chatCurrentlyUnread && !loading) {
    openUnread.current = false
  }

  const unreadAnchorID = openUnread.current ? findUnreadAnchorMessageID(published, true) : null
  const scrollToTop = useCallback((element: HTMLElement, top: number) => {
    const before = element.scrollTop
    element.scrollTop = top
    // The browser clamps the value, and sends no event when nothing moved.
    if (element.scrollTop !== before) programmaticTop.current = element.scrollTop
    lastTop.current = element.scrollTop
  }, [])
  const compensateAnchor = useCallback((element: HTMLElement): number => {
    if (element.clientHeight === 0 && element.scrollHeight === 0) return 0
    const saved = viewportAnchor.current
    if (!saved) return 0
    const anchorNode = findMessageElement(element, saved.id)
    if (!anchorNode || !hasMeasuredLayout(anchorNode)) return 0
    const currentContentTop = measureAnchorTop(element, anchorNode)
    const nextTop = computeAnchoredScrollTop(
      element.scrollTop,
      element.scrollHeight,
      element.clientHeight,
      saved.contentTop,
      currentContentTop,
    )
    viewportAnchor.current = { id: saved.id, contentTop: currentContentTop }
    if (nextTop === null) return 0
    const before = element.scrollTop
    scrollToTop(element, nextTop)
    return element.scrollTop - before
  }, [scrollToTop])
  const readerScrolled = useCallback((element: HTMLElement) => {
    const previousTop = lastTop.current
    const appliedDelta = compensateAnchor(element)
    if (appliedDelta === 0) programmaticTop.current = null
    const top = element.scrollTop
    const effectivePreviousTop = previousTop !== null ? previousTop + appliedDelta : null
    const following = followsBottom(effectivePreviousTop, element.scrollHeight, top, element.clientHeight)
    lastTop.current = top
    openUnread.current = false
    userScrolled.current = !following
    atBottom.current = following
    viewportAnchor.current = captureViewportAnchor(element)
    updateAway(!isNearBottom(element.scrollHeight, top, element.clientHeight))
  }, [compensateAnchor, updateAway])
  const alignScroll = useCallback(() => {
    const element = scroller.current
    if (!element) return
    // The reader has already scrolled, but the event is still on its way: do not pull them back.
    // A position above the new maximum was only clamped by the browser.
    if (
      !(userScrolled.current && !atBottom.current)
      && lastTop.current !== null
      && Math.abs(element.scrollTop - lastTop.current) > 2
      && element.scrollHeight - element.clientHeight >= lastTop.current
    ) readerScrolled(element)
    if (userScrolled.current && !atBottom.current) {
      if (element.clientHeight === 0 && element.scrollHeight === 0) return
      const saved = viewportAnchor.current
      if (!saved) {
        viewportAnchor.current = captureViewportAnchor(element)
        return
      }
      const anchorNode = findMessageElement(element, saved.id)
      if (!anchorNode || !hasMeasuredLayout(anchorNode)) {
        viewportAnchor.current = captureViewportAnchor(element)
        return
      }
      compensateAnchor(element)
      updateAway(!isNearBottom(element.scrollHeight, element.scrollTop, element.clientHeight))
      return
    }

    // `openUnread` may have ended after the render that made this callback.
    const anchor = openUnread.current && !userScrolled.current && unreadAnchorID
      ? findMessageElement(element, unreadAnchorID)
      : null
    const target = computeOpenScrollTop({
      scrollHeight: element.scrollHeight,
      clientHeight: element.clientHeight,
      anchorTop: anchor ? measureAnchorTop(element, anchor) : null,
    })

    scrollToTop(element, target.top)

    const nextAtBottom = target.mode === 'bottom'
    atBottom.current = nextAtBottom
    viewportAnchor.current = captureViewportAnchor(element)
    updateAway(!nextAtBottom)
  }, [unreadAnchorID, updateAway, readerScrolled, scrollToTop, compensateAnchor])

  const alignScrollRef = useRef(alignScroll)
  alignScrollRef.current = alignScroll

  const loadEarlier = (untilNew: boolean) => { void loadHistory(new Set(published.map((message) => message.id)), untilNew) }
  /** Requests the next page once the reader is close to the oldest message that the loaded history covers. */
  const loadNearby = () => {
    const element = scroller.current
    if (!element || !userScrolled.current || !hasEarlier || !macOnline || loading || history.status !== 'idle') return
    const oldest = history.started ? history.before : chat.messages[0]?.id
    const node = oldest ? findMessageElement(element, oldest) : null
    const covered = node && hasMeasuredLayout(node) ? Math.max(0, measureAnchorTop(element, node)) : 0
    if (element.scrollTop < covered + historyLoadPx) loadEarlier(false)
  }
  const loadNearbyRef = useRef(loadNearby)
  loadNearbyRef.current = loadNearby
  // A page with nothing new above leaves the reader where the next one is needed.
  useEffect(() => { loadNearbyRef.current() }, [history, macOnline])

  const holdPosition = useCallback(() => {
    const element = scroller.current
    if (!element) return
    openUnread.current = false
    userScrolled.current = true
    atBottom.current = false
    lastTop.current = element.scrollTop
    viewportAnchor.current = captureViewportAnchor(element)
  }, [])

  const onScroll = () => {
    const element = scroller.current
    if (!element) return
    const expected = programmaticTop.current
    programmaticTop.current = null
    if (expected !== null && Math.abs(element.scrollTop - expected) <= 2) {
      if (atBottom.current && !isNearBottom(element.scrollHeight, element.scrollTop, element.clientHeight)) alignScrollRef.current()
      return
    }
    readerScrolled(element)
    loadNearby()
  }

  // Sending a message brings the reader to it, wherever they were in the transcript.
  const newest = messages[messages.length - 1]
  const sendingID = newest?.outgoing && inFlight.has(key) ? newest.id : null
  useLayoutEffect(() => {
    if (!sendingID) return
    openUnread.current = false
    userScrolled.current = false
    atBottom.current = true
    viewportAnchor.current = null
    lastTop.current = null
    alignScrollRef.current()
  }, [sendingID])

  // Runs before `alignScroll`, which keeps the place by a measured message; without one, what was added above moves the reader down.
  useLayoutEffect(() => {
    const element = scroller.current
    const height = heightBefore.current
    heightBefore.current = null
    if (!element || height === null || !userScrolled.current || atBottom.current) return
    const anchor = viewportAnchor.current && findMessageElement(element, viewportAnchor.current.id)
    if ((anchor && hasMeasuredLayout(anchor)) || element.scrollHeight === height) return
    scrollToTop(element, element.scrollTop + element.scrollHeight - height)
    viewportAnchor.current = captureViewportAnchor(element)
  }, [history, scrollToTop])

  useLayoutEffect(() => {
    alignScroll()
  }, [
    alignScroll,
    key,
    messages,
    loading,
    chat.running,
    chat.approvals.length,
    chat.interactions?.length,
    chat.handoffs?.length,
    chat.audioJobs?.length,
    chat.handoffPlan,
    chat.crossReview,
    chat.plan,
    chat.compactions,
    turns,
    chat.progress?.updatedAt,
    chat.progress?.current,
    chat.progress?.steps?.length,
  ])

  useEffect(() => {
    const frame = typeof requestAnimationFrame === 'function'
      ? requestAnimationFrame(() => alignScrollRef.current())
      : null
    if (typeof ResizeObserver === 'undefined') {
      return () => {
        if (frame !== null) cancelAnimationFrame(frame)
      }
    }
    const observer = new ResizeObserver(() => {
      alignScrollRef.current()
    })
    if (column.current) observer.observe(column.current)
    if (scroller.current) observer.observe(scroller.current)
    return () => {
      if (frame !== null) cancelAnimationFrame(frame)
      observer.disconnect()
    }
  }, [key])

  const jumpToMessage = useCallback((messageID: string, instant: boolean) => {
    const element = scroller.current
    if (!element) return
    const target = findMessageElement(element, messageID)
    if (!target) return
    openUnread.current = false
    const maxScrollTop = Math.max(0, element.scrollHeight - element.clientHeight)
    const targetContentTop = measureAnchorTop(element, target)
    const top = Math.max(0, Math.min(maxScrollTop, targetContentTop - 16))
    const nearBottom = isNearBottom(element.scrollHeight, top, element.clientHeight)
    userScrolled.current = !nearBottom
    atBottom.current = nearBottom
    updateAway(!nearBottom)
    const reduceMotion = typeof matchMedia === 'function' && matchMedia('(prefers-reduced-motion: reduce)').matches
    if (instant || reduceMotion) {
      scrollToTop(element, top)
      viewportAnchor.current = nearBottom ? null : { id: messageID, contentTop: targetContentTop }
    } else {
      programmaticTop.current = null
      viewportAnchor.current = null
      element.scrollTo({ top, behavior: 'smooth' })
    }
  }, [updateAway, scrollToTop])

  const jump = () => {
    const element = scroller.current
    if (!element) return
    openUnread.current = false
    userScrolled.current = false
    atBottom.current = true
    viewportAnchor.current = null
    updateAway(false)
    const reduceMotion = typeof matchMedia === 'function' && matchMedia('(prefers-reduced-motion: reduce)').matches
    if (reduceMotion) {
      scrollToTop(element, element.scrollHeight)
    } else {
      element.scrollTo({ top: element.scrollHeight, behavior: 'smooth' })
    }
  }

  useEffect(() => {
    if (!visible || covered || away) return
    void dismissChatTurnNotifications(chat.id)
  }, [chat.id, visible, covered, away])
  const waitingForLatestMessage = Boolean(
    (loading || (!web && (chat.webMessages ?? 0) > chat.messages.length))
    && (published.length === 0 || published[published.length - 1]?.truncated === true),
  )
  useEffect(() => {
    if (!unreadCompletionID || acknowledgedCompletionID === unreadCompletionID) return
    if (!visible || covered || away || waitingForLatestMessage || state.connection !== 'connected') return
    void engine.markRead(device.id, chat.project, chat.id, unreadCompletionID)
  }, [engine, device.id, chat.project, chat.id, unreadCompletionID, acknowledgedCompletionID, visible, covered, away, waitingForLatestMessage, state.connection])
  const supportsControl = project?.overview != null || typeof chat.disableIdleTakeover === 'boolean'
  // Focus heartbeat every 30s while this chat tab is visible and focused so 5-min idle takeover stays paused.
  useEffect(() => {
    if (!visible || covered || !macOnline || !supportsControl || state.connection !== 'connected') return
    const sendHeartbeat = () => {
      if (typeof document !== 'undefined' && (document.visibilityState !== 'visible' || (typeof document.hasFocus === 'function' && !document.hasFocus()))) return
      void engine.perform((owner) => commands.presenceHeartbeat({ owner, device: device.id, project: chat.project }, chat.id, false))
    }
    const timer = window.setInterval(sendHeartbeat, 30_000)
    window.addEventListener('focus', sendHeartbeat)
    return () => {
      window.clearInterval(timer)
      window.removeEventListener('focus', sendHeartbeat)
    }
  }, [engine, device.id, chat.project, chat.id, visible, covered, macOnline, supportsControl, state.connection])
  const phone = useMediaQuery(mobileSheetQuery)
  /** Where the chat menu opens; null while it is closed. */
  const [menuPoint, setMenuPoint] = useState<{ x: number; y: number } | null>(null)
  // An open menu closes on the pointer press, before the click that would open it again.
  const menuWasOpen = useRef(false)
  const [planOpen, setPlanOpen] = useState(false)
  const closeMenu = useCallback(() => setMenuPoint(null), [])
  const [copiedLink, setCopiedLink] = useState(false)
  const copyTimer = useRef<number | null>(null)
  useEffect(() => {
    setCopiedLink(false)
    return () => {
      if (copyTimer.current !== null) window.clearTimeout(copyTimer.current)
    }
  }, [chat.id])
  const copyLink = () => {
    void navigator.clipboard?.writeText(chatReferenceLink(chat.id)).then(() => {
      setCopiedLink(true)
      if (copyTimer.current !== null) window.clearTimeout(copyTimer.current)
      copyTimer.current = window.setTimeout(() => setCopiedLink(false), 1500)
    }).catch(() => {})
  }

  const onImageLoad = useCallback(() => {
    alignScrollRef.current()
  }, [])
  const canDownloadOriginal = (project?.attachmentVersion ?? 0) >= 1 && Boolean(engine.downloadOriginal)
  const downloadOriginal = useMemo(
    () => (canDownloadOriginal
      ? (id: string) => engine.downloadOriginal!(device.id, chat.project, chat.id, id)
      : undefined),
    [canDownloadOriginal, engine, device.id, chat.project, chat.id],
  )
  const currentLang = language()
  // It has nothing left to do, so it waits behind a button instead of staying under the last message.
  const endedPlan = chat.handoffPlan && !isActivePlan(chat.handoffPlan) ? chat.handoffPlan : null

  const turnDetails = (id: string) => {
    const summary = turns.byMessage.get(id)
    if (!summary || !engine.fetchTurnDetail) return null
    const steps = chat.plan?.steps
    const hidePlan = id === turns.latestPlan && steps !== undefined && steps.length === summary.planTotal
      && steps.filter((step) => step.status === 'completed').length === (summary.planDone ?? 0)
    return <TurnDetails key={chat.id + id} engine={engine} deviceID={device.id} chatID={chat.id} summary={summary} hidePlan={hidePlan} macOnline={macOnline} onToggle={holdPosition} onPreviewFile={bridge ? previewFile : undefined} lang={currentLang} />
  }

  return (
    <section className="chat">
      <Toolbar title={chat.title || s('newChat')} subtitle={project?.name}>
        {endedPlan && (
          <button type="button" className="icon-button" onClick={() => {
            uiActions.record({ element: UIElementID.chatPlanSheetOpen, action: 'open', category: 'plan', project: chat.project, chat: chat.id, target: endedPlan.id })
            setPlanOpen(true)
          }} aria-haspopup="dialog" aria-label={s('endedPlan')} title={s('endedPlan')}>
            <Icon name="document" size={16} />
          </button>
        )}
        {onNewCoordinator && <NewConversationButton chat={chat} onClick={onNewCoordinator} />}
        {chat.launchedByCoordinator && <span className="handoff-plan-pill" title={s('launchedByCoordinator')}>{s('coordinator')}</span>}
        <DirectChatActions chatID={chat.id} onOpenFiles={() => setFiles({ chat: chat.id })} />
        {!phone && (
          <>
            {detail && <span className="toolbar-detail">{detail}</span>}
            <button
              type="button"
              className="icon-button"
              onClick={copyLink}
              aria-label={copiedLink ? s('copied') : s('copyChatID')}
              title={copiedLink ? s('copied') : s('copyChatID')}
            >
              <Icon name={copiedLink ? 'check' : 'link'} size={16} />
            </button>
          </>
        )}
        <button type="button" className="icon-button" aria-haspopup="menu" aria-expanded={menuPoint !== null} aria-label={s('chatActions')} title={s('chatActions')}
          onPointerDown={() => { menuWasOpen.current = menuPoint !== null }}
          onClick={(event) => {
            const box = event.currentTarget.getBoundingClientRect()
            setMenuPoint(menuWasOpen.current ? null : { x: box.right - chatMenuWidth, y: box.bottom + 6 })
            menuWasOpen.current = false
          }}>
          <Icon name="more" size={18} />
        </button>
      </Toolbar>
      {endedPlan && planOpen && (
        <SheetModal title={s('endedPlan')} onClose={() => setPlanOpen(false)}>
          <HandoffPlanCard engine={engine} device={device} chat={chat} plan={endedPlan} onOpen={onOpen} locked={engine.isBlocked(key)} sentCommands={state.commands} lang={currentLang} />
        </SheetModal>
      )}
      {menuPoint && <ChatContextMenu engine={engine} device={device} chat={chat} point={menuPoint} onClose={closeMenu} />}
      <HandoffLinks key={chat.id} parentID={chat.handoffParentChatID} parentTitle={chat.handoffParentChatTitle} items={chat.handoffChildren} onOpen={onOpen} />
      <DevServersStrip chatID={chat.id} chats={device.snapshot.chats} />
      {fileNotice?.chat === chat.id && (
        <div className="direct-file-notice" role="alert">
          <Icon name={fileNotice.error ? 'warning' : 'external'} size={14} />
          <span className="direct-file-notice-text">
            {fileNotice.path.slice(fileNotice.path.lastIndexOf('/') + 1)}: {s(fileNotice.error ? errorKey(fileNotice.error) : 'popupBlockedOpen')}{' '}
            {fileNotice.url && <a href={fileNotice.url} target="_blank" rel="noopener noreferrer" onClick={() => setFileNotice(null)}>{s('openInNewTab')}</a>}
          </span>
          <button type="button" className="icon-button small" onClick={() => setFileNotice(null)} aria-label={s('dismiss')} title={s('dismiss')}><Icon name="close" size={12} /></button>
        </div>
      )}
      <div className="transcript-wrap">
        <div className="transcript" ref={scroller} onScroll={onScroll} onClick={onTranscriptClick}>
          <div className="column" ref={column}>
            {!canLoadHistory && web?.messages && web.messages.length >= 500 && <p className="transcript-note">{s('olderOnMac')}</p>}
            {loading && <p className="transcript-note" role="status"><span className="pulse-dot" aria-hidden="true" /> {s('loadingMessages')}</p>}
            {web?.error && <p className="transcript-note error">{tx(web.error)}</p>}
            {messages.length === 0 && !loading && <p className="transcript-note">{s('emptyChat')}</p>}
            {!loading && (missingEarlier || history.status === 'failed') && (
              <div className="history-more">
                {!macOnline ? <p className="transcript-note" role="status">{s('historyMacOffline')}</p>
                  : history.status === 'loading' ? <p className="transcript-note" role="status"><span className="pulse-dot" aria-hidden="true" /> {s('loadingMessages')}</p>
                    : (
                      <>
                        {history.status === 'failed' && <p className="transcript-note error" role="alert">{s(history.error === 'mac_offline' ? 'historyMacOffline' : 'historyLoadFailed')}</p>}
                        <button type="button" className="button text" onClick={() => loadEarlier(true)}>{s(history.status === 'failed' ? 'tryAgain' : 'archiveLoadEarlier')}</button>
                      </>
                    )}
              </div>
            )}
            {!missingEarlier && turnDetails('leading')}
            {compactions.leading.map((marker) => <CompactionDivider key={marker.id} marker={marker} />)}
            {messages.map((message, index) => (
              <Fragment key={message.id}>
                {!turns.byMessage.get(message.id)?.after && turnDetails(message.id)}
                <Message message={message} links={linkRender} localhost={bridge?.localhost} fileLinks={Boolean(bridge)} original={downloadOriginal}
                  onImageLoad={onImageLoad}
                  onOpenImage={openImage}
                  streaming={chat.running && index === messages.length - 1 && message.role !== 'user'}
                  author={message.role !== 'user' && (index === 0 || messages[index - 1].role === 'user') ? author : null}
                  authorProvider={authorProvider} lang={currentLang}
                  delivery={message.outgoing && <Delivery engine={engine} state={state} item={message.outgoing} worktreeMissing={isWorktreeMissing(chat)} />} />
                {turns.byMessage.get(message.id)?.after && turnDetails(message.id)}
                {compactions.after.get(message.id)?.map((marker) => <CompactionDivider key={marker.id} marker={marker} />)}
              </Fragment>
            ))}
            {chat.audioJobs && chat.audioJobs.length > 0 && (
              <div className="job-list">
                {chat.audioJobs.map((job) => (
                  <div key={job.id} className="job-pill" role="status">
                    <Icon name="audio" size={14} className="job-pill-icon" />
                    <span className="job-pill-stage">{jobStage(job.stage)}</span>
                    <span className="job-pill-path ellipsis" title={job.path ?? job.id}>{job.path ?? job.id.slice(0, 12)}</span>
                  </div>
                ))}
              </div>
            )}
            {chat.chatSearch !== true && unlisted.map(([lower, entry]) => {
              const status = restoreStatus(lower)
              if (status === 'rejected' || status === 'uncertain') {
                return <p key={lower} className="transcript-note error" role="alert">{s(status === 'rejected' ? 'chatLinkUnavailable' : 'restoreFailed')}</p>
              }
              return (opening?.id.toLowerCase() === lower || state.inFlight.has(chatKey(device.id, entry.chat)))
                && <p key={lower} className="transcript-note" role="status"><span className="pulse-dot" aria-hidden="true" /> {s('openingChat')}</p>
            })}
            {restoreErrors.map((error, index) => <p key={index} className="transcript-note error">{error}</p>)}
            {chat.crossReview && (
              <CrossReviewCard engine={engine} device={device} chat={chat} review={chat.crossReview} lang={currentLang} />
            )}
            {chat.plan && chat.plan.steps.length > 0 && (
              <AgentPlanCard plan={chat.plan} chatID={chat.id} lang={currentLang} />
            )}
            {chat.running && chat.progress && (
              <TurnProgressCard engine={engine} device={device} chat={chat} progress={chat.progress} hideSteps={Boolean(chat.plan?.steps.length)} lang={currentLang} />
            )}
            {chat.running && <WorkingRow engine={engine} device={device.id} chat={chat} />}
          </div>
        </div>
        <ChatMinimap scrollerRef={scroller} messages={messages} author={author} lang={currentLang} onJump={jumpToMessage} />
        <button
          type="button"
          className={'jump-button' + (away ? ' visible' : '')}
          onClick={() => {
            uiActions.record({ element: UIElementID.chatScrollBottom, action: 'click', category: 'chat', project: chat.project, chat: chat.id })
            jump()
          }}
          aria-label={s('jumpToLatest')}
          title={s('jumpToLatest')}
          aria-hidden={!away || undefined}
          tabIndex={away ? 0 : -1}
          disabled={!away}
        >
          <Icon name="arrowDown" />
        </button>
      </div>
      <ChatDock engine={engine} state={state} device={device} chat={chat} lang={currentLang} onOpen={onOpen} onNewChat={onNewChat} />
      {lightbox && lightboxImages && (
        <ChatImageLightbox
          images={lightboxImages}
          index={lightbox.index}
          onIndex={(next) => setLightbox((prev) => (prev ? { ...prev, index: next } : null))}
          onClose={() => setLightbox(null)}
          original={downloadOriginal}
          preferOriginal={Boolean(bridge)}
        />
      )}
      {files?.chat === chat.id && <DirectFileDrawer chatID={chat.id} file={files.file} fileOnly={files.fileOnly} onClose={() => setFiles(null)} />}
      {diagram !== null && <DiagramLightbox text={diagram} onClose={() => setDiagram(null)} />}
    </section>
  )
}

/** A text diagram in its own view, where long lines scroll and do not wrap. */
export function DiagramLightbox({ text, onClose }: { text: string; onClose: () => void }) {
  const dialog = useRef<HTMLDivElement>(null)
  const [copied, setCopied] = useState(false)
  useEffect(() => {
    const before = document.activeElement as HTMLElement | null
    dialog.current?.focus()
    return () => before?.focus?.()
  }, [])
  useEffect(() => {
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.preventDefault()
        event.stopPropagation()
        onClose()
      } else if (event.key === 'Tab') {
        // Focus stays in the dialog.
        const controls = [...dialog.current?.querySelectorAll<HTMLElement>('button, pre') ?? []]
        const step = event.shiftKey ? -1 : 1
        const current = controls.indexOf(document.activeElement as HTMLElement)
        event.preventDefault()
        controls[current < 0 ? (step > 0 ? 0 : controls.length - 1) : (current + step + controls.length) % controls.length]?.focus()
      }
    }
    window.addEventListener('keydown', onKeyDown, true)
    return () => window.removeEventListener('keydown', onKeyDown, true)
  }, [onClose])
  const copy = () => {
    void navigator.clipboard?.writeText(text).then(() => {
      setCopied(true)
      setTimeout(() => setCopied(false), 1500)
    }, () => {})
  }
  const closeOnBackdrop = (event: MouseEvent) => { if (event.target === event.currentTarget) onClose() }
  return createPortal(
    <div className="lightbox" role="dialog" aria-modal="true" aria-label={s('textDiagram')} tabIndex={-1} ref={dialog}>
      <div className="lightbox-head">
        <span className="lightbox-title ellipsis">{s('textDiagram')}</span>
        <div className="lightbox-actions">
          <button type="button" className="image-action" onClick={copy}>{copied ? s('copied') : s('copy')}</button>
          <button type="button" className="icon-button" onClick={onClose} aria-label={s('close')} title={s('close')}>
            <Icon name="close" size={16} />
          </button>
        </div>
      </div>
      <div className="diagram-lightbox-body" onClick={closeOnBackdrop}>
        <pre tabIndex={0}><code>{text}</code></pre>
      </div>
    </div>,
    document.body,
  )
}

interface DockProps { engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat; lang: string; onOpen: (id: string) => void; onNewChat?: (project: string) => void }

function sameDockProps(
  prev: DockProps,
  next: DockProps,
): boolean {
  return (
    prev.engine === next.engine &&
    prev.device === next.device &&
    prev.chat === next.chat &&
    prev.lang === next.lang &&
    prev.onOpen === next.onOpen &&
    prev.onNewChat === next.onNewChat &&
    prev.state.commands === next.state.commands &&
    prev.state.own === next.state.own &&
    prev.state.macs === next.state.macs &&
    prev.state.receipts === next.state.receipts &&
    prev.state.outgoing === next.state.outgoing &&
    prev.state.undelivered === next.state.undelivered &&
    prev.state.inFlight === next.state.inFlight &&
    prev.state.chatErrors === next.state.chatErrors &&
    prev.state.voice === next.state.voice
  )
}

const ChatDock = memo(function ChatDock({ engine, state, device, chat, onOpen, onNewChat }: DockProps) {
  return (
    <Dock engine={engine} state={state} device={device} chat={chat} onOpen={onOpen}>
      <Composer engine={engine} state={state} device={device} chat={chat} onOpen={onOpen} onNewChat={onNewChat} />
    </Dock>
  )
}, sameDockProps)

/** Persistent collapsible `/cross-review` stage tracker synced from the Mac.
 *  `lang` only re-renders the memoized card when the interface language changes. */
const CrossReviewCard = memo(function CrossReviewCard({ engine, device, chat, review }: { engine: EngineLike; device: RemoteDevice; chat: RemoteChat; review: RemoteCrossReview; lang: string }) {
  const [open, setOpen] = useState(review.status === 'paused' || review.status === 'failed')
  const [acting, setActing] = useState(false)
  const isRunning = review.status === 'running' && (review.canStop ?? chat.running)
  const stopping = useControlCommand(engine, device.id, stopCrossReviewPrefix + chat.id)
  const resumable = review.resumable && !isWorktreeMissing(chat)
  const now = useNow(1000, isRunning)

  const currentRound = review.rounds.find((round) => round.number === review.currentRound) ?? review.rounds[review.rounds.length - 1]
  const activeStage = (() => {
    for (const round of review.rounds) {
      for (const stage of [round.draft, round.review, round.feedback]) {
        if (stage.status === 'in_progress') return { round: round.number, stage }
      }
    }
    for (const round of review.rounds) {
      for (const stage of [round.draft, round.review, round.feedback]) {
        if (stage.status === 'interrupted' || stage.status === 'failed') return { round: round.number, stage }
      }
    }
    return currentRound ? { round: currentRound.number, stage: currentRound.feedback } : null
  })()

  const stageTitle = (kind: string, round: number) => {
    if (kind === 'draft') return round === 1 ? s('crossReviewStageDraftFirst') : s('crossReviewStageDraftNext')
    if (kind === 'review') return s('crossReviewStageReview')
    return s('crossReviewStageFeedback')
  }

  const stageElapsed = (stage: RemoteCrossReviewStage): number | null => {
    if (!stage.startedAt) return null
    const start = Date.parse(stage.startedAt)
    if (!Number.isFinite(start)) return null
    const end = stage.finishedAt ? Date.parse(stage.finishedAt) : (stage.status === 'in_progress' ? now : start)
    if (!Number.isFinite(end)) return null
    return Math.max(0, Math.floor((end - start) / 1000))
  }

  const headline = (() => {
    if (review.status === 'completed') {
      const doneCount = review.rounds.filter((r) => r.review.status === 'completed').length
      return t(`Кросс-ревью завершено · ${doneCount}/${review.totalRounds}`, `Cross-review completed · ${doneCount}/${review.totalRounds}`)
    }
    if (review.status === 'paused') {
      const label = activeStage ? stageTitle(activeStage.stage.kind, activeStage.round) : s('crossReviewPaused')
      return t(`Кросс-ревью на паузе · ${label}`, `Cross-review paused · ${label}`)
    }
    if (review.status === 'failed') {
      return t(`Ошибка кросс-ревью · раунд ${review.currentRound}`, `Cross-review failed · round ${review.currentRound}`)
    }
    if (!activeStage) return s('crossReviewTitle')
    if (activeStage.stage.kind === 'draft') {
      return activeStage.round === 1
        ? t('Кросс-ревью · Автор готовит черновик плана', 'Cross-review · Author drafting plan')
        : t(`Кросс-ревью · Автор дорабатывает план (раунд ${activeStage.round})`, `Cross-review · Author revising plan (round ${activeStage.round})`)
    }
    if (activeStage.stage.kind === 'review') {
      const modelName = activeStage.stage.modelTitle || activeStage.stage.model || review.defaultReviewerModelTitle
      const effort = activeStage.stage.effort || review.defaultReviewerEffort
      return t(`Кросс-ревью · Ревьюер ${modelName} (${effort})`, `Cross-review · Reviewer ${modelName} (${effort})`)
    }
    return t(`Кросс-ревью · Автор разбирает замечания раунда ${activeStage.round}`, `Cross-review · Author triaging round ${activeStage.round} findings`)
  })()

  const activeElapsed = isRunning && activeStage?.stage.status === 'in_progress' ? stageElapsed(activeStage.stage) : null

  const resume = async () => {
    if (acting || chat.running || !resumable) return
    uiActions.record({ element: UIElementID.chatCrossReviewResume, action: 'click', category: 'chat', project: chat.project, chat: chat.id, target: review.id })
    setActing(true)
    try {
      await engine.perform((owner) => commands.send({ owner, device: device.id, project: chat.project }, chat.id, '/cross-review --resume', chat.turn))
    } finally {
      setActing(false)
    }
  }

  const stop = () => {
    uiActions.record({ element: UIElementID.chatCrossReviewStop, action: 'cancel', category: 'chat', project: chat.project, chat: chat.id, target: review.id })
    void engine.perform((owner) => commands.stopCrossReview({ owner, device: device.id, project: chat.project }, chat.id))
  }

  const dismiss = async () => {
    if (acting || isRunning) return
    uiActions.record({ element: UIElementID.chatCrossReviewDismiss, action: 'dismiss', category: 'chat', friction: 'cross_review_dismissed', project: chat.project, chat: chat.id, target: review.id })
    setActing(true)
    try {
      await engine.perform((owner) => commands.dismissCrossReview({ owner, device: device.id, project: chat.project }, chat.id, review.id))
    } finally {
      setActing(false)
    }
  }

  return (
    <section className={'cross-review ' + review.status + (open ? ' open' : '')} aria-label={s('crossReviewTitle')}>
      <div className="turn-progress-head">
        <button type="button" className="turn-progress-toggle" aria-expanded={open} onClick={() => {
          uiActions.record({ element: UIElementID.chatTurnProgressToggle, action: 'toggle', category: 'chat', project: chat.project, chat: chat.id, outcome: open ? 'collapse' : 'expand' })
          setOpen((value) => !value)
        }}>
          <span className="turn-progress-icon" aria-hidden="true">
            {isRunning ? <span className="pulse-dot" /> : <Icon name={review.status === 'completed' ? 'check' : 'sparkle'} size={14} />}
          </span>
          <span className="turn-progress-headline">{headline}</span>
          {activeElapsed !== null && (
            <span className="cross-review-stage-time">{formatElapsed(activeElapsed)}</span>
          )}
          {currentRound && (
            <span className="cross-review-dots" aria-hidden="true">
              {[currentRound.draft, currentRound.review, currentRound.feedback].map((stage) => (
                <span key={stage.kind} className={'cross-review-dot ' + stage.status} />
              ))}
            </span>
          )}
          <span className="turn-progress-badge">{t(`Р${review.currentRound}/${review.totalRounds}`, `R${review.currentRound}/${review.totalRounds}`)}</span>
          <Icon name="chevronRight" size={14} className={'turn-progress-chevron' + (open ? ' open' : '')} />
        </button>
        <div className="cross-review-head-actions">
          {isRunning && (
            <button type="button" className="cross-review-action-btn" onClick={stop} disabled={stopping.busy}>
              {s('crossReviewStop')}
            </button>
          )}
          {resumable && !chat.running && (
            <button type="button" className="cross-review-action-btn" onClick={() => { void resume() }} disabled={acting}>
              {s('crossReviewResume')}
            </button>
          )}
          {!isRunning && (
            <button
              type="button"
              className="icon-button small"
              onClick={() => { void dismiss() }}
              disabled={acting}
              aria-label={s('crossReviewDismiss')}
              title={s('crossReviewDismiss')}
            >
              <Icon name="close" size={13} />
            </button>
          )}
        </div>
      </div>
      {isRunning && <ControlNotice engine={engine} control={stopping} />}
      {open && (
        <div className="turn-progress-body">
          {review.task && (
            <div className="turn-progress-block">
              <div className="turn-progress-label">{s('crossReviewTask')}</div>
              <p className="turn-progress-text">{review.task}</p>
            </div>
          )}
          {review.pauseReason && (review.status === 'paused' || review.status === 'failed') && (
            <div className={'cross-review-banner ' + review.status}>{review.pauseReason}</div>
          )}
          {review.rounds.map((round) => {
            const reviewerLabel = `${round.reviewerModelTitle || round.reviewerModel || review.defaultReviewerModelTitle} · ${round.reviewerEffort || review.defaultReviewerEffort}`
            return (
              <div key={round.number} className="cross-review-round">
                <div className="cross-review-round-head">
                  <span className="cross-review-round-title">{t(`Раунд ${round.number}`, `Round ${round.number}`)}</span>
                  <span className="turn-progress-badge">{reviewerLabel}</span>
                </div>
                <ul className="cross-review-stages">
                  {[round.draft, round.review, round.feedback].map((stage) => {
                    const elapsed = stageElapsed(stage)
                    return (
                      <li key={stage.kind} className={'cross-review-stage ' + stage.status}>
                        <span className="cross-review-stage-dot" aria-hidden="true" />
                        <div className="cross-review-stage-main">
                          <div className="cross-review-stage-top">
                            <span className="cross-review-stage-name">{stageTitle(stage.kind, round.number)}</span>
                            {elapsed !== null && <span className="cross-review-stage-time">{formatElapsed(elapsed)}</span>}
                          </div>
                          {stage.summary && <p className="cross-review-stage-summary">{stage.summary}</p>}
                          {!stage.summary && stage.error && <p className="cross-review-stage-summary error">{stage.error}</p>}
                          {!stage.summary && !stage.error && stage.status === 'in_progress' && (
                            <p className="cross-review-stage-summary muted">
                              {stage.kind === 'draft' ? s('crossReviewDraftRunning')
                                : stage.kind === 'review' ? s('crossReviewReviewerRunning')
                                  : s('crossReviewFeedbackRunning')}
                            </p>
                          )}
                          {!stage.summary && !stage.error && stage.status === 'interrupted' && (
                            <p className="cross-review-stage-summary muted">{s('crossReviewStageInterrupted')}</p>
                          )}
                        </div>
                      </li>
                    )
                  })}
                </ul>
              </div>
            )
          })}
          {(resumable || !isRunning) && (
            <div className="cross-review-footer">
              {resumable ? (
                <button type="button" className="cross-review-action-btn" onClick={() => { void resume() }} disabled={acting || chat.running}>
                  {s('crossReviewResumeFull')}
                </button>
              ) : <span />}
              {!isRunning && (
                <button type="button" className="cross-review-action-btn" onClick={() => { void dismiss() }} disabled={acting}>
                  {s('crossReviewDismiss')}
                </button>
              )}
            </div>
          )}
        </div>
      )}
    </section>
  )
})

/** Collapsible live turn progress card synced from the Mac during long Antigravity turns.
 *  `hideSteps`: the plan card above already shows them. */
const TurnProgressCard = memo(function TurnProgressCard({ engine, device, chat, progress, hideSteps }: { engine: EngineLike; device: RemoteDevice; chat: RemoteChat; progress: RemoteTurnProgress; hideSteps: boolean; lang: string }) {
  const [open, setOpen] = useState(false)
  const [requesting, setRequesting] = useState(false)
  const steps = hideSteps ? [] : progress.steps ?? []
  const completedSteps = steps.filter((step) => step.status === 'completed').length
  const history = progress.history ?? []
  const activeStep = steps.find((step) => step.status === 'in_progress')
  const activeTool = progress.activeTool?.trim() || ''
  const headline = progress.current?.trim()
    || (progress.refreshing ? s('progressRefreshing') : activeStep?.title || activeTool || s('progressWaiting'))
  const refreshing = progress.refreshing === true || requesting

  const refresh = async () => {
    if (refreshing || !progress.turnID) return
    setRequesting(true)
    try {
      await engine.perform((owner) => commands.refreshProgress({ owner, device: device.id, project: chat.project }, chat.id, progress.turnID))
    } finally {
      setRequesting(false)
    }
  }

  const updatedClock = formatClockTime(progress.updatedAt)
  const updatedFull = formatFullDateTime(progress.updatedAt)

  return (
    <section className={'turn-progress' + (open ? ' open' : '')} aria-label={s('progressTitle')}>
      <div className="turn-progress-head">
        <button type="button" className="turn-progress-toggle" aria-expanded={open} onClick={() => {
          uiActions.record({ element: UIElementID.chatTurnProgressToggle, action: 'toggle', category: 'chat', project: chat.project, chat: chat.id, outcome: open ? 'collapse' : 'expand' })
          setOpen((value) => !value)
        }}>
          <span className="turn-progress-icon" aria-hidden="true">
            {refreshing ? <span className="pulse-dot" /> : <Icon name="sparkle" size={14} />}
          </span>
          <span className="turn-progress-headline">{headline}</span>
          {updatedClock && (
            <time className="turn-progress-time" dateTime={progress.updatedAt ?? undefined} title={updatedFull ?? undefined}>
              {updatedClock}
            </time>
          )}
          {steps.length > 0 && (
            <span className="turn-progress-badge">{completedSteps}/{steps.length}</span>
          )}
          <Icon name="chevronRight" size={14} className={'turn-progress-chevron' + (open ? ' open' : '')} />
        </button>
        <button
          type="button"
          className="icon-button small turn-progress-refresh"
          onClick={() => { void refresh() }}
          disabled={refreshing}
          aria-label={s('progressRefresh')}
          title={s('progressRefresh')}
        >
          <Icon name="refresh" size={14} />
        </button>
      </div>
      {open && (
        <div className="turn-progress-body">
          {progress.current && (
            <div className="turn-progress-block">
              <div className="turn-progress-label">{s('progressCurrent')}</div>
              <p className="turn-progress-text">{progress.current}</p>
              {progress.next && (
                <p className="turn-progress-next"><strong>{s('progressNext')}:</strong> {progress.next}</p>
              )}
              {updatedClock && (
                <p className="turn-progress-updated">
                  {t(`Обновлено в ${updatedClock}`, `Updated at ${updatedClock}`)}
                </p>
              )}
            </div>
          )}
          {!progress.current && activeTool && (
            <div className="turn-progress-block">
              <div className="turn-progress-label">{s('progressActivity')}</div>
              <p className="turn-progress-text">{activeTool}</p>
            </div>
          )}
          {progress.done.length > 0 && (
            <div className="turn-progress-block">
              <div className="turn-progress-label">{s('progressDone')}</div>
              <ul className="turn-progress-list">
                {progress.done.map((item, index) => (
                  <li key={index} className="turn-progress-done-item">
                    <Icon name="check" size={13} className="turn-progress-check" />
                    <span>{item}</span>
                  </li>
                ))}
              </ul>
            </div>
          )}
          {steps.length > 0 && (
            <div className="turn-progress-block">
              <div className="turn-progress-label">{s('progressSteps')} ({completedSteps}/{steps.length})</div>
              <ul className="turn-progress-list">
                {steps.map((step, index) => (
                  <li key={index} className={'turn-progress-step ' + step.status}>
                    <span className="turn-progress-step-dot" aria-hidden="true" />
                    <span>{step.title}</span>
                  </li>
                ))}
              </ul>
            </div>
          )}
          {history.length > 1 && (
            <div className="turn-progress-block">
              <div className="turn-progress-label">{s('progressHistory')} ({history.length})</div>
              <ul className="turn-progress-history">
                {[...history].reverse().map((entry) => {
                  const entryClock = formatClockTime(entry.generatedAt)
                  const entryFull = formatFullDateTime(entry.generatedAt)
                  return (
                    <li key={entry.id} className="turn-progress-history-item">
                      <span className="turn-progress-elapsed">{formatElapsed(entry.elapsedSeconds)}</span>
                      {entryClock && (
                        <time className="turn-progress-history-time" dateTime={entry.generatedAt} title={entryFull ?? undefined}>
                          {entryClock}
                        </time>
                      )}
                      <span className="turn-progress-history-text">{entry.current}</span>
                    </li>
                  )
                })}
              </ul>
            </div>
          )}
        </div>
      )}
    </section>
  )
})

/** The last row of the transcript while the agent works: pulsing dot, latest activity, elapsed turn time, and last-activity/stall timestamp. */
const WorkingRow = memo(function WorkingRow({ engine, device, chat }: { engine: EngineLike; device: string; chat: RemoteChat }) {
  const now = useNow(1000, true)
  const startMs = chat.runningSince ? Date.parse(chat.runningSince) : Number.NaN
  const elapsedSeconds = Number.isFinite(startMs) ? Math.max(0, Math.floor((now - startMs) / 1000)) : null
  const stalledMs = chat.stalledSince ? Date.parse(chat.stalledSince) : Number.NaN
  const isStalled = Number.isFinite(stalledMs)
  const stalledSeconds = isStalled ? Math.max(0, Math.floor((now - stalledMs) / 1000)) : null
  const stalledClock = isStalled ? formatClockTime(chat.stalledSince, now) : null
  const stalledFull = isStalled ? formatFullDateTime(chat.stalledSince) : null

  const lastActivityISO = chat.lastActivityAt ?? chat.progress?.updatedAt ?? null
  const lastActivityMs = lastActivityISO ? Date.parse(lastActivityISO) : Number.NaN
  const hasLastActivity = Number.isFinite(lastActivityMs)
  const quietSeconds = hasLastActivity ? Math.max(0, Math.floor((now - lastActivityMs) / 1000)) : null
  const lastActivityClock = hasLastActivity ? formatClockTime(lastActivityISO, now) : null
  const lastActivityFull = hasLastActivity ? formatFullDateTime(lastActivityISO) : null
  const isQuietWarning = !isStalled && quietSeconds !== null && quietSeconds >= 120

  return (
    <div className={'working-row' + (isStalled ? ' stalled' : '')} role="status">
      <div className="working-main">
        {isStalled
          ? <Icon name="warning" size={14} className="working-stall-icon" />
          : <span className="pulse-dot" aria-hidden="true" />}
        <span className="working-text">{chat.activity || s('agentWorking')}</span>
        {elapsedSeconds !== null && (
          <span className="working-elapsed" title={formatFullDateTime(chat.runningSince) ?? undefined}>
            {formatElapsed(elapsedSeconds)}
          </span>
        )}
      </div>
      {isStalled && stalledClock && stalledSeconds !== null ? (
        <span className="working-activity-time stalled" title={stalledFull ?? undefined}>
          {t(`Нет активности с ${stalledClock} (${formatElapsed(stalledSeconds)})`, `No activity since ${stalledClock} (${formatElapsed(stalledSeconds)})`)}
        </span>
      ) : hasLastActivity && lastActivityClock && quietSeconds !== null ? (
        <span className={'working-activity-time' + (isQuietWarning ? ' attention' : '')} title={lastActivityFull ?? undefined}>
          {quietSeconds >= 30
            ? t(`тихо ${formatElapsed(quietSeconds)} · с ${lastActivityClock}`, `quiet ${formatElapsed(quietSeconds)} · since ${lastActivityClock}`)
            : t(`активность ${lastActivityClock}`, `active ${lastActivityClock}`)}
        </span>
      ) : null}
      {isStalled && chat.canRetryStuckTurn && chat.turn && !chat.readOnly && <RetryStuckTurn key={chat.turn} engine={engine} device={device} chat={chat} turn={chat.turn} />}
    </div>
  )
})

/** Interrupts the stuck turn and sends its request again. A delivered command keeps the button off until the turn changes. */
function RetryStuckTurn({ engine, device, chat, turn }: { engine: EngineLike; device: string; chat: RemoteChat; turn: string }) {
  const control = useControlCommand(engine, device, retryStuckTurnPrefix + chat.id, turn)
  const retry = () => {
    uiActions.record({ element: UIElementID.chatRetryStuckTurn, action: 'click', category: 'chat', project: chat.project, chat: chat.id })
    void engine.perform((owner) => commands.retryStuckTurn({ owner, device, project: chat.project }, chat.id, turn))
  }
  return (
    <>
      <button type="button" className="cross-review-action-btn" disabled={control.busy || control.sent?.status === 'submitted'} onClick={retry}>{s('retryStuckTurn')}</button>
      <ControlNotice engine={engine} control={control} />
    </>
  )
}

/** Delivery of a message sent from this browser, under its bubble. With `worktreeMissing` the recovery card holds its text. */
export function Delivery({ engine, state, item, worktreeMissing }: { engine: EngineLike; state: EngineState; item: Outgoing; worktreeMissing: boolean }) {
  const phase = deliveryPhase(item, state)
  const { id, text } = item.command
  const blocked = engine.isBlocked(outgoingKey(item)) && !state.receipts.contains(id)
  const receipt = state.receipts.commands.find((command) => command.id === id)
  const undelivered = phase === 'failed' || phase === 'rejected'
  return (
    <div className="delivery">
      <div className={'status-line ' + (undelivered || phase === 'unknown' || phase === 'uncertain' ? 'bad' : phase === 'submitted' ? 'ok' : 'wait')} role="status">
        {deliveryText(state, item)}
        {phase === 'failed' && item.error && <> · {tx(item.error)}</>}
      </div>
      {((undelivered && !worktreeMissing) || phase === 'unknown' || phase === 'uncertain') && (
        <div className="delivery-actions">
          {phase === 'unknown' && receipt && <button type="button" className="button" onClick={() => void engine.checkDelivery(receipt)}>{s('checkDelivery')}</button>}
          {undelivered && (
            <button type="button" className="button text" onClick={() => {
              engine.forget(id)
              if (!engine.getState().outgoing.some((value) => value.command.id === id)) returnToDraft(outgoingKey(item), text)
            }}>{s('returnToComposer')}</button>
          )}
          {canRetry(item, phase) && <button type="button" className="button primary" disabled={blocked} onClick={() => void engine.retry(id)}>{s('sendAgain')}</button>}
          {phase === 'uncertain' && <button type="button" className="button text" onClick={() => engine.forget(id)}>{s('dismiss')}</button>}
        </div>
      )}
    </div>
  )
}

function ChatImageLightbox({ images, index, onIndex, onClose, original, preferOriginal }: {
  images: NonNullable<TranscriptMessage['images']>
  index: number
  onIndex: (index: number) => void
  onClose: () => void
  original?: (id: string) => Promise<Blob>
  preferOriginal: boolean
}) {
  // The default limit is per message; a chat gallery cut to it opens the wrong image.
  const { shown } = useMessageImageURLs(images, false, images.length)
  if (shown.length === 0) return null
  return createPortal(
    <ImageLightbox items={shown} index={Math.min(index, shown.length - 1)} onIndex={onIndex} onClose={onClose} original={original} preferOriginal={preferOriginal} />,
    document.body,
  )
}

interface MessageProps {
  delivery?: ReactNode
  original?: (id: string) => Promise<Blob>
  message: TranscriptMessage
  links?: ChatLinkRender | null
  /** Direct mode only. */
  localhost?: LocalhostLookup | null
  /** Direct mode only: files that the answer names open on this page. */
  fileLinks?: boolean
  author?: string | null
  authorProvider?: ProviderKind
  onImageLoad?: () => void
  onOpenImage?: (messageId: string, index: number) => void
  streaming?: boolean
  lang?: string
}

function areMessagePropsEqual(prev: MessageProps, next: MessageProps): boolean {
  return (
    prev.delivery === next.delivery &&
    prev.lang === next.lang &&
    prev.streaming === next.streaming &&
    prev.author === next.author &&
    prev.authorProvider === next.authorProvider &&
    prev.links === next.links &&
    prev.localhost === next.localhost &&
    prev.fileLinks === next.fileLinks &&
    prev.onImageLoad === next.onImageLoad &&
    prev.onOpenImage === next.onOpenImage &&
    prev.original === next.original &&
    prev.message.id === next.message.id &&
    prev.message.role === next.message.role &&
    prev.message.text === next.message.text &&
    prev.message.origin === next.message.origin &&
    prev.message.at === next.message.at &&
    prev.message.duration === next.message.duration &&
    prev.message.truncated === next.message.truncated &&
    prev.message.full === next.message.full &&
    prev.message.imageError === next.message.imageError &&
    prev.message.images === next.message.images
  )
}

/** A user message is literal text; valid chat references are clickable. */
function userText(text: string, links: ChatLinkRender | null): ReactNode {
  if (!links?.inline) return text
  return text.split(new RegExp(`(${chatReferencePattern.source})`, 'gi')).map((part, index) => {
    const id = index % 2 === 1 ? chatLinkID(part) : null
    if (!id) return part
    if (links.disabled(id)) return <span key={index} title={s('chatLinkUnavailable')}>{part}</span>
    const busy = links.busy?.(id) ?? false
    return <button key={index} type="button" className="chat-open" data-restore={id} title={links.label(id)} disabled={busy} aria-busy={busy || undefined}>{part}</button>
  })
}

export const Message = memo(function Message({ message, links: allLinks = null, localhost = null, fileLinks = false, author = null, authorProvider = 'openai', onImageLoad, onOpenImage, original, streaming = false, lang: langProp, delivery }: MessageProps) {
  const user = message.role === 'user'
  const isAutoReply = user && message.origin === 'coordinatorAutoReply'
  const fromCoordinator = user && (message.origin === 'coordinator' || isAutoReply)
  const coordinatorLabel = isAutoReply ? s('coordinatorAutoReply') : s('coordinator')
  const coordinatorTitle = isAutoReply ? s('coordinatorAutoReply') : s('fromCoordinator')
  const resolvedImages = useMessageImageURLs(message.images, message.imageError)
  const inlineImages = useMemo<InlineImageLookup | null>(() => {
    if (user || resolvedImages.shown.length === 0) return null
    const byHash = new Map<string, { index: number; name: string; video?: boolean }>()
    resolvedImages.shown.forEach((item, index) => {
      for (const ref of item.image.refs ?? []) {
        if (!byHash.has(ref)) byHash.set(ref, { index, name: item.image.name, ...(item.image.video ? { video: true } : {}) })
      }
    })
    if (byHash.size === 0) return null
    return {
      match(href: string) {
        return byHash.get(imageRefHash(href)) ?? null
      },
    }
  }, [user, resolvedImages.shown])
  // Messages without chat links keep the cached block render.
  const links = allLinks && /switchboard-chat:/i.test(message.text) ? allLinks : null
  const pages = localhost && mentionsLocalhost(message.text) ? localhost : null
  const files = fileLinks && mentionsFileLink(message.text)
  // Link and copy labels change with the restore state and the language; the HTML is rebuilt when they do.
  const labels = links ? collectLabels(message.text, links).join('|') : ''
  const lang = langProp ?? language()
  const hasMermaid = !user && hasMermaidFence(message.text)
  const segments = useMemo(() => (hasMermaid ? splitMarkdownMermaid(message.text) : null), [hasMermaid, message.text])
  const segmentHtmls = useMemo(
    () => (segments ? segments.map((segment) => (segment.kind === 'markdown' ? renderMarkdown(segment.text, links, inlineImages, pages, files) : '')) : null),
    [segments, links, inlineImages, pages, files, labels, lang],
  )
  const html = useMemo(() => (user || hasMermaid ? '' : renderMarkdown(message.text, links, inlineImages, pages, files)), [user, hasMermaid, message.text, labels, links === null, inlineImages, pages, files, lang])
  const inlineImageIndices = useMemo(() => {
    if (user || !inlineImages) return undefined
    const combined = segmentHtmls ? segmentHtmls.join('\n') : html
    const indices = collectInlineImageIndices(combined)
    return indices.size > 0 ? indices : undefined
  }, [user, inlineImages, segmentHtmls, html])
  const markdownRef = useRef<HTMLDivElement>(null)
  useLayoutEffect(() => {
    const container = markdownRef.current
    if (!container || !inlineImages) return
    const slots = container.querySelectorAll<HTMLElement>('[data-inline-image-slot]')
    slots.forEach((slot) => {
      const index = Number(slot.dataset.inlineImageSlot)
      const item = Number.isInteger(index) ? resolvedImages.shown[index] : undefined
      if (!item) {
        slot.replaceChildren()
        return
      }
      let img = slot.querySelector<HTMLImageElement>('img.md-inline-img')
      if (!img) {
        img = document.createElement('img')
        img.className = 'md-inline-img'
        img.draggable = false
        slot.replaceChildren(img)
      }
      img.alt = slot.dataset.inlineImageAlt || item.image.name || s('attachedPhoto')
      img.onload = () => onImageLoad?.()
      img.onerror = () => resolvedImages.fail(item.url)
      if (img.getAttribute('src') !== item.url) img.src = item.url
    })
  }, [html, segmentHtmls, inlineImages, resolvedImages.shown, onImageLoad, resolvedImages.fail])
  const [copied, setCopied] = useState(false)
  const copy = () => {
    void navigator.clipboard?.writeText(fromCoordinator ? `${coordinatorLabel}: ${message.text}` : message.text).then(() => {
      setCopied(true)
      setTimeout(() => setCopied(false), 1500)
    }, () => {})
  }
  const openThisMessageImage = useMemo(
    () => (onOpenImage ? (index: number) => onOpenImage(message.id, index) : undefined),
    [onOpenImage, message.id],
  )
  const clockTime = formatClockTime(message.at)
  const fullTime = formatFullDateTime(message.at)
  const durationLabel = !user && typeof message.duration === 'number' && Number.isFinite(message.duration) && message.duration >= 0
    ? formatWorked(message.duration)
    : null
  const meta = (clockTime || durationLabel) && (
    <div className="message-meta">
      {durationLabel && <span className="message-duration">{durationLabel}</span>}
      {durationLabel && clockTime && <span className="message-meta-sep" aria-hidden="true">·</span>}
      {clockTime && (
        <time className="message-time" dateTime={message.at ?? undefined} title={fullTime ?? undefined}>
          {clockTime}
        </time>
      )}
    </div>
  )
  // Not an answer: no Copy, sources or images.
  if (message.role === 'refusal') {
    return (
      <article className="message assistant refusal" data-message-id={message.id}>
        <div className="refusal-card" role="note">
          <Icon name="warning" size={16} />
          <div className="refusal-body">
            <h3>{s('refusalTitle')}</h3>
            {message.text.trim() && <div className="refusal-text">{message.text}</div>}
          </div>
        </div>
        {meta && <div className="message-footer">{meta}</div>}
      </article>
    )
  }
  return (
    <article className={'message ' + (user ? 'user' : 'assistant')} data-message-id={message.id}>
      <h3 className="sr-only">{fromCoordinator ? coordinatorLabel : user ? s('you') : author ?? s('agent')}</h3>
      {author && (
        <div className="author" aria-hidden="true">
          <span className="author-badge"><ProviderIcon provider={authorProvider} size={12} tinted /></span>
          <span className="author-name">{author}</span>
        </div>
      )}
      {fromCoordinator && <span className="tag message-origin" title={coordinatorTitle} aria-hidden="true">{coordinatorLabel}</span>}
      {user ? (
        <div className="bubble">{userText(message.text, links)}</div>
      ) : segments && segmentHtmls ? (
        <div className="markdown" ref={markdownRef}>
          {segments.map((segment, index) => (
            segment.kind === 'mermaid' ? (
              <MermaidBlock
                key={`mermaid-${index}`}
                source={segment.source}
                closed={segment.closed}
                streaming={streaming}
                lang={lang}
              />
            ) : (
              <div key={`md-${index}`} dangerouslySetInnerHTML={{ __html: segmentHtmls[index] }} />
            )
          ))}
        </div>
      ) : (
        <div className="markdown" ref={markdownRef} dangerouslySetInnerHTML={{ __html: html }} />
      )}
      <MessageImages
        original={original}
        images={message.images}
        imageError={message.imageError}
        onLoad={onImageLoad}
        hiddenIndices={inlineImageIndices}
        onOpen={openThisMessageImage}
        resolved={resolvedImages}
      />
      {!user && !streaming && <MessageSources text={message.text} hidesLocalhost={localhost !== null} />}
      {message.truncated && <div className="message-note">{s('messageTruncated')}</div>}
      {delivery}
      <div className="message-footer">
        {meta}
        <div className="message-tools">
          <button type="button" className="icon-button small" onClick={copy} aria-label={copied ? s('copied') : s('copyMessage')} title={copied ? s('copied') : s('copyMessage')}>
            <Icon name={copied ? 'check' : 'copy'} size={14} />
          </button>
        </div>
      </div>
    </article>
  )
}, areMessagePropsEqual)

/** The web pages an answer links to, collapsed until the reader opens the list. */
/** `hidesLocalhost`: such an address means the Mac here, and the list would open it on the reader's Mac. */
function MessageSources({ text, hidesLocalhost }: { text: string; hidesLocalhost: boolean }) {
  const sources = useMemo(() => extractWebSources(text).filter((source) => !hidesLocalhost || !parseLocalhostURL(source.url)), [text, hidesLocalhost])
  const [open, setOpen] = useState(false)
  if (sources.length < sourcesThreshold) return null
  return (
    <div className="message-sources">
      <button type="button" className="message-sources-toggle" aria-expanded={open} onClick={() => setOpen((value) => !value)}>
        <span aria-hidden="true">{open ? '▾' : '▸'}</span> {sourcesTitle(sources.length)}
      </button>
      {open && (
        <ol>
          {sources.map((source) => (
            <li key={source.url}>
              <a href={source.url} title={source.url} target="_blank" rel="noopener noreferrer nofollow">{source.host}</a>
              {source.title && ` — ${source.title}`}
            </li>
          ))}
        </ol>
      )}
    </div>
  )
}

/** Labels of the chat links of one message, so its rendering updates when a restore progresses. */
function collectLabels(text: string, links: ChatLinkRender): string[] {
  return extractChatLinkIDs(text).map((id) => links.label(id) + (links.disabled(id) ? '1' : '0') + (links.busy?.(id) ? '1' : '0'))
}
