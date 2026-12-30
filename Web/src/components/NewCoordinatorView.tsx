import { useContext, useEffect, useRef, useState, type FormEvent } from 'react'
import { s } from '../i18n/strings'
import { commands, coordinatorStartChat, coordinatorStartText, limits, utf8Length, webChatID } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import { agentTitle, findCoordinatorHome } from '../protocol/snapshot'
import type { RemoteChat, RemoteCommand, RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { returnToDraft, useAutosize, useDraft } from './Composer'
import { ChoiceMenu } from './ComposerMenus'
import { DeliveryNotice } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { submitOnEnter } from './keys'
import { cancelOnEscape } from './NewChatForm'
import { PanelContext, Toolbar } from './Toolbar'
import { isCoarsePointer } from './useMediaQuery'

/** The Mac refuses to archive a conversation with open work (`OverviewCoordinator.agentChangeRefusal`). */
export function hasOpenWork(chat: RemoteChat): boolean {
  return chat.running || chat.approvals.length > 0
    || [chat.interactions, chat.handoffs, chat.queue].some((items) => (items?.length ?? 0) > 0)
}

function startText(command: RemoteCommand): string {
  try {
    const input = (JSON.parse(command.text) as { input?: unknown } | null)?.input
    return typeof input === 'string' ? input : ''
  } catch {
    return ''
  }
}

interface Attempt {
  id: string
  text: string
  /** `perform` did not confirm the command; a later delivery check may still find it. */
  lost: boolean
}

/** The start of a new coordinator conversation. It lives in the page, not in `NewCoordinatorView`: on a phone the view leaves
 *  the screen with its tab, and the old chat leaves the snapshot before the new one appears.
 *  `current`: the coordinator chat to replace. `adopts`: also follow a start sent before this page opened. */
export function useCoordinatorStart({ engine, state, device, current, adopts, onCreated }: {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  current: RemoteChat | undefined
  adopts: boolean
  onCreated?: (chatID: string) => void
}) {
  const key = chatKey(device.id, coordinatorStartChat)
  const [text, setText] = useDraft(key)
  const [composing, setComposing] = useState(false)
  const [attempt, setAttempt] = useState<Attempt | null>(null)
  const [picked, setPicked] = useState<string | null>(null)
  const home = findCoordinatorHome(device)
  /** Empty when there is nothing to choose; the command then names no agent. */
  const agents = (home?.coordinatorAgents ?? []).length > 1 ? home!.coordinatorAgents! : []
  const agent = agents.find((value) => value === picked) ?? agents.find((value) => value === home?.coordinatorAgent) ?? agents[0]

  const sent = state.commands.filter((command) => chatKey(command.device, command.chat) === key)
  const command = attempt ? sent.find((value) => value.id === attempt.id) : undefined
  const failed = attempt !== null && (command ? command.status === 'rejected' || command.status === 'uncertain' : attempt.lost)
  const listedID = (commandID: string) => device.snapshot.chats.find((chat) => chat.id === webChatID(commandID))?.id
  // The chat may be listed before its command is reported as done; that start is over.
  const earlier = adopts && !attempt
    ? sent.find((value) => (value.status === 'pending' || value.status === 'claimed') && !listedID(value.id)) : undefined
  useEffect(() => {
    if (earlier) setAttempt({ id: earlier.id, text: startText(earlier), lost: false })
  }, [earlier])
  // The page closed before the chat appeared, so the sent text is still in the field.
  useEffect(() => {
    if (adopts && text && sent.some((value) => value.status === 'submitted' && startText(value) === text)) setText('')
  }, [])

  const created = attempt ? listedID(attempt.id) : undefined
  useEffect(() => {
    if (!attempt || !created) return
    // The Mac made the chat but did not confirm the message: the text goes on in the new chat.
    if (failed) returnToDraft(chatKey(device.id, created), attempt.text)
    setText('')
    setAttempt(null)
    setComposing(false)
    setPicked(null)
    if (composing) onCreated?.(created)
  }, [created])

  const online = state.macs.has(device.id.toLowerCase())
  const busy = current !== undefined && hasOpenWork(current)
  const tooLong = utf8Length(coordinatorStartText(text, current?.id, agent)) > limits.controlBytes
  const starting = attempt !== null && !failed
  const canSend = home !== undefined && online && !busy && !tooLong && !starting && !engine.isBlocked(key) && text.trim() !== ''
  const send = async () => {
    // `isBlocked` reads the engine itself, so a second tap before the next render sends nothing.
    if (!canSend || engine.isBlocked(key)) return
    let id = ''
    uiActions.record({ element: UIElementID.overviewCoordinatorNew, action: 'submit', category: 'navigation', project: home.id, chat: current?.id })
    const result = await engine.perform((owner) => {
      const value = commands.startCoordinator({ owner, device: device.id, project: home.id }, text, current?.id, agent)
      id = value.id
      setAttempt({ id, text, lost: false })
      return value
    })
    if (!result) setAttempt((value) => (value?.id === id ? { ...value, lost: true } : value))
  }
  return {
    agents, agent, setAgent: setPicked,
    key, text, setText, composing, attempt, failed, starting, online, busy, tooLong, canSend, send,
    open: () => setComposing(true),
    /** Closes the view; a start that is on its way goes on. */
    cancel: () => {
      setComposing(false)
      if (failed) setAttempt(null)
    },
  }
}

/** A new conversation with the Overview coordinator: a greeting and a message field. The chat appears with the first message. */
export function NewCoordinatorView({ engine, state, start, existingChat }: {
  engine: EngineLike
  state: EngineState
  start: ReturnType<typeof useCoordinatorStart>
  /** The conversation that the new one replaces. */
  existingChat?: RemoteChat
}) {
  const panel = useContext(PanelContext)
  const field = useRef<HTMLTextAreaElement>(null)
  useAutosize(field, start.text)
  const cancel = start.composing && existingChat ? start.cancel : undefined
  const submit = (event: FormEvent) => {
    event.preventDefault()
    void start.send()
  }
  return (
    <section className="chat">
      <Toolbar title={s(existingChat ? 'newConversation' : 'coordinator')}>
        {cancel && <button type="button" className="button text" onClick={cancel}>{s('cancel')}</button>}
      </Toolbar>
      {start.starting ? (
        <div className="transcript-wrap">
          <div className="transcript">
            <div className="column">
              <article className="message user">
                <h3 className="sr-only">{s('you')}</h3>
                <div className="bubble">{start.attempt?.text}</div>
              </article>
              <div className="working-row" role="status"><span className="pulse-dot" aria-hidden="true" /><span className="working-text">{s('chatStarting')}</span></div>
            </div>
          </div>
        </div>
      ) : <EmptyState icon="sparkle" title={s('coordinatorStartHeadline')} text={s(existingChat ? 'coordinatorReplaceHint' : 'coordinatorStartHint')} />}
      <form className="dock" onSubmit={submit} onKeyDown={cancel && cancelOnEscape(cancel)}>
        {start.failed && <div className="composer-note bad" role="alert">{s('coordinatorStartFailed')}</div>}
        <DeliveryNotice engine={engine} state={state} keyValue={start.key} />
        {!start.online && <div className="composer-note" role="status">{s(start.starting ? 'macOffline' : 'coordinatorStartOffline')}</div>}
        {!start.starting && (
          <>
            {start.busy && <div className="composer-note" role="status">{s('coordinatorHasOpenWork')}</div>}
            {start.tooLong && <div className="composer-note bad" role="alert">{s('coordinatorStartTooLong')}</div>}
            <div className="composer">
              <textarea ref={field} className="composer-input" rows={1} enterKeyHint="enter" value={start.text}
                placeholder={s('askCoordinator')} aria-label={s('firstMessage')}
                onChange={(event) => start.setText(event.target.value)} onKeyDown={submitOnEnter}
                // Only after the user's click: the panel beside Overview must not take the focus by itself.
                autoFocus={start.composing && panel?.keepsFocus !== true && !isCoarsePointer()} />
              <div className="composer-bar">
                {start.agent && (
                  <div className="composer-chips">
                    <ChoiceMenu label={s('coordinatorAgent')} options={start.agents.map((id) => ({ id, label: agentTitle({ agent: id }) }))} value={start.agent} onChange={start.setAgent} />
                  </div>
                )}
                <span className="composer-spacer" />
                <div className="composer-actions">
                  <button type="submit" className="round-button" disabled={!start.canSend} aria-label={s('send')} title={s('send')}>
                    <Icon name="arrowUp" size={15} />
                  </button>
                </div>
              </div>
            </div>
          </>
        )}
      </form>
    </section>
  )
}

/** Opens `NewCoordinatorView` for the coordinator chat on screen. */
export function NewConversationButton({ chat, onClick }: { chat: RemoteChat; onClick: () => void }) {
  const busy = hasOpenWork(chat)
  return (
    <button type="button" className="icon-button" disabled={busy} onClick={onClick} aria-label={s('newConversation')} title={s(busy ? 'coordinatorHasOpenWork' : 'newConversation')}>
      <Icon name="compose" size={16} />
    </button>
  )
}
