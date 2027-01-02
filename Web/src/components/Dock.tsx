import { useEffect, useRef, useState, type ReactNode } from 'react'
import { language, t, tx } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { allowChatDecision, allowTurnDecision, commands, fullApprovalDecision, interactionAnswerPrefix, isValidAnswers, limitResumePrefix, projectSettingsDecision, queueClearChatPrefix, queueRetryChatPrefix, restoreColdSessionPrefix, validateAnswers } from '../protocol/commands'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { isActivePlan } from '../protocol/overview'
import { dropImageMarkers } from '../protocol/inlineImages'
import { chatKey, creationKey } from '../protocol/receipts'
import { newChatProjects } from '../protocol/snapshot'
import { deliveryPhase, waitsInQueue } from '../protocol/outgoing'
import { displayPastedTexts } from '../protocol/pastedText'
import type { MacRestart } from '../protocol/realtime'
import type { LimitResumeChoice, LoadedInteraction, QueueWaitReasonCode, RemoteApproval, RemoteChat, RemoteColdSession, RemoteCommand, RemoteDevice, RemoteInteraction, RemoteLimitResume, RemoteQuestion, RemoteQueuedMessage, RemoteQueuedMessageDetail } from '../protocol/types'
import { describeError } from '../sync/errors'
import type { Engine, EngineState } from '../sync/engine'
import type { EngineLike } from './engineLike'
import { coldSessionErrorText } from './backupErrors'
import { commandStatusText, formatClockTime, statusTone } from './format'
import { HandoffCard, useOpenLaunchedChat } from './HandoffCard'
import { HandoffPlanCard } from './HandoffPlanCard'
import { ChatRestartIndicator } from './ChatRestartIndicator'
import { ChatWorkBar } from './ChatWorkBar'
import { ControlNotice, useControlCommand } from './ControlNotice'
import { Icon } from './Icon'
import { shouldSubmitOnEnter } from './keys'
import { SettingsProposalCard } from './SettingsProposalCard'
import { approvalCommand, chatOutgoing, deliveryText, handoffCommand, latestOwnCommand, unlistedQueueCommands } from './selectors'
import { readDraft, writeDraft } from './storage'

/** The real engine loads what the snapshot cut; the preview has no Mac to ask. */
type DockEngine = EngineLike & Partial<Pick<Engine, 'fetchApprovalDetail' | 'fetchInteractionDetail' | 'fetchQueueList'>>

/** The chat's worktree folder is gone: nothing may be sent to it. */
export function isWorktreeMissing(chat: RemoteChat): boolean {
  return chat.worktreeMissing === true || chat.queueWaitReasonCode === 'worktreeMissing'
}

/** True when the chat is idle after a stopped turn and can be continued with one click. */
export function canContinueStoppedChat(chat: RemoteChat): boolean {
  return chat.stopped === true
    && !chat.running
    && !chat.readOnly
    && !isWorktreeMissing(chat)
    && !chat.limitResume
    && chat.crossReview?.status !== 'paused'
    && (chat.queueCount ?? chat.queue?.length ?? 0) === 0
    && chat.approvals.length === 0
    && (chat.interactions?.length ?? 0) === 0
}

interface WaitingCard {
  id: string
  label: string
  /** The user answered it, and the Mac did not refuse the answer. */
  answered: boolean
  render: () => ReactNode
}

/** The latest reply to a question or form: `answer`, `deny`, or the `answer_interaction` of a large form. */
function interactionReply(state: EngineState, device: string, chat: string, interaction: string): RemoteCommand | undefined {
  const named = JSON.stringify(interaction).toLowerCase()
  return state.commands.find((command) => command.device.toLowerCase() === device.toLowerCase()
    && ((command.chat === chat && command.approval?.toLowerCase() === interaction.toLowerCase())
      || (command.chat === interactionAnswerPrefix + chat && command.text.toLowerCase().includes(named))))
}

/** Everything that waits for the user in this chat, one card at a time. The shown card stays until it is answered or gone. */
function WaitingCards({ cards }: { cards: WaitingCard[] }) {
  const [shown, setShown] = useState<{ id: string; index: number; answered: boolean } | null>(null)
  /** Cards the user left keep what was typed into them. */
  const [visited, setVisited] = useState<ReadonlySet<string>>(new Set())
  const kept = cards.findIndex((card) => card.id === shown?.id)
  // An answered card is left at once, but the user may come back to it.
  const stays = kept >= 0 && (!cards[kept]!.answered || shown!.answered)
  const from = kept >= 0 ? kept : Math.min(shown?.index ?? 0, Math.max(cards.length - 1, 0))
  const open = [...cards.slice(from), ...cards.slice(0, from)].find((card) => !card.answered)
  const index = stays ? kept : open ? cards.indexOf(open) : from
  const current = cards[index]
  if (current && (shown?.id !== current.id || shown.index !== index || (shown.answered && !current.answered))) {
    setShown({ id: current.id, index, answered: current.answered })
  }
  if (current && !visited.has(current.id)) setVisited(new Set(visited).add(current.id))
  if (!current) {
    if (shown) setShown(null)
    return null
  }
  const show = (next: number) => setShown({ id: cards[next]!.id, index: next, answered: cards[next]!.answered })
  return (
    <>
      {cards.length > 1 && (
        <div className="card-switcher" role="group" aria-label={s('waitingCards')}>
          <span className="card-switcher-label ellipsis">{current.label}</span>
          <button type="button" className="icon-button small" disabled={index === 0} onClick={() => show(index - 1)} aria-label={s('previousCard')} title={s('previousCard')}>
            <Icon name="chevronRight" size={13} className="chevron-back" />
          </button>
          <span className="card-counter" role="status">{index + 1} / {cards.length}</span>
          <button type="button" className="icon-button small" disabled={index === cards.length - 1} onClick={() => show(index + 1)} aria-label={s('nextCard')} title={s('nextCard')}>
            <Icon name="chevronRight" size={13} />
          </button>
        </div>
      )}
      {cards.filter((card) => card === current || visited.has(card.id)).map((card) => (
        <div key={card.id} className="waiting-card" hidden={card !== current}>{card.render()}</div>
      ))}
    </>
  )
}

/** Everything under a chat's transcript, in the composer's column: delivery notice, the requests waiting for an answer
 *  (approvals, then questions, then handoffs), the active handoff plan, the desktop queue, then the composer. The working row sits at the end of the transcript. */
export function Dock({ engine, state, device, chat, restart, onOpen, onNewChat, children }: {
  engine: DockEngine; state: EngineState; device: RemoteDevice; chat: RemoteChat; restart?: MacRestart | null; onOpen?: (chatID: string) => void
  /** Opens the new chat form for a project. */
  onNewChat?: (project: string) => void
  children: ReactNode
}) {
  // The launched card leaves the chat before the new chat is on the list, so the dock waits for it.
  const onLaunch = useOpenLaunchedChat(device, onOpen)
  const key = chatKey(device.id, chat.id)
  const answered = (reply: RemoteCommand | undefined) => (reply?.status ?? 'rejected') !== 'rejected'
  const cards: WaitingCard[] = [
    ...chat.approvals.map((approval): WaitingCard => ({
      id: 'approval:' + approval.id, label: s(approval.settingsProposal ? 'settingsProposalTitle' : 'approvalRequired'), answered: answered(approvalCommand(state, device.id, chat.id, approval.id)),
      render: () => approval.settingsProposal
        ? <SettingsProposalCard engine={engine} state={state} device={device} chat={chat} approval={approval} proposal={approval.settingsProposal} />
        : <ApprovalCard engine={engine} state={state} device={device} chat={chat} approval={approval} />,
    })),
    ...(chat.interactions ?? []).map((interaction): WaitingCard => ({
      id: 'interaction:' + interaction.id, label: s(interaction.kind === 'questions' ? 'question' : 'toolRequest'),
      answered: answered(interactionReply(state, device.id, chat.id, interaction.id)),
      render: () => <QuestionCard engine={engine} state={state} device={device} chat={chat} interaction={interaction} />,
    })),
    ...(chat.handoffs ?? []).map((handoff): WaitingCard => ({
      id: 'handoff:' + handoff.id, label: s('handoffCardLabel'), answered: answered(handoffCommand(state, device.id, chat.id, handoff.id)),
      render: () => <HandoffCard engine={engine} state={state} device={device} chat={chat} proposal={handoff}
        plan={chat.handoffPlan?.id.toLowerCase() === handoff.planID?.toLowerCase() ? chat.handoffPlan ?? undefined : undefined}
        onOpen={onOpen} onLaunch={onLaunch} />,
    })),
  ]
  return (
    <div className="dock">
      <DeliveryNotice engine={engine} state={state} keyValue={key} onMessage />
      <WaitingCards key={'cards:' + chat.id} cards={cards} />
      {/* An ended plan waits behind the button of the toolbar instead of taking space here. */}
      {chat.handoffPlan && isActivePlan(chat.handoffPlan) && (
        <HandoffPlanCard engine={engine} device={device} chat={chat} plan={chat.handoffPlan} onOpen={onOpen}
          locked={engine.isBlocked(key)} sentCommands={state.commands} lang={language()} />
      )}
      <ChatWorkBar engine={engine} state={state} device={device} chat={chat} />
      <ChatRestartIndicator chat={chat} restart={restart ?? null} />
      {chat.coldSession && <ColdSessionBanner key={'cold|' + chat.id} engine={engine} device={device} chat={chat} session={chat.coldSession} onNewChat={onNewChat} />}
      {chat.limitResume && !chat.running && !chat.readOnly && <LimitResumeBar key={chat.id} engine={engine} device={device} chat={chat} resume={chat.limitResume} />}
      {canContinueStoppedChat(chat) && <StoppedChatBar key={'stopped|' + chat.id} engine={engine} state={state} device={device} chat={chat} />}
      <QueueList key={'queue:' + chat.id} engine={engine} state={state} device={device} chat={chat} />
      {children}
    </div>
  )
}

/** The chat's session is in Google Drive, comes back, or did not come back. */
function ColdSessionBanner({ engine, device, chat, session, onNewChat }: {
  engine: EngineLike; device: RemoteDevice; chat: RemoteChat; session: RemoteColdSession; onNewChat?: (project: string) => void
}) {
  const control = useControlCommand(engine, device.id, restoreColdSessionPrefix + chat.id)
  if (session.state === 'restoring') {
    return (
      <div className="cold-session restoring" role="status">
        <span className="spinner small" aria-hidden="true" />
        <span className="cold-session-text">{s('coldSessionRestoring')}</span>
      </div>
    )
  }
  const failed = session.errorCode != null
  const text = failed ? `${s('coldSessionFailed')} ${s(coldSessionErrorText(session.errorCode!))}` : s('coldSessionIdle')
  const target = newChatProjects(device).find((project) => project.id.toLowerCase() === chat.project.toLowerCase())
  const restore = () => void engine.perform((owner) => commands.restoreColdSession({ owner, device: device.id, project: chat.project }, chat.id))
  /** Copies the draft: this chat keeps its own, as on the Mac. */
  const openNewChat = (project: string) => {
    // The photos stay behind.
    const draft = dropImageMarkers(readDraft(chatKey(device.id, chat.id)), 0)
    const key = creationKey(device.id, project)
    const waiting = readDraft(key)
    if (draft.trim() !== '' && !waiting.includes(draft)) writeDraft(key, waiting.trim() === '' ? draft : waiting + '\n\n' + draft)
    onNewChat?.(project)
  }
  return (
    <div className={'cold-session' + (failed ? ' failed' : '')} role={failed ? 'alert' : 'status'}>
      <Icon name={failed ? 'warning' : 'archive'} size={14} />
      <span className="cold-session-text" title={text}>{text}</span>
      <div className="cold-session-actions">
        <button type="button" className="button" disabled={control.busy} onClick={restore}>{s(failed ? 'coldSessionRetry' : 'coldSessionRestore')}</button>
        {failed && onNewChat && target && (
          <button type="button" className="button" title={s('coldSessionNewChatHint')} onClick={() => openNewChat(target.id)}>{s('coldSessionNewChat')}</button>
        )}
      </div>
      <ControlNotice engine={engine} control={control} />
    </div>
  )
}

/** The chat stopped on a usage limit: when the limit resets, and one click to continue after it. */
function LimitResumeBar({ engine, device, chat, resume }: { engine: EngineLike; device: RemoteDevice; chat: RemoteChat; resume: RemoteLimitResume }) {
  const control = useControlCommand(engine, device.id, limitResumePrefix + chat.id)
  const due = formatClockTime(resume.continueAt)
  const reset = formatClockTime(resume.resetsAt)
  const choose = (choice: LimitResumeChoice) => {
    uiActions.record({ element: UIElementID.chatLimitResume, action: 'click', category: 'chat', project: chat.project, chat: chat.id, outcome: choice })
    void engine.perform((owner) => commands.limitResume({ owner, device: device.id, project: chat.project }, chat.id, choice))
  }
  return (
    <div className="limit-resume" role="group" aria-label={s('limitContinue')}>
      <Icon name={due ? 'clock' : 'hourglass'} size={14} />
      <span className="limit-resume-text">
        {due ? t(`Чат продолжится: ${due}`, `The chat continues: ${due}`) : reset ? t(`Лимит исчерпан. Сброс: ${reset}`, `Usage limit reached. Resets: ${reset}`) : s('limitReached')}
      </span>
      <div className="limit-resume-actions">
        {due
          ? <button type="button" className="button" disabled={control.busy} onClick={() => choose('cancel')}>{s('cancel')}</button>
          : resume.canArm && <button type="button" className="button" disabled={control.busy} onClick={() => choose('arm')}>{s('limitContinue')}</button>}
        <button type="button" className="icon-button small" disabled={control.busy} onClick={() => choose('dismiss')} aria-label={s('dismiss')} title={s('dismiss')}>
          <Icon name="close" size={13} />
        </button>
      </div>
      <ControlNotice engine={engine} control={control} />
    </div>
  )
}

/** One-click continuation strip for a chat whose last turn was stopped. */
function StoppedChatBar({ engine, state, device, chat }: { engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat }) {
  const key = chatKey(device.id, chat.id)
  const blocked = engine.isBlocked(key)
  const sending = state.inFlight.has(key)
  const base = { owner: engine.owner, device: device.id, project: chat.project }
  const continueChat = () => {
    if (blocked) return
    uiActions.record({ element: UIElementID.chatContinueStopped, action: 'click', category: 'chat', project: chat.project, chat: chat.id })
    void engine.perform(() => commands.send(base, chat.id, s('continueStoppedPrompt'), chat.turn))
  }
  return (
    <div className="stopped-chat" role="group" aria-label={s('continueStopped')}>
      <Icon name="pause" size={14} />
      <span className="stopped-chat-text">{s('responseStopped')}</span>
      <div className="stopped-chat-actions">
        <button
          type="button"
          className="button primary"
          disabled={blocked}
          aria-busy={sending || undefined}
          onClick={continueChat}
          title={s('continueStoppedHint')}
        >
          <Icon name="play" size={11} />
          <span>{s('continueStopped')}</span>
        </button>
      </div>
    </div>
  )
}

/** The unresolved command of a chat (or of a new chat in a project): unknown outcome, or proven absent.
 *  `onMessage`: the open chat shows the delivery of a message on the message itself. */
export function DeliveryNotice({ engine, state, keyValue, onMessage = false }: { engine: EngineLike; state: EngineState; keyValue: string; onMessage?: boolean }) {
  const blocking = state.receipts.blocking(keyValue)
  const receipt = onMessage && state.outgoing.some((item) => item.command.id === blocking?.id) ? undefined : blocking
  const busy = state.inFlight.has(keyValue)
  const error = state.chatErrors[keyValue]
  if (!receipt && !error) return null
  const missing = receipt ? state.undelivered.has(receipt.id) : false
  return (
    <div className={'banner ' + (receipt ? 'attention' : 'problem')} role="status">
      <Icon name="warning" />
      <div className="banner-body">
        {receipt && <div>{busy ? s('sending') : missing ? s('deliveryMissing') : s('deliveryUnknown')}</div>}
        {error && <div>{tx(error)}</div>}
      </div>
      <div className="banner-actions">
        {receipt && !busy && !missing && <button type="button" className="button" onClick={() => void engine.checkDelivery(receipt)}>{s('checkDelivery')}</button>}
        {receipt && !busy && missing && (
          <>
            <button type="button" className="button" onClick={() => engine.discard(receipt)}>{s('discard')}</button>
            <button type="button" className="button primary" onClick={() => void engine.resend(receipt)}>{s('sendAgain')}</button>
          </>
        )}
        {!receipt && error && (
          <button type="button" className="icon-button" onClick={() => engine.clearError(keyValue)} aria-label={s('dismiss')} title={s('dismiss')}>
            <Icon name="close" />
          </button>
        )}
      </div>
    </div>
  )
}

export function CollapseButton({ onClick }: { onClick: () => void }) {
  return (
    <button type="button" className="button collapse-button" aria-expanded onClick={onClick}>
      {s('collapse')}
      <Icon name="chevronRight" size={12} className="chevron-down" />
    </button>
  )
}

/** A collapsed request: one row, so the transcript above can be read before answering. */
export function CollapsedCard({ title, detail, onExpand }: { title: string; detail: string; onExpand: () => void }) {
  return (
    <div className="dock-pill attention" role="group" aria-label={title}>
      <span className="dock-pill-icon"><Icon name="diamond" size={16} /></span>
      <div className="dock-pill-text">
        <strong className="ellipsis">{title}</strong>
        <div className="dock-pill-meta">
          <span className="ellipsis">{detail}</span>
        </div>
      </div>
      <div className="dock-pill-actions">
        <button type="button" className="button primary" aria-expanded={false} autoFocus onClick={onExpand}>
          {s('expand')}
          <Icon name="chevronRight" size={12} className="chevron-up" />
        </button>
      </div>
    </div>
  )
}

function firstLine(text: string): string {
  return text.trim().split('\n')[0]!
}

/** A part of a request that the Mac sends on demand. */
type OnDemand<Value> = { state: 'idle' | 'loading' | 'failed' | 'gone' } | { state: 'loaded'; value: Value }

/** Loads the rest of a request after a click and says what became of it. */
function LoadRest<Value>({ rest, label, onLoad }: { rest: OnDemand<Value>; label: StringKey; onLoad: (() => void) | undefined }) {
  if (rest.state === 'loaded') return null
  if (rest.state === 'gone') return <div className="status-line bad" role="alert">{s('requestGone')}</div>
  return (
    <div className="load-rest">
      {onLoad && <button type="button" className="button" disabled={rest.state === 'loading'} onClick={onLoad}>{s(rest.state === 'loading' ? 'loading' : label)}</button>}
      {rest.state === 'failed' && <div className="status-line bad" role="alert">{s('requestLoadFailed')}</div>}
    </div>
  )
}

function ApprovalCard({ engine, state, device, chat, approval }: { engine: DockEngine; state: EngineState; device: RemoteDevice; chat: RemoteChat; approval: RemoteApproval }) {
  const [rest, setRest] = useState<OnDemand<{ text: string; digest: string }>>({ state: 'idle' })
  const [collapsed, setCollapsed] = useState(false)
  const response = approvalCommand(state, device.id, chat.id, approval.id)
  const locked = engine.isBlocked(chatKey(device.id, chat.id)) || (response !== undefined && response.status !== 'rejected')
  const base = { owner: engine.owner, device: device.id, project: chat.project }
  const cut = approval.detailsTruncated === true
  const full = cut && rest.state === 'loaded' ? rest.value : null
  const allowed = cut ? approval.canAllowAfterLoad === true && rest.state !== 'gone' : approval.canAllow
  // Nobody can allow a cut request before its whole text is on screen.
  const allowLocked = locked || (cut && !full)
  const load = engine.fetchApprovalDetail && (async () => {
    setRest({ state: 'loading' })
    try {
      const { text, digest, notFound } = await engine.fetchApprovalDetail!(device.id, chat.id, approval.id)
      setRest(notFound ? { state: 'gone' } : digest ? { state: 'loaded', value: { text, digest } } : { state: 'failed' })
    } catch {
      setRest({ state: 'failed' })
    }
  })
  const allow = (scope: 'once' | 'turn' | 'chat') => reply('allow', full ? fullApprovalDecision(scope, full.digest)
    : scope === 'turn' ? allowTurnDecision : scope === 'chat' ? allowChatDecision : approval.projectSettings ? projectSettingsDecision : '')
  const explanation = language() === 'en' ? approval.explanationEn ?? approval.explanation : approval.explanation ?? approval.explanationEn
  const reply = (kind: 'allow' | 'deny', decision = '') => {
    uiActions.record({
      element: kind === 'allow' ? UIElementID.approvalAllow : UIElementID.approvalDeny,
      action: kind === 'allow' ? 'click' : 'dismiss',
      category: 'approval',
      friction: kind === 'deny' ? 'proposal_denied' : undefined,
      project: chat.project,
      chat: chat.id,
      target: approval.id,
    })
    void engine.perform(() => (kind === 'allow'
      ? commands.allow(base, chat.id, approval.id, chat.turn, decision)
      : commands.deny(base, chat.id, approval.id, chat.turn)))
  }
  if (collapsed) {
    return <CollapsedCard title={s('approvalRequired')} detail={response ? commandStatusText(response) : firstLine(approval.details)} onExpand={() => setCollapsed(false)} />
  }
  return (
    <div className="action-card approval-card" role="group" aria-label={s('approvalRequired')}>
      <div className="action-head">
        <Icon name="diamond" size={17} className="action-icon" />
        <strong className="action-title">{s('approvalRequired')}</strong>
        <CollapseButton onClick={() => setCollapsed(true)} />
      </div>
      {approval.reason && <div className="approval-reason"><strong>{s('approvalReason')}:</strong> {approval.reason}</div>}
      {explanation && <div className="approval-warning"><Icon name="warning" size={14} /><span>{explanation}</span></div>}
      <pre className="action-details">{full?.text ?? approval.details}</pre>
      {cut && <LoadRest rest={rest} label="loadFullText" onLoad={load && (() => void load())} />}
      {!allowed && rest.state !== 'gone' && <div className="action-note">{s('cannotAllowHere')}</div>}
      <div className="approval-buttons">
        <div className="approval-row main">
          {allowed && (
            <button type="button" className="button primary" disabled={allowLocked} onClick={() => allow('once')}>
              {approval.projectSettings ? s('applySettings') : s('allowOnce')}
            </button>
          )}
          <button type="button" className="button" disabled={locked} onClick={() => reply('deny')}>{s('decline')}</button>
        </div>
        {allowed && !approval.projectSettings && (approval.canAllowChat || approval.canAllowTurn) && (
          <div className="approval-row">
            {approval.canAllowChat && (
              <button type="button" className="button" disabled={allowLocked} onClick={() => allow('chat')}>{s('allowChat')}</button>
            )}
            {approval.canAllowTurn && (
              <button type="button" className="button" disabled={allowLocked} onClick={() => allow('turn')}>{s('allowTurn')}</button>
            )}
          </div>
        )}
      </div>
      {response && <div className={'status-line ' + statusTone(response.status)} role="status">{commandStatusText(response)}</div>}
    </div>
  )
}

const macOnlyText: Record<string, StringKey> = {
  secret: 'macOnlySecret', tooLarge: 'macOnlyTooLarge', unsupported: 'macOnlyUnsupported', link: 'macOnlyLink', setup: 'macOnlySetup',
}

/** A question or tool form: options, free text where the agent accepts it ("Other"), Decline where the desktop has it.
 *  A request that cannot be shown faithfully says "answer on the Mac". */
function QuestionCard({ engine, state, device, chat, interaction: published }: { engine: DockEngine; state: EngineState; device: RemoteDevice; chat: RemoteChat; interaction: RemoteInteraction }) {
  const [rest, setRest] = useState<OnDemand<Extract<LoadedInteraction, { digest: string }>>>({ state: 'idle' })
  // Only a form that is too large: one with a secret stays on the Mac.
  const cut = published.macOnly === 'tooLarge'
  const full = cut && rest.state === 'loaded' ? rest.value : null
  const interaction = full?.interaction ?? published
  const [collapsed, setCollapsed] = useState(false)
  const [chosen, setChosen] = useState<Record<string, string>>({})
  const [other, setOther] = useState<Record<string, string>>({})
  const [typing, setTyping] = useState<Set<string>>(new Set())
  const [localError, setLocalError] = useState<string | null>(null)
  const response = interactionReply(state, device.id, chat.id, interaction.id)
  const answerKey = chatKey(device.id, interactionAnswerPrefix + chat.id)
  const locked = engine.isBlocked(chatKey(device.id, chat.id)) || engine.isBlocked(answerKey) || (response !== undefined && response.status !== 'rejected')
  const isQuestions = interaction.kind === 'questions'

  const answers: Record<string, string> = {}
  for (const question of interaction.questions) {
    const value = typing.has(question.id) || question.options.length === 0 ? other[question.id] ?? '' : chosen[question.id] ?? ''
    // Questions need every key; a form leaves out what the user did not fill in.
    if (isQuestions || value.trim() !== '') answers[question.id] = value
  }
  const valid = interaction.canAnswer && isValidAnswers(interaction, answers)
  const base = { owner: engine.owner, device: device.id, project: chat.project }

  const send = () => {
    try {
      validateAnswers(interaction, answers)
    } catch (error) {
      setLocalError(tx(describeError(error)))
      return
    }
    setLocalError(null)
    uiActions.record({ element: UIElementID.questionSubmit, action: 'submit', category: 'approval', project: chat.project, chat: chat.id, target: interaction.id })
    void engine.perform(() => (full
      ? commands.answerInteraction(base, chat.id, interaction.id, full.digest, answers)
      : commands.answer(base, chat.id, interaction.id, answers)))
  }
  const decline = () => {
    uiActions.record({ element: UIElementID.questionDismiss, action: 'dismiss', category: 'approval', friction: 'card_dismissed', project: chat.project, chat: chat.id, target: interaction.id })
    void engine.perform(() => commands.deny(base, chat.id, interaction.id, chat.turn))
  }
  const load = cut && engine.fetchInteractionDetail ? async () => {
    setRest({ state: 'loading' })
    try {
      const form = await engine.fetchInteractionDetail!(device.id, chat.id, published.id)
      if (form.notFound) setRest({ state: 'gone' })
      else setRest(form.interaction.canAnswer && !form.interaction.questions.some((question) => question.secret) ? { state: 'loaded', value: form } : { state: 'failed' })
    } catch {
      setRest({ state: 'failed' })
    }
  } : undefined
  // The status of a `control` command speaks about a started run.
  const responseText = response && commandStatusText(response.kind === 'control' ? { ...response, kind: 'answer' } : response)
  const macOnly = interaction.canAnswer || load ? null : s(macOnlyText[interaction.macOnly ?? ''] ?? 'answerOnMac')

  const optionRow = (question: RemoteQuestion) => {
    const selected = typing.has(question.id) ? null : chosen[question.id] ?? null
    const preview = question.options.find((option) => option.label === selected)?.preview
    return (
      <fieldset className="options" disabled={locked}>
        <legend className="sr-only">{question.text}</legend>
        {question.options.map((option, index) => (
          <label key={index} className={'option' + (selected === option.label ? ' selected' : '')}>
            <input type="radio" name={interaction.id + ':' + question.id} checked={selected === option.label}
              onChange={() => {
                setChosen((value) => ({ ...value, [question.id]: option.label }))
                setTyping((value) => { const next = new Set(value); next.delete(question.id); return next })
              }} />
            <span className="option-text">
              <span className="option-label">{option.label}</span>
              {option.description && <span className="option-description">{option.description}</span>}
            </span>
          </label>
        ))}
        {question.allowsOther && (
          <label className={'option other' + (typing.has(question.id) || question.options.length === 0 ? ' selected' : '')}>
            {question.options.length > 0 && (
              <input type="radio" name={interaction.id + ':' + question.id} checked={typing.has(question.id)}
                onChange={() => setTyping((value) => new Set(value).add(question.id))} />
            )}
            <textarea rows={1} enterKeyHint="enter" className="field-input" placeholder={question.options.length ? s('otherAnswer') : s('answer')} value={other[question.id] ?? ''}
              aria-label={question.options.length ? s('otherAnswer') : s('answer')}
              onFocus={() => question.options.length && setTyping((value) => new Set(value).add(question.id))}
              onChange={(event) => setOther((value) => ({ ...value, [question.id]: event.target.value }))} />
          </label>
        )}
        {preview && <pre className="action-details">{preview}</pre>}
      </fieldset>
    )
  }

  if (collapsed) {
    return <CollapsedCard title={isQuestions ? s('question') : s('toolRequest')}
      detail={responseText ?? firstLine(interaction.message || interaction.questions[0]?.text || '')} onExpand={() => setCollapsed(false)} />
  }
  return (
    <div className="action-card" role="group" aria-label={isQuestions ? s('question') : s('toolRequest')}>
      <div className="action-head">
        <Icon name="diamond" size={17} className="action-icon" />
        <strong className="action-title">{isQuestions ? s('question') : s('toolRequest')}</strong>
        <CollapseButton onClick={() => setCollapsed(true)} />
      </div>
      <div className="action-scroll">
        {interaction.message && <p className="action-message">{interaction.message}</p>}
        {interaction.questions.map((question) => (
          <div key={question.id} className="question-block">
            {question.header && <div className="question-header">{question.header}</div>}
            <div className="question-text">
              {question.text}
              {!question.required && interaction.canAnswer && <span className="question-optional"> · {s('optional')}</span>}
            </div>
            {interaction.canAnswer ? optionRow(question) : question.options.length > 0 && (
              <div className="action-note">{question.options.map((option) => option.label).join(' · ')}</div>
            )}
          </div>
        ))}
      </div>
      {load && <LoadRest rest={rest} label="loadFullForm" onLoad={() => void load()} />}
      {macOnly && <div className="action-note">{macOnly}</div>}
      {(interaction.canAnswer || interaction.canDecline) && (
        <div className="action-buttons">
          {interaction.canDecline && <button type="button" className="button" disabled={locked} onClick={decline}>{s('decline')}</button>}
          {interaction.canAnswer && <button type="button" className="button primary" disabled={locked || !valid} onClick={send}>{s('sendAnswer')}</button>}
        </div>
      )}
      {localError && <div className="status-line bad" role="alert">{localError}</div>}
      {response && <div className={'status-line ' + statusTone(response.status)} role="status">{responseText}</div>}
      {full && <DeliveryNotice engine={engine} state={state} keyValue={answerKey} />}
    </div>
  )
}

const queueWaitText: Record<QueueWaitReasonCode, StringKey> = {
  worktreeMissing: 'worktreeMissingHint', codingWorkerHoldsChat: 'queueWaitCodingWorker', chatUnavailable: 'queueWaitChatUnavailable',
  isChangingChat: 'queueWaitChangingChat', chatNotAcceptingMessages: 'queueWaitNotAccepting', queuePaused: 'queueWaitPaused',
  missingProject: 'queueWaitMissingProject', agentConnecting: 'queueWaitAgentConnecting', agentOffline: 'queueWaitAgentOffline',
  authRequired: 'queueWaitAuthRequired', queueWaiting: 'queueWaitWaiting',
  restoringSession: 'queueWaitRestoringSession',
}
const retryableWaits = new Set<string>(['queuePaused', 'agentOffline', 'authRequired', 'queueWaiting'] satisfies QueueWaitReasonCode[])

/** The user can release the paused queue of an idle chat ("Resume"). */
function canResumeQueue(chat: RemoteChat): boolean {
  return chat.queuePaused === true && !chat.running && !chat.readOnly && chat.canQueue === true
}

/** Last command and busy state of a `control` command about the chat's queue. */
function queueControl(engine: EngineLike, state: EngineState, device: RemoteDevice, chat: RemoteChat, prefix: string) {
  const key = chatKey(device.id, prefix + chat.id)
  const sent = latestOwnCommand(state, device.id, prefix + chat.id)
  return { key, sent, busy: engine.isBlocked(key) || sent?.status === 'pending' || sent?.status === 'claimed' }
}

/** Why the queue does not move, with the ways out: Retry where it can help, and Clear queue. */
function QueueWait({ engine, state, device, chat, reason }: { engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat; reason: string }) {
  // "Resume" in the header sends the same command, so only its result shows here.
  const resumes = reason === 'queuePaused' && canResumeQueue(chat)
  const controls = [
    ...(retryableWaits.has(reason) ? [{ prefix: queueRetryChatPrefix, label: s(resumes ? 'resumeQueue' : 'retryQueue'), make: commands.retryQueue }] : []),
    ...(chat.queue?.some((item) => !item.claimed) ? [{ prefix: queueClearChatPrefix, label: s('clearQueue'), make: commands.clearQueue }] : []),
  ].map((control) => ({ ...control, ...queueControl(engine, state, device, chat, control.prefix) }))
  const buttons = controls.filter(({ prefix }) => !(resumes && prefix === queueRetryChatPrefix))
  const busy = controls.some((control) => control.busy)
  // The queue itself shows the result of a delivered command.
  const reported = controls.filter(({ sent }) => sent && sent.status !== 'submitted')
  return (
    <div className="queue-wait">
      <p className="queue-wait-hint">{s(resumes ? 'queueWaitResume' : Object.hasOwn(queueWaitText, reason) ? queueWaitText[reason as QueueWaitReasonCode] : 'queueWaitUnknown')}</p>
      {!chat.readOnly && buttons.length > 0 && (
        <div className="queue-wait-actions">
          {buttons.map(({ prefix, label, make }) => (
            <button key={prefix} type="button" className="button" disabled={busy}
              onClick={() => void engine.perform((owner) => make({ owner, device: device.id, project: chat.project }, chat.id))}>{label}</button>
          ))}
        </div>
      )}
      {reported.map(({ prefix, label, sent }) => (
        <div key={prefix} className={'status-line ' + statusTone(sent!.status)} role="status">{label}: {commandStatusText(sent!)}</div>
      ))}
      {controls.map(({ prefix, key }) => <DeliveryNotice key={prefix} engine={engine} state={state} keyValue={key} />)}
    </div>
  )
}

/** The chat's desktop queue, with messages from the browser or phone still on their way. */
function QueueList({ engine, state, device, chat }: { engine: DockEngine; state: EngineState; device: RemoteDevice; chat: RemoteChat }) {
  /** The open editor: the full text it started from and, for a truncated row, the version the Mac must still have. */
  const [editing, setEditing] = useState<{ id: string; original: string; baseHash: string | null } | null>(null)
  const [draft, setDraft] = useState('')
  const [loadingID, setLoadingID] = useState<string | null>(null)
  const [editError, setEditError] = useState<{ id: string; text: StringKey } | null>(null)
  /** Counts Edit clicks, so a late reply never opens an editor the user has left. */
  const editRequest = useRef(0)
  /** The messages behind the published ones, once the user asked for all of them. */
  const [expanded, setExpanded] = useState(false)
  const [rest, setRest] = useState<{ state: 'loading' | 'loaded' | 'failed'; items: RemoteQueuedMessage[] }>({ state: 'loaded', items: [] })
  const published = chat.queue ?? []
  const hasMore = (chat.queueCount ?? 0) > published.length
  // An edit behind the published messages changes nothing in the snapshot, so the last command counts too.
  const lastCommand = latestOwnCommand(state, device.id, chat.id, ['queue', 'interrupt'])
  const version = JSON.stringify([published, chat.queueCount, lastCommand?.id, lastCommand?.status])
  useEffect(() => {
    if (!hasMore) {
      setExpanded(false)
      setRest((value) => (value.state === 'loaded' && value.items.length === 0 ? value : { state: 'loaded', items: [] }))
      return
    }
    if (!expanded || !engine.fetchQueueList) return
    let current = true
    // The rows stay while they are read again, so an open editor keeps its text.
    setRest((value) => ({ state: 'loading', items: value.items }))
    engine.fetchQueueList(device.id, chat.id, published.length).then(
      ({ items }) => { if (current) setRest({ state: 'loaded', items }) },
      () => {
        if (!current) return
        setExpanded(false)
        setRest({ state: 'failed', items: [] })
      },
    )
    return () => { current = false }
  }, [engine, device.id, chat.id, expanded, hasMore, version])
  // The queue may move between two pages, so a message can come twice.
  const queued = [...new Map([...published, ...rest.items.filter((item) => !published.some(({ id }) => id === item.id))].map((item) => [item.id, item])).values()]
  const sending = [
    ...unlistedQueueCommands(state, device.id, chat).map((command) => ({ command, note: commandStatusText(command) })),
    ...chatOutgoing(state, chatKey(device.id, chat.id))
      .filter((item) => waitsInQueue(item, deliveryPhase(item, state), chat) && !queued.some((row) => row.command?.toLowerCase() === item.command.id.toLowerCase()))
      .map((item) => ({ command: item.command, note: item.status === 'submitted' ? s('statusQueued') : deliveryText(state, item) })),
  ]
  const total = Math.max(chat.queueCount ?? 0, queued.length) + sending.length
  if (total === 0) return null
  const key = chatKey(device.id, chat.id)
  const blocked = engine.isBlocked(key)
  const canPromote = chat.canInterrupt === true && Boolean(chat.turn) && !chat.readOnly
  const base = { owner: engine.owner, device: device.id, project: chat.project }
  const rows = [
    ...queued.map((item) => ({
      id: item.id, queuedID: item.id, text: item.text, truncated: item.truncated === true, note: item.claimed ? s('queuedSending') : null, remote: Boolean(item.command), claimed: Boolean(item.claimed), origin: item.origin,
    })),
    ...sending.map(({ command, note }) => ({ id: 'command:' + command.id, queuedID: null as string | null, text: displayPastedTexts(command.text), truncated: false, note, remote: true, claimed: true, origin: null })),
  ]
  // The recovery card in place of the composer explains a missing worktree.
  const waitReason = isWorktreeMissing(chat) ? null : chat.queueWaitReasonCode || (chat.queuePaused ? 'queuePaused' : null)
  const title = chat.queuePaused ? s('queuePaused') : t(`В очереди · ${total}`, `Queued · ${total}`)

  const anyClaimed = queued.some((item) => item.claimed)
  const canSendNow = !chat.running && chat.canQueue === true && !chat.readOnly && !anyClaimed
  const canSendAll = queued.length > 1 && !chat.readOnly && !anyClaimed
  const resume = queueControl(engine, state, device, chat, queueRetryChatPrefix)

  const openEdit = (id: string, original: string, baseHash: string | null) => {
    setEditing({ id, original, baseHash })
    setDraft(original)
  }
  const startEdit = async (row: { queuedID: string; text: string; truncated: boolean }) => {
    const request = ++editRequest.current
    const id = row.queuedID
    setEditError(null)
    setLoadingID(null)
    if (!row.truncated) return openEdit(id, row.text, null)
    setEditing(null)
    setLoadingID(id)
    let detail: RemoteQueuedMessageDetail | null = null
    try {
      detail = await engine.fetchQueueMessageText?.(device.id, chat.id, id) ?? null
    } catch {
      // Reported below, as an answer without the text is.
    }
    if (request !== editRequest.current) return
    setLoadingID(null)
    if (detail && !detail.truncated && !detail.notFound && typeof detail.text === 'string' && detail.baseHash) openEdit(id, detail.text, detail.baseHash)
    else setEditError({ id, text: detail?.notFound ? 'queueTextGone' : detail?.truncated ? 'queueTextTooLong' : 'queueTextFailed' })
  }
  const saveEdit = (row: { truncated: boolean }) => {
    if (!editing) return
    if (draft.trim() !== '' && draft !== editing.original) {
      // The message grew on the Mac while its short text was open here: saving would lose the rest.
      if (row.truncated && !editing.baseHash) return setEditError({ id: editing.id, text: 'queueTextChanged' })
      void engine.perform(() => commands.editQueued(base, chat.id, editing.id, draft, editing.baseHash))
    }
    setEditing(null)
    setEditError(null)
  }
  const cancelEdit = () => {
    setEditing(null)
    setEditError(null)
  }

  const isOpen = (row: { queuedID: string | null; claimed: boolean }) => editing !== null && editing.id === row.queuedID && !row.claimed

  return (
    <section className="queue" aria-label={title}>
      <div className="queue-head">
        <span className="queue-title">{title}</span>
        {canResumeQueue(chat) && (
          <button type="button" className="queue-action" disabled={resume.busy} onClick={() => void engine.perform(() => commands.retryQueue(base, chat.id))}>
            <Icon name="play" size={13} />
            {s('resumeQueue')}
          </button>
        )}
        {canSendAll && canPromote && (
          <button type="button" className="queue-action" disabled={blocked} onClick={() => void engine.perform(() => commands.interruptAllQueued(base, chat.id, chat.turn!))}>
            <Icon name="interrupt" size={13} />
            {s('interruptAndSendAll')}
          </button>
        )}
        {canSendAll && !canPromote && canSendNow && (
          <button type="button" className="queue-action" disabled={blocked} onClick={() => void engine.perform(() => commands.sendAllQueuedNow(base, chat.id))}>
            <Icon name="arrowUp" size={13} />
            {s('sendAllQueuedNow')}
          </button>
        )}
      </div>
      {waitReason && <QueueWait engine={engine} state={state} device={device} chat={chat} reason={waitReason} />}
      <ul className={'queue-list' + (rows.some((row) => isOpen(row)) ? ' editing' : '') + (rest.items.length > 0 ? ' all' : '')}>
        {rows.map((row) => {
          const isEditing = isOpen(row)
          const loading = loadingID !== null && loadingID === row.queuedID
          return (
            <li key={row.id} className={'queue-row' + (isEditing ? ' editing' : '')}>
              {isEditing && row.queuedID ? (
                <div className="queue-edit-form">
                  <textarea
                    className="field-input queue-edit-input"
                    rows={editing?.baseHash ? 7 : 2}
                    enterKeyHint="enter"
                    value={draft}
                    onChange={(event) => setDraft(event.target.value)}
                    onKeyDown={(event) => {
                      if (event.key === 'Escape') {
                        event.preventDefault()
                        cancelEdit()
                      } else if (shouldSubmitOnEnter(event)) {
                        event.preventDefault()
                        saveEdit(row)
                      }
                    }}
                    disabled={blocked}
                    aria-label={s('edit')}
                  />
                  <div className="queue-edit-actions">
                    <button type="button" className="button text" onClick={cancelEdit}>{s('cancel')}</button>
                    <button
                      type="button"
                      className="button primary"
                      disabled={blocked || draft.trim() === '' || draft === editing?.original}
                      onClick={() => saveEdit(row)}
                    >
                      {s('save')}
                    </button>
                  </div>
                </div>
              ) : (
                <>
                  <span className="queue-origin" title={row.remote ? s('fromBrowser') : s('fromMac')}>
                    <Icon name={row.remote ? 'phone' : 'desktop'} size={14} label={row.remote ? s('fromBrowser') : s('fromMac')} />
                  </span>
                  {(row.origin === 'coordinator' || row.origin === 'coordinatorAutoReply') && (
                    <span className="tag" title={row.origin === 'coordinatorAutoReply' ? s('coordinatorAutoReply') : s('fromCoordinator')}>
                      {row.origin === 'coordinatorAutoReply' ? s('coordinatorAutoReply') : s('coordinator')}
                    </span>
                  )}
                  <span className="queue-text" title={row.text.trim()}>{row.text.trim()}</span>
                  {row.note ? (
                    <span className="queue-note">{row.note}</span>
                  ) : row.queuedID && !row.claimed && !chat.readOnly ? (
                    <div className="queue-row-actions">
                      {canPromote && (
                        <button
                          type="button"
                          className="queue-action"
                          disabled={blocked}
                          aria-label={s('interruptAndSend')}
                          title={s('interruptAndSend')}
                          onClick={() => void engine.perform(() => commands.interruptQueued(base, chat.id, chat.turn!, row.queuedID!))}
                        >
                          <Icon name="interrupt" size={13} />
                          <span className="chip-label-desktop">{s('interruptAndSend')}</span>
                        </button>
                      )}
                      {!canPromote && canSendNow && (
                        <button
                          type="button"
                          className="queue-action"
                          disabled={blocked}
                          aria-label={s('sendQueuedNow')}
                          title={s('sendQueuedNow')}
                          onClick={() => void engine.perform(() => commands.sendQueuedNow(base, chat.id, row.queuedID!))}
                        >
                          <Icon name="arrowUp" size={13} />
                          <span className="chip-label-desktop">{s('sendQueuedNow')}</span>
                        </button>
                      )}
                      <button
                        type="button"
                        className="icon-button small"
                        disabled={blocked || loading}
                        aria-label={s(loading ? 'queueTextLoading' : 'edit')}
                        title={s(loading ? 'queueTextLoading' : 'edit')}
                        onClick={() => void startEdit({ queuedID: row.queuedID!, text: row.text, truncated: row.truncated })}
                      >
                        {loading ? <span className="spinner small" aria-hidden="true" /> : <Icon name="pencil" size={13} />}
                      </button>
                      <button
                        type="button"
                        className="icon-button small"
                        disabled={blocked}
                        aria-label={s('removeFromQueue')}
                        title={s('removeFromQueue')}
                        onClick={() => void engine.perform(() => commands.removeQueued(base, chat.id, row.queuedID!))}
                      >
                        <Icon name="close" size={13} />
                      </button>
                    </div>
                  ) : null}
                </>
              )}
              {loading && !row.claimed && <div className="status-line" role="status">{s('queueTextLoading')}</div>}
              {editError !== null && editError.id === row.queuedID && <div className="status-line bad" role="alert">{s(editError.text)}</div>}
            </li>
          )
        })}
      </ul>
      {total > rows.length && (engine.fetchQueueList ? (
        <button type="button" className="button text small queue-more" disabled={expanded && rest.state === 'loading'} onClick={() => setExpanded(true)}>
          {expanded && rest.state === 'loading' ? s('loading') : t(`Показать ещё ${total - rows.length}`, `Show all (+${total - rows.length})`)}
        </button>
      ) : <div className="queue-more">{t(`Ещё ${total - rows.length}`, `+${total - rows.length} more`)}</div>)}
      {rest.state === 'failed' && <div className="status-line bad" role="alert">{s('queueLoadFailed')}</div>}
    </section>
  )
}
