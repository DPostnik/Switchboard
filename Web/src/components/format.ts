import { locale, t } from '../i18n'
import { s } from '../i18n/strings'
import { isAttentionControlText, isChatStateControlText, isCrossReviewDismissControlText, isHandoffDismissText, isHandoffLaunchText, isProgressRefreshControlText } from '../protocol/commands'
import type { RemoteCommand } from '../protocol/types'

export function formatElapsed(seconds: number): string {
  if (seconds >= 3600) {
    const hours = Math.floor(seconds / 3600)
    const minutes = Math.floor((seconds % 3600) / 60)
    return t(`${hours} ч ${minutes} мин`, `${hours}h ${minutes}m`)
  }
  if (seconds >= 60) return t(`${Math.floor(seconds / 60)} мин ${seconds % 60} с`, `${Math.floor(seconds / 60)}m ${seconds % 60}s`)
  return t(`${seconds} с`, `${seconds}s`)
}

export function formatDate(date: Date): string {
  return date.toLocaleDateString(locale(), { day: 'numeric', month: 'short' })
}

export function formatDateTime(date: Date): string {
  return date.toLocaleString(locale(), { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' })
}

/** Clock time ("14:35") when on the same local calendar day as `now`, otherwise short date + time ("Dec 28, 14:35"). */
export function formatClockTime(iso: string | Date | null | undefined, now = Date.now()): string | null {
  if (!iso) return null
  const date = iso instanceof Date ? iso : new Date(iso)
  const ms = date.getTime()
  if (!Number.isFinite(ms)) return null
  const ref = new Date(now)
  const sameDay = date.getFullYear() === ref.getFullYear()
    && date.getMonth() === ref.getMonth()
    && date.getDate() === ref.getDate()
  if (sameDay) return date.toLocaleTimeString(locale(), { hour: '2-digit', minute: '2-digit' })
  return formatDateTime(date)
}

/** Full date and time (with seconds) for tooltips. */
export function formatFullDateTime(iso: string | Date | null | undefined): string | null {
  if (!iso) return null
  const date = iso instanceof Date ? iso : new Date(iso)
  if (!Number.isFinite(date.getTime())) return null
  return date.toLocaleString(locale(), { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit', second: '2-digit' })
}

/** Finished response duration label matching macOS `ResponseTiming.label`. */
export function formatWorked(seconds: number): string {
  const duration = formatElapsed(Math.max(0, Math.floor(seconds)))
  return t(`Работал ${duration}`, `Worked for ${duration}`)
}

/** "5 min ago", "yesterday", or a date. */
export function formatRelative(iso: string | null | undefined, now = Date.now()): string | null {
  if (!iso) return null
  const value = Date.parse(iso)
  if (!Number.isFinite(value)) return null
  const seconds = Math.max(0, Math.round((now - value) / 1000))
  if (seconds < 45) return t('только что', 'just now')
  const minutes = Math.round(seconds / 60)
  if (minutes < 60) return t(`${minutes} мин назад`, `${minutes} min ago`)
  const hours = Math.round(minutes / 60)
  if (hours < 24) return t(`${hours} ч назад`, `${hours} h ago`)
  return formatDateTime(new Date(value))
}

export function commandStatusText(command: Pick<RemoteCommand, 'status' | 'kind'> & { text?: string }): string {
  if (command.status === 'submitted') {
    switch (command.kind) {
      case 'queue': return isAttentionControlText(command.text)
        ? s('statusAttentionResolved')
        : isProgressRefreshControlText(command.text)
          ? s('statusProgressRefreshed')
          : isCrossReviewDismissControlText(command.text)
            ? s('statusCrossReviewDismissed')
            : isHandoffLaunchText(command.text)
              ? s('statusHandoffLaunched')
              : isHandoffDismissText(command.text)
                ? s('statusHandoffDismissed')
            : isChatStateControlText(command.text) ? s('statusConfigured') : s('statusQueued')
      case 'interrupt': return s('statusInterrupted')
      case 'answer': return s('statusAnswered')
      case 'configure': return s('statusConfigured')
      case 'restore': return s('statusRestored')
      case 'create':
      case 'search': return s('statusCreated')
      case 'control': return s('statusRunStarted')
    }
  }
  switch (command.status) {
    case 'pending': return s('statusPending')
    case 'claimed': return s('statusClaimed')
    case 'submitted': return s('statusSubmitted')
    case 'stop_requested': return s('statusStopRequested')
    case 'rejected': return s('statusRejected')
    default: return s('statusUncertain')
  }
}

export function statusTone(status: string): 'ok' | 'wait' | 'bad' {
  if (status === 'submitted' || status === 'stop_requested') return 'ok'
  if (status === 'pending' || status === 'claimed') return 'wait'
  return 'bad'
}
