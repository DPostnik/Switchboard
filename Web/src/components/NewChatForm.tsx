import { useRef, useState, type FormEvent, type KeyboardEvent, type ReactNode } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { commands, limits, utf8Length } from '../protocol/commands'
import { creationKey } from '../protocol/receipts'
import { agentTitle, newChatModels, newChatRoles } from '../protocol/snapshot'
import type { RemoteDevice, RemoteProject } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { AttachmentBar } from './AttachmentBar'
import { useAutosize } from './Composer'
import { DeliveryNotice } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { Icon, type IconName } from './Icon'
import { submitOnEnter } from './keys'
import { Toolbar } from './Toolbar'
import { useAttachments } from './useAttachments'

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

/** A new chat as the Mac app starts one: an empty transcript with a greeting, and the composer with its chips. */
export function NewChatForm({ engine, state, device, projects, project, onSelectProject, onOpen, onCancel }: Props) {
  const models = newChatModels(project)
  const { roles, defaultRole } = newChatRoles(project)
  const [modelChoice, setModel] = useState('')
  const [roleChoice, setRole] = useState('')
  const [text, setText] = useState('')
  const field = useRef<HTMLTextAreaElement>(null)
  useAutosize(field, text)
  const model = models.some((value) => value.id === modelChoice) ? modelChoice
    : models.find((value) => value.id === project?.settings?.options.model)?.id ?? models[0]?.id ?? ''
  const role = roles.some((value) => value.id === roleChoice) ? roleChoice : defaultRole ?? ''
  const key = project ? creationKey(device.id, project.id) : ''
  const blocked = key ? engine.isBlocked(key) : true
  const canOriginal = Boolean(project && model && project.attachmentVersion === 1)
  const attachments = useAttachments(
    key,
    { canPhotos: Boolean(project && model), canOriginal },
    () => !key || engine.isBlocked(key),
  )
  const hasContent = text.trim() !== '' || attachments.hasAttachments
  const tooLong = utf8Length(text) > limits.textBytes

  const submit = async (event: FormEvent) => {
    event.preventDefault()
    if (!project || !model || !hasContent || blocked || attachments.loading || tooLong) return
    const sentPhotos = attachments.photos
    const sentOriginal = attachments.original
    const command = await engine.perform((owner) => {
      const value = commands.create({ owner, device: device.id, project: project.id }, text, { model, role: role || null })
      if (sentPhotos.length) value.photos = sentPhotos
      return value
    }, attachments.upload)
    if (command) {
      attachments.clearSent(sentPhotos, sentOriginal)
      setText('')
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
      />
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
        {tooLong && <div className="composer-note bad" role="alert">{s('textTooLong')}</div>}
        {key && <DeliveryNotice engine={engine} state={state} keyValue={key} />}
        {blocked && key && state.receipts.blocking(key) && <div className="composer-note">{s('creationPending')}</div>}
        <div className={'composer' + (attachments.dragging ? ' dragging' : '')}>
          {attachments.dragging && (
            <div className="drop-overlay" role="status">
              <Icon name="paperclip" size={18} />
              <span>{s(canOriginal ? 'dropFiles' : 'dropPhotos')}</span>
            </div>
          )}
          <AttachmentBar attachments={attachments} disabled={blocked} />
          <textarea
            ref={field}
            className="composer-input"
            rows={1}
            value={text}
            placeholder={s('firstMessagePlaceholder')}
            aria-label={s('firstMessage')}
            onPaste={attachments.onPaste}
            onChange={(event) => setText(event.target.value)}
            onKeyDown={submitOnEnter}
            autoFocus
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
              <ChipSelect icon="folder" label={s('project')} value={project?.id ?? ''} onChange={(value) => { onSelectProject(value); setModel(''); setRole('') }}>
                {projects.map((value) => <option key={value.id} value={value.id}>{value.name}</option>)}
              </ChipSelect>
              {roles.length > 0 && (
                <ChipSelect icon="lock" label={s('role')} value={role} onChange={setRole}>
                  {roles.map((value) => <option key={value.id} value={value.id}>{value.name}</option>)}
                </ChipSelect>
              )}
              <ChipSelect icon="sparkle" label={s('model')} value={model} onChange={setModel} disabled={models.length === 0}>
                {models.map((value) => <option key={value.id} value={value.id}>{value.name} · {agentTitle(value)}</option>)}
              </ChipSelect>
            </div>
            <span className="composer-spacer" />
            <div className="composer-actions">
              <button
                type="submit"
                className="round-button"
                disabled={!model || !hasContent || blocked || attachments.loading || tooLong}
                aria-label={s('startChat')}
                title={s('startChat')}
                aria-busy={sending || undefined}
              >
                <Icon name="arrowUp" size={15} />
              </button>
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

/** A native select drawn as a composer chip: icon, current value, chevron. */
export function ChipSelect({ icon, label, value, onChange, disabled = false, children }: { icon: IconName; label: string; value: string; onChange: (value: string) => void; disabled?: boolean; children: ReactNode }) {
  return (
    <label className={'chip chip-select' + (disabled ? ' disabled' : '')} title={label}>
      <Icon name={icon} size={13} />
      <select value={value} onChange={(event) => onChange(event.target.value)} disabled={disabled} aria-label={label}>{children}</select>
      <svg className="chip-chevron" width="8" height="8" viewBox="0 0 8 8" aria-hidden="true"><path d="M1.5 3 4 5.5 6.5 3" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" /></svg>
    </label>
  )
}
