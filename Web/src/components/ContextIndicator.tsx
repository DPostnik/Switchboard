import { useId, useRef, useState } from 'react'
import { locale, t } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteChat, RemoteChatContext, RemoteCompactionMarker } from '../protocol/types'
import { MenuPortal, blurActiveInputOnTouch, usePopoverDismiss } from './ComposerMenus'
import { formatClockTime } from './format'
import { Icon } from './Icon'
import { isCoarsePointer } from './useMediaQuery'
import { useNow } from './useNow'

/** Exact token count grouped by thousands with a no-break space in both languages, as on the Mac. */
export function formatTokens(value: number): string {
  return String(value).replace(/\B(?=(\d{3})+$)/g, '\u00a0')
}

/** Short token count of `ContextCompaction.tokens`: 950, 9.5k, 120k, 1.2M (decimal comma in Russian). */
export function shortTokens(value: number): string {
  const short = (scaled: number, unit: string) =>
    scaled.toLocaleString(locale(), { maximumFractionDigits: scaled < 9.95 ? 1 : 0, useGrouping: false }) + unit
  if (value < 1_000) return String(value)
  return value < 999_500 ? short(value / 1_000, 'k') : short(value / 1_000_000, 'M')
}

export interface PromptCache {
  state: 'warm' | 'expiring' | 'cold'
  /** Seconds left; 0 when cold. */
  remaining: number
  ttl: number
}

/** Mirrors `UsageSnapshot.cacheState`; null until a request with a known cache lifetime. */
export function promptCache(context: Pick<RemoteChatContext, 'lastRequestAt' | 'cacheTTL'>, now: number): PromptCache | null {
  const ttl = context.cacheTTL ?? 0
  const requested = Date.parse(context.lastRequestAt ?? '')
  if (!(ttl > 0) || !Number.isFinite(requested)) return null
  // The page's clock ticks every 30 seconds, so a new request can be ahead of it.
  const remaining = ttl - Math.max(0, now - requested) / 1000
  if (remaining <= 0) return { state: 'cold', remaining: 0, ttl }
  return { state: remaining <= Math.min(300, ttl / 5) ? 'expiring' : 'warm', remaining, ttl }
}

const minutesLeft = (cache: PromptCache) => Math.max(1, Math.ceil(cache.remaining / 60))

function cacheSummary(cache: PromptCache): string {
  if (cache.state === 'cold') return s('promptCacheExpired')
  const minutes = minutesLeft(cache)
  return t(`Кэш: ${minutes} мин`, `Cache: ${minutes} min`)
}

function cacheRemaining(cache: PromptCache): string {
  if (cache.state === 'cold') return s('promptCacheCold')
  const minutes = minutesLeft(cache)
  const total = Math.max(minutes, Math.round(cache.ttl / 60))
  return t(`${minutes} из ${total} мин`, `${minutes} of ${total} min`)
}

/** Quiet context line below the composer with its details; nothing until the Mac reports token counts. */
export function ContextBar({ chat, compactBlocked, onCompact }: {
  chat: RemoteChat
  /** A compaction command of this chat is on its way or its outcome is unknown. */
  compactBlocked: boolean
  onCompact: () => void
}) {
  const context = chat.context
  const [open, setOpen] = useState(false)
  const root = useRef<HTMLDivElement>(null)
  const popover = useRef<HTMLDivElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const popoverID = useId()
  const close = () => setOpen(false)
  usePopoverDismiss(open, root, popover, trigger, close)
  const now = useNow(30_000, Boolean(context?.lastRequestAt && context.cacheTTL))
  if (!context) return null

  const { percent, last } = context
  const high = context.high === true
  const cache = promptCache(context, now)
  const cacheWarns = cache !== null && cache.state !== 'warm'
  const canCompact = context.canCompact === true
  const compactDisabled = chat.running || compactBlocked || chat.compactions?.some((marker) => marker.inProgress) === true
  const label = percent != null ? `${s('context')} ${percent}%` : last != null ? `${s('context')} ${formatTokens(last)}` : s('context')
  const summary = cache ? `${label} · ${cacheSummary(cache)}` : label
  const updated = formatClockTime(context.measuredAt)
  const row = (name: string, value: number | null | undefined, indented = false) => (
    <div className={'context-row' + (indented ? ' indented' : '')}>
      <dt>{name}</dt>
      <dd>{value != null ? formatTokens(value) : '—'}</dd>
    </div>
  )

  return (
    <div className="context-bar" ref={root}>
      {high && <span className="context-warn"><Icon name="warning" size={12} />{s('autoCompactSoon')}</span>}
      {context.suggestCompact === true && canCompact && (
        <button type="button" className={'context-compact-btn' + (high ? ' high' : '')} disabled={compactDisabled} onClick={onCompact}
          aria-label={s('compactContext')} title={s('compactContext')}>{s('compact')}</button>
      )}
      <button
        ref={trigger}
        type="button"
        className={'context-chip' + (high ? ' high' : '') + (open ? ' open' : '')}
        onClick={() => {
          blurActiveInputOnTouch()
          setOpen((shown) => !shown)
        }}
        aria-haspopup="dialog"
        aria-expanded={open}
        aria-controls={open ? popoverID : undefined}
        aria-label={summary}
        title={cacheWarns ? `${summary}\n\n${s('promptCacheHelp')}` : summary}
      >
        {label}
        {cacheWarns && <span className="context-dot" aria-hidden="true" />}
      </button>
      <MenuPortal open={open} trigger={trigger} popoverRef={popover} className="context-popover" id={popoverID} role="dialog" label={s('contextTitle')} width={330} onClose={close}>
        <div className="context-head">
          <strong className="context-title">{s('contextTitle')}</strong>
          {percent != null && <strong className={'context-percent' + (high ? ' high' : '')}>{percent}%</strong>}
        </div>
        {percent != null && <progress className={'context-progress' + (high ? ' high' : '')} max={100} value={percent} aria-label={s('contextInUse')} />}
        {(context.suggestCompact === true || high) && (
          <div className="context-callout">
            <Icon name="warning" size={13} />
            <span><strong>{s('autoCompactSoon')}.</strong> {s('autoCompactHint')}</span>
          </div>
        )}
        <dl className="context-grid">
          {row(s('contextInUse'), last)}
          {row(s('contextWindow'), context.window)}
        </dl>
        <div className="context-section">{s('contextConversation')}</div>
        <dl className="context-grid">
          {row(s('contextInput'), context.input)}
          {row(context.cachedPercent != null ? `${s('contextCached')} · ${context.cachedPercent}%` : s('contextCached'), context.cached, true)}
          {row(s('contextOutput'), context.output)}
        </dl>
        {cache && (
          <>
            <div className="context-section">{s('promptCache')}</div>
            <dl className="context-grid">
              <div className="context-row">
                <dt>{s('promptCacheLeft')}</dt>
                <dd className={cacheWarns ? 'high' : undefined}>{cacheRemaining(cache)}</dd>
              </div>
            </dl>
          </>
        )}
        {updated && <p className="context-note">{t(`Обновлено в ${updated}`, `Updated at ${updated}`)}</p>}
        {canCompact && (
          <button type="button" className="button wide" disabled={compactDisabled} onClick={() => {
            close()
            onCompact()
            if (!isCoarsePointer()) trigger.current?.focus()
          }}>{s('compactContext')}</button>
        )}
        <p className="context-note">{s('contextFootnote')}</p>
      </MenuPortal>
    </div>
  )
}

/** Chats whose nudge was closed; it stays closed until the page reloads, as on the Mac until the app restarts. */
const dismissedNudges = new Set<string>()

/** Advice above the composer to start the next task in a new chat, when the Mac asks for it. */
export function HighContextNudge({ chatKey, chat, onNewChat }: { chatKey: string; chat: RemoteChat; onNewChat?: (project: string) => void }) {
  const [dismissed, setDismissed] = useState(() => dismissedNudges.has(chatKey))
  const tokens = chat.context?.nudgeTokensText
  if (chat.context?.nudgeNewChat !== true || !tokens || dismissed) return null
  return (
    <div className="high-context-nudge" role="status">
      <Icon name="warning" size={14} />
      <span className="high-context-nudge-text">
        {t(`Контекст ${tokens} токенов — следующую задачу лучше начать в новом чате.`, `Context is at ${tokens} tokens — start the next task in a new chat.`)}
      </span>
      {onNewChat && <button type="button" className="button small" onClick={() => onNewChat(chat.project)}>{s('newChat')}</button>}
      <button type="button" className="icon-button small" aria-label={s('dismiss')} title={s('dismiss')} onClick={() => {
        dismissedNudges.add(chatKey)
        setDismissed(true)
      }}>
        <Icon name="close" size={12} />
      </button>
    </div>
  )
}

function triggerName(trigger: string | null | undefined): string | null {
  return trigger === 'auto' ? s('compactedAutomatically') : trigger === 'manual' ? s('compactedManually') : null
}

/** "Context compacted: 120k → 30k · automatic", worded as `ContextCompaction.caption`. */
export function compactionCaption({ before, after, trigger, inProgress }: RemoteCompactionMarker): string {
  if (inProgress) return s('compactingContext')
  let text = s('contextCompacted')
  if (before != null && after != null) text += `: ${shortTokens(before)} → ${shortTokens(after)}`
  else if (before != null) text += t(` · было ${shortTokens(before)}`, ` · was ${shortTokens(before)}`)
  const name = triggerName(trigger)
  return name ? `${text} · ${name}` : text
}

/** Exact numbers behind the caption, one per line; undefined when nothing is known. */
export function compactionDetail({ before, after, trigger }: RemoteCompactionMarker): string | undefined {
  const lines: string[] = []
  if (before != null) lines.push(t(`Токенов до сжатия: ${formatTokens(before)}`, `Tokens before: ${formatTokens(before)}`))
  if (after != null) lines.push(t(`Токенов после: ${formatTokens(after)}`, `Tokens after: ${formatTokens(after)}`))
  const name = triggerName(trigger)
  if (name) lines.push(t(`Запуск: ${name}`, `Trigger: ${name}`))
  return lines.length ? lines.join('\n') : undefined
}

export function CompactionDivider({ marker }: { marker: RemoteCompactionMarker }) {
  return (
    <div className="compaction-divider" title={compactionDetail(marker)}>
      <span>{compactionCaption(marker)}</span>
    </div>
  )
}

/** Places compactions in the shown messages: `leading` before the first one, `after` by message ID. A marker whose message
 *  is not shown is left out; one without a message needs the `complete` list, because it stands before the first message. */
export function compactionsByMessage(markers: readonly RemoteCompactionMarker[] | null | undefined, messageIDs: readonly string[], complete: boolean): {
  leading: RemoteCompactionMarker[]
  after: Map<string, RemoteCompactionMarker[]>
} {
  const shown = new Set(messageIDs)
  const leading: RemoteCompactionMarker[] = []
  const after = new Map<string, RemoteCompactionMarker[]>()
  for (const marker of markers ?? []) {
    const id = marker.afterMessageID
    if (id == null) {
      if (complete) leading.push(marker)
    } else if (shown.has(id)) after.set(id, [...(after.get(id) ?? []), marker])
  }
  return { leading, after }
}
