import { useMemo, useState } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { commands, limits, utf8Length } from '../protocol/commands'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import {
  availableHandoffAgents,
  effortMenuOptions,
  effortsForHandoffModel,
  handoffCommandModelFields,
  handoffSelectionIssueText,
  initialHandoffSelection,
  modelMenuOptions,
  modelsForHandoffAgent,
  reconcileHandoffSelection,
  type HandoffModelSelection,
} from '../protocol/handoffModelSelection'
import { chatKey } from '../protocol/receipts'
import { agentTitle, findProject } from '../protocol/snapshot'
import type { RemoteChat, RemoteDevice, RemoteHandoffProposal } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { ChoiceMenu, type ChoiceOption } from './ComposerMenus'
import type { EngineLike } from './engineLike'
import { commandStatusText, statusTone } from './format'
import { Icon } from './Icon'
import { handoffCommand } from './selectors'
import { SheetModal } from './SheetModal'
import { useNow } from './useNow'

interface Props {
  engine: EngineLike
  state: EngineState
  device: RemoteDevice
  chat: RemoteChat
  proposal: RemoteHandoffProposal
  position: number
  total: number
}

const defaultRoleValue = ''

/** A staged `prepare_handoff` proposal: a one-row pill above the composer, with every setting in a sheet. */
export function HandoffCard({ engine, state, device, chat, proposal, position, total }: Props) {
  const [editing, setEditing] = useState(false)
  const remoteHidden = proposal.hidden === true
  const [optimisticHidden, setOptimisticHidden] = useState<{ base: boolean; value: boolean } | null>(null)
  const hidden = optimisticHidden && optimisticHidden.base === remoteHidden ? optimisticHidden.value : remoteHidden
  const [projectID, setProjectID] = useState(proposal.targetProjectID)
  const [roleID, setRoleID] = useState(defaultRoleValue)
  const [title, setTitle] = useState(proposal.title)
  const [prompt, setPrompt] = useState(proposal.prompt)
  const [useWorktree, setUseWorktree] = useState(proposal.useWorktree === true)

  const sourceProject = findProject(device, chat.project)
  const selectedProject = findProject(device, projectID)
  const projectShared = selectedProject !== undefined

  const projectOptions = useMemo<ChoiceOption[]>(() => {
    const list: ChoiceOption[] = device.snapshot.projects.map((project) => ({ id: project.id, label: project.name }))
    const initialID = proposal.targetProjectID
    if (!list.some((item) => item.id.toLowerCase() === initialID.toLowerCase())) {
      list.unshift({ id: initialID, label: proposal.targetProjectName })
    }
    return list
  }, [device.snapshot.projects, proposal.targetProjectID, proposal.targetProjectName])

  const activeProjectID = projectOptions.find((item) => item.id.toLowerCase() === projectID.toLowerCase())?.id ?? projectOptions[0]?.id ?? projectID

  const agentOptions = useMemo(
    () => availableHandoffAgents(selectedProject, sourceProject, proposal.defaultAgent),
    [selectedProject, sourceProject, proposal.defaultAgent],
  )
  const [selection, setSelection] = useState<HandoffModelSelection>(() => initialHandoffSelection({
    targetProject: findProject(device, proposal.targetProjectID),
    fallbackProject: sourceProject,
    chat,
    savedAgent: proposal.defaultAgent,
    savedModel: proposal.defaultModel,
    savedEffort: proposal.defaultEffort,
    hasSavedApproval: Boolean(proposal.defaultModel || proposal.defaultEffort),
    hasSuggestedSelection: proposal.hasSuggestedSelection === true,
  }))
  const [userEditedSelection, setUserEditedSelection] = useState(false)
  const [roleAddOns, setRoleAddOns] = useState<string[]>(() => {
    if (proposal.defaultRoleAddOns != null) return [...proposal.defaultRoleAddOns]
    const initialProject = findProject(device, proposal.targetProjectID)
    return [...(initialProject?.settings?.projectAddOns ?? [])]
  })
  const [hasExplicitAddOns, setHasExplicitAddOns] = useState(() => proposal.defaultRoleAddOns != null)
  const [skipVerifyBuild, setSkipVerifyBuild] = useState(() => proposal.defaultSkipVerifyBuild === true)
  const supportsVerifyBuild = Boolean(selectedProject?.supportsVerifyBuild ?? proposal.supportsVerifyBuild)
  const reconciledSelection = useMemo(
    () => reconcileHandoffSelection(selection, selectedProject, sourceProject, agentOptions),
    [selection, selectedProject, sourceProject, agentOptions],
  )
  const agentModels = useMemo(
    () => modelsForHandoffAgent(selectedProject, sourceProject, reconciledSelection.agent),
    [selectedProject, sourceProject, reconciledSelection.agent],
  )
  const modelOptions = useMemo(
    () => modelMenuOptions(selectedProject, agentModels),
    [selectedProject, agentModels],
  )
  const { efforts, defaultEffort } = useMemo(
    () => effortsForHandoffModel(selectedProject, agentModels, reconciledSelection.model),
    [selectedProject, agentModels, reconciledSelection.model],
  )
  const effortOptions = useMemo(
    () => effortMenuOptions(efforts, defaultEffort),
    [efforts, defaultEffort],
  )

  const handleProjectChange = (nextProjectID: string) => {
    setProjectID(nextProjectID)
    const nextProject = findProject(device, nextProjectID)
    setSelection((current) => reconcileHandoffSelection(current, nextProject, sourceProject))
  }
  const handleAgentChange = (nextAgent: string) => {
    setUserEditedSelection(true)
    setSelection((current) => reconcileHandoffSelection({ ...current, agent: nextAgent }, selectedProject, sourceProject, agentOptions))
  }
  const handleModelChange = (nextModel: string) => {
    setUserEditedSelection(true)
    setSelection((current) => reconcileHandoffSelection({ ...current, model: nextModel }, selectedProject, sourceProject, agentOptions))
  }
  const handleEffortChange = (nextEffort: string) => {
    setUserEditedSelection(true)
    setSelection((current) => reconcileHandoffSelection({ ...current, effort: nextEffort }, selectedProject, sourceProject, agentOptions))
  }

  const roleOptions = useMemo<ChoiceOption[]>(() => {
    const roles = selectedProject?.settings?.roles ?? sourceProject?.settings?.roles ?? []
    const defaultRoleID = selectedProject?.settings?.projectRole ?? null
    const defaultRoleName = defaultRoleID ? roles.find((role) => role.id === defaultRoleID)?.name : null
    const inheritedLabel = defaultRoleName
      ? t(`По умолчанию (${defaultRoleName})`, `Default (${defaultRoleName})`)
      : s('handoffProjectDefault')
    return [{ id: defaultRoleValue, label: inheritedLabel }, ...roles.map((role) => ({ id: role.id, label: role.name }))]
  }, [selectedProject, sourceProject])

  const activeRole = roleOptions.some((item) => item.id === roleID) ? roleID : defaultRoleValue

  const response = handoffCommand(state, device.id, chat.id, proposal.id)
  const pendingCommand = response !== undefined && response.status !== 'rejected'
  const launching = proposal.launching === true || (pendingCommand && response.status !== 'submitted')
  const locked = engine.isBlocked(chatKey(device.id, chat.id)) || proposal.launching === true || pendingCommand

  const activeSelectionIssue = !userEditedSelection && proposal.selectionIssue ? proposal.selectionIssue : null
  const trimmedTitle = title.trim()
  const trimmedPrompt = prompt.trim()
  const promptTooLong = utf8Length(trimmedPrompt) > limits.handoffPromptBytes
  const canLaunch = !locked && !activeSelectionIssue && trimmedTitle.length > 0 && trimmedPrompt.length > 0 && !promptTooLong
  const base = { owner: engine.owner, device: device.id, project: chat.project }
  const hasCountdown = Boolean(proposal.planID && (proposal.countdownFireAt || proposal.countdownSeconds != null))
  const now = useNow(500, hasCountdown)
  const countdownRemaining = (() => {
    if (!hasCountdown) return null
    if (proposal.countdownFireAt) {
      const fireMs = Date.parse(proposal.countdownFireAt)
      if (Number.isFinite(fireMs)) {
        return Math.max(1, Math.ceil((fireMs - now) / 1000))
      }
    }
    return proposal.countdownSeconds != null ? Math.max(1, proposal.countdownSeconds) : null
  })()

  const pauseCountdown = () => {
    if (!proposal.planID || engine.isBlocked(chatKey(device.id, chat.id))) return
    void engine.perform(() => commands.handoffPlanPause(base, chat.id, proposal.planID!))
  }

  const toggleHidden = (next: boolean) => {
    setEditing(false)
    setOptimisticHidden({ base: remoteHidden, value: next })
    uiActions.record({
      element: UIElementID.handoffHide,
      action: 'toggle',
      category: 'handoff',
      project: chat.project,
      chat: chat.id,
      target: proposal.id,
      outcome: next ? 'hide' : 'show',
    })
    void engine.perform(() => commands.setHandoffHidden(base, chat.id, proposal.id, next))
  }

  const dismiss = () => {
    if (locked) return
    setEditing(false)
    uiActions.record({ element: UIElementID.handoffDismiss, action: 'dismiss', category: 'handoff', friction: 'handoff_dismissed', project: chat.project, chat: chat.id, target: proposal.id })
    void engine.perform(() => commands.dismissHandoff(base, chat.id, proposal.id))
  }

  const launch = () => {
    if (!canLaunch) return
    setEditing(false)
    uiActions.record({ element: UIElementID.handoffLaunch, action: 'click', category: 'handoff', project: activeProjectID, chat: chat.id, target: proposal.id })
    void engine.perform(() => commands.launchHandoff(base, chat.id, {
      id: proposal.id,
      project: activeProjectID,
      agent: reconciledSelection.agent,
      role: activeRole || null,
      ...handoffCommandModelFields(reconciledSelection),
      ...(hasExplicitAddOns ? { roleAddOns: ['mail', 'userChrome'].filter((id) => roleAddOns.includes(id)) } : {}),
      ...(supportsVerifyBuild ? { skipVerifyBuild } : {}),
      title: [...trimmedTitle].slice(0, limits.handoffTitleLength).join(''),
      prompt: trimmedPrompt,
      worktree: useWorktree || undefined,
    }))
  }

  const stepLabel = proposal.stepPosition != null && proposal.totalSteps != null
    ? t(`Шаг ${proposal.stepPosition}/${proposal.totalSteps}`, `Step ${proposal.stepPosition}/${proposal.totalSteps}`)
    : null
  const modelLabel = (reconciledSelection.model && modelOptions.find((item) => item.id === reconciledSelection.model)?.label)
    || agentTitle(reconciledSelection)
  const projectLabel = projectOptions.find((item) => item.id === activeProjectID)?.label
  const problem = activeSelectionIssue ? handoffSelectionIssueText(activeSelectionIssue) : promptTooLong ? s('handoffPromptTooLong') : null

  if (hidden) {
    return (
      <div className="handoff-chip handoff-card" role="group" aria-label={s('handoffCardTitle')}>
        <span className="handoff-chip-icon"><Icon name="external" size={14} /></span>
        <span className="handoff-chip-title ellipsis" title={trimmedTitle}>{trimmedTitle || s('handoffCardTitle')}</span>
        {countdownRemaining != null && (
          <button type="button" className="handoff-countdown-badge" onClick={pauseCountdown} title={s('handoffPlanPause')}
            aria-label={t(`Автозапуск через ${countdownRemaining} с. Поставить на паузу`, `Auto-launching in ${countdownRemaining}s. Pause`)}>
            <span aria-hidden="true">❚❚</span> {t(`${countdownRemaining} с`, `${countdownRemaining}s`)}
          </button>
        )}
        {total > 1 && <span className="card-counter">{t(`${position} из ${total}`, `${position} of ${total}`)}</span>}
        <button
          type="button"
          className="button small handoff-chip-expand"
          aria-expanded={false}
          aria-label={s('handoffShow')}
          title={s('handoffShowHint')}
          onClick={() => toggleHidden(false)}
        >
          {s('handoffShow')}
          <Icon name="chevronRight" size={12} className="chevron-up" />
        </button>
      </div>
    )
  }

  return (
    <div className="dock-pill handoff-card" role="group" aria-label={s('handoffCardTitle')}>
      <span className="dock-pill-icon"><Icon name="external" size={16} /></span>
      <div className="dock-pill-text">
        <strong className="ellipsis" title={trimmedTitle}>{trimmedTitle || s('handoffCardTitle')}</strong>
        <div className="dock-pill-meta">
          {countdownRemaining != null && (
            <button type="button" className="handoff-countdown-badge" onClick={pauseCountdown} title={s('handoffPlanPause')}
              aria-label={t(`Автозапуск через ${countdownRemaining} с. Поставить на паузу`, `Auto-launching in ${countdownRemaining}s. Pause`)}>
              <span aria-hidden="true">❚❚</span> {t(`${countdownRemaining} с`, `${countdownRemaining}s`)}
            </button>
          )}
          {launching ? (
            <span className="handoff-launching ellipsis" role="status">
              <span className="spinner small" aria-hidden="true" />
              <span>{s('handoffLaunching')}</span>
            </span>
          ) : (
            <span className={'ellipsis' + (problem ? ' handoff-plan-warn' : '')} title={problem ?? undefined}>
              {problem ?? [projectLabel, modelLabel, stepLabel].filter(Boolean).join(' · ')}
            </span>
          )}
          {total > 1 && <span className="card-counter">{t(`${position} из ${total}`, `${position} of ${total}`)}</span>}
        </div>
      </div>
      <div className="dock-pill-actions">
        <button type="button" className="button primary" disabled={!canLaunch} onClick={launch}>{s('handoffLaunch')}</button>
        <button type="button" className="icon-button" onClick={() => setEditing(true)} aria-haspopup="dialog" aria-label={s('handoffConfigure')} title={s('handoffConfigure')}>
          <Icon name="pencil" size={15} />
        </button>
        <button type="button" className="icon-button" aria-expanded onClick={() => toggleHidden(true)} aria-label={s('handoffHide')} title={s('handoffHideHint')}>
          <Icon name="chevronRight" size={15} className="chevron-down" />
        </button>
        <button type="button" className="icon-button" disabled={locked} onClick={dismiss} aria-label={s('handoffDismiss')} title={s('handoffDismissHint')}>
          <Icon name="close" size={15} />
        </button>
      </div>
      {response && <div className={'status-line ' + statusTone(response.status)} role="status">{commandStatusText(response)}</div>}

      {editing && (
        <SheetModal
          title={s('handoffCardTitle')}
          subtitle={[stepLabel, s('handoffParentLinkHint')].filter(Boolean).join(' · ')}
          onClose={() => setEditing(false)}
          footer={(
            <>
              <button type="button" className="button" disabled={locked} onClick={dismiss} title={s('handoffDismissHint')}>{s('handoffDismiss')}</button>
              <button type="button" className="button primary" disabled={!canLaunch} onClick={launch}>
                {total > 1 ? s('handoffLaunch') : s('handoffLaunchChat')}
              </button>
            </>
          )}
        >
          {countdownRemaining != null && (
            <div className="handoff-countdown-banner" role="status">
              <span>
                {t(
                  `Автозапуск шага через ${countdownRemaining} с`,
                  `Auto-launching step in ${countdownRemaining}s`,
                )}
              </span>
              <button type="button" className="button small" onClick={pauseCountdown}>
                {s('handoffPlanPause')}
              </button>
            </div>
          )}

          <div className="handoff-controls">
            <ChoiceMenu
              icon="folder"
              label={s('project')}
              options={projectOptions}
              value={activeProjectID}
              onChange={handleProjectChange}
              disabled={locked}
              direction="up"
            />
            <ChoiceMenu
              icon="cpu"
              label={s('agent')}
              options={agentOptions}
              value={reconciledSelection.agent}
              onChange={handleAgentChange}
              disabled={locked}
              direction="up"
            />
            <ChoiceMenu
              icon="lock"
              label={s('role')}
              options={roleOptions}
              value={activeRole}
              onChange={setRoleID}
              disabled={locked}
              direction="up"
            />
            <ChoiceMenu
              icon="sparkle"
              label={s('model')}
              options={modelOptions}
              value={reconciledSelection.model}
              onChange={handleModelChange}
              disabled={locked}
              direction="up"
            />
            {effortOptions.length > 0 && (
              <ChoiceMenu
                icon="diamond"
                label={s('reasoning')}
                options={effortOptions}
                value={reconciledSelection.effort}
                onChange={handleEffortChange}
                disabled={locked}
                direction="up"
              />
            )}
          </div>

          <input
            type="text"
            className="field-input handoff-title-input"
            value={title}
            maxLength={limits.handoffTitleLength}
            disabled={locked}
            placeholder={s('handoffTitlePlaceholder')}
            aria-label={s('handoffTitlePlaceholder')}
            onChange={(event) => setTitle(event.target.value)}
          />

          <textarea
            className="field-input handoff-prompt"
            rows={4}
            value={prompt}
            disabled={locked}
            placeholder={s('handoffPromptPlaceholder')}
            aria-label={s('handoffPromptPlaceholder')}
            onChange={(event) => setPrompt(event.target.value)}
          />

          <div className="handoff-options">
            <label className="handoff-checkbox">
              <input
                type="checkbox"
                checked={useWorktree}
                disabled={locked}
                onChange={(event) => setUseWorktree(event.target.checked)}
              />
              <span>{s('handoffWorktree')}</span>
            </label>
            <label className="handoff-checkbox">
              <input
                type="checkbox"
                checked={roleAddOns.includes('mail')}
                disabled={locked}
                onChange={(event) => {
                  setRoleAddOns((prev) => event.target.checked
                    ? Array.from(new Set([...prev, 'mail']))
                    : prev.filter((id) => id !== 'mail'))
                  setHasExplicitAddOns(true)
                }}
              />
              <span>{s('handoffAddOnMail')}</span>
            </label>
            <label className="handoff-checkbox">
              <input
                type="checkbox"
                checked={roleAddOns.includes('userChrome')}
                disabled={locked}
                onChange={(event) => {
                  setRoleAddOns((prev) => event.target.checked
                    ? Array.from(new Set([...prev, 'userChrome']))
                    : prev.filter((id) => id !== 'userChrome'))
                  setHasExplicitAddOns(true)
                }}
              />
              <span>{s('handoffAddOnUserChrome')}</span>
            </label>
            {supportsVerifyBuild && (
              <label className="handoff-checkbox">
                <input
                  type="checkbox"
                  checked={skipVerifyBuild}
                  disabled={locked}
                  onChange={(event) => setSkipVerifyBuild(event.target.checked)}
                />
                <span>{s('skipVerifyBuild')}</span>
              </label>
            )}
          </div>

          {activeSelectionIssue && (
            <div className="status-line bad" role="alert">{handoffSelectionIssueText(activeSelectionIssue)}</div>
          )}
          {!projectShared && <div className="action-note">{s('handoffProjectNotShared')}</div>}
          {promptTooLong && <div className="status-line bad" role="alert">{s('handoffPromptTooLong')}</div>}
        </SheetModal>
      )}
    </div>
  )
}
