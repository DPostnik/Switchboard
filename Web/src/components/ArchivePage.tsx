import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, type FormEvent } from 'react'
import { language, t } from '../i18n'
import { s } from '../i18n/strings'
import { commands, limits, utf8Length } from '../protocol/commands'
import { mergeTranscript } from '../protocol/messages'
import { deliveryPhase } from '../protocol/outgoing'
import { displayPastedTexts } from '../protocol/pastedText'
import { chatKey } from '../protocol/receipts'
import { findProject } from '../protocol/snapshot'
import type { RemoteArchiveChatDetail, RemoteArchiveList, RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { agentIdentity, Delivery, DiagramLightbox, Message } from './ChatView'
import { returnToDraft, useAutosize, useDraft } from './Composer'
import { ChoiceMenu } from './ComposerMenus'
import { DeliveryNotice } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { formatRelative } from './format'
import { Icon } from './Icon'
import { submitOnEnter } from './keys'
import { runMarkdownAction } from './markdown'
import { chatOutgoing } from './selectors'
import { DeleteChatSheet } from './Sidebar'
import { Toolbar } from './Toolbar'

const searchDelayMs = 300
/** `RemoteArchiveList.queryLimit`. */
const queryLimit = 200

interface PageProps {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  onOpen: (chatID: string) => void
}

/** The Mac's archived chats, or one of them (`chatID`). Everything is loaded on demand and stays archived until the user writes to it. */
export function ArchivePage({ engine, state, device, chatID, onOpen, onShow }: PageProps & {
  chatID?: string
  /** Shows one archived chat, or the list without an ID. */
  onShow: (id?: string) => void
}) {
  const online = state.macs.has(device.id.toLowerCase())
  // Kept here, so that the list is the same after a visit to a chat.
  const [project, setProject] = useState('')
  const [text, setText] = useState('')
  const list = useArchiveList(engine, device.id, project, text, online)
  const scrollTop = useRef(0)
  if (chatID) {
    return <ArchivedChat key={chatID} engine={engine} state={state} device={device} chatID={chatID} online={online} onOpen={onOpen} onBack={() => onShow()}
      onDeleted={() => { list.remove(chatID); onShow() }} />
  }
  return <ArchiveList device={device} online={online} project={project} onProject={setProject} text={text} onText={setText} list={list} scrollTop={scrollTop} onShow={onShow} />
}

interface ArchiveListState {
  /** Null until the first page of the current search is here, and after it failed. */
  page: RemoteArchiveList | null
  status: 'loading' | 'loadingMore' | 'ready' | 'failed'
  reload: () => void
  loadMore: () => void
  remove: (id: string) => void
}

function useArchiveList(engine: EngineLike, device: string, project: string, text: string, online: boolean): ArchiveListState {
  const [query, setQuery] = useState(text.trim())
  useEffect(() => {
    const timer = setTimeout(() => setQuery(text.trim()), searchDelayMs)
    return () => clearTimeout(timer)
  }, [text])
  const [page, setPage] = useState<RemoteArchiveList | null>(null)
  const [status, setStatus] = useState<ArchiveListState['status']>('loading')
  /** Only the answer to the latest request counts. */
  const request = useRef(0)
  const load = useCallback(async (offset: number) => {
    const id = ++request.current
    setStatus(offset > 0 ? 'loadingMore' : 'loading')
    try {
      if (!engine.fetchArchiveList) throw new Error('unsupported')
      const next = await engine.fetchArchiveList(device, { project, query, offset })
      if (id !== request.current) return
      setPage((previous) => {
        if (offset === 0 || !previous) return next
        const known = new Set(previous.chats.map((chat) => chat.id))
        return { ...next, chats: [...previous.chats, ...next.chats.filter((chat) => !known.has(chat.id))] }
      })
      setStatus('ready')
    } catch {
      if (id !== request.current) return
      // Chats of an earlier search must not stand under the new one.
      if (offset === 0) setPage(null)
      setStatus('failed')
    }
  }, [engine, device, project, query])
  useEffect(() => {
    if (online) void load(0)
    return () => { request.current += 1 }
  }, [load, online])
  return {
    page, status,
    reload: () => void load(0),
    loadMore: () => { if (page?.nextOffset != null && status !== 'loadingMore') void load(page.nextOffset) },
    remove: (id) => setPage((previous) => (previous?.chats.some((chat) => chat.id === id)
      ? { ...previous, chats: previous.chats.filter((chat) => chat.id !== id), total: previous.total - 1, nextOffset: previous.nextOffset == null ? null : previous.nextOffset - 1 }
      : previous)),
  }
}

function ArchiveList({ device, online, project, onProject, text, onText, list, scrollTop, onShow }: {
  device: RemoteDevice
  online: boolean
  project: string
  onProject: (id: string) => void
  text: string
  onText: (text: string) => void
  list: ArchiveListState
  scrollTop: { current: number }
  onShow: (id: string) => void
}) {
  const { page, status } = list
  const body = useRef<HTMLDivElement>(null)
  useLayoutEffect(() => { if (body.current) body.current.scrollTop = scrollTop.current }, [scrollTop])
  const filtered = project !== '' || text.trim() !== ''
  const options = useMemo(() => [{ id: '', label: s('allProjects') }, ...device.snapshot.projects.map((value) => ({ id: value.id, label: value.name }))], [device.snapshot.projects, language()])
  const chats = page?.chats ?? []
  const toStart = () => { scrollTop.current = 0; if (body.current) body.current.scrollTop = 0 }

  return (
    <section className="page">
      <Toolbar title={s('archive')} subtitle={page && online ? t(`Чатов: ${page.total}`, `Chats: ${page.total}`) : undefined} />
      <div className="page-body" ref={body} onScroll={(event) => { scrollTop.current = event.currentTarget.scrollTop }}>
        <div className="archive-page">
          <div className="archive-filters">
            <div className="sidebar-search archive-search">
              <Icon name="search" size={14} />
              <input type="search" value={text} maxLength={queryLimit} disabled={!online} placeholder={s('archiveSearch')} aria-label={s('archiveSearch')} autoComplete="off" spellCheck={false}
                onChange={(event) => { onText(event.target.value); toStart() }} />
              {text && (
                <button type="button" className="icon-button small" onClick={() => { onText(''); toStart() }} aria-label={s('searchClear')} title={s('searchClear')}>
                  <Icon name="close" size={12} />
                </button>
              )}
            </div>
            <ChoiceMenu icon="folder" label={s('project')} options={options} value={project} disabled={!online} direction="down" triggerClassName="select-trigger"
              onChange={(id) => { onProject(id); toStart() }} />
          </div>
          {!online && chats.length > 0 && <p className="transcript-note" role="status">{s('archiveOfflineText')}</p>}
          {chats.length > 0 ? (
            <ul className="archive-list" aria-busy={status === 'loading' || undefined}>
              {chats.map((chat) => (
                <li key={chat.id}>
                  <button type="button" className="archive-row" onClick={() => onShow(chat.id)}>
                    <span className="archive-row-title">{chat.title || s('newChat')}</span>
                    {chat.snippet && <span className="archive-row-snippet">{chat.snippet}</span>}
                    <span className="archive-row-meta">
                      {[findProject(device, chat.project)?.name, formatRelative(chat.updated)].filter(Boolean).join(' · ')}
                    </span>
                  </button>
                </li>
              ))}
            </ul>
          ) : !online ? <EmptyState icon="desktop" title={s('archiveOfflineTitle')} text={s('archiveOfflineText')} />
            : status === 'failed' ? (
              <EmptyState icon="warning" title={s('archiveFailedTitle')} text={s('archiveFailedText')}>
                <button type="button" className="button" onClick={list.reload}>{s('tryAgain')}</button>
              </EmptyState>
            ) : !page || status === 'loading' ? <EmptyState icon="archive" title={s('loading')} busy />
              : filtered ? <EmptyState icon="search" title={s('archiveNothingFound')} text={s('archiveNothingFoundText')} />
                : <EmptyState icon="archive" title={s('archiveEmptyTitle')} text={s('archiveEmptyText')} />}
          {online && chats.length > 0 && status === 'failed' && <p className="transcript-note error" role="alert">{s('archiveFailedText')}</p>}
          {online && chats.length > 0 && page?.nextOffset != null && (
            <button type="button" className="button archive-more" disabled={status === 'loading' || status === 'loadingMore'} onClick={list.loadMore}>
              {status === 'loadingMore' ? s('loading') : s('archiveLoadMore')}
            </button>
          )}
        </div>
      </div>
    </section>
  )
}

/** Reads one archived chat without restoring it. A message sent from here restores it on the Mac; the chat then opens in the chat view. */
function ArchivedChat({ engine, state, device, chatID, online, onOpen, onBack, onDeleted }: PageProps & {
  chatID: string
  online: boolean
  onBack: () => void
  onDeleted: () => void
}) {
  const key = chatKey(device.id, chatID)
  const [detail, setDetail] = useState<RemoteArchiveChatDetail | null>(null)
  const [status, setStatus] = useState<'loading' | 'loadingEarlier' | 'ready' | 'failed'>('loading')
  const request = useRef(0)
  const load = useCallback(async (before: string | null) => {
    const id = ++request.current
    setStatus(before ? 'loadingEarlier' : 'loading')
    try {
      if (!engine.fetchArchiveChat) throw new Error('unsupported')
      const next = await engine.fetchArchiveChat(device.id, chatID, before)
      if (id !== request.current) return
      if (before && (next.unavailable || next.notFound)) throw new Error('unavailable')
      setDetail((previous) => {
        if (!before || !previous) return next
        const known = new Set(previous.messages.map((message) => message.id))
        return { ...next, chat: next.chat ?? previous.chat, messages: [...next.messages.filter((message) => !known.has(message.id)), ...previous.messages] }
      })
      setStatus('ready')
    } catch {
      if (id === request.current) setStatus('failed')
    }
  }, [engine, device.id, chatID])
  const loaded = detail !== null
  useEffect(() => {
    // Messages that are already here stay when the Mac goes away and returns.
    if (online && !loaded) void load(null)
  }, [load, online, loaded])
  useEffect(() => () => { request.current += 1 }, [])

  const chat = detail?.chat ?? undefined
  const messages = useMemo(() => mergeTranscript(null, detail?.messages ?? []), [detail?.messages])
  const listed = device.snapshot.chats.some((value) => value.id === chatID)
  const waiting = chatOutgoing(state, key).map((item) => ({ item, phase: deliveryPhase(item, state) }))
  const onItsWay = waiting.some(({ phase }) => phase === 'sending' || phase === 'pending' || phase === 'claimed')
  // A message sent from here opens the chat as soon as the Mac lists it again.
  const [sentHere, setSentHere] = useState(onItsWay)
  const restored = sentHere && listed
  useEffect(() => { if (restored) onOpen(chatID) }, [restored, onOpen, chatID])
  const restoring = onItsWay || (sentHere && waiting.some(({ phase }) => phase === 'submitted'))

  const [draft, setDraft] = useDraft(key)
  const field = useRef<HTMLTextAreaElement>(null)
  useAutosize(field, draft)
  const tooLong = utf8Length(draft) > limits.textBytes
  const canSend = online && chat?.canSend === true && !restoring && !engine.isBlocked(key)
  const submit = async (event: FormEvent) => {
    event.preventDefault()
    const text = draft
    if (!chat || !canSend || text.trim() === '' || tooLong) return
    uiActions.record({ element: UIElementID.chatSend, action: 'submit', category: 'chat', project: chat.project, chat: chat.id, outcome: 'archive' })
    let id = ''
    setSentHere(true)
    setDraft('')
    const sent = await engine.perform((owner) => {
      const command = commands.send({ owner, device: device.id, project: chat.project }, chat.id, text)
      id = command.id
      return command
    })
    // Without a row that shows the message, its text goes back to the field.
    if (!sent && !engine.getState().outgoing.some((item) => item.command.id === id)) returnToDraft(key, text)
  }

  const scroller = useRef<HTMLDivElement>(null)
  /** Distance from the end, which earlier messages above do not change. */
  const fromEnd = useRef(0)
  useLayoutEffect(() => {
    const element = scroller.current
    if (element) element.scrollTop = element.scrollHeight - element.clientHeight - fromEnd.current
  }, [messages])

  const [deleting, setDeleting] = useState(false)
  const [diagram, setDiagram] = useState<string | null>(null)
  const { name: author, provider } = agentIdentity(device, { project: chat?.project ?? '', agent: chat?.agent })
  const lang = language()
  const retry = <button type="button" className="button" onClick={() => void load(null)}>{s('tryAgain')}</button>

  return (
    <section className="chat archived-chat">
      <Toolbar title={chat?.title || s('archive')} subtitle={chat ? [findProject(device, chat.project)?.name, formatRelative(chat.updated)].filter(Boolean).join(' · ') : undefined}
        leading={<button type="button" className="icon-button" onClick={onBack} aria-label={s('back')} title={s('back')}><Icon name="chevronRight" size={16} className="flipped" /></button>}>
        {chat && (
          <button type="button" className="icon-button" disabled={!online || !chat.canDelete || restoring || engine.isBlocked(key)} onClick={() => setDeleting(true)}
            aria-haspopup="dialog" aria-label={s('deleteChat')} title={s('deleteChat')}>
            <Icon name="trash" size={16} />
          </button>
        )}
      </Toolbar>
      {chat && deleting && <DeleteChatSheet engine={engine} device={device} chat={chat} onClose={() => setDeleting(false)} onDeleted={onDeleted} />}
      {!detail ? (
        !online ? <EmptyState icon="desktop" title={s('archiveOfflineTitle')} text={s('archiveOfflineText')} />
          : status === 'failed' ? <EmptyState icon="warning" title={s('archiveFailedTitle')} text={s('archiveFailedText')}>{retry}</EmptyState>
            : <EmptyState icon="archive" title={s('loadingMessages')} busy />
      ) : detail.notFound ? (
        <EmptyState icon="archive" title={s('archiveChatMissing')} text={s('archiveChatMissingText')}>
          {listed && <button type="button" className="button primary" onClick={() => onOpen(chatID)}>{s('openChat')}</button>}
        </EmptyState>
      ) : (
        <div className="transcript-wrap">
          <div className="transcript" ref={scroller} onClick={(event) => { runMarkdownAction(event, messages, setDiagram) }}
            onScroll={(event) => { const element = event.currentTarget; fromEnd.current = element.scrollHeight - element.clientHeight - element.scrollTop }}>
            <div className="column">
              {detail.before && (
                <button type="button" className="button archive-more" disabled={!online || status === 'loadingEarlier'} onClick={() => void load(detail.before!)}>
                  {status === 'loadingEarlier' ? s('loadingMessages') : s('archiveLoadEarlier')}
                </button>
              )}
              {detail.before && status === 'failed' && <p className="transcript-note error" role="alert">{s('archiveLoadEarlierFailed')}</p>}
              {detail.unavailable ? (
                <div className="archive-unreadable">
                  <p className="transcript-note error" role="alert">{s('archiveChatUnreadable')}</p>
                  {online && retry}
                </div>
              ) : messages.length === 0 && <p className="transcript-note">{s('emptyChat')}</p>}
              {messages.map((message, index) => (
                <Message key={message.id} message={message} lang={lang} authorProvider={provider}
                  author={message.role !== 'user' && (index === 0 || messages[index - 1].role === 'user') ? author : null} />
              ))}
              {waiting.filter(({ phase }) => phase !== 'submitted').map(({ item }) => (
                <Message key={item.command.id} lang={lang} message={{ id: 'outgoing:' + item.command.id, role: 'user', text: displayPastedTexts(item.command.text), truncated: false, full: true }}
                  delivery={<Delivery engine={engine} state={state} item={item} worktreeMissing={false} />} />
              ))}
              {restoring && <p className="transcript-note" role="status"><span className="pulse-dot" aria-hidden="true" /> {s('archiveRestoring')}</p>}
            </div>
          </div>
        </div>
      )}
      {chat && !detail?.notFound && (
        <form className="dock" onSubmit={(event) => void submit(event)}>
          <DeliveryNotice engine={engine} state={state} keyValue={key} onMessage />
          <div className="composer-note">{s(!online ? 'archiveOfflineTitle' : chat.canSend ? 'archiveSendHint' : 'archiveCannotSend')}</div>
          {tooLong && <div className="composer-note bad" role="alert">{s('textTooLong')}</div>}
          <div className="composer">
            <textarea ref={field} className="composer-input" rows={1} enterKeyHint="enter" value={draft} disabled={!chat.canSend || restoring}
              placeholder={s('messagePlaceholder')} aria-label={s('messagePlaceholder')} onChange={(event) => setDraft(event.target.value)} onKeyDown={submitOnEnter} />
            <div className="composer-bar">
              <span className="composer-spacer" />
              <div className="composer-actions">
                <button type="submit" className="round-button" disabled={!canSend || draft.trim() === '' || tooLong} aria-label={s('send')} title={s('send')} aria-busy={restoring || undefined}>
                  <Icon name="arrowUp" size={15} />
                </button>
              </div>
            </div>
          </div>
        </form>
      )}
      {diagram !== null && <DiagramLightbox text={diagram} onClose={() => setDiagram(null)} />}
    </section>
  )
}
