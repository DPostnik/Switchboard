import { memo, useCallback, useContext, useEffect, useLayoutEffect, useRef, useState, type KeyboardEvent, type RefObject } from 'react'
import { language } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { archiveChatPrefix, commands, compactChatPrefix, coordinatorAgentPrefix, defaultModelPrefix, limits, utf8Length } from '../protocol/commands'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { appendDictatedText } from '../protocol/dictation'
import { displayPastedTexts, expandPastedTexts, withPastedTexts } from '../protocol/pastedText'
import { chatKey, creationKey } from '../protocol/receipts'
import { deliveryPhase, isMessageCommand } from '../protocol/outgoing'
import { agentTitle, chatModels, chatRoles, findCoordinatorHome, findProject, newChatModels, newChatRoles, sameAddOnSet, toggleAddOn } from '../protocol/snapshot'
import type { RemoteChat, RemoteChatOptions, RemoteChatSettings, RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import type { EngineState, VoiceState } from '../sync/engine'
import { AttachmentBar } from './AttachmentBar'
import { ChoiceMenu, ModelMenu, RoleMenu, addOnIcon, addOnTitle, effortLabel } from './ComposerMenus'
import { ContextBar, HighContextNudge } from './ContextIndicator'
import { useControlCommand } from './ControlNotice'
import { DeliveryNotice, isWorktreeMissing } from './Dock'
import type { EngineLike } from './engineLike'
import { dropImageMarkers } from '../protocol/inlineImages'
import { commandStatusText, statusTone } from './format'
import { Icon } from './Icon'
import { shouldSubmitOnEnter } from './keys'
import { ProviderIcon, providerOf } from './ProviderIcon'
import { chatOutgoing, latestOwnCommand } from './selectors'
import { useSkillMenu } from './SkillMenu'
import { readDraft, readSentDraft, writeDraft, writeSentDraft } from './storage'
import { attachedToDraft, useAttachments } from './useAttachments'
import { useInlineImages } from './useInlineImages'
import { isCoarsePointer } from './useMediaQuery'
import { PanelContext } from './Toolbar'

const draftListeners = new Set<(key: string) => void>()

/** Puts the text of an undelivered message back into the chat's message field, after what is already typed there. */
export function returnToDraft(key: string, sent: string): void {
  const typed = readDraft(key)
  const attached = attachedToDraft(key)
  // A message that failed on this page is still in the field with everything attached to it.
  const intact = readSentDraft(key)?.text === typed && (attached.texts > 0 || expandPastedTexts(sent) === sent)
  if (!intact) writeDraft(key, mergeUnsent(typed, dropImageMarkers(expandPastedTexts(sent), attached.photos)))
  writeSentDraft(key, null)
  for (const listener of draftListeners) listener(key)
}

/** The persistent draft of a chat key, shared with `returnToDraft`. */
export function useDraft(key: string): [string, (next: string | ((previous: string) => string)) => void] {
  const [state, setState] = useState(() => ({ key, text: readDraft(key) }))
  const draft = state.key === key ? state.text : readDraft(key)
  const setDraft = useCallback((next: string | ((previous: string) => string)) => {
    const value = typeof next === 'function' ? next(readDraft(key)) : next
    writeDraft(key, value)
    setState({ key, text: value })
  }, [key])
  useEffect(() => {
    const listener = (changed: string) => { if (changed === key) setState({ key, text: readDraft(key) }) }
    draftListeners.add(listener)
    return () => { draftListeners.delete(listener) }
  }, [key])
  return [draft, setDraft]
}

type Action = 'send' | 'queue' | 'interrupt'

function resizeField(element: HTMLTextAreaElement | null, max: number): void {
  if (!element) return
  const viewportHeight = window.visualViewport?.height ?? window.innerHeight
  const limit = viewportHeight > 0 ? Math.min(max, Math.max(88, Math.floor(viewportHeight * 0.38))) : max
  element.style.height = 'auto'
  element.style.height = Math.min(element.scrollHeight, limit) + 'px'
  element.style.overflowY = element.scrollHeight > limit ? 'auto' : 'hidden'
}

/** Grows a text field with its content up to the Mac composer's T3 Code cap (208 px), bounded on short mobile viewports. */
export function useAutosize(field: RefObject<HTMLTextAreaElement | null>, value: string, max = 208): void {
  useLayoutEffect(() => resizeField(field.current, max), [field, value, max])
  useEffect(() => {
    const viewport = window.visualViewport
    const resize = () => resizeField(field.current, max)
    viewport?.addEventListener('resize', resize)
    return () => viewport?.removeEventListener('resize', resize)
  }, [field, max])
}

export function VoiceBanner({ voice, active }: { voice: VoiceState; active: boolean }) {
  if (!active) return null
  return (
    <div className="composer-voice" role="status" aria-live="polite">
      <span className={'voice-dot' + (voice.phase === 'recording' ? ' live' : '')} aria-hidden="true" />
      <span className="composer-voice-text">
        {voice.partial || s(voice.phase === 'starting' ? 'dictationStarting' : voice.phase === 'finishing' ? 'dictationFinishing' : 'dictationListening')}
      </span>
    </div>
  )
}

export function VoiceButton({
  active,
  disabled,
  macOnline,
  onClick,
}: {
  active: boolean
  disabled: boolean
  macOnline: boolean
  onClick: () => void
}) {
  return (
    <button
      type="button"
      className={active ? 'round-button stop-button voice-stop' : 'voice-button'}
      onClick={onClick}
      disabled={disabled}
      aria-label={active ? s('stopDictation') : s('dictate')}
      title={active ? s('stopDictation') : macOnline ? s('dictate') : s('dictationOffline')}
      aria-pressed={active}
    >
      <Icon name={active ? 'stop' : 'mic'} size={active ? 11 : 16} />
    </button>
  )
}

/** Unsent texts already moved into their chat's draft (chat key + text), so an edited or used text does not come back. */
const recoveredTexts = new Set<string>()

/** `part` stands in `text` as whole paragraphs. The Mac cuts a long text, so a long part may end inside one. */
function holds(text: string, part: string): boolean {
  return ('\n\n' + text.trim() + '\n\n').includes('\n\n' + part.trim() + '\n\n') || (part.length >= 200 && text.includes(part.trim()))
}

/** `text` with `unsent` added, unless one already holds the other. */
function mergeUnsent(text: string, unsent: string): string {
  if (!text.trim() || holds(unsent, text)) return unsent
  return holds(text, unsent) ? text : text + '\n\n' + unsent
}

/** In place of the composer when the chat's worktree is gone. The unsent text moves into the chat's draft, where it can be
 *  edited; it leaves only as the first message of a new chat, never to this chat or the project folder behind it. */
function WorktreeMissingRecovery({ engine, state, device, chat, pasted, onSent, onOpen }: {
  engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat
  /** Large pastes attached to the unsent message. */
  pasted: string[]; onSent: () => void; onOpen: (id: string) => void
}) {
  const key = chatKey(device.id, chat.id)
  const [text, setText] = useDraft(key)
  const field = useRef<HTMLTextAreaElement>(null)
  useAutosize(field, text)
  useEffect(() => engine.cancelVoice(key), [engine, key])
  const unsent = chatOutgoing(state, key)
    .filter((item) => isMessageCommand(item.command) && ['failed', 'rejected'].includes(deliveryPhase(item, state)))
    .map((item) => item.command.text)
  if (chat.worktreeMissingText) unsent.push(chat.worktreeMissingText)
  useEffect(() => {
    for (const value of unsent) {
      if (!value.trim() || recoveredTexts.has(key + '\n' + value)) continue
      recoveredTexts.add(key + '\n' + value)
      setText((previous) => mergeUnsent(previous, expandPastedTexts(value)))
    }
  })

  const project = findProject(device, chat.project)
  const models = newChatModels(project)
  const options = chat.settings?.options
  const model = models.find((value) => value.id === options?.model)
    ?? models.find((value) => value.id === project?.settings?.options.model)
    ?? models[0]
  const body = withPastedTexts(text, pasted)
  const createKey = creationKey(device.id, chat.project)
  const archiveID = archiveChatPrefix + chat.id
  const archiveKey = chatKey(device.id, archiveID)
  const archiving = latestOwnCommand(state, device.id, archiveID)
  const problem = !model ? s('noModels')
    : body.trim() === '' ? s('worktreeMissingEmpty')
      : utf8Length(body) > limits.textBytes ? s('textTooLong')
        : state.receipts.blocking(createKey) ? s('creationPending') : null

  const startChat = async () => {
    if (!model || problem) return
    // The role and add-ons of this chat, so the new one gets no extra rights.
    const role = project?.settings?.roles?.some((value) => value.id === options?.role) ? options?.role : newChatRoles(project).defaultRole
    const command = await engine.perform((owner) => commands.create({ owner, device: device.id, project: chat.project }, body, {
      model: model.id,
      effort: options?.effort && model.id === options.model && model.efforts?.includes(options.effort) ? options.effort : null,
      role,
      addOns: options?.addOns,
    }))
    if (!command) return
    uiActions.record({ element: UIElementID.chatCreate, action: 'submit', category: 'chat', project: chat.project, chat: command.chat, outcome: model.id })
    // A text that arrived from the Mac meanwhile stays.
    setText((current) => (current === text ? '' : current))
    onSent()
    onOpen(command.chat)
  }

  return (
    <div className="composer-area">
      <div className="action-card worktree-missing" role="group" aria-label={s('worktreeMissingTitle')}>
        <div className="action-head">
          <Icon name="folder" size={17} className="action-icon" />
          <strong className="action-title">{s('worktreeMissingTitle')}</strong>
        </div>
        <p className="worktree-missing-hint">{s('worktreeMissingHint')}</p>
        <label className="worktree-missing-text">
          <span className="action-note">{s('worktreeMissingPreservedLabel')}</span>
          <textarea ref={field} className="field-input" rows={2} enterKeyHint="enter" value={text} disabled={state.inFlight.has(createKey)}
            onChange={(event) => setText(event.target.value)} />
        </label>
        {pasted.length > 0 && <div className="action-note">{displayPastedTexts(pasted.join(' '))}</div>}
        {problem && <div className="action-note" role="status">{problem}</div>}
        <div className="action-buttons">
          <button type="button" className="button" disabled={engine.isBlocked(archiveKey) || archiving?.status === 'pending' || archiving?.status === 'claimed'}
            onClick={() => void engine.perform((owner) => commands.archiveChat({ owner, device: device.id, project: chat.project }, chat.id))}>{s('archiveChat')}</button>
          <button type="button" className="button primary" disabled={problem !== null || engine.isBlocked(createKey)} onClick={() => void startChat()}>{s('newChatWithMessage')}</button>
        </div>
        {archiving && archiving.status !== 'submitted' && (
          <div className={'status-line ' + statusTone(archiving.status)} role="status">{s('archiveChat')}: {commandStatusText(archiving)}</div>
        )}
        <DeliveryNotice engine={engine} state={state} keyValue={archiveKey} />
        <DeliveryNotice engine={engine} state={state} keyValue={createKey} />
      </div>
    </div>
  )
}

/** Delivery and result of the latest `control` command in a synthetic chat column; nothing once the Mac accepted it. */
export function ControlStatus({ engine, state, device, column, label }: { engine: EngineLike; state: EngineState; device: RemoteDevice; column: string; label: string }) {
  const [dismissed, setDismissed] = useState<string | null>(null)
  const command = latestOwnCommand(state, device.id, column)
  const tone = command && statusTone(command.status)
  return (
    <>
      {command && tone === 'wait' && <div className="composer-note" role="status">{label}: {commandStatusText(command)}</div>}
      {command && tone === 'bad' && dismissed !== command.id && (
        <div className="composer-status bad" role="status">
          <span>{label}: {commandStatusText(command)}</span>
          <button type="button" className="icon-button small" onClick={() => setDismissed(command.id)} aria-label={s('dismiss')} title={s('dismiss')}>
            <Icon name="close" size={12} />
          </button>
        </div>
      )}
      <DeliveryNotice engine={engine} state={state} keyValue={chatKey(device.id, column)} />
    </>
  )
}

export function Composer({ engine, state, device, chat, onOpen, onNewChat }: {
  engine: EngineLike; state: EngineState; device: RemoteDevice; chat: RemoteChat; onOpen: (id: string) => void
  /** Opens the new chat form for a project. */
  onNewChat?: (project: string) => void
}) {
  const key = chatKey(device.id, chat.id)
  const [savedDraft, storeDraft] = useDraft(key)
  const sending = state.inFlight.has(key)
  const sent = sending || state.outgoing.length > 0 ? readSentDraft(key) : null
  const sentItem = sent ? state.outgoing.find((item) => item.command.id === sent.id) : undefined
  // While the chat shows the message as being sent, the field looks empty; the draft goes only after the confirmation.
  const draft = sending && sentItem && savedDraft === sent?.text && deliveryPhase(sentItem, state) === 'sending' ? '' : savedDraft
  const project = findProject(device, chat.project)
  const lastTypingHeartbeat = useRef<number>(0)
  const sendTypingHeartbeat = () => {
    if (state.connection !== 'connected' || !state.macs.has(device.id.toLowerCase())) return
    if (project?.overview == null && typeof chat.disableIdleTakeover !== 'boolean') return
    const now = Date.now()
    if (now - lastTypingHeartbeat.current < 30_000) return
    lastTypingHeartbeat.current = now
    void engine.perform((owner) => commands.presenceHeartbeat({ owner, device: device.id, project: chat.project }, chat.id, true))
  }
  const setDraft = (value: string) => {
    storeDraft(value)
    if (value.trim() !== '') sendTypingHeartbeat()
  }
  const appendDraft = (words: string) => storeDraft((previous) => appendDictatedText(previous, words))
  useEffect(() => () => engine.cancelVoice(key), [engine, key])
  const capable = (findProject(device, chat.project)?.attachmentVersion ?? 0) >= 1
  const [delivery, setDelivery] = useState<string | null>(null)
  const [dismissedDelivery, setDismissedDelivery] = useState<string | null>(null)
  const refreshDelivery = () => {
    if (!capable || !engine.latestUpload) return
    void engine.latestUpload(device.id, chat.id).then((result) => setDelivery(result), () => {})
  }
  useEffect(() => {
    let active = true
    setDelivery(null)
    setDismissedDelivery(null)
    if (!capable || !engine.latestUpload) return
    void engine.latestUpload(device.id, chat.id).then((result) => { if (active) setDelivery(result) }, () => {})
    return () => { active = false }
  }, [capable, chat.id, device.id, engine])
  useEffect(() => {
    if (!capable || !engine.latestUpload) return
    if (delivery !== 'uploading' && delivery !== 'ready') return
    let active = true
    const timer = setInterval(() => {
      void engine.latestUpload!(device.id, chat.id).then((result) => { if (active) setDelivery(result) }, () => {})
    }, 10000)
    return () => { active = false; clearInterval(timer) }
  }, [capable, chat.id, delivery, device.id, engine])

  const writable = !chat.readOnly && !isWorktreeMissing(chat)
  const input = useRef<HTMLTextAreaElement>(null)
  const images = useInlineImages(input, draft, storeDraft)
  const attachments = useAttachments(
    key,
    {
      canPhotos: chat.supportsPhotos === true && writable,
      canOriginal: capable && writable,
      canAnyFile: (project?.attachmentVersion ?? 0) >= 2,
    },
    () => engine.isBlocked(key),
    images,
  )
  // Photos do not survive a reload, so their markers in the saved text name nothing.
  useEffect(() => storeDraft((previous) => dropImageMarkers(previous, attachedToDraft(key).photos)), [key, storeDraft])
  // A message whose outcome was unknown or that was sent again has arrived: its text is no longer a draft.
  useEffect(() => {
    if (!sent) return
    const stored = state.commands.find((command) => command.id === sent.id)
    const phase = sentItem ? deliveryPhase(sentItem, state) : stored?.status
    if (!phase || !['pending', 'claimed', 'submitted'].includes(phase)) return
    const command = sentItem?.command ?? stored!
    storeDraft((current) => (dropImageMarkers(current, 0) === dropImageMarkers(sent.text, 0) ? '' : current))
    writeSentDraft(key, null)
    attachments.clearSent(
      attachments.photos.filter((photo) => command.photos?.some((value) => value.id === photo.id)),
      command.attachment_ids?.length ? attachments.original : null,
      attachments.pastedTexts.filter((item) => item.block !== null && command.text.includes(item.block)),
    )
  })
  const skills = useSkillMenu({
    engine, device: device.id, project: chat.project,
    agent: chat.agent ?? chatModels(project, chat).find((value) => value.id === chat.settings?.options.model)?.agent,
    field: input, text: draft, setText: storeDraft, disabled: state.inFlight.has(key),
  })

  const panelKeepsFocus = useContext(PanelContext)?.keepsFocus === true
  useEffect(() => {
    const field = input.current
    if (!field || isCoarsePointer() || panelKeepsFocus) return
    field.focus()
    field.setSelectionRange(field.value.length, field.value.length)
  }, [key])
  useAutosize(input, draft)
  const settingsSync = useChatSettingsSync(engine, state, device.id, chat)

  if (isWorktreeMissing(chat)) {
    return <WorktreeMissingRecovery key={key} engine={engine} state={state} device={device} chat={chat} pasted={attachments.pastedBlocks}
      onSent={() => attachments.clearSent([], null, attachments.pastedTexts.filter((item) => item.block !== null))} onOpen={onOpen} />
  }
  if (chat.readOnly) return <div className="banner neutral"><Icon name="lock" /><span>{s('readOnly')}</span></div>

  const blocked = engine.isBlocked(key)
  const macOnline = state.macs.has(device.id.toLowerCase())
  const voiceActiveHere = state.voice.key === key
  const voiceBusyElsewhere = state.voice.key !== null && !voiceActiveHere
  const canDictate = voiceActiveHere || (macOnline && !blocked && !voiceBusyElsewhere)
  const hasContent = draft.trim() !== '' || attachments.hasAttachments
  const body = withPastedTexts(draft, attachments.pastedBlocks)
  const tooLong = utf8Length(body) > limits.textBytes
  const canQueue = chat.running && chat.canQueue === true
  const canInterrupt = chat.running && chat.canInterrupt === true && Boolean(chat.turn)
  const primary: Action | null = !chat.running ? 'send' : canQueue ? 'queue' : canInterrupt ? 'interrupt' : null
  // One round control, as on the Mac: stop while a response runs and nothing can be sent, otherwise send or queue.
  const stops = chat.running && (!hasContent || !primary)
  const base = { owner: engine.owner, device: device.id, project: chat.project }
  const compactColumn = compactChatPrefix + chat.id
  const compactBlocked = engine.isBlocked(chatKey(device.id, compactColumn)) || state.commands.some((command) =>
    command.chat === compactColumn && command.device.toLowerCase() === device.id.toLowerCase() && ['pending', 'claimed'].includes(command.status))
  const defaultColumn = defaultModelPrefix + chat.project.toLowerCase()
  const coordinatorHome = chat.coordinator ? findCoordinatorHome(device) : undefined

  const submit = async (action: Action) => {
    const text = draft
    if (blocked || settingsSync.waitingToSend || attachments.loading || !hasContent || tooLong || voiceActiveHere) return
    if (!(await settingsSync.waitForPending())) return
    const sentPhotos = attachments.photos
    const sentOriginal = attachments.original
    const sentTexts = attachments.pastedTexts
    // The Mac refuses a plain message while an earlier one is on its way; its queue takes both in order.
    const waiting = chat.canQueue === true
      && chatOutgoing(state, key).some((item) => ['pending', 'claimed', 'submitted'].includes(deliveryPhase(item, state)))
    let built: RemoteCommand | undefined
    const performed = engine.perform(() => {
      const build = () => {
        switch (action) {
          case 'queue':
            uiActions.record({ element: UIElementID.chatQueue, action: 'submit', category: 'chat', project: chat.project, chat: chat.id })
            return commands.queue(base, chat.id, body)
          case 'interrupt':
            uiActions.record({ element: UIElementID.chatInterrupt, action: 'submit', category: 'chat', friction: 'turn_interrupted', project: chat.project, chat: chat.id })
            return commands.interrupt(base, chat.id, chat.turn ?? '', body)
          default:
            uiActions.record({ element: waiting ? UIElementID.chatQueue : UIElementID.chatSend, action: 'submit', category: 'chat', project: chat.project, chat: chat.id })
            return waiting ? commands.queue(base, chat.id, body) : commands.send(base, chat.id, body, chat.turn)
        }
      }
      const value = build()
      if (sentPhotos.length) value.photos = sentPhotos
      built = value
      return value
    }, attachments.upload)
    // From here the chat shows the message with its delivery. The draft stays until the cloud confirms the message.
    // A resumed upload changes the command's ID before the message is shown, so the ID is read each time.
    const shown = () => engine.getState().outgoing.some((item) => item.command.id === built?.id)
    let noted = false
    const note = () => {
      if (noted || !built || !shown()) return
      noted = true
      writeSentDraft(key, { id: built.id, text })
    }
    note()
    // An upload shows its message only after the file is hashed.
    const unsubscribe = engine.subscribe(note)
    const command = await performed
    unsubscribe()
    if (command) {
      // Text typed meanwhile stays.
      storeDraft((current) => (current === text ? '' : current))
      writeSentDraft(key, null)
      attachments.clearSent(sentPhotos, sentOriginal, sentTexts)
      if (sentOriginal) refreshDelivery()
    } else if (!shown()) writeSentDraft(key, null)
  }
  // Without a turn the Mac stops the coding worker or cross-review that runs.
  const stop = () => {
    uiActions.record({ element: UIElementID.chatInterrupt, action: 'cancel', category: 'chat', friction: 'turn_interrupted', project: chat.project, chat: chat.id })
    void engine.perform(() => commands.stop(base, chat.id, chat.turn ?? undefined))
  }

  const onKeyDown = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    if (skills.onKeyDown(event)) return
    if (event.key === 'Escape' && voiceActiveHere) {
      event.preventDefault()
      engine.cancelVoice(key)
      return
    }
    if (!shouldSubmitOnEnter(event)) return
    event.preventDefault()
    if (primary) void submit(primary)
  }

  const hint = primary === 'queue' ? s('queueHint') : primary === 'interrupt' ? s('interruptHint') : s('sendHint')
  const sendLabel = primary === 'queue' ? s('queue') : primary === 'interrupt' ? s('interruptAndSend') : s('send')
  const attachLabel = attachments.loading
    ? s('preparingPhotos')
    : attachments.canOriginal ? s('attachFiles') : s('attachPhotos')
  const showDelivery = capable && delivery && ['ready', 'expired', 'failed'].includes(delivery) && dismissedDelivery !== delivery

  return (
    <div className="composer-area">
      {showDelivery && (
        <div className={'composer-status ' + (delivery === 'ready' ? 'ok' : 'bad')} role="status">
          <span className="ellipsis">{s(delivery === 'ready' ? 'uploadStored' : delivery === 'expired' ? 'uploadExpired' : 'uploadFailed')}</span>
          <button type="button" className="icon-button small" onClick={() => setDismissedDelivery(delivery)} aria-label={s('dismiss')} title={s('dismiss')}>
            <Icon name="close" size={12} />
          </button>
        </div>
      )}
      <CommandLine state={state} device={device} chat={chat} lang={language()} />
      {settingsSync.busy && (
        <div className="composer-note" role="status">
          {s(settingsSync.waitingToSend ? 'settingsApplyingBeforeSend' : 'settingsApplying')}
        </div>
      )}
      {settingsSync.error && (
        <div role="alert" className="composer-status bad">
          <span className="ellipsis">{s(settingsSync.error)}</span>
          <button type="button" className="icon-button small" onClick={settingsSync.clearError} aria-label={s('dismiss')} title={s('dismiss')}>
            <Icon name="close" size={12} />
          </button>
        </div>
      )}
      <ControlStatus engine={engine} state={state} device={device} column={compactColumn} label={s('compactContext')} />
      <ControlStatus engine={engine} state={state} device={device} column={defaultColumn} label={s('defaultModel')} />
      {coordinatorHome && <ControlStatus engine={engine} state={state} device={device} column={coordinatorAgentPrefix + coordinatorHome.id.toLowerCase()} label={s('coordinatorAgent')} />}
      <VoiceBanner voice={state.voice} active={voiceActiveHere} />
      {chat.running && !primary && hasContent && <div className="composer-note">{s('busyNoQueue')}</div>}
      {tooLong && <div className="composer-note bad" role="alert">{s('textTooLong')}</div>}
      {attachments.error && (
        <div role="alert" className="composer-status bad">
          <span className="ellipsis">{s(attachments.error)}</span>
          <button type="button" className="icon-button small" onClick={attachments.clearError} aria-label={s('dismiss')} title={s('dismiss')}>
            <Icon name="close" size={12} />
          </button>
        </div>
      )}
      <HighContextNudge key={'nudge|' + key} chatKey={key} chat={chat} onNewChat={onNewChat} />
      <div className={'composer' + (attachments.dragging ? ' dragging' : '')}>
        {attachments.dragging && (
          <div className="drop-overlay" role="status">
            <Icon name="paperclip" size={18} />
            <span>{s(attachments.canOriginal ? 'dropFiles' : 'dropPhotos')}</span>
          </div>
        )}
        {skills.menu}
        <AttachmentBar attachments={attachments} disabled={blocked} onInsertPhoto={images.insert} />
        <textarea
          ref={input}
          className="composer-input"
          value={draft}
          rows={1}
          enterKeyHint="enter"
          placeholder={chat.running && primary ? s('queuePlaceholder') : s('messagePlaceholder')}
          onPaste={attachments.onPaste}
          onChange={(event) => {
            setDraft(event.target.value)
            skills.onCaret(event)
          }}
          onSelect={skills.onCaret}
          onFocus={images.onFocus}
          onBlur={skills.onBlur}
          onKeyDown={onKeyDown}
          {...skills.fieldProps}
          disabled={blocked}
          aria-label={s('message')}
        />
        <div className="composer-bar">
          {attachments.enabled && (
            <>
              <input
                ref={attachments.picker}
                type="file"
                accept={attachments.accept}
                multiple
                hidden
                onChange={(event) => {
                  void attachments.addFiles(Array.from(event.target.files ?? []))
                  event.target.value = ''
                }}
              />
              <button
                type="button"
                className="attach-button"
                disabled={blocked || attachments.loading || !attachments.canPickMore}
                onClick={() => {
                  uiActions.record({ element: UIElementID.chatAttachOpen, action: 'open', category: 'chat', project: chat.project, chat: chat.id })
                  attachments.picker.current?.click()
                }}
                aria-label={attachLabel}
                title={attachLabel}
              >
                {attachments.loading ? <span className="spinner small" aria-hidden="true" /> : <Icon name="paperclip" size={16} />}
              </button>
            </>
          )}
          <div className="composer-chips">
            <ChatChips engine={engine} device={device} chat={chat} disabled={blocked}
              defaultBlocked={engine.isBlocked(chatKey(device.id, defaultColumn))}
              effectiveOptions={settingsSync.effectiveOptions}
              onConfigure={settingsSync.applyPatch}
              lang={language()} />
            {coordinatorHome && (coordinatorHome.coordinatorAgents ?? []).length > 1 && (
              <CoordinatorAgentChip key={coordinatorHome.id} engine={engine} device={device} chat={chat} home={coordinatorHome} disabled={blocked || !macOnline} />
            )}
          </div>
          <span className="composer-spacer" />
          <div className="composer-actions">
            {!voiceActiveHere && canInterrupt && canQueue && hasContent && (
              <button type="button" className="chip-button" onClick={() => void submit('interrupt')} disabled={blocked || settingsSync.waitingToSend || attachments.loading || tooLong}
                aria-label={s('interruptAndSend')} title={s('interruptAndSend')}>
                <Icon name="interrupt" size={13} />
                <span className="chip-label-desktop">{s('interruptAndSend')}</span>
              </button>
            )}
            <VoiceButton
              active={voiceActiveHere}
              disabled={!canDictate}
              macOnline={macOnline}
              onClick={() => {
                uiActions.record({ element: UIElementID.chatVoiceToggle, action: 'toggle', category: 'chat', project: chat.project, chat: chat.id, outcome: voiceActiveHere ? 'stop' : 'start' })
                void engine.toggleVoice(device.id, chat.id, appendDraft)
              }}
            />
            {!voiceActiveHere && (stops ? (
              <button type="button" className="round-button stop-button" onClick={stop} disabled={blocked} aria-label={s('stopResponse')} title={s('stopResponse')}>
                <Icon name="stop" size={11} />
              </button>
            ) : (
              <button
                type="button"
                className="round-button"
                onClick={() => primary && void submit(primary)}
                disabled={blocked || settingsSync.waitingToSend || attachments.loading || !hasContent || tooLong || !primary}
                aria-label={sendLabel}
                title={hint}
                aria-busy={sending || settingsSync.waitingToSend || undefined}
              >
                <Icon name="arrowUp" size={15} />
              </button>
            ))}
          </div>
        </div>
      </div>
      <ContextBar key={'context|' + key} chat={chat} compactBlocked={compactBlocked} onCompact={() => void engine.perform(() => commands.compactChat(base, chat.id))} />
    </div>
  )
}

/** The coordinator's agent. The Mac archives the conversation when it changes. */
function CoordinatorAgentChip({ engine, device, chat, home, disabled }: { engine: EngineLike; device: RemoteDevice; chat: RemoteChat; home: RemoteProject; disabled: boolean }) {
  const control = useControlCommand(engine, device.id, coordinatorAgentPrefix + home.id.toLowerCase())
  const agents = home.coordinatorAgents ?? [], current = chat.agent ?? home.coordinatorAgent ?? ''
  // An agent that the coordinator can no longer have is still its agent.
  const options = (current && !agents.includes(current) ? [current, ...agents] : agents).map((id) => ({ id, label: agentTitle({ agent: id }) }))
  return (
    <ChoiceMenu label={s('coordinatorAgent')} options={options} value={current} disabled={disabled || control.busy || home.canChangeCoordinatorAgent !== true} onChange={(agent) => {
      if (agent === current) return
      uiActions.record({ element: UIElementID.coordinatorAgentSelect, action: 'click', category: 'chat', project: chat.project, chat: chat.id, outcome: agent })
      void engine.perform((owner) => commands.setCoordinatorAgent({ owner, device: device.id, project: home.id }, agent, chat.id))
    }} />
  )
}

const showVerifyBuildUI = false // shortcut: hidden per user decision 2026-12-29 (screen 6 #3); keep code

const configureWaitTimeoutMs = 20_000

interface ActiveConfigure {
  id: string | null
  target: RemoteChatOptions
  confirmed: boolean
}

function optionsMatch(actual: RemoteChatOptions | undefined, target: RemoteChatOptions): boolean {
  if (!actual) return false
  if (actual.model !== target.model) return false
  if ((actual.role ?? null) !== (target.role ?? null)) return false
  if ((actual.access ?? null) !== (target.access ?? null)) return false
  if (target.effort != null && (actual.effort ?? null) !== target.effort) return false
  if (target.addOns != null && !sameAddOnSet(actual.addOns ?? [], target.addOns)) return false
  return true
}

/** Serializes chat role, add-on and model `configure` commands so consecutive clicks coalesce instead of racing against
 *  a stale `expected` snapshot, gates outgoing messages until the Mac confirms the change, and surfaces failures clearly. */
function useChatSettingsSync(engine: EngineLike, state: EngineState, deviceID: string, chat: RemoteChat) {
  const key = chatKey(deviceID, chat.id)
  const [active, setActive] = useState<ActiveConfigure | null>(null)
  const [queued, setQueued] = useState<RemoteChatOptions | null>(null)
  const [error, setError] = useState<StringKey | null>(null)
  const [waitingToSend, setWaitingToSend] = useState(false)

  const keyRef = useRef(key)
  const activeRef = useRef<ActiveConfigure | null>(null)
  const queuedRef = useRef<RemoteChatOptions | null>(null)
  const waitersRef = useRef<Array<(ok: boolean) => void>>([])
  const settingsRef = useRef<RemoteChatSettings | null | undefined>(chat.settings)
  const chatRef = useRef(chat)
  settingsRef.current = chat.settings
  chatRef.current = chat

  const resolveWaiters = useCallback((ok: boolean) => {
    const pending = waitersRef.current.splice(0)
    if (pending.length > 0) setWaitingToSend(false)
    for (const resolve of pending) resolve(ok)
  }, [])

  const clearPending = useCallback(() => {
    activeRef.current = null
    queuedRef.current = null
    setActive(null)
    setQueued(null)
  }, [])

  useEffect(() => {
    keyRef.current = key
    clearPending()
    setError(null)
    resolveWaiters(false)
    return () => {
      resolveWaiters(false)
    }
  }, [key, clearPending, resolveWaiters])

  const dispatchConfigure = useCallback((target: RemoteChatOptions, currentSettings: RemoteChatSettings) => {
    const currentChat = chatRef.current
    const currentKey = keyRef.current
    const nextActive: ActiveConfigure = { id: null, target, confirmed: false }
    activeRef.current = nextActive
    setActive(nextActive)
    setError(null)
    const base = { owner: engine.owner, device: deviceID, project: currentChat.project }
    void engine.perform(() => commands.configure(base, currentChat.id, target, currentSettings)).then((command) => {
      if (keyRef.current !== currentKey) return
      if (!command) {
        clearPending()
        setError(waitersRef.current.length > 0 ? 'settingsFailedNotSent' : 'settingsSendFailed')
        resolveWaiters(false)
        return
      }
      const updated: ActiveConfigure = { id: command.id, target, confirmed: false }
      activeRef.current = updated
      setActive(updated)
    })
  }, [engine, deviceID, clearPending, resolveWaiters])

  useEffect(() => {
    const current = activeRef.current
    if (!current || !current.id) return
    const command = state.commands.find((item) => item.id === current.id)
    if (!command || command.status === 'pending' || command.status === 'claimed') return

    if (command.status === 'rejected' || command.status === 'uncertain') {
      const hadWaiters = waitersRef.current.length > 0
      clearPending()
      setError(hadWaiters ? 'settingsFailedNotSent' : command.status === 'rejected' ? 'settingsRejected' : 'settingsUncertain')
      resolveWaiters(false)
      return
    }

    if (command.status === 'submitted') {
      const nextQueued = queuedRef.current
      if (!nextQueued || optionsMatch(current.target, nextQueued)) {
        clearPending()
        resolveWaiters(true)
        return
      }
      const freshSettings = settingsRef.current
      if (freshSettings && optionsMatch(freshSettings.options, current.target)) {
        queuedRef.current = null
        setQueued(null)
        if (optionsMatch(freshSettings.options, nextQueued)) {
          clearPending()
          resolveWaiters(true)
        } else {
          dispatchConfigure(nextQueued, freshSettings)
        }
      } else if (!current.confirmed) {
        const confirmed: ActiveConfigure = { ...current, confirmed: true }
        activeRef.current = confirmed
        setActive(confirmed)
      }
    }
  }, [active, state.commands, chat.settings, clearPending, dispatchConfigure, resolveWaiters])

  const applyPatch = useCallback((patch: Partial<RemoteChatOptions>) => {
    const currentSettings = settingsRef.current
    if (!currentSettings) return
    setError(null)
    const baseOptions = queuedRef.current ?? activeRef.current?.target ?? currentSettings.options
    const nextTarget: RemoteChatOptions = { ...baseOptions, ...patch }
    if (activeRef.current) {
      queuedRef.current = nextTarget
      setQueued(nextTarget)
      return
    }
    if (optionsMatch(currentSettings.options, nextTarget)) return
    dispatchConfigure(nextTarget, currentSettings)
  }, [dispatchConfigure])

  const waitForPending = useCallback((): Promise<boolean> => {
    if (!activeRef.current && !queuedRef.current) return Promise.resolve(true)
    setWaitingToSend(true)
    return new Promise<boolean>((resolve) => {
      let settled = false
      const finish = (ok: boolean) => {
        if (settled) return
        settled = true
        clearTimeout(timer)
        resolve(ok)
      }
      const timer = setTimeout(() => {
        const idx = waitersRef.current.indexOf(finish)
        if (idx >= 0) waitersRef.current.splice(idx, 1)
        if (waitersRef.current.length === 0) setWaitingToSend(false)
        setError('settingsFailedNotSent')
        finish(false)
      }, configureWaitTimeoutMs)
      waitersRef.current.push(finish)
    })
  }, [])

  return {
    effectiveOptions: queued ?? active?.target ?? chat.settings?.options,
    busy: active !== null || queued !== null,
    waitingToSend,
    error,
    clearError: useCallback(() => setError(null), []),
    applyPatch,
    waitForPending,
  }
}

/** The chat's role and model chips: editable via `configure` when idle and allowed by the Mac, read-only otherwise.
 *  `lang` only re-renders the memoized chips when the interface language changes. */
const ChatChips = memo(function ChatChips({ engine, device, chat, disabled, defaultBlocked, effectiveOptions, onConfigure }: {
  engine: EngineLike; device: RemoteDevice; chat: RemoteChat; disabled: boolean; defaultBlocked: boolean
  effectiveOptions?: RemoteChatOptions; onConfigure: (patch: Partial<RemoteChatOptions>) => void; lang: string
}) {
  const settings = chat.settings
  if (!settings) return null
  const displayOptions = effectiveOptions ?? settings.options
  const displaySettings = displayOptions === settings.options ? settings : { ...settings, options: displayOptions }
  const project = findProject(device, chat.project)
  const modelID = displayOptions.model
  const models = chatModels(project, chat)
  const model = [...models, ...(project?.models ?? []), ...(project?.newChatModels ?? [])].find((value) => value.id === modelID)
  const { roles, activeRole } = chatRoles(displaySettings)
  const roleID = activeRole
  const role = (settings.roles ?? []).find((value) => value.id === roleID)
  const full = (displayOptions.access ?? settings.projectAccess) === 'fullAccess' || roleID === 'operator'
  const provider = providerOf({ agent: chat.agent ?? model?.agent, id: modelID, name: model?.name })
  const canEdit = settings.canEdit && !chat.running && !chat.readOnly
  const base = { owner: engine.owner, device: device.id, project: chat.project }

  const onRoleChange = (nextRole: string) => {
    if (nextRole === roleID) return
    uiActions.record({ element: UIElementID.chatRoleSelect, action: 'click', category: 'chat', project: chat.project, chat: chat.id, outcome: nextRole })
    if (nextRole === settings.projectRole) {
      onConfigure({ role: null, access: null })
    } else {
      onConfigure({ role: nextRole, access: nextRole === 'operator' ? 'fullAccess' : 'standard' })
    }
  }

  const currentEffort = displayOptions.effort ?? model?.defaultEffort ?? null
  const onModelApply = (nextModel: string, _nextAgent: string | null, nextEffort: string | null) => {
    const modelChanged = Boolean(nextModel) && nextModel !== modelID
    const effortChanged = nextEffort !== null && nextEffort !== currentEffort
    if (!modelChanged && !effortChanged) return
    if (modelChanged) uiActions.record({ element: UIElementID.chatModelSelect, action: 'click', category: 'chat', project: chat.project, chat: chat.id, outcome: nextModel })
    if (effortChanged && nextEffort) uiActions.record({ element: UIElementID.chatEffortSelect, action: 'click', category: 'chat', project: chat.project, chat: chat.id, outcome: nextEffort })
    onConfigure({
      model: modelChanged ? nextModel : modelID,
      effort: effortChanged ? nextEffort : (modelChanged ? null : displayOptions.effort ?? null),
    })
  }

  const hint = chat.running ? s('chipBusy') : s('chipReadOnly')
  const addOns = settings.addOns ?? []
  const activeAddOns = displayOptions.addOns ?? settings.projectAddOns ?? []
  const activeAddOnOptions = addOns.filter((item) => activeAddOns.includes(item.id))
  const onToggleAddOn = (id: string) => {
    onConfigure({ addOns: toggleAddOn(addOns, activeAddOns, id) })
  }
  const editableRole = canEdit && (roles.length > 1 || addOns.length > 0) && roleID !== null
  const hasEfforts = (model?.efforts?.length ?? 0) > 0
  const editableModel = canEdit && (models.length > 1 || hasEfforts) && models.some((item) => item.id === modelID)
  const readOnlyModelLabel = modelID
    ? (currentEffort ? `${model?.name ?? modelID} · ${effortLabel(currentEffort)}` : (model?.name ?? modelID))
    : ''
  const readOnlyRoleTitle = (full ? s('accessFull') : s('accessStandard'))
    + (activeAddOnOptions.length > 0 ? ' · ' + activeAddOnOptions.map(addOnTitle).join(', ') : '')
    + ' · ' + hint

  return (
    <>
      <div className="composer-chip-pair">
        {editableRole ? (
          <RoleMenu
            roles={roles}
            value={roleID}
            onChange={onRoleChange}
            addOns={addOns}
            selectedAddOns={activeAddOns}
            onToggleAddOn={onToggleAddOn}
            closeOnToggleAddOn={false}
            disabled={disabled}
          />
        ) : role ? (
          <span className={'chip' + (full ? ' is-elevated' : '')} title={readOnlyRoleTitle}>
            <Icon name={full ? 'lockOpen' : 'lock'} size={13} label={full ? s('accessFull') : s('accessStandard')} />
            <span className="ellipsis">{role.name}</span>
            {activeAddOnOptions.map((item) => (
              <Icon key={item.id} name={addOnIcon(item)} size={12} />
            ))}
          </span>
        ) : null}
        {editableModel ? (
          <ModelMenu models={models} value={modelID} effort={currentEffort} onApply={onModelApply} disabled={disabled}
            defaultScope={project && !chat.coordinator ? {
              projectName: project.name,
              onMakeDefault: (projectOnly, nextModel, _agent, nextEffort) => void engine.perform(() => commands.setDefaultModel(base, nextModel, nextEffort, projectOnly)),
              disabled: defaultBlocked,
            } : undefined} />
        ) : modelID ? (
          <span className="chip chip-model" title={hint}>
            <ProviderIcon provider={provider} size={13} tinted />
            <span className="ellipsis">{readOnlyModelLabel}</span>
          </span>
        ) : null}
      </div>
      {showVerifyBuildUI && project?.supportsVerifyBuild && !chat.readOnly && (
        <button
          type="button"
          className={'chip' + (chat.skipVerifyBuild ? ' is-elevated' : '')}
          disabled={disabled}
          aria-pressed={Boolean(chat.skipVerifyBuild)}
          title={chat.skipVerifyBuild ? s('verifyBuildOffHint') : s('verifyBuildOnHint')}
          onClick={() => void engine.perform(() => commands.setSkipVerifyBuild(base, chat.id, !chat.skipVerifyBuild))}
        >
          <span className="ellipsis">{s('skipVerifyBuild')}</span>
        </button>
      )}
    </>
  )
})

interface CommandLineProps { state: EngineState; device: RemoteDevice; chat: RemoteChat; lang: string }

function sameCommandLineProps(prev: CommandLineProps, next: CommandLineProps): boolean {
  return (
    prev.device.id === next.device.id &&
    prev.chat.id === next.chat.id &&
    prev.lang === next.lang &&
    prev.state.commands === next.state.commands &&
    prev.state.own === next.state.own &&
    prev.state.receipts === next.state.receipts
  )
}

/** State of the latest stop or settings change this tab sent in the chat; fades once delivered. A message shows its own. */
const CommandLine = memo(function CommandLine({ state, device, chat }: CommandLineProps) {
  const command: RemoteCommand | undefined = latestOwnCommand(state, device.id, chat.id, ['send', 'queue', 'interrupt', 'stop', 'configure', 'restore', 'search'])
  const [hidden, setHidden] = useState<string | null>(null)
  const done = command?.status === 'submitted' || command?.status === 'stop_requested'
  useEffect(() => {
    if (!command || !done) return
    const timer = setTimeout(() => setHidden(command.id + command.status), 8000)
    return () => clearTimeout(timer)
  }, [command, done])
  if (!command || isMessageCommand(command) || (command.kind === 'configure' && statusTone(command.status) !== 'ok') || hidden === command.id + command.status) return null
  return <div className={'composer-note status-line ' + statusTone(command.status)} role="status">{commandStatusText(command)}</div>
}, sameCommandLineProps)
