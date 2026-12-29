import { useEffect, useRef, useState, type FormEvent } from 'react'
import { s } from '../i18n/strings'
import { commands, limits } from '../protocol/commands'
import { appendDictatedText } from '../protocol/dictation'
import { creationKey } from '../protocol/receipts'
import type { RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import { VoiceBanner, VoiceButton, useAutosize } from './Composer'
import { ChoiceMenu } from './ComposerMenus'
import { DeliveryNotice } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { Icon } from './Icon'
import { submitOnEnter } from './keys'
import { cancelOnEscape, FormPage } from './NewChatForm'
import { isCoarsePointer } from './useMediaQuery'

interface Props {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  initialProject: string
  onOpen: (chat: string) => void
  onCancel: () => void
}

/** "Find in archive": starts a read-only chat-search agent on the Mac in the chosen project. */
export function SearchForm({ engine, state, device, initialProject, onOpen, onCancel }: Props) {
  const projects = device.snapshot.projects.filter((project) => project.canUseWeb === true && project.canSearchChats === true)
  const [projectID, setProjectID] = useState(() => (projects.some((project) => project.id === initialProject) ? initialProject : projects[0]?.id ?? ''))
  const project = projects.find((value) => value.id === projectID)
  const [text, setText] = useState('')
  const field = useRef<HTMLTextAreaElement>(null)
  useAutosize(field, text)
  const key = project ? creationKey(device.id, project.id) : ''
  const voiceChatID = project ? 'create:' + project.id.toLowerCase() : ''
  const blocked = key ? engine.isBlocked(key) : true
  const macOnline = state.macs.has(device.id.toLowerCase())
  const voiceActiveHere = Boolean(key) && state.voice.key === key
  const voiceBusyElsewhere = state.voice.key !== null && !voiceActiveHere
  const canDictate = voiceActiveHere || (Boolean(project) && macOnline && !blocked && !voiceBusyElsewhere)
  const appendText = (words: string) => setText((previous) => appendDictatedText(previous, words))
  useEffect(() => () => { if (key) engine.cancelVoice(key) }, [engine, key])
  const tooLong = [...text.trim()].length > limits.searchCharacters

  const submit = async (event: FormEvent) => {
    event.preventDefault()
    if (!project || text.trim() === '' || blocked || tooLong || voiceActiveHere) return
    const command = await engine.perform((owner) => commands.search({ owner, device: device.id, project: project.id }, text))
    if (command) {
      uiActions.record({ element: UIElementID.searchSubmit, action: 'submit', category: 'navigation', project: project.id, chat: command.chat })
      setText('')
      onOpen(command.chat)
    }
  }

  if (projects.length === 0) {
    return (
      <FormPage title={s('searchTitle')} onCancel={onCancel}>
        <EmptyState icon="search" title={s('searchTitle')} text={s('noSearchProjects')} />
      </FormPage>
    )
  }
  return (
    <FormPage title={s('searchTitle')} subtitle={project?.name} onCancel={onCancel}>
      <EmptyState icon="search" title={s('searchTitle')} text={s('searchLead')} />
      <form className="dock" onSubmit={submit} onKeyDown={cancelOnEscape(onCancel)}>
        {tooLong && <div className="composer-note bad" role="alert">{s('searchTooLong')}</div>}
        {key && <DeliveryNotice engine={engine} state={state} keyValue={key} />}
        <VoiceBanner voice={state.voice} active={voiceActiveHere} />
        <div className="composer">
          <textarea ref={field} className="composer-input" rows={1} enterKeyHint="enter" value={text} placeholder={s('searchPlaceholder')} aria-label={s('searchRequest')}
            onChange={(event) => setText(event.target.value)} onKeyDown={(event) => {
              if (event.key === 'Escape' && voiceActiveHere) {
                event.preventDefault()
                engine.cancelVoice(key)
                return
              }
              submitOnEnter(event)
            }} autoFocus={!isCoarsePointer()} />
          <div className="composer-bar">
            <ChoiceMenu
              icon="folder"
              label={s('project')}
              options={projects.map((value) => ({ id: value.id, label: value.name }))}
              value={projectID}
              onChange={setProjectID}
              disabled={blocked}
            />
            <span className="composer-spacer" />
            <div className="composer-actions">
              <VoiceButton
                active={voiceActiveHere}
                disabled={!canDictate}
                macOnline={macOnline}
                onClick={() => voiceChatID && void engine.toggleVoice(device.id, voiceChatID, appendText)}
              />
              {!voiceActiveHere && (
                <button type="submit" className="round-button" disabled={text.trim() === '' || blocked || tooLong}
                  aria-label={s('startSearch')} title={s('startSearch')} aria-busy={state.inFlight.has(key) || undefined}>
                  <Icon name="search" size={15} />
                </button>
              )}
            </div>
          </div>
        </div>
      </form>
    </FormPage>
  )
}
