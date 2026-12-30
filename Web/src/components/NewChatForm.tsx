import { useCallback, useEffect, useRef, useState, type FormEvent, type KeyboardEvent, type ReactNode } from 'react'
import { t } from '../i18n'
import { roleRefusalNotice, s } from '../i18n/strings'
import { commands, defaultModelPrefix, limits, utf8Length } from '../protocol/commands'
import { appendDictatedText } from '../protocol/dictation'
import { dropImageMarkers } from '../protocol/inlineImages'
import { withPastedTexts } from '../protocol/pastedText'
import { chatKey, creationKey } from '../protocol/receipts'
import { agentTitle, newChatModels, newChatRoles, sameAddOnSet, toggleAddOn } from '../protocol/snapshot'
import type { RemoteDevice, RemoteProject } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { AttachmentBar } from './AttachmentBar'
import { ControlStatus, VoiceBanner, VoiceButton, useAutosize } from './Composer'
import { ChoiceMenu, ModelMenu, RoleMenu, modelGroupKey } from './ComposerMenus'
import { DeliveryNotice } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { submitOnEnter } from './keys'
import { useSkillMenu } from './SkillMenu'
import { readNewChatDraft, writeNewChatDraft } from './storage'
import { Toolbar } from './Toolbar'
import { attachedToDraft, useAttachments } from './useAttachments'
import { useInlineImages } from './useInlineImages'
import { isCoarsePointer } from './useMediaQuery'

interface Props {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  projects: RemoteProject[]
  project: RemoteProject | undefined
  onSelectProject: (id: string) => void
  onOpen: (chat: string) => void
  onCancel: () => void
}

/** A new chat as the Mac app starts one: an empty transcript with a greeting, and the composer with role & model menus. */
export function NewChatForm({ engine, state, device, projects, project, onSelectProject, onOpen, onCancel }: Props) {
  const models = newChatModels(project)
  const { roles, defaultRole } = newChatRoles(project)
  const key = project ? creationKey(device.id, project.id) : ''
  const keyRef = useRef(key)
  keyRef.current = key
  const [modelChoice, setModelChoice] = useState<{ id: string; agent: string | null } | null>(null)
  const [effortChoice, setEffortChoice] = useState<string | null>(null)
  const [roleChoice, setRole] = useState('')
  const [addOnsChoice, setAddOnsChoice] = useState<string[] | null>(null)
  const [draftState, setDraftState] = useState(() => ({ key, text: readNewChatDraft(key) }))
  const text = draftState.key === key ? draftState.text : readNewChatDraft(key)
  if (draftState.key !== key) setDraftState({ key, text })
  const setText = useCallback((next: string | ((previous: string) => string)) => {
    const value = typeof next === 'function' ? next(readNewChatDraft(key)) : next
    writeNewChatDraft(key, value)
    if (key === keyRef.current) setDraftState({ key, text: value })
  }, [key])
  const field = useRef<HTMLTextAreaElement>(null)
  useAutosize(field, text)
  const addOns = project?.settings?.addOns ?? []
  const projectAddOns = project?.settings?.projectAddOns ?? []
  const selectedAddOns = addOnsChoice ?? projectAddOns
  const selectedModel =
    (modelChoice
      ? models.find((value) => value.id === modelChoice.id && (!modelChoice.agent || modelGroupKey(value) === modelChoice.agent.toLowerCase()))
      : undefined)
    ?? models.find((value) => value.id === project?.settings?.options.model)
    ?? models[0]
  const model = selectedModel?.id ?? ''
  const modelAgent = selectedModel ? modelGroupKey(selectedModel) : null
  const modelEfforts = selectedModel?.efforts ?? []
  const projectDefaultEffort = selectedModel?.id === project?.settings?.options.model ? (project?.settings?.options.effort ?? null) : null
  const defaultEffort = (projectDefaultEffort && modelEfforts.includes(projectDefaultEffort) ? projectDefaultEffort : null)
    ?? selectedModel?.defaultEffort
    ?? modelEfforts[0]
    ?? null
  const effort = (effortChoice && modelEfforts.includes(effortChoice) ? effortChoice : null) ?? defaultEffort
  const role = roles.some((value) => value.id === roleChoice) ? roleChoice : defaultRole ?? ''
  const selectProject = (id: string) => {
    const nextKey = creationKey(device.id, id)
    if (nextKey !== key) {
      const targetDraft = readNewChatDraft(nextKey)
      if (text !== '' && targetDraft === '') {
        // Carry the typed message over when switching to a project without its own draft. The photos stay behind.
        writeNewChatDraft(nextKey, dropImageMarkers(text, 0))
        writeNewChatDraft(key, '')
      }
    }
    // The role and add-ons must not carry their access over to another project.
    setModelChoice(null)
    setEffortChoice(null)
    setRole('')
    setAddOnsChoice(null)
    onSelectProject(id)
  }
  const voiceChatID = project ? 'create:' + project.id.toLowerCase() : ''
  const blocked = key ? engine.isBlocked(key) : true
  const macOnline = state.macs.has(device.id.toLowerCase())
  const voiceActiveHere = Boolean(key) && state.voice.key === key
  const voiceBusyElsewhere = state.voice.key !== null && !voiceActiveHere
  const canDictate = voiceActiveHere || (Boolean(project) && macOnline && !blocked && !voiceBusyElsewhere)
  const appendText = (words: string) => setText((previous) => appendDictatedText(previous, words))
  useEffect(() => () => { if (key) engine.cancelVoice(key) }, [engine, key])
  const canOriginal = Boolean(project && model && (project.attachmentVersion ?? 0) >= 1)
  const images = useInlineImages(field, text, setText)
  const attachments = useAttachments(
    key,
    { canPhotos: Boolean(project && model), canOriginal, canAnyFile: (project?.attachmentVersion ?? 0) >= 2 },
    () => !key || engine.isBlocked(key),
    images,
  )
  // Photos do not survive a reload, so their markers in the saved text name nothing.
  useEffect(() => setText((previous) => dropImageMarkers(previous, attachedToDraft(key).photos)), [key, setText])
  const skills = useSkillMenu({ engine, device: device.id, project: project?.id, agent: modelAgent, field, text, setText, disabled: blocked })
  const unmet = project?.roleRefusals?.[modelAgent ?? '']?.[role] ?? []
  const hasContent = text.trim() !== '' || attachments.hasAttachments
  const body = withPastedTexts(text, attachments.pastedBlocks)
  const tooLong = utf8Length(body) > limits.textBytes

  const submit = async (event: FormEvent) => {
    event.preventDefault()
    if (!project || !model || !hasContent || blocked || attachments.loading || tooLong || voiceActiveHere || unmet.length > 0) return
    const sentPhotos = attachments.photos
    const sentOriginal = attachments.original
    const sentTexts = attachments.pastedTexts
    const command = await engine.perform((owner) => {
      const explicitEffort = effort && effort !== selectedModel?.defaultEffort ? effort : null
      const explicitAddOns = addOnsChoice != null && !sameAddOnSet(addOnsChoice, projectAddOns) ? addOnsChoice : null
      const value = commands.create({ owner, device: device.id, project: project.id }, body, {
        model,
        effort: explicitEffort,
        role: role || null,
        addOns: explicitAddOns,
      })
      if (sentPhotos.length) value.photos = sentPhotos
      return value
    }, attachments.upload)
    if (command) {
      uiActions.record({ element: UIElementID.chatCreate, action: 'submit', category: 'chat', project: project.id, chat: command.chat, outcome: model })
      attachments.clearSent(sentPhotos, sentOriginal, sentTexts)
      // Text typed meanwhile stays.
      setText((current) => (current === text ? '' : current))
      onOpen(command.chat)
    }
  }

  if (projects.length === 0) {
    return (
      <FormPage title={s('newChatTitle')} onCancel={onCancel}>
        <EmptyState icon="folder" title={s('newChatTitle')} text={s('noProjects')} />
      </FormPage>
    )
  }
  const sending = state.inFlight.has(key)
  const attachLabel = attachments.loading
    ? s('preparingPhotos')
    : canOriginal ? s('attachFiles') : s('attachPhotos')

  return (
    <FormPage title={s('newChatTitle')} subtitle={project?.name} onCancel={onCancel}>
      <EmptyState
        icon="bubbles"
        title={s('newChatHeadline')}
        text={project ? t(`Первое сообщение создаст новый чат в папке «${project.name}»`, `Your first message will create a new chat in “${project.name}”`) : undefined}
      >
        <div className="project-field">
          <span aria-hidden="true">{s('project')}</span>
          <ChoiceMenu
            icon="folder"
            label={s('project')}
            options={projects.map((item) => ({ id: item.id, label: item.name }))}
            value={project?.id ?? ''}
            onChange={selectProject}
            disabled={sending || attachments.loading}
            direction="down"
            triggerClassName="project-picker"
          />
        </div>
      </EmptyState>
      <form className="dock" onSubmit={submit} onKeyDown={cancelOnEscape(onCancel)}>
        {attachments.error && (
          <div role="alert" className="composer-status bad">
            <span className="ellipsis">{s(attachments.error)}</span>
            <button type="button" className="icon-button small" onClick={attachments.clearError} aria-label={s('dismiss')} title={s('dismiss')}>
              <Icon name="close" size={12} />
            </button>
          </div>
        )}
        {models.length === 0 && <div className="composer-note bad">{s('noModels')}</div>}
        {selectedModel && unmet.length > 0 && (
          <div className="composer-note bad with-icon" role="alert">
            <Icon name="warning" size={13} />
            <span>
              {roleRefusalNotice(agentTitle({ agent: modelAgent }), roles.find((value) => value.id === role)?.name ?? role, unmet,
                roles.find((value) => value.id === 'developer')?.name ?? t('Разработчик', 'Developer'))}
            </span>
          </div>
        )}
        {tooLong && <div className="composer-note bad" role="alert">{s('textTooLong')}</div>}
        {key && <DeliveryNotice engine={engine} state={state} keyValue={key} />}
        {project && <ControlStatus engine={engine} state={state} device={device} column={defaultModelPrefix + project.id.toLowerCase()} label={s('defaultModel')} />}
        <VoiceBanner voice={state.voice} active={voiceActiveHere} />
        {blocked && key && state.receipts.blocking(key) && <div className="composer-note">{s('creationPending')}</div>}
        <div className={'composer' + (attachments.dragging ? ' dragging' : '')}>
          {attachments.dragging && (
            <div className="drop-overlay" role="status">
              <Icon name="paperclip" size={18} />
              <span>{s(canOriginal ? 'dropFiles' : 'dropPhotos')}</span>
            </div>
          )}
          {skills.menu}
          <AttachmentBar attachments={attachments} disabled={blocked} onInsertPhoto={images.insert} />
          <textarea
            ref={field}
            className="composer-input"
            rows={1}
            enterKeyHint="enter"
            value={text}
            placeholder={s('firstMessagePlaceholder')}
            aria-label={s('firstMessage')}
            onPaste={attachments.onPaste}
            onChange={(event) => {
              setText(event.target.value)
              skills.onCaret(event)
            }}
            onSelect={skills.onCaret}
            onFocus={images.onFocus}
            onBlur={skills.onBlur}
            {...skills.fieldProps}
            onKeyDown={(event) => {
              if (skills.onKeyDown(event)) return
              if (event.key === 'Escape' && voiceActiveHere) {
                event.preventDefault()
                engine.cancelVoice(key)
                return
              }
              submitOnEnter(event)
            }}
            autoFocus={!isCoarsePointer()}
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
                  disabled={blocked || attachments.loading || !attachments.canPickMore || !model}
                  onClick={() => attachments.picker.current?.click()}
                  aria-label={attachLabel}
                  title={attachLabel}
                >
                  {attachments.loading ? <span className="spinner small" aria-hidden="true" /> : <Icon name="paperclip" size={16} />}
                </button>
              </>
            )}
            <div className="composer-chips">
              {roles.length > 0 && (
                <RoleMenu
                  roles={roles}
                  value={role}
                  onChange={(nextRole) => {
                    if (nextRole !== role) uiActions.record({ element: UIElementID.chatRoleSelect, action: 'click', category: 'chat', project: project?.id, outcome: nextRole })
                    setRole(nextRole)
                  }}
                  addOns={addOns}
                  selectedAddOns={selectedAddOns}
                  onToggleAddOn={(id) => setAddOnsChoice((previous) => toggleAddOn(addOns, previous ?? projectAddOns, id))}
                  closeOnToggleAddOn={false}
                  disabled={blocked}
                />
              )}
              <ModelMenu
                models={models}
                value={model}
                agent={modelAgent}
                effort={effort}
                onApply={(id, nextAgent, nextEffort) => {
                  if (id !== model) uiActions.record({ element: UIElementID.chatModelSelect, action: 'click', category: 'chat', project: project?.id, outcome: id })
                  if (nextEffort && nextEffort !== effort) uiActions.record({ element: UIElementID.chatEffortSelect, action: 'click', category: 'chat', project: project?.id, outcome: nextEffort })
                  setModelChoice({ id, agent: nextAgent })
                  setEffortChoice(nextEffort)
                }}
                disabled={blocked || models.length === 0}
                defaultScope={project && {
                  projectName: project.name,
                  onMakeDefault: (projectOnly, id, _agent, nextEffort) => void engine.perform((owner) =>
                    commands.setDefaultModel({ owner, device: device.id, project: project.id }, id, nextEffort, projectOnly)),
                  disabled: engine.isBlocked(chatKey(device.id, defaultModelPrefix + project.id.toLowerCase())),
                }}
              />
            </div>
            <span className="composer-spacer" />
            <div className="composer-actions">
              <VoiceButton
                active={voiceActiveHere}
                disabled={!canDictate}
                macOnline={macOnline}
                onClick={() => voiceChatID && void engine.toggleVoice(device.id, voiceChatID, appendText)}
              />
              {!voiceActiveHere && (
                <button
                  type="submit"
                  className="round-button"
                  disabled={!model || !hasContent || blocked || attachments.loading || tooLong || unmet.length > 0}
                  aria-label={s('startChat')}
                  title={s('startChat')}
                  aria-busy={sending || undefined}
                >
                  <Icon name="arrowUp" size={15} />
                </button>
              )}
            </div>
          </div>
        </div>
      </form>
    </FormPage>
  )
}

/** Escape leaves the page, as closing a sheet on the Mac. */
export function cancelOnEscape(onCancel: () => void) {
  return (event: KeyboardEvent) => {
    if (event.key !== 'Escape' || event.defaultPrevented) return
    event.preventDefault()
    onCancel()
  }
}

/** A page with the toolbar, a centered greeting and the composer at the bottom. */
export function FormPage({ title, subtitle, onCancel, children }: { title: string; subtitle?: string; onCancel: () => void; children: ReactNode }) {
  return (
    <section className="chat">
      <Toolbar title={title} subtitle={subtitle}>
        <button type="button" className="button text" onClick={onCancel}>{s('cancel')}</button>
      </Toolbar>
      {children}
    </section>
  )
}
