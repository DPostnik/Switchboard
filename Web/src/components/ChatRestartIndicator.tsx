import { s, type StringKey } from '../i18n/strings'
import type { MacRestart } from '../protocol/realtime'
import type { RemoteChat } from '../protocol/types'
import { formatClockTime, formatFullDateTime } from './format'
import { Icon } from './Icon'

export function waitsForRestart(chat: RemoteChat): boolean {
  return chat.restartWaiting === true || chat.state?.reason === 'restart'
}

/** What an app restart means for this chat: it is under way, it is expected, or it interrupted the chat's work. */
export function ChatRestartIndicator({ chat, restart }: { chat: RemoteChat; restart: MacRestart | null }) {
  if (restart === 'restarting') {
    const detail: StringKey = waitsForRestart(chat) ? 'chatRestartContinues' : chat.running ? 'chatRestartPaused' : 'chatRestartReconnect'
    return (
      <div className="chat-restart-indicator" role="status">
        <span className="spinner small" aria-hidden="true" />
        <span className="chat-restart-text">{s('appRestarting')} {s(detail)}</span>
      </div>
    )
  }
  const waits = waitsForRestart(chat)
  if (waits || restart === 'pending') {
    return (
      <div className="chat-restart-indicator" role="status">
        <Icon name="refresh" size={14} />
        <span className="chat-restart-text">{s(waits ? 'waitingForRestart' : 'appRestartPending')}</span>
      </div>
    )
  }
  if (!chat.restartInterruptedAt || chat.running) return null
  const time = formatClockTime(chat.restartInterruptedAt)
  return (
    <div className="chat-restart-indicator interrupted" role="status">
      <Icon name="warning" size={14} />
      <span className="chat-restart-text">
        {s('chatRestartInterrupted')}
        {time && <> · <time dateTime={chat.restartInterruptedAt} title={formatFullDateTime(chat.restartInterruptedAt) ?? undefined}>{time}</time></>}
      </span>
    </div>
  )
}
