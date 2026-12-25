import { useMemo, useState } from 'react'
import { t } from '../i18n'
import { s } from '../i18n/strings'
import { commands, limits, utf8Length } from '../protocol/commands'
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

/** Confirmation card for a staged `prepare_handoff` proposal, mirroring desktop `HandoffProposalCard`. */
export function HandoffCard({ engine, state, device, chat, proposal, position, total }: Props) {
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

  const dismiss = () => {
    if (locked) return
    void engine.perform(() => commands.dismissHandoff(base, chat.id, proposal.id))
  }

  const launch = () => {
    if (!canLaunch) return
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

  return (
    <div className="action-card handoff-card" role="group" aria-label={s('handoffCardTitle')}>
      <div className="action-head">
        <Icon name="external" size={17} className="action-icon" />
        <strong className="action-title">{s('handoffCardTitle')}</strong>
        {proposal.stepPosition != null && proposal.totalSteps != null && (
          <span className="handoff-plan-step-badge">
            {t(`Шаг ${proposal.stepPosition}/${proposal.totalSteps}`, `Step ${proposal.stepPosition}/${proposal.totalSteps}`)}
          </span>
        )}
        <span className="handoff-plan-step-badge" title={s('agent')}>{agentTitle(reconciledSelection)}</span>
        {total > 1 && <span className="card-counter">{t(`${position} из ${total}`, `${position} of ${total}`)}</span>}
      </div>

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
        <span className="handoff-hint">{s('handoffParentLinkHint')}</span>
      </div>

      {activeSelectionIssue && (
        <div className="status-line bad" role="alert">{handoffSelectionIssueText(activeSelectionIssue)}</div>
      )}
      {!projectShared && <div className="action-note">{s('handoffProjectNotShared')}</div>}
      {promptTooLong && <div className="status-line bad" role="alert">{s('handoffPromptTooLong')}</div>}

      <div className="action-buttons">
        {launching && (
          <span className="handoff-launching" role="status">
            <span className="spinner small" aria-hidden="true" />
            <span>{s('handoffLaunching')}</span>
          </span>
        )}
        <button type="button" className="button" disabled={locked} onClick={dismiss}>
          {s('handoffDismiss')}
        </button>
        <button type="button" className="button primary" disabled={!canLaunch} onClick={launch}>
          {total > 1 ? s('handoffLaunch') : s('handoffLaunchChat')}
        </button>
      </div>

      {response && <div className={'status-line ' + statusTone(response.status)} role="status">{commandStatusText(response)}</div>}
    </div>
  )
}
