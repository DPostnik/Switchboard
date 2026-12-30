import { useRef, useState, type ReactNode } from 'react'
import { language, t, tx } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { allowChatDecision, allowTurnDecision, commands, isValidAnswers, limitResumePrefix, projectSettingsDecision, queueClearChatPrefix, queueRetryChatPrefix, validateAnswers } from '../protocol/commands'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { isActivePlan } from '../protocol/overview'
import { chatKey } from '../protocol/receipts'
import { deliveryPhase, waitsInQueue } from '../protocol/outgoing'
import { displayPastedTexts } from '../protocol/pastedText'
import type { LimitResumeChoice, QueueWaitReasonCode, RemoteApproval, RemoteChat, RemoteDevice, RemoteInteraction, RemoteLimitResume, RemoteQuestion, RemoteQueuedMessageDetail } from '../protocol/types'
import { describeError } from '../sync/errors'
import type { EngineState } from '../sync/engine'
import type { EngineLike } from './engineLike'
import { commandStatusText, formatClockTime, statusTone } from './format'
import { HandoffCard, useOpenLaunchedChat } from './HandoffCard'
import { HandoffPlanCard } from './HandoffPlanCard'
import { ChatWorkBar } from './ChatWorkBar'
import { ControlNotice, useControlCommand } from './ControlNotice'
import { Icon } from './Icon'
import { shouldSubmitOnEnter } from './keys'
import { approvalCommand, chatOutgoing, deliveryText, handoffCommand, latestOwnCommand, unlistedQueueCommands } from './selectors'

/** The chat's worktree folder is gone: nothing may be sent to it. */
export function isWorktreeMissing(chat: RemoteChat): boolean {
  return chat.worktreeMissing === true || chat.queueWaitReasonCode === 'worktreeMissing'
}

/** Everything under a chat's transcript, in the composer's column: delivery notice, the request waiting for an answer
 *  (approval, then question, then handoff), the active handoff plan, the desktop queue, then the composer. The working row sits at the end of the transcript. */
export function Dock({ engine, state, device, chat, onOpen, children }: { engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat; onOpen?: (chatID: string) => void; children: ReactNode }) {
  // The launched card leaves the chat before the new chat is on the list, so the dock waits for it.
  const onLaunch = useOpenLaunchedChat(device, onOpen)
  const key = chatKey(device.id, chat.id)
  const pending = (id: string) => approvalCommand(state, device.id, chat.id, id)
  // The first request without an accepted reply; once all have one, the first, so its status stays visible.
  const approval = chat.approvals.find((value) => (pending(value.id)?.status ?? 'rejected') === 'rejected') ?? chat.approvals[0]
  const interactions = chat.interactions ?? []
  const interaction = interactions.find((value) => (pending(value.id)?.status ?? 'rejected') === 'rejected') ?? interactions[0]
  const handoffs = chat.handoffs ?? []
  const handoff = handoffs.find((value) => (handoffCommand(state, device.id, chat.id, value.id)?.status ?? 'rejected') === 'rejected') ?? handoffs[0]
  return (
    <div className="dock">
      <DeliveryNotice engine={engine} state={state} keyValue={key} onMessage />
      {approval ? (
        <ApprovalCard key={approval.id} engine={engine} state={state} device={device} chat={chat} approval={approval}
          position={chat.approvals.indexOf(approval) + 1} total={chat.approvals.length} />
      ) : interaction ? (
        <QuestionCard key={interaction.id} engine={engine} state={state} device={device} chat={chat} interaction={interaction}
          position={interactions.indexOf(interaction) + 1} total={interactions.length} />
      ) : handoff ? (
        <HandoffCard key={handoff.id} engine={engine} state={state} device={device} chat={chat} proposal={handoff}
          plan={chat.handoffPlan?.id.toLowerCase() === handoff.planID?.toLowerCase() ? chat.handoffPlan ?? undefined : undefined}
          position={handoffs.indexOf(handoff) + 1} total={handoffs.length} onOpen={onOpen} onLaunch={onLaunch} />
      ) : null}
      {/* An ended plan waits behind the button of the toolbar instead of taking space here. */}
      {chat.handoffPlan && isActivePlan(chat.handoffPlan) && (
        <HandoffPlanCard engine={engine} device={device} chat={chat} plan={chat.handoffPlan} onOpen={onOpen}
          locked={engine.isBlocked(key)} sentCommands={state.commands} lang={language()} />
      )}
      <ChatWorkBar engine={engine} state={state} device={device} chat={chat} />
      {chat.limitResume && !chat.running && !chat.readOnly && <LimitResumeBar key={chat.id} engine={engine} device={device} chat={chat} resume={chat.limitResume} />}
      <QueueList engine={engine} state={state} device={device} chat={chat} />
      {children}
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

function Counter({ position, total }: { position: number; total: number }) {
  if (total <= 1) return null
  return <span className="card-counter">{t(`${position} из ${total}`, `${position} of ${total}`)}</span>
}

function CollapseButton({ onClick }: { onClick: () => void }) {
  return (
    <button type="button" className="button collapse-button" aria-expanded onClick={onClick}>
      {s('collapse')}
      <Icon name="chevronRight" size={12} className="chevron-down" />
    </button>
  )
}

/** A collapsed request: one row, so the transcript above can be read before answering. */
function CollapsedCard({ title, detail, position, total, onExpand }: { title: string; detail: string; position: number; total: number; onExpand: () => void }) {
  return (
    <div className="dock-pill attention" role="group" aria-label={title}>
      <span className="dock-pill-icon"><Icon name="diamond" size={16} /></span>
      <div className="dock-pill-text">
        <strong className="ellipsis">{title}</strong>
        <div className="dock-pill-meta">
          <span className="ellipsis">{detail}</span>
          <Counter position={position} total={total} />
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

function ApprovalCard({ engine, state, device, chat, approval, position, total }: { engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat; approval: RemoteApproval; position: number; total: number }) {
  const [collapsed, setCollapsed] = useState(false)
  const response = approvalCommand(state, device.id, chat.id, approval.id)
  const locked = engine.isBlocked(chatKey(device.id, chat.id)) || (response !== undefined && response.status !== 'rejected')
  const base = { owner: engine.owner, device: device.id, project: chat.project }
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
    return <CollapsedCard title={s('approvalRequired')} detail={response ? commandStatusText(response) : firstLine(approval.details)}
      position={position} total={total} onExpand={() => setCollapsed(false)} />
  }
  return (
    <div className="action-card approval-card" role="group" aria-label={s('approvalRequired')}>
      <div className="action-head">
        <Icon name="diamond" size={17} className="action-icon" />
        <strong className="action-title">{s('approvalRequired')}</strong>
        <Counter position={position} total={total} />
        <CollapseButton onClick={() => setCollapsed(true)} />
      </div>
      <pre className="action-details">{approval.details}</pre>
      {!approval.canAllow && <div className="action-note">{s('cannotAllowHere')}</div>}
      <div className="approval-buttons">
        <div className="approval-row main">
          {approval.canAllow && (
            <button type="button" className="button primary" disabled={locked} onClick={() => reply('allow', approval.projectSettings ? projectSettingsDecision : '')}>
              {approval.projectSettings ? s('applySettings') : s('allowOnce')}
            </button>
          )}
          <button type="button" className="button" disabled={locked} onClick={() => reply('deny')}>{s('decline')}</button>
        </div>
        {approval.canAllow && !approval.projectSettings && (approval.canAllowChat || approval.canAllowTurn) && (
          <div className="approval-row">
            {approval.canAllowChat && (
              <button type="button" className="button" disabled={locked} onClick={() => reply('allow', allowChatDecision)}>{s('allowChat')}</button>
            )}
            {approval.canAllowTurn && (
              <button type="button" className="button" disabled={locked} onClick={() => reply('allow', allowTurnDecision)}>{s('allowTurn')}</button>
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
function QuestionCard({ engine, state, device, chat, interaction, position, total }: { engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat; interaction: RemoteInteraction; position: number; total: number }) {
  const [collapsed, setCollapsed] = useState(false)
  const [chosen, setChosen] = useState<Record<string, string>>({})
  const [other, setOther] = useState<Record<string, string>>({})
  const [typing, setTyping] = useState<Set<string>>(new Set())
  const [localError, setLocalError] = useState<string | null>(null)
  const response = approvalCommand(state, device.id, chat.id, interaction.id)
  const locked = engine.isBlocked(chatKey(device.id, chat.id)) || (response !== undefined && response.status !== 'rejected')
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
    void engine.perform(() => commands.answer(base, chat.id, interaction.id, answers))
  }
  const decline = () => {
    uiActions.record({ element: UIElementID.questionDismiss, action: 'dismiss', category: 'approval', friction: 'card_dismissed', project: chat.project, chat: chat.id, target: interaction.id })
    void engine.perform(() => commands.deny(base, chat.id, interaction.id, chat.turn))
  }
  const macOnly = interaction.canAnswer ? null : s(macOnlyText[interaction.macOnly ?? ''] ?? 'answerOnMac')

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
      detail={response ? commandStatusText(response) : firstLine(interaction.message || interaction.questions[0]?.text || '')}
      position={position} total={total} onExpand={() => setCollapsed(false)} />
  }
  return (
    <div className="action-card" role="group" aria-label={isQuestions ? s('question') : s('toolRequest')}>
      <div className="action-head">
        <Icon name="diamond" size={17} className="action-icon" />
        <strong className="action-title">{isQuestions ? s('question') : s('toolRequest')}</strong>
        <Counter position={position} total={total} />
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
      {macOnly && <div className="action-note">{macOnly}</div>}
      {(interaction.canAnswer || interaction.canDecline) && (
        <div className="action-buttons">
          {interaction.canDecline && <button type="button" className="button" disabled={locked} onClick={decline}>{s('decline')}</button>}
          {interaction.canAnswer && <button type="button" className="button primary" disabled={locked || !valid} onClick={send}>{s('sendAnswer')}</button>}
        </div>
      )}
      {localError && <div className="status-line bad" role="alert">{localError}</div>}
      {response && <div className={'status-line ' + statusTone(response.status)} role="status">{commandStatusText(response)}</div>}
    </div>
  )
}

const queueWaitText: Record<QueueWaitReasonCode, StringKey> = {
  worktreeMissing: 'worktreeMissingHint', codingWorkerHoldsChat: 'queueWaitCodingWorker', chatUnavailable: 'queueWaitChatUnavailable',
  isChangingChat: 'queueWaitChangingChat', chatNotAcceptingMessages: 'queueWaitNotAccepting', queuePaused: 'queueWaitPaused',
  missingProject: 'queueWaitMissingProject', agentConnecting: 'queueWaitAgentConnecting', agentOffline: 'queueWaitAgentOffline',
  authRequired: 'queueWaitAuthRequired', queueWaiting: 'queueWaitWaiting',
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
function QueueList({ engine, state, device, chat }: { engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat }) {
  /** The open editor: the full text it started from and, for a truncated row, the version the Mac must still have. */
  const [editing, setEditing] = useState<{ id: string; original: string; baseHash: string | null } | null>(null)
  const [draft, setDraft] = useState('')
  const [loadingID, setLoadingID] = useState<string | null>(null)
  const [editError, setEditError] = useState<{ id: string; text: StringKey } | null>(null)
  /** Counts Edit clicks, so a late reply never opens an editor the user has left. */
  const editRequest = useRef(0)
  const queued = chat.queue ?? []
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
      <ul className={'queue-list' + (rows.some((row) => isOpen(row)) ? ' editing' : '')}>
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
      {total > rows.length && <div className="queue-more">{t(`Ещё ${total - rows.length}`, `+${total - rows.length} more`)}</div>}
    </section>
  )
}
