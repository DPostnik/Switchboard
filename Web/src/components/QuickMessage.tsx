import { useRef, useState } from 'react'
import { s } from '../i18n/strings'
import { commands, limits, utf8Length } from '../protocol/commands'
import { deliveryPhase } from '../protocol/outgoing'
import { chatKey } from '../protocol/receipts'
import type { RemoteChat, RemoteCommand, RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { useAutosize } from './Composer'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { shouldSubmitOnEnter } from './keys'
import { chatOutgoing } from './selectors'

/** Whether a plain message can go to the chat now: a running chat takes it only through its queue. */
export function acceptsMessage(chat: RemoteChat): boolean {
  return chat.readOnly !== true && (!chat.running || chat.canQueue === true)
}

/** One text field that sends a message to `chat` without opening it. */
export function QuickMessage({ engine, state, device, chat, placeholder, compose = (text) => text, onSent, onOpen }: {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  chat: RemoteChat
  placeholder: string
  /** Adds the context the chat needs to understand the text. */
  compose?: (text: string) => string
  onSent?: () => void
  onOpen: (chatID: string) => void
}) {
  const [text, setText] = useState('')
  const [result, setResult] = useState<'sent' | 'failed' | null>(null)
  const field = useRef<HTMLTextAreaElement>(null)
  useAutosize(field, text, 120)
  const key = chatKey(device.id, chat.id)
  const accepts = acceptsMessage(chat)
  const blocked = engine.isBlocked(key)
  const body = compose(text)
  const ready = accepts && !blocked && text.trim() !== '' && utf8Length(body) <= limits.textBytes

  const send = async () => {
    if (!ready) return
    setResult(null)
    // As in the composer: the queue keeps the order while an earlier message is on its way.
    const queues = chat.canQueue === true && (chat.running
      || chatOutgoing(state, key).some((item) => ['pending', 'claimed', 'submitted'].includes(deliveryPhase(item, state))))
    let built: RemoteCommand | undefined
    const command = await engine.perform((owner) => {
      const base = { owner, device: device.id, project: chat.project }
      built = queues ? commands.queue(base, chat.id, body) : commands.send(base, chat.id, body, chat.turn)
      return built
    })
    // A tracked message is retried from its chat; keeping the text here would invite a duplicate.
    if (command || engine.getState().outgoing.some((item) => item.command.id === built?.id)) setText('')
    setResult(command ? 'sent' : 'failed')
    if (command) onSent?.()
  }

  return (
    <div className="quick-message">
      <div className="quick-message-row">
        <textarea ref={field} className="field-input" rows={1} value={text} placeholder={placeholder} aria-label={placeholder} disabled={!accepts || blocked}
          onChange={(event) => { setText(event.target.value); setResult(null) }}
          onKeyDown={(event) => {
            if (!shouldSubmitOnEnter(event.nativeEvent)) return
            event.preventDefault()
            void send()
          }} />
        <button type="button" className="round-button" disabled={!ready} onClick={() => void send()} aria-label={s('send')} title={s('send')}>
          <Icon name="arrowUp" size={15} />
        </button>
      </div>
      {!accepts && <div className="quick-message-note">{s('quickMessageBusy')}</div>}
      {result && (
        <div className={'quick-message-note' + (result === 'failed' ? ' error' : '')} role="status">
          <span>{s(result === 'sent' ? 'quickMessageSent' : 'quickMessageFailed')}</span>
          <button type="button" className="button text" onClick={() => onOpen(chat.id)}>{s('openChat')}</button>
        </div>
      )}
    </div>
  )
}
