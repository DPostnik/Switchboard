import { useEffect, useState } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { attentionChatPrefix, commands } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import { openAttentionItems, waitingChats } from '../protocol/snapshot'
import type { RemoteAttentionItem, RemoteChat, RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import type { EngineLike } from './engineLike'
import { EmptyState } from './EmptyState'
import { formatDateTime } from './format'
import { Icon, type IconName } from './Icon'
import { Toolbar } from './Toolbar'

interface Props {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  onOpen: (chatID: string) => void
}

/** The "Needs you" page: waiting chats (approvals/questions) and open important messages from scheduled jobs. */
export function AttentionView({ engine, state, device, onOpen }: Props) {
  const [resolving, setResolving] = useState<Record<string, string>>({})
  const [restoring, setRestoring] = useState<Record<string, string>>({})
  const waiting = waitingChats(device)
  const important = openAttentionItems(device)

  const isListedChat = (id: string) => device.snapshot.chats.some((chat) => chat.id === id)

  useEffect(() => {
    for (const chatID of Object.keys(restoring)) {
      if (!isListedChat(chatID)) continue
      setRestoring((current) => {
        const next = { ...current }
        delete next[chatID]
        return next
      })
      onOpen(chatID)
      break
    }
  }, [device.snapshot.chats, restoring, onOpen])

  const commandByID = (id: string | undefined): RemoteCommand | undefined =>
    id ? state.commands.find((command) => command.id === id) : undefined

  const resolveItem = async (item: RemoteAttentionItem, project: RemoteProject) => {
    const command = await engine.perform((owner) =>
      commands.resolveAttention({ owner, device: device.id, project: project.id }, item.id),
    )
    if (command) setResolving((current) => ({ ...current, [item.id]: command.id }))
  }

  const openOrRestore = async (chatID: string, projectID: string) => {
    if (isListedChat(chatID)) {
      onOpen(chatID)
      return
    }
    const command = await engine.perform((owner) =>
      commands.restore({ owner, device: device.id, project: projectID }, chatID),
    )
    if (command) setRestoring((current) => ({ ...current, [chatID]: command.id }))
  }

  const restoreState = (chatID: string): 'idle' | 'busy' | 'failed' => {
    if (isListedChat(chatID)) return 'idle'
    if (state.inFlight.has(chatKey(device.id, chatID))) return 'busy'
    const command = commandByID(restoring[chatID])
    if (!command) return 'idle'
    if (command.status === 'rejected' || command.status === 'uncertain') return 'failed'
    return 'busy'
  }

  const resolveState = (itemID: string): 'idle' | 'busy' | 'failed' => {
    const syntheticChat = attentionChatPrefix + itemID.toLowerCase()
    if (state.inFlight.has(chatKey(device.id, syntheticChat))) return 'busy'
    const command = commandByID(resolving[itemID])
    if (!command) return 'idle'
    if (command.status === 'rejected' || command.status === 'uncertain') return 'failed'
    return 'busy'
  }

  const empty = waiting.length === 0 && important.length === 0

  return (
    <section className="page">
      <Toolbar title={s('needsYou')} subtitle={device.name} />
      <div className="page-body">
        <div className="attention-page">
          {empty && <EmptyState icon="check" title={s('nothingNeedsYou')} text={s('nothingNeedsYouHint')} />}

          {waiting.length > 0 && (
            <div className="attention-section">
              <div className="attention-section-head">
                <h2>{s('waitingChats')}</h2>
                <span className="attention-count">{waiting.length}</span>
              </div>
              <div className="attention-list">
                {waiting.map(({ chat, project }) => {
                  const status = restoreState(chat.id)
                  const canOpen = isListedChat(chat.id) || (chat.readOnly !== true && chat.chatSearch !== true)
                  return (
                    <button
                      key={chat.id}
                      type="button"
                      className="attention-waiting-row"
                      disabled={!canOpen || status === 'busy'}
                      onClick={() => void openOrRestore(chat.id, chat.project)}
                    >
                      <span className="dot attention" aria-hidden="true" />
                      <span className="attention-waiting-body">
                        <span className="attention-waiting-title ellipsis">{chat.title}</span>
                        <span className="attention-waiting-meta ellipsis">
                          {waitingReason(chat)}
                          {project ? ` · ${project.name}` : ''}
                          {status === 'busy' ? ` · ${s('opening')}` : status === 'failed' ? ` · ${s('restoreFailed')}` : ''}
                        </span>
                      </span>
                      <Icon name="chevronRight" size={14} className="attention-chevron" />
                    </button>
                  )
                })}
              </div>
            </div>
          )}

          {important.length > 0 && (
            <div className="attention-section">
              <div className="attention-section-head">
                <h2>{s('importantSection')}</h2>
                <span className="attention-count">{important.length}</span>
              </div>
              <p className="attention-lead">{s('importantLead')}</p>
              <div className="attention-list">
                {important.map(({ item, project }) => {
                  const rState = resolveState(item.id)
                  const threadID = item.threadID ?? null
                  const alreadyListed = threadID ? isListedChat(threadID) : false
                  const canOpenReport = Boolean(threadID && (alreadyListed || item.canRestoreChat === true))
                  const openState = threadID ? restoreState(threadID) : 'idle'
                  const tone = item.kind === 'blocker' ? 'blocker' : item.kind === 'quotaWait' ? 'quotaWait' : 'runProblem'
                  return (
                    <article key={item.id} className={'attention-card ' + tone}>
                      <Icon name={kindIcon(item.kind)} size={18} className="attention-card-icon" />
                      <div className="attention-card-body">
                        <div className="attention-card-kind">{kindTitle(item.kind)}</div>
                        <div className="attention-card-text">{item.text}</div>
                        {item.detail && <div className="attention-card-detail">{item.detail}</div>}
                        <div className="attention-card-meta">{formatMeta(item, project)}</div>
                        <div className="attention-card-actions">
                          <button
                            type="button"
                            className="button primary small"
                            disabled={rState === 'busy'}
                            onClick={() => void resolveItem(item, project)}
                          >
                            <Icon name="check" size={14} />
                            <span>{rState === 'busy' ? s('resolving') : s('markResolved')}</span>
                          </button>
                          {canOpenReport && threadID && (
                            <button
                              type="button"
                              className="button small"
                              disabled={openState === 'busy'}
                              onClick={() => void openOrRestore(threadID, project.id)}
                            >
                              <Icon name="bubbles" size={14} />
                              <span>
                                {openState === 'busy'
                                  ? s('opening')
                                  : openState === 'failed'
                                    ? s('restoreFailed')
                                    : s('openReport')}
                              </span>
                            </button>
                          )}
                          {rState === 'failed' && <span className="attention-error">{s('resolveFailed')}</span>}
                        </div>
                      </div>
                    </article>
                  )
                })}
              </div>
            </div>
          )}
        </div>
      </div>
    </section>
  )
}

function waitingReason(chat: RemoteChat): string {
  const parts: string[] = []
  if (chat.approvals.length > 0) parts.push(s('waitingForApproval'))
  if ((chat.interactions ?? []).length > 0) parts.push(s('waitingForAnswer'))
  if ((chat.handoffs ?? []).length > 0) parts.push(s('waitingForHandoff'))
  return parts.join(' · ') || s('actionRequired')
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

function formatMeta(item: RemoteAttentionItem, project: RemoteProject): string {
  const parts = [project.name, item.jobName]
  const created = Date.parse(item.created)
  if (Number.isFinite(created)) {
    parts.push(t(`впервые ${formatDateTime(new Date(created))}`, `first ${formatDateTime(new Date(created))}`))
  }
  if (item.occurrences > 1) {
    const last = Date.parse(item.lastSeen)
    const lastText = Number.isFinite(last) ? formatDateTime(new Date(last)) : ''
    parts.push(t(
      `повторялось: ${item.occurrences}${lastText ? `, последний раз ${lastText}` : ''}`,
      `seen ${item.occurrences} times${lastText ? `, last ${lastText}` : ''}`,
    ))
  }
  return parts.filter(Boolean).join(' · ')
}
