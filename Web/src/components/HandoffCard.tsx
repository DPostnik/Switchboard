import { useCallback, useEffect, useMemo, useState, type ReactNode } from 'react'
import { t } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { commands, limits, utf8Length } from '../protocol/commands'
import { uiActions, UIElementID } from '../telemetry/uiActions'
import {
  availableHandoffAgents,
  effortMenuOptions,
  effortsForHandoffModel,
  formatHandoffModelSummary,
  handoffCommandModelFields,
  handoffSelectionIssueText,
  initialHandoffSelection,
  modelMenuOptions,
  modelsForHandoffAgent,
  reconcileHandoffSelection,
  type HandoffModelSelection,
} from '../protocol/handoffModelSelection'
import { isQueuedPlan } from '../protocol/overview'
import { chatKey } from '../protocol/receipts'
import { agentTitle, findProject, launchedChatID } from '../protocol/snapshot'
import type { RemoteChat, RemoteDevice, RemoteHandoffPlan, RemoteHandoffPlanStep, RemoteHandoffPlanStepActionID, RemoteHandoffProposal } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { ChoiceMenu, type ChoiceOption } from './ComposerMenus'
import { DirectConfirmDialog } from './DirectActionsContext'
import type { EngineLike } from './engineLike'
import { commandStatusText, statusTone } from './format'
import { Icon, type IconName } from './Icon'
import { handoffCommand } from './selectors'
import { SheetModal } from './SheetModal'
import { useNow } from './useNow'

const showVerifyBuildUI = false // shortcut: hidden per user decision 2026-12-29 (screen 6 #3); keep code

interface Props {
  engine: EngineLike
  state?: EngineState
  device: RemoteDevice
  chat: RemoteChat
  proposal?: RemoteHandoffProposal
  plan?: RemoteHandoffPlan
  position?: number
  total?: number
  /** The card stands on a page away from its chat, so it also links to that chat. */
  compact?: boolean
  onOpen?: (chatID: string) => void
  /** Reports a launch (null: it failed) to a parent that opens the new chat, because the card itself may leave before that. */
  onLaunch?: (launch: HandoffLaunchRef | null) => void
}

/** The one card of a staged `prepare_handoff` proposal and of a `/handoff-plan`: a one-row pill, with the rest in a sheet. */
export function HandoffCard(props: Props) {
  if (props.proposal) return <ProposalCard {...props} proposal={props.proposal} />
  return props.plan ? <PlanCard {...props} plan={props.plan} /> : null
}

export interface HandoffLaunchRef {
  proposalID: string
  stepID?: string | null
}

/** Opens the chat of a launched handoff once, when the Mac publishes it. Returns what reports the launch. */
export function useOpenLaunchedChat(device: RemoteDevice, onOpen: ((chatID: string) => void) | undefined): (launch: HandoffLaunchRef | null) => void {
  const [pending, setPending] = useState<HandoffLaunchRef | null>(null)
  const chatID = pending && launchedChatID(device, pending.proposalID, pending.stepID)
  useEffect(() => {
    if (!chatID) return
    setPending(null)
    onOpen?.(chatID)
  }, [chatID, onOpen])
  return useCallback((launch) => setPending(launch), [])
}

function CardShell({ className, label, icon, title, meta, actions, children }: {
  className: string
  label: string
  icon: IconName
  title: string
  meta: ReactNode
  actions: ReactNode
  children: ReactNode
}) {
  return (
    <section className={'dock-pill ' + className} aria-label={label}>
      <span className="dock-pill-icon"><Icon name={icon} size={16} /></span>
      <div className="dock-pill-text">
        <strong className="ellipsis" title={title}>{title || label}</strong>
        <div className="dock-pill-meta">{meta}</div>
      </div>
      <div className="dock-pill-actions">{actions}</div>
      {children}
    </section>
  )
}

/** What the previous step did and left for the next one. */
function StepReport({ summary, notes }: { summary?: string | null; notes?: string | null }) {
  if (!summary && !notes) return null
  return (
    <div className="handoff-step-report">
      {summary && <p title={summary}><strong>{s('handoffPreviousStep')}:</strong> {summary}</p>}
      {notes && <p title={notes}><strong>{s('handoffNextStepNotes')}:</strong> {notes}</p>}
    </div>
  )
}

/** Links between the chats of a handoff: the chat it came from and the chats started from this one. */
export function HandoffLinks({ parentID, parentTitle, items, onOpen, children }: {
  parentID?: string | null
  parentTitle?: string | null
  items?: RemoteChat['handoffChildren']
  onOpen?: (chatID: string) => void
  children?: ReactNode
}) {
  const [open, setOpen] = useState(false)
  const listed = onOpen ? items ?? [] : []
  const parent = onOpen ? parentID : null
  if (!parent && listed.length === 0 && !children) return null
  return (
    <div className="handoff-links">
      {parent && (
        <button type="button" className="button text small handoff-link" title={parentTitle ?? undefined} onClick={() => onOpen!(parent)}>
          <Icon name="link" size={12} /><span className="ellipsis">{s('handoffSourceChat')}{parentTitle && `: ${parentTitle}`}</span>
        </button>
      )}
      {listed.length > 0 && (
        <button type="button" className="button text small" aria-expanded={open} onClick={() => setOpen((value) => !value)}>
          {t(`Хендоффы (${listed.length})`, `Handoffs (${listed.length})`)}
          <Icon name="chevronRight" size={11} className={open ? 'chevron-down' : ''} />
        </button>
      )}
      {children}
      {open && listed.length > 0 && (
        <ul className="handoff-children">
          {listed.map((item) => (
            <li key={item.id}>
              <button type="button" className="button text small handoff-link" title={item.title} onClick={() => { setOpen(false); onOpen!(item.id) }}>
                <span className="ellipsis">{item.title || s('newChat')}</span>
              </button>
            </li>
          ))}
        </ul>
      )}
    </div>
  )
}

/** The links on the card itself. In its own chat the strip under the toolbar already has them. */
function CardLinks({ chat, sourceID, sourceTitle, compact, onOpen, children }: {
  chat: RemoteChat
  sourceID?: string | null
  sourceTitle?: string | null
  compact: boolean
  onOpen?: (chatID: string) => void
  children?: ReactNode
}) {
  const shown = sourceID && (compact || (sourceID !== chat.id && sourceID !== chat.handoffParentChatID)) ? sourceID : null
  const title = sourceTitle || (sourceID === chat.id ? chat.title : sourceID === chat.handoffParentChatID ? chat.handoffParentChatTitle : null)
  return <HandoffLinks parentID={shown} parentTitle={title} items={compact ? chat.handoffChildren : null} onOpen={onOpen}>{children}</HandoffLinks>
}

interface CountdownProps {
  /** ISO 8601 time of the launch; without it `remaining` stands still. */
  fireAt?: string | null
  remaining?: number | null
}

function useCountdownSeconds({ fireAt, remaining }: CountdownProps): number {
  const now = useNow(500)
  const fireMs = Date.parse(fireAt ?? '')
  return Math.max(1, Number.isFinite(fireMs) ? Math.ceil((fireMs - now) / 1000) : remaining ?? 1)
}

/** Owns its timer, so a tick does not re-render the whole card. With `onPause` it is the button that stops the countdown. */
function CountdownBadge({ position, onPause, ...countdown }: CountdownProps & { position?: number | null; onPause?: () => void }) {
  const seconds = useCountdownSeconds(countdown)
  if (onPause) {
    return (
      <button type="button" className="handoff-countdown-badge" onClick={onPause} title={s('handoffPlanPause')}
        aria-label={t(`Автозапуск через ${seconds} с. Поставить на паузу`, `Auto-launching in ${seconds}s. Pause`)}>
        <span aria-hidden="true">❚❚</span> {t(`${seconds} с`, `${seconds}s`)}
      </button>
    )
  }
  return <span className="handoff-plan-head-countdown" role="status">{t(`Шаг ${position} через ${seconds} с`, `Step ${position} in ${seconds}s`)}</span>
}

function CountdownBanner({ position, total, detail, summary, notes, disabled, onPause, ...countdown }: CountdownProps & {
  position?: number | null
  total?: number | null
  detail?: string
  summary?: string | null
  notes?: string | null
  disabled: boolean
  onPause: () => void
}) {
  const seconds = useCountdownSeconds(countdown)
  const step = position != null && total != null ? ` ${position}/${total}` : ''
  return (
    <div className="handoff-countdown-banner" role="status">
      <div className="handoff-countdown-copy">
        <strong>{t(`Автозапуск шага${step} через ${seconds} с`, `Auto-launching step${step} in ${seconds}s`)}</strong>
        {detail && <span>{detail}</span>}
        <StepReport summary={summary} notes={notes} />
      </div>
      <button type="button" className="button small" disabled={disabled} onClick={onPause}>
        {s('handoffPlanPause')}
      </button>
    </div>
  )
}

const defaultRoleValue = ''

function ProposalCard({ engine, state = engine.getState(), device, chat, proposal, plan, position = 1, total = 1, compact = false, onOpen, onLaunch }: Props & { proposal: RemoteHandoffProposal }) {
  const ownLaunch = useOpenLaunchedChat(device, onOpen)
  const reportLaunch = onLaunch ?? ownLaunch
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

  // The Mac refused the launch, so no chat follows.
  const refusedLaunch = response?.status === 'rejected' ? response.id : null
  useEffect(() => { if (refusedLaunch) reportLaunch(null) }, [refusedLaunch, reportLaunch])

  const activeSelectionIssue = !userEditedSelection && proposal.selectionIssue ? proposal.selectionIssue : null
  const trimmedTitle = title.trim()
  const trimmedPrompt = prompt.trim()
  const promptTooLong = utf8Length(trimmedPrompt) > limits.handoffPromptBytes
  const canLaunch = !locked && !activeSelectionIssue && trimmedTitle.length > 0 && trimmedPrompt.length > 0 && !promptTooLong
  const base = { owner: engine.owner, device: device.id, project: chat.project }
  const hasCountdown = Boolean(proposal.planID && (proposal.countdownFireAt || proposal.countdownSeconds != null))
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
    reportLaunch({ proposalID: proposal.id, stepID: proposal.stepID })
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
    })).then((command) => { if (!command) reportLaunch(null) })
  }

  const stepLabel = proposal.stepPosition != null && proposal.totalSteps != null
    ? t(`Шаг ${proposal.stepPosition}/${proposal.totalSteps}`, `Step ${proposal.stepPosition}/${proposal.totalSteps}`)
    : null
  const modelLabel = (reconciledSelection.model && modelOptions.find((item) => item.id === reconciledSelection.model)?.label)
    || agentTitle(reconciledSelection)
  const projectLabel = projectOptions.find((item) => item.id === activeProjectID)?.label
  const problem = activeSelectionIssue ? handoffSelectionIssueText(activeSelectionIssue) : promptTooLong ? s('handoffPromptTooLong') : null

  const countdown = { fireAt: proposal.countdownFireAt, remaining: proposal.countdownSeconds }
  // The plan's own row shows the report of the same countdown.
  const showsReport = hasCountdown && plan?.countdown?.proposalID !== proposal.id
  const launchingLabel = (
    <span className="handoff-launching ellipsis" role="status">
      <span className="spinner small" aria-hidden="true" />
      <span>{s('handoffLaunching')}</span>
    </span>
  )
  const counter = total > 1 && <span className="card-counter">{t(`${position} из ${total}`, `${position} of ${total}`)}</span>
  const status = response && <div className={'status-line ' + statusTone(response.status)} role="status">{commandStatusText(response)}</div>

  if (hidden) {
    return (
      <div className="handoff-chip handoff-card" role="group" aria-label={s('handoffCardTitle')}>
        <span className="handoff-chip-icon"><Icon name="external" size={14} /></span>
        <span className="handoff-chip-title ellipsis" title={trimmedTitle}>{trimmedTitle || s('handoffCardTitle')}</span>
        {hasCountdown && <CountdownBadge {...countdown} onPause={pauseCountdown} />}
        {counter}
        {launching ? launchingLabel : (
          <button type="button" className="button small primary handoff-chip-launch" disabled={!canLaunch} title={problem ?? undefined} onClick={launch}>{s('handoffLaunch')}</button>
        )}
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
        {status}
      </div>
    )
  }

  return (
    <CardShell className="handoff-card" label={s('handoffCardTitle')} icon="external" title={trimmedTitle}
      meta={(
        <>
          {hasCountdown && <CountdownBadge {...countdown} onPause={pauseCountdown} />}
          {launching ? launchingLabel : (
            <span className={'ellipsis' + (problem ? ' handoff-plan-warn' : '')} title={problem ?? undefined}>
              {problem ?? [projectLabel, modelLabel, stepLabel].filter(Boolean).join(' · ')}
            </span>
          )}
          {counter}
        </>
      )}
      actions={(
        <>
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
        </>
      )}
    >
      {showsReport && <StepReport summary={proposal.previousStepSummary} notes={proposal.previousStepNotes} />}
      {/* Next to its plan, the plan's row has the links. */}
      {!plan && <CardLinks chat={chat} sourceID={proposal.sourceChatID} sourceTitle={proposal.sourceChatTitle} compact={compact} onOpen={onOpen} />}
      {status}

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
          {hasCountdown ? (
            <CountdownBanner {...countdown} summary={proposal.previousStepSummary} notes={proposal.previousStepNotes} disabled={false} onPause={pauseCountdown} />
          ) : <StepReport summary={proposal.previousStepSummary} notes={proposal.previousStepNotes} />}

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
            {showVerifyBuildUI && supportsVerifyBuild && (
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
    </CardShell>
  )
}

const pauseReasonKeys: Record<string, StringKey> = {
  turnFailed: 'handoffPlanPauseTurnFailed',
  turnStopped: 'handoffPlanPauseTurnStopped',
  limitReached: 'handoffPlanPauseLimitReached',
  chatBusy: 'handoffPlanPauseChatBusy',
  pendingApproval: 'handoffPlanPausePendingApproval',
  settingsProposalOpen: 'handoffPlanPauseSettingsProposalOpen',
  restartPending: 'handoffPlanPauseRestartPending',
  missingProposal: 'handoffPlanPauseMissingProposal',
  proposalMismatch: 'handoffPlanPauseProposalMismatch',
  stepDismissed: 'handoffPlanPauseStepDismissed',
  planCancelled: 'handoffPlanPausePlanCancelled',
  planModified: 'handoffPlanPausePlanModified',
  roleChanged: 'handoffPlanPauseRoleChanged',
  boundaryCrossing: 'handoffPlanPauseBoundaryCrossing',
  operatorRoleNotAutoLaunched: 'handoffPlanPauseOperatorBlocked',
  unmergedWorktreeCommits: 'handoffPlanPauseUnmergedWorktree',
  targetUnavailable: 'handoffPlanPauseTargetUnavailable',
  uncertainLaunch: 'handoffPlanPauseUncertainLaunch',
  interruptedLaunch: 'handoffPlanPauseInterruptedLaunch',
  appRestarted: 'handoffPlanPauseAppRestarted',
  userActivityInChat: 'handoffPlanPauseUserActivity',
  userPaused: 'handoffPlanPauseUserPaused',
  stepNotDone: 'handoffPlanPauseStepNotDone',
  coordinatorPaused: 'handoffPlanPauseCoordinator',
  coordinatorMandatePaused: 'handoffPlanPauseCoordinatorMandate',
  coordinatorGuardrailBlocked: 'handoffPlanPauseCoordinatorGuardrail',
  narrowAccessBlocked: 'handoffPlanPauseNarrowAccessBlocked',
  queuedWaiting: 'handoffPlanPauseQueuedWaiting',
  queuedPredecessorFailed: 'handoffPlanPauseQueuedPredecessorFailed',
  queuedExpired: 'handoffPlanPauseQueuedExpired',
  queuedQuotaWait: 'handoffPlanPauseQueuedQuotaWait',
  queuedCapacityWait: 'handoffPlanPauseQueuedCapacityWait',
  awaitingBatchPublish: 'handoffPlanPauseAwaitingBatchPublish',
}

function localizedPauseReason(reason: string): string {
  const key = pauseReasonKeys[reason]
  return key ? s(key) : reason
}

function isNotDone(step: RemoteHandoffPlanStep): boolean {
  return step.status === 'completed' && step.result === 'not_done'
}

function localizedStepStatus(step: RemoteHandoffPlanStep): string {
  switch (step.status) {
    case 'completed': return s(isNotDone(step) ? 'handoffPlanStatusNotDone' : 'handoffPlanStatusDone')
    case 'running': return s('handoffPlanStatusRunning')
    case 'launching': return s('handoffPlanStatusLaunching')
    case 'preparing': return s('handoffPlanStatusPreparing')
    case 'staged': return s('handoffPlanStatusStaged')
    case 'uncertain': return s('handoffPlanStatusUncertain')
    case 'skipped': return s('handoffPlanStatusSkipped')
    case 'cancelled': return s('handoffPlanStatusCancelled')
    default: return s('handoffPlanStatusPending')
  }
}

function hasStepDetails(step: RemoteHandoffPlanStep): boolean {
  return Boolean(step.prompt.trim() || step.acceptanceCriteria?.trim())
}

function activePlanStep(steps: readonly RemoteHandoffPlanStep[]): RemoteHandoffPlanStep | undefined {
  return steps.find((step) => step.status === 'running' || step.status === 'launching' || step.status === 'preparing')
    ?? steps.find((step) => step.status === 'staged' || step.status === 'uncertain')
    ?? steps.find((step) => step.status === 'pending')
}

interface StepReviewDraft {
  agent: string
  model: string
  effort: string
  userEditedModel?: boolean
  roleAddOns: string[]
  hasExplicitAddOns: boolean
  skipVerifyBuild: boolean
}

const HANDOFF_ADD_ONS: readonly { id: 'mail' | 'userChrome'; labelKey: StringKey }[] = [
  { id: 'mail', labelKey: 'handoffAddOnMail' },
  { id: 'userChrome', labelKey: 'handoffAddOnUserChrome' },
]

function canonicalRoleAddOns(ids: Iterable<string>): string[] {
  const set = new Set(ids)
  return HANDOFF_ADD_ONS.map((item) => item.id).filter((id) => set.has(id))
}

function toggleAddOnList(current: string[], id: string, enabled: boolean): string[] {
  const next = new Set(current)
  if (enabled) next.add(id)
  else next.delete(id)
  return canonicalRoleAddOns(next)
}

function queueStateText(plan: RemoteHandoffPlan): string {
  switch (plan.queueState) {
    case 'waiting': return s('handoffPlanPauseQueuedWaiting')
    case 'predecessorFailed': return s('handoffPlanPauseQueuedPredecessorFailed')
    case 'expired': return s('handoffPlanPauseQueuedExpired')
    default: return plan.pausedReason?.startsWith('queued') ? localizedPauseReason(plan.pausedReason) : s('handoffPlanPauseQueuedWaiting')
  }
}

/** What the user can do about a step that waits or is stuck; nothing here launches it. */
function stepActions(step: RemoteHandoffPlanStep): { action: RemoteHandoffPlanStepActionID; label: StringKey; hint?: StringKey }[] {
  if (step.status === 'uncertain') return [{ action: 'reset_uncertain', label: 'handoffPlanStepReset', hint: 'handoffPlanStepResetHint' }]
  if (step.status === 'skipped') return [{ action: 'unskip', label: 'handoffPlanStepUnskip' }]
  return [
    ...(step.isDismissed && (step.status === 'pending' || step.status === 'staged') ? [{ action: 'restore_dismissed', label: 'handoffPlanStepRestore' } as const] : []),
    ...(step.status === 'pending' ? [{ action: 'skip', label: 'handoffPlanStepSkip' } as const] : []),
  ]
}

/** Multi-step `/handoff-plan` tracker synced from the Mac: a one-row pill, with the steps and auto-advance review in a sheet. */
function PlanCard({ engine, device, chat, plan, compact = false, onOpen }: Props & { plan: RemoteHandoffPlan }) {
  const [open, setOpen] = useState(false)
  const [expandedSteps, setExpandedSteps] = useState<Set<string>>(() => new Set())
  const [reviewMode, setReviewMode] = useState<'enable' | 'reapprove' | null>(null)
  const [confirmCancel, setConfirmCancel] = useState(false)
  const [confirmFullAccess, setConfirmFullAccess] = useState(false)
  const [acting, setActing] = useState(false)
  const [lastAutoCommandID, setLastAutoCommandID] = useState<string | null>(null)

  const remainingSteps = useMemo<RemoteHandoffPlanStep[]>(
    () => plan.steps.filter((step) => step.status !== 'completed' && step.status !== 'skipped' && step.status !== 'cancelled'),
    [plan.steps],
  )
  const sourceProject = findProject(device, chat.project)
  const targetProject = findProject(device, remainingSteps[0]?.targetProjectID ?? chat.project) ?? sourceProject

  const agentOptions = useMemo(
    () => availableHandoffAgents(targetProject, sourceProject, plan.autoAdvanceAgent),
    [targetProject, sourceProject, plan.autoAdvanceAgent],
  )
  const [selection, setSelection] = useState<HandoffModelSelection>(() => initialHandoffSelection({
    targetProject,
    fallbackProject: sourceProject,
    chat,
    savedAgent: plan.autoAdvanceAgent,
    savedModel: plan.autoAdvanceModel,
    savedEffort: plan.autoAdvanceEffort,
    hasSavedApproval: plan.autoAdvanceEnabled === true,
  }))
  const [stepDrafts, setStepDrafts] = useState<Record<string, StepReviewDraft>>({})
  const [openChatAfterAuto, setOpenChatAfterAuto] = useState(plan.autoAdvanceOpenChat === true)

  const reconciledSelection = useMemo(
    () => reconcileHandoffSelection(selection, targetProject, sourceProject, agentOptions),
    [selection, targetProject, sourceProject, agentOptions],
  )
  const agentModels = useMemo(
    () => modelsForHandoffAgent(targetProject, sourceProject, reconciledSelection.agent),
    [targetProject, sourceProject, reconciledSelection.agent],
  )
  const modelOptions = useMemo(
    () => modelMenuOptions(targetProject, agentModels),
    [targetProject, agentModels],
  )
  const { efforts, defaultEffort } = useMemo(
    () => effortsForHandoffModel(targetProject, agentModels, reconciledSelection.model),
    [targetProject, agentModels, reconciledSelection.model],
  )
  const effortOptions = useMemo(
    () => effortMenuOptions(efforts, defaultEffort),
    [efforts, defaultEffort],
  )

  const buildInitialDrafts = (baseSelection: HandoffModelSelection): Record<string, StepReviewDraft> => {
    const drafts: Record<string, StepReviewDraft> = {}
    for (const step of remainingSteps) {
      const stepAgent = (step.agent || baseSelection.agent).toLowerCase()
      const hasStepPref = Boolean(
        step.hasModelOverride || step.hasEffortOverride || step.model || step.effort || step.selectionIssue || plan.autoAdvanceEnabled || stepAgent !== baseSelection.agent,
      )
      drafts[step.id.toLowerCase()] = {
        agent: stepAgent,
        model: hasStepPref ? (step.model ?? '') : baseSelection.model,
        effort: hasStepPref ? (step.effort ?? '') : baseSelection.effort,
        roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? step.roleAddOns ?? []),
        hasExplicitAddOns: step.roleAddOns != null,
        skipVerifyBuild: step.skipVerifyBuild === true,
      }
    }
    return drafts
  }

  const openReview = (mode: 'enable' | 'reapprove') => {
    const initial = initialHandoffSelection({
      targetProject,
      fallbackProject: sourceProject,
      chat,
      savedAgent: plan.autoAdvanceAgent,
      savedModel: plan.autoAdvanceModel,
      savedEffort: plan.autoAdvanceEffort,
      hasSavedApproval: plan.autoAdvanceEnabled === true,
    })
    setSelection(initial)
    setStepDrafts(buildInitialDrafts(initial))
    setOpenChatAfterAuto(plan.autoAdvanceOpenChat === true)
    setLastAutoCommandID(null)
    setReviewMode(mode)
  }

  const updateAgent = (nextAgent: string) => {
    setSelection((current) => reconcileHandoffSelection({ ...current, agent: nextAgent }, targetProject, sourceProject, agentOptions))
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = {}
      for (const step of remainingSteps) {
        const key = step.id.toLowerCase()
        const draft = prev[key]
        if (!draft) continue
        const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
        const reconciled = reconcileHandoffSelection({ agent: nextAgent, model: draft.model, effort: draft.effort }, stepProject, sourceProject, agentOptions)
        next[key] = { ...draft, agent: reconciled.agent, model: reconciled.model, effort: reconciled.effort, userEditedModel: true }
      }
      return next
    })
  }
  const updateModel = (nextModel: string) => {
    setSelection((current) => reconcileHandoffSelection({ ...current, model: nextModel }, targetProject, sourceProject, agentOptions))
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = { ...prev }
      for (const step of remainingSteps) {
        const key = step.id.toLowerCase()
        const draft = prev[key] ?? { agent: reconciledSelection.agent, model: '', effort: '', roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []), hasExplicitAddOns: step.roleAddOns != null, skipVerifyBuild: step.skipVerifyBuild === true }
        const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
        const reconciled = reconcileHandoffSelection({ agent: reconciledSelection.agent, model: nextModel, effort: draft.effort }, stepProject, sourceProject, agentOptions)
        next[key] = { ...draft, agent: reconciled.agent, model: reconciled.model, effort: reconciled.effort, userEditedModel: true }
      }
      return next
    })
  }
  const updateEffort = (nextEffort: string) => {
    setSelection((current) => reconcileHandoffSelection({ ...current, effort: nextEffort }, targetProject, sourceProject, agentOptions))
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = { ...prev }
      for (const step of remainingSteps) {
        const key = step.id.toLowerCase()
        const draft = prev[key] ?? { agent: reconciledSelection.agent, model: '', effort: '', roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []), hasExplicitAddOns: step.roleAddOns != null, skipVerifyBuild: step.skipVerifyBuild === true }
        const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
        const reconciled = reconcileHandoffSelection({ agent: draft.agent, model: draft.model, effort: nextEffort }, stepProject, sourceProject, agentOptions)
        next[key] = { ...draft, effort: reconciled.effort, userEditedModel: true }
      }
      return next
    })
  }
  const applyAddOnToAll = (addOnID: string, enabled: boolean) => {
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = { ...prev }
      for (const step of remainingSteps) {
        const key = step.id.toLowerCase()
        const draft = prev[key] ?? { agent: (step.agent || reconciledSelection.agent).toLowerCase(), model: reconciledSelection.model, effort: reconciledSelection.effort, roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []), hasExplicitAddOns: true, skipVerifyBuild: step.skipVerifyBuild === true }
        next[key] = {
          ...draft,
          roleAddOns: toggleAddOnList(draft.roleAddOns, addOnID, enabled),
          hasExplicitAddOns: true,
        }
      }
      return next
    })
  }
  const applySkipVerifyBuildToAll = (skip: boolean) => {
    setStepDrafts((prev) => {
      const next: Record<string, StepReviewDraft> = { ...prev }
      for (const step of remainingSteps) {
        if (!step.supportsVerifyBuild) continue
        const key = step.id.toLowerCase()
        const draft = prev[key] ?? { agent: (step.agent || reconciledSelection.agent).toLowerCase(), model: reconciledSelection.model, effort: reconciledSelection.effort, roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []), hasExplicitAddOns: step.roleAddOns != null, skipVerifyBuild: skip }
        next[key] = { ...draft, skipVerifyBuild: skip }
      }
      return next
    })
  }

  const activeAutoSummary = useMemo(() => {
    if (!plan.autoAdvanceEnabled) return null
    const first = remainingSteps[0]
    const allSame = remainingSteps.length <= 1 || remainingSteps.every((step) =>
      (step.model ?? '') === (first?.model ?? '')
      && (step.effort ?? '') === (first?.effort ?? '')
      && (step.roleAddOns ?? []).join(',') === (first?.roleAddOns ?? []).join(','),
    )
    if (!allSame) return s('handoffPlanStepPerStepSummary')
    return formatHandoffModelSummary({
      agent: (plan.autoAdvanceAgent || reconciledSelection.agent).toLowerCase(),
      model: plan.autoAdvanceModel ?? '',
      effort: plan.autoAdvanceEffort ?? '',
      targetProject,
      fallbackProject: sourceProject,
    })
  }, [plan.autoAdvanceEnabled, plan.autoAdvanceAgent, plan.autoAdvanceModel, plan.autoAdvanceEffort, remainingSteps, reconciledSelection.agent, targetProject, sourceProject])

  const lastAutoCommand = lastAutoCommandID
    ? engine.getState().commands.find((item) => item.id === lastAutoCommandID)
    : undefined

  const countdown = plan.countdown ?? null

  // The first step of a queued plan was started here: its chat opens once the Mac lists it.
  const [queuedLaunch, setQueuedLaunch] = useState<{ commandID: string; stepID: string | undefined; earlierChat: string | null } | null>(null)
  const queuedLaunchStatus = queuedLaunch ? engine.getState().commands.find((item) => item.id === queuedLaunch.commandID)?.status ?? 'pending' : null
  const queuedLaunchFailed = queuedLaunchStatus === 'rejected' || queuedLaunchStatus === 'uncertain'
  const stepChat = queuedLaunch && launchedChatID(device, queuedLaunch.commandID, queuedLaunch.stepID)
  // The Mac names the new chat in place of a status. The plan's step names it too, also when that answer does not arrive.
  const queuedLaunchChat = !queuedLaunch || queuedLaunchFailed ? null
    : device.snapshot.chats.find((item) => item.id === queuedLaunchStatus)?.id ?? (stepChat === queuedLaunch.earlierChat ? null : stepChat)
  useEffect(() => {
    if (!queuedLaunchChat) return
    setQueuedLaunch(null)
    onOpen?.(queuedLaunchChat)
  }, [queuedLaunchChat, onOpen])

  const cancelled = plan.cancelled === true
  const closed = plan.closed === true
  const withdrawn = cancelled || closed
  const finished = plan.finished === true
  const operatorBlocked = plan.operatorBlocked === true
  /** Only a manual launch with full access continues this plan, with or without auto-advance. */
  const narrowBlocked = !withdrawn && !finished && plan.pausedReason === 'narrowAccessBlocked'

  const blocked = acting || engine.isBlocked(chatKey(device.id, chat.id))
  const base = { owner: engine.owner, device: device.id, project: chat.project }

  const runAction = (action: () => ReturnType<typeof commands.handoffPlanPause>, trackAutoCommand = false) => {
    if (blocked) return
    setActing(true)
    void engine.perform(action)
      .then((cmd) => {
        if (trackAutoCommand && cmd) setLastAutoCommandID(cmd.id)
      })
      .finally(() => setActing(false))
  }

  const pausePlan = () => {
    uiActions.record({ element: UIElementID.planPause, action: 'click', category: 'plan', project: chat.project, chat: chat.id, target: plan.id })
    runAction(() => commands.handoffPlanPause(base, chat.id, plan.id))
  }
  const disableAuto = () => {
    uiActions.record({ element: UIElementID.planAutoAdvanceToggle, action: 'toggle', category: 'plan', project: chat.project, chat: chat.id, target: plan.id, outcome: 'disable' })
    runAction(() => commands.handoffPlanAuto(base, chat.id, { planID: plan.id, action: 'disable' }), true)
  }
  const resumeAuto = () => {
    uiActions.record({ element: UIElementID.planAutoAdvanceToggle, action: 'toggle', category: 'plan', project: chat.project, chat: chat.id, target: plan.id, outcome: 'resume' })
    runAction(() => commands.handoffPlanAuto(base, chat.id, {
      planID: plan.id,
      action: 'resume',
      planDigest: plan.planImmutableDigest,
    }), true)
  }
  const hasReviewSelectionIssue = remainingSteps.some((step) => {
    const draft = stepDrafts[step.id.toLowerCase()]
    return Boolean(step.selectionIssue && !draft?.userEditedModel)
  })
  const confirmReview = () => {
    if (!reviewMode || operatorBlocked || hasReviewSelectionIssue || remainingSteps.length === 0) return
    const action = reviewMode
    setReviewMode(null)
    const stepSelections = remainingSteps.map((step) => {
      const draft = stepDrafts[step.id.toLowerCase()]
      const modelFields = handoffCommandModelFields({
        model: draft?.model ?? reconciledSelection.model,
        effort: draft?.effort ?? reconciledSelection.effort,
      })
      return {
        stepID: step.id,
        agent: draft?.agent ?? (step.agent || reconciledSelection.agent),
        ...modelFields,
        ...(draft?.hasExplicitAddOns ? { roleAddOns: canonicalRoleAddOns(draft.roleAddOns) } : {}),
        ...(step.supportsVerifyBuild ? { skipVerifyBuild: draft?.skipVerifyBuild ?? (step.skipVerifyBuild === true) } : {}),
      }
    })
    runAction(() => commands.handoffPlanAuto(base, chat.id, {
      planID: plan.id,
      action,
      planDigest: plan.planImmutableDigest,
      agent: reconciledSelection.agent,
      ...handoffCommandModelFields(reconciledSelection),
      stepSelections,
      openChat: openChatAfterAuto,
    }), true)
  }
  const updatePendingStepConfig = (
    step: RemoteHandoffPlanStep,
    patch: { model?: string; effort?: string; roleAddOns?: string[]; skipVerifyBuild?: boolean },
  ) => {
    const payload: Parameters<typeof commands.handoffPlanStepConfig>[2] = {
      planID: plan.id,
      stepID: step.id,
    }
    if (patch.model !== undefined) {
      if (patch.model === '') payload.useDefaultModel = true
      else payload.model = patch.model
    }
    if (patch.effort !== undefined) {
      if (patch.effort === '') payload.useDefaultEffort = true
      else payload.effort = patch.effort
    }
    if (patch.roleAddOns !== undefined) {
      payload.roleAddOns = canonicalRoleAddOns(patch.roleAddOns)
    }
    if (patch.skipVerifyBuild !== undefined) {
      payload.skipVerifyBuild = patch.skipVerifyBuild
    }
    runAction(() => commands.handoffPlanStepConfig(base, chat.id, payload))
  }
  const cancelPlan = () => {
    setConfirmCancel(false)
    uiActions.record({ element: UIElementID.planCancel, action: 'cancel', category: 'plan', friction: 'card_dismissed', project: chat.project, chat: chat.id, target: plan.id })
    runAction(() => commands.handoffPlanCancel(base, chat.id, plan.id))
  }
  const stepAction = (step: RemoteHandoffPlanStep, action: RemoteHandoffPlanStepActionID) => {
    uiActions.record({ element: UIElementID.planStepAction, action: 'click', category: 'plan', project: chat.project, chat: chat.id, target: `${plan.id}:${step.id}`, outcome: action })
    runAction(() => commands.handoffPlanStepAction(base, chat.id, { planID: plan.id, stepID: step.id, action }))
  }
  const dequeue = () => {
    uiActions.record({ element: UIElementID.planQueueCancel, action: 'cancel', category: 'plan', project: chat.project, chat: chat.id, target: plan.id })
    runAction(() => commands.handoffPlanDequeue(base, chat.id, plan.id))
  }
  const launchQueued = () => {
    if (blocked) return
    uiActions.record({ element: UIElementID.planStepLaunch, action: 'click', category: 'plan', project: chat.project, chat: chat.id, target: plan.id, outcome: 'queued' })
    setActing(true)
    const stepID = remainingSteps[0]?.id, earlierChat = stepID ? launchedChatID(device, plan.id, stepID) : null
    void engine.perform(() => commands.handoffPlanLaunchQueued(base, chat.id, plan.id))
      .then((command) => { if (command) setQueuedLaunch({ commandID: command.id, stepID, earlierChat }) })
      .finally(() => setActing(false))
  }
  const closePlan = () => {
    uiActions.record({ element: UIElementID.planClose, action: 'close', category: 'plan', project: chat.project, chat: chat.id, target: plan.id })
    runAction(() => commands.handoffPlanClose(base, chat.id, plan.id))
  }
  const onPlanBranch = plan.deliveryPolicy === 'plan_branch'
  const setPlanBranch = (enabled: boolean) => {
    const deliveryPolicy = enabled ? 'plan_branch' : 'per_step'
    uiActions.record({ element: UIElementID.planDeliveryPolicyToggle, action: 'toggle', category: 'plan', project: chat.project, chat: chat.id, target: plan.id, outcome: deliveryPolicy })
    runAction(() => commands.handoffPlanDeliveryPolicy(base, chat.id, { planID: plan.id, deliveryPolicy }))
  }
  const stageNext = (stepID: string) => {
    const step = plan.steps.find((item) => item.id === stepID)
    const isRetry = Boolean(plan.pausedReason || step?.status === 'failed')
    uiActions.record({
      element: isRetry ? UIElementID.planStepRetry : UIElementID.planStepLaunch,
      action: isRetry ? 'retry' : 'click',
      category: 'plan',
      friction: isRetry ? 'manual_plan_retry' : undefined,
      project: chat.project,
      chat: chat.id,
      target: `${plan.id}:${stepID}`,
    })
    runAction(() => commands.handoffPlanStageNext(base, chat.id, { planID: plan.id, stepID }))
  }

  const currentStep = finished ? plan.totalSteps : remainingSteps[0]?.position ?? Math.min(plan.completedCount + 1, plan.totalSteps)
  const activeStep = useMemo(() => (withdrawn || finished ? undefined : activePlanStep(plan.steps)), [plan.steps, withdrawn, finished])
  const expandableStepIDs = useMemo(() => plan.steps.filter(hasStepDetails).map((step) => step.id), [plan.steps])
  const allExpanded = expandableStepIDs.length > 0 && expandableStepIDs.every((id) => expandedSteps.has(id))
  const toggleStepExpanded = (stepID: string) => {
    setExpandedSteps((prev) => {
      const next = new Set(prev)
      if (next.has(stepID)) next.delete(stepID)
      else next.add(stepID)
      return next
    })
  }
  const toggleExpandAll = () => {
    setExpandedSteps(allExpanded ? new Set() : new Set(expandableStepIDs))
  }
  const autoActive = !withdrawn && !finished && plan.autoAdvanceEnabled === true
  const closeSheet = () => {
    setOpen(false)
    setConfirmCancel(false)
  }
  const openChat = onOpen && ((id: string) => {
    closeSheet()
    onOpen(id)
  })
  const queued = !withdrawn && !finished && isQueuedPlan(plan)
  const uncertain = withdrawn || finished ? undefined : plan.steps.find((step) => step.status === 'uncertain')
  const closable = plan.canClose === true && !withdrawn
  // A project's copy of a plan has no step prompts, and nobody can approve steps without reading them.
  const lacksPrompts = compact && remainingSteps.some((step) => !step.prompt.trim())
  const queueBusy = blocked || (queuedLaunch !== null && !queuedLaunchFailed)
  const queueRefusal = queuedLaunchFailed ? queuedLaunchStatus : lastAutoCommand?.status === 'rejected' ? lastAutoCommand.status : null
  const queueRow = queued && (
    <div className="handoff-queue-row">
      <span>
        {[plan.queuedAfterPlanTitle && t(`В очереди после «${plan.queuedAfterPlanTitle}».`, `Queued after “${plan.queuedAfterPlanTitle}”.`), queueStateText(plan)].filter(Boolean).join(' ')}
      </span>
      <div className="handoff-queue-actions">
        {plan.queueState != null && plan.pausedReason !== 'narrowAccessBlocked' && (
          <button type="button" className="button small primary" disabled={queueBusy} onClick={launchQueued}>{s('handoffPlanLaunchNow')}</button>
        )}
        {plan.pausedReason !== 'queuedWaiting' && plan.pausedIsTransient && (
          <button type="button" className="button small" disabled={queueBusy} onClick={resumeAuto}>{s('handoffPlanReturnToQueue')}</button>
        )}
        <button type="button" className="button small" disabled={queueBusy} onClick={dequeue}>{s('handoffPlanDequeue')}</button>
      </div>
      {queueRefusal && <div className="status-line bad" role="alert">{commandStatusText({ kind: 'queue', status: queueRefusal })}</div>}
    </div>
  )
  const closeButton = closable && (
    <button type="button" className="button small" disabled={blocked} title={s('handoffPlanCloseHint')} onClick={closePlan}>{s('handoffPlanClose')}</button>
  )
  const resumeFromPill = () => {
    if (!plan.pausedRequiresReapproval) {
      resumeAuto()
      return
    }
    openReview('reapprove')
    setOpen(true)
  }

  return (
    <CardShell className="handoff-plan" label={s('handoffPlanTitle')} icon="document" title={plan.title}
      meta={(
        <>
          {countdown ? (
            <CountdownBadge fireAt={countdown.fireAt} remaining={countdown.remainingSeconds} position={countdown.nextStepPosition} />
          ) : (
            <span className="handoff-plan-pill">
              {cancelled ? s('handoffPlanCancelled') : closed ? s('handoffPlanClosed') : t(`Шаг ${currentStep}/${plan.totalSteps}`, `Step ${currentStep}/${plan.totalSteps}`)}
            </span>
          )}
          {finished && !withdrawn && <span className="handoff-plan-pill good">{s('handoffPlanStatusDone')}</span>}
          {onPlanBranch && !withdrawn && (
            <span className="handoff-plan-pill" title={plan.planBranch ?? s('handoffPlanBranchHint')}>{s('handoffPlanBranch')}</span>
          )}
          {queued ? <span className="handoff-plan-pill">{s('handoffPlanQueuedBadge')}</span> : (autoActive || narrowBlocked) && (
            <span className={'handoff-plan-pill ' + (plan.pausedReason ? 'warn' : 'good')}>
              {plan.pausedReason ? s('handoffPlanPausedBadge') : s('handoffPlanAutoBadge')}
            </span>
          )}
          {uncertain && (
            <span className="handoff-plan-pill warn">{t(`Шаг ${uncertain.position}: запуск не подтверждён`, `Step ${uncertain.position}: launch not confirmed`)}</span>
          )}
          {!countdown && activeStep && (
            <span className="ellipsis handoff-plan-current-step" title={activeStep.title}>{activeStep.title}</span>
          )}
        </>
      )}
      actions={(
        <>
          {(countdown || (autoActive && !plan.pausedReason)) && (
            <button type="button" className="button" disabled={blocked} onClick={pausePlan}>{s('handoffPlanPause')}</button>
          )}
          {!countdown && autoActive && plan.pausedReason && (plan.pausedRequiresReapproval ? !lacksPrompts : plan.pausedIsTransient) && (
            <button type="button" className="button primary" disabled={blocked || (plan.pausedRequiresReapproval === true && operatorBlocked)} onClick={resumeFromPill}>
              {s('handoffPlanResume')}
            </button>
          )}
          <button type="button" className="button" aria-haspopup="dialog" onClick={() => setOpen(true)}>{s('progressSteps')}</button>
        </>
      )}
    >
      {countdown && <StepReport summary={countdown.summary} notes={countdown.nextStepNotes} />}
      {queueRow}
      <CardLinks chat={chat} sourceID={plan.sourceChatID} compact={compact} onOpen={openChat}>{compact && closeButton}</CardLinks>
      {!open && lastAutoCommand?.status === 'rejected' && (
        <div className="status-line bad" role="alert">{s('handoffPlanAutoRejected')}</div>
      )}

      {/* Takes the place of the plan's sheet. It stays when the snapshot shows the launch before the answer comes. */}
      {confirmFullAccess && (
        <DirectConfirmDialog action="launch_plan_step_full_access" target={plan.id} title={s('handoffPlanLaunchFullAccess')} confirmLabel={s('handoffPlanLaunchFullAccess')}
          onClose={() => setConfirmFullAccess(false)}
          onSuccess={({ chatId }) => { if (chatId && openChat) openChat(chatId); else closeSheet() }} />
      )}
      {open && !confirmFullAccess && (
        <SheetModal title={plan.title} subtitle={s('handoffPlanTitle')} className="handoff-plan-body" onClose={closeSheet}>
          {plan.documentPath && (
            <div className="handoff-plan-meta">
              {s('handoffPlanSpec')}: <code>{plan.documentPath}</code>
            </div>
          )}

          {countdown && (
            <CountdownBanner fireAt={countdown.fireAt} remaining={countdown.remainingSeconds} position={countdown.nextStepPosition} total={countdown.totalSteps}
              detail={`${countdown.targetProjectName} · ${countdown.nextStepTitle}`} summary={countdown.summary} notes={countdown.nextStepNotes} disabled={blocked} onPause={pausePlan} />
          )}
          {queueRow}

          {cancelled ? (
            <p className="handoff-plan-note muted">{s('handoffPlanCancelledNote')}</p>
          ) : closed ? (
            <p className="handoff-plan-note muted">{s('handoffPlanClosedNote')}</p>
          ) : !finished && remainingSteps.length > 0 && (
            <div className="handoff-plan-auto-box">
              <div className="handoff-plan-auto-row">
                <strong>{s('handoffPlanAutoToggle')}</strong>
                <div className="handoff-plan-auto-actions">
                  {!plan.autoAdvanceEnabled ? !lacksPrompts && (
                    <button
                      type="button"
                      className="button small primary"
                      disabled={blocked || operatorBlocked}
                      onClick={() => openReview('enable')}
                    >
                      {s('handoffPlanAutoEnable')}
                    </button>
                  ) : (
                    <>
                      {!plan.pausedReason && (
                        <button type="button" className="button small" disabled={blocked} onClick={pausePlan}>
                          {s('handoffPlanPause')}
                        </button>
                      )}
                      <button type="button" className="button small" disabled={blocked} onClick={disableAuto}>
                        {s('handoffPlanAutoDisable')}
                      </button>
                    </>
                  )}
                </div>
              </div>

              {lacksPrompts && (!plan.autoAdvanceEnabled || plan.pausedRequiresReapproval) && (
                <p className="handoff-plan-note muted">{s('handoffPlanReviewInChat')}</p>
              )}
              {operatorBlocked && !plan.autoAdvanceEnabled && (
                <p className="handoff-plan-warn">{s('handoffPlanPauseOperatorBlocked')}</p>
              )}

              {(plan.autoAdvanceEnabled || narrowBlocked) && plan.pausedReason && (
                <div className="handoff-plan-paused">
                  <p className="handoff-plan-warn">{plan.pausedDetail || localizedPauseReason(plan.pausedReason)}</p>
                  {narrowBlocked ? (
                    <button type="button" className="button small primary" disabled={blocked} onClick={() => setConfirmFullAccess(true)}>
                      {s('handoffPlanLaunchFullAccess')}
                    </button>
                  ) : plan.pausedRequiresReapproval ? !lacksPrompts && (
                    <button
                      type="button"
                      className="button small primary"
                      disabled={blocked || operatorBlocked}
                      onClick={() => openReview('reapprove')}
                    >
                      {s('handoffPlanAutoReapprove')}
                    </button>
                  ) : plan.pausedIsTransient ? (
                    <div className="handoff-plan-auto-actions">
                      <button type="button" className="button small primary" disabled={blocked} onClick={resumeAuto}>
                        {s('handoffPlanAutoResume')}
                      </button>
                      {plan.pausedReason === 'targetUnavailable' && !lacksPrompts && (
                        <button
                          type="button"
                          className="button small"
                          disabled={blocked || operatorBlocked}
                          onClick={() => openReview('reapprove')}
                        >
                          {s('handoffPlanAutoChangeAndResume')}
                        </button>
                      )}
                    </div>
                  ) : null}
                </div>
              )}

              {lastAutoCommand?.status === 'rejected' && (
                <p className="status-line bad" role="alert">{s('handoffPlanAutoRejected')}</p>
              )}

              {plan.autoAdvanceEnabled && !plan.pausedReason && (
                <>
                  {activeAutoSummary && (
                    <p className="handoff-plan-note">
                      <strong>{s('model')}:</strong> {activeAutoSummary}
                    </p>
                  )}
                  <p className="handoff-plan-note muted">{s('handoffPlanAutoActiveHint')}</p>
                </>
              )}

              {reviewMode && (
                <div className="handoff-plan-review" role="region" aria-label={s('handoffPlanAutoReviewTitle')}>
                  <strong>
                    {reviewMode === 'reapprove' ? s('handoffPlanAutoReapproveTitle') : s('handoffPlanAutoReviewTitle')}
                  </strong>
                  <p className="handoff-plan-note muted">{s('handoffPlanAutoReviewHint')}</p>

                  <div className="handoff-plan-review-controls">
                    <ChoiceMenu
                      icon="cpu"
                      label={s('agent')}
                      options={agentOptions}
                      value={reconciledSelection.agent}
                      onChange={updateAgent}
                      disabled={blocked}
                      direction="up"
                    />
                    <ChoiceMenu
                      icon="sparkle"
                      label={s('model')}
                      options={modelOptions}
                      value={reconciledSelection.model}
                      onChange={updateModel}
                      disabled={blocked}
                      direction="up"
                    />
                    {effortOptions.length > 0 && (
                      <ChoiceMenu
                        icon="diamond"
                        label={s('reasoning')}
                        options={effortOptions}
                        value={reconciledSelection.effort}
                        onChange={updateEffort}
                        disabled={blocked}
                        direction="up"
                      />
                    )}
                    {HANDOFF_ADD_ONS.map((addOn) => {
                      const allChecked = remainingSteps.length > 0 && remainingSteps.every((step) =>
                        (stepDrafts[step.id.toLowerCase()]?.roleAddOns ?? step.effectiveRoleAddOns ?? []).includes(addOn.id),
                      )
                      return (
                        <label key={addOn.id} className="handoff-checkbox">
                          <input
                            type="checkbox"
                            checked={allChecked}
                            disabled={blocked}
                            onChange={(event) => applyAddOnToAll(addOn.id, event.target.checked)}
                          />
                          <span>{s(addOn.labelKey)}</span>
                        </label>
                      )
                    })}
                    {showVerifyBuildUI && remainingSteps.some((step) => step.supportsVerifyBuild) && (
                      <label className="handoff-checkbox">
                        <input
                          type="checkbox"
                          checked={remainingSteps.filter((step) => step.supportsVerifyBuild).every((step) =>
                            stepDrafts[step.id.toLowerCase()]?.skipVerifyBuild ?? (step.skipVerifyBuild === true),
                          )}
                          disabled={blocked}
                          onChange={(event) => applySkipVerifyBuildToAll(event.target.checked)}
                        />
                        <span>{s('skipVerifyBuildAll')}</span>
                      </label>
                    )}
                    <label className="handoff-checkbox">
                      <input
                        type="checkbox"
                        checked={openChatAfterAuto}
                        disabled={blocked}
                        onChange={(event) => setOpenChatAfterAuto(event.target.checked)}
                      />
                      <span>{s('handoffPlanOpenChatAfterAuto')}</span>
                    </label>
                  </div>

                  <div className="handoff-plan-review-list">
                    {remainingSteps.map((step) => {
                      const stepKey = step.id.toLowerCase()
                      const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
                      const draft = stepDrafts[stepKey] ?? {
                        agent: (step.agent || reconciledSelection.agent).toLowerCase(),
                        model: reconciledSelection.model,
                        effort: reconciledSelection.effort,
                        roleAddOns: canonicalRoleAddOns(step.effectiveRoleAddOns ?? []),
                        hasExplicitAddOns: step.roleAddOns != null,
                        skipVerifyBuild: step.skipVerifyBuild === true,
                      }
                      const stepAgentOptions = availableHandoffAgents(stepProject, sourceProject, draft.agent)
                      const stepAgentModels = modelsForHandoffAgent(stepProject, sourceProject, draft.agent)
                      const stepModelOptions = modelMenuOptions(stepProject, stepAgentModels)
                      const stepEffortInfo = effortsForHandoffModel(stepProject, stepAgentModels, draft.model)
                      const stepEffortOptions = effortMenuOptions(stepEffortInfo.efforts, stepEffortInfo.defaultEffort)
                      const stepModelSummary = formatHandoffModelSummary({
                        agent: draft.agent,
                        model: draft.model,
                        effort: draft.effort,
                        targetProject: stepProject,
                        fallbackProject: sourceProject,
                      })
                      const activeStepIssue = !draft.userEditedModel && step.selectionIssue ? step.selectionIssue : null
                      return (
                        <div key={step.id} className="handoff-plan-review-step">
                          <div className="handoff-plan-step-head">
                            <strong>{step.position}. {step.title}</strong>
                            {step.useWorktree && <span className="handoff-plan-pill">worktree</span>}
                          </div>
                          <div className="handoff-plan-step-meta">
                            <span>{step.targetProjectName}</span>
                            <span>· {stepModelSummary}</span>
                            {step.effectiveRoleName && (
                              <span className={step.isOperatorRole ? 'handoff-plan-warn' : undefined}>
                                · {step.effectiveRoleName}
                              </span>
                            )}
                          </div>
                          <div className="handoff-plan-review-controls">
                            <ChoiceMenu
                              icon="cpu"
                              label={s('agent')}
                              options={stepAgentOptions}
                              value={draft.agent}
                              onChange={(nextAgent) => {
                                const reconciled = reconcileHandoffSelection({ agent: nextAgent, model: draft.model, effort: draft.effort }, stepProject, sourceProject, stepAgentOptions)
                                setStepDrafts((prev) => ({
                                  ...prev,
                                  [stepKey]: { ...draft, agent: reconciled.agent, model: reconciled.model, effort: reconciled.effort, userEditedModel: true },
                                }))
                              }}
                              disabled={blocked}
                              direction="up"
                            />
                            <ChoiceMenu
                              icon="sparkle"
                              label={s('model')}
                              options={stepModelOptions}
                              value={draft.model}
                              onChange={(nextModel) => {
                                const reconciled = reconcileHandoffSelection({ agent: draft.agent, model: nextModel, effort: draft.effort }, stepProject, sourceProject, stepAgentOptions)
                                setStepDrafts((prev) => ({
                                  ...prev,
                                  [stepKey]: { ...draft, model: reconciled.model, effort: reconciled.effort, userEditedModel: true },
                                }))
                              }}
                              disabled={blocked}
                              direction="up"
                            />
                            {stepEffortOptions.length > 0 && (
                              <ChoiceMenu
                                icon="diamond"
                                label={s('reasoning')}
                                options={stepEffortOptions}
                                value={draft.effort}
                                onChange={(nextEffort) => {
                                  setStepDrafts((prev) => ({
                                    ...prev,
                                    [stepKey]: { ...draft, effort: nextEffort, userEditedModel: true },
                                  }))
                                }}
                                disabled={blocked}
                                direction="up"
                              />
                            )}
                            {HANDOFF_ADD_ONS.map((addOn) => (
                              <label key={addOn.id} className="handoff-checkbox">
                                <input
                                  type="checkbox"
                                  checked={draft.roleAddOns.includes(addOn.id)}
                                  disabled={blocked}
                                  onChange={(event) => {
                                    setStepDrafts((prev) => ({
                                      ...prev,
                                      [stepKey]: {
                                        ...draft,
                                        roleAddOns: toggleAddOnList(draft.roleAddOns, addOn.id, event.target.checked),
                                        hasExplicitAddOns: true,
                                      },
                                    }))
                                  }}
                                />
                                <span>{s(addOn.labelKey)}</span>
                              </label>
                            ))}
                            {showVerifyBuildUI && step.supportsVerifyBuild && (
                              <label className="handoff-checkbox">
                                <input
                                  type="checkbox"
                                  checked={draft.skipVerifyBuild}
                                  disabled={blocked}
                                  onChange={(event) => {
                                    setStepDrafts((prev) => ({
                                      ...prev,
                                      [stepKey]: { ...draft, skipVerifyBuild: event.target.checked },
                                    }))
                                  }}
                                />
                                <span>{s('skipVerifyBuild')}</span>
                              </label>
                            )}
                          </div>
                          {activeStepIssue && (
                            <p className="handoff-plan-warn">{handoffSelectionIssueText(activeStepIssue)}</p>
                          )}
                          <pre className="handoff-plan-review-prompt">{step.prompt}</pre>
                          {step.acceptanceCriteria && (
                            <div className="handoff-plan-step-meta">
                              {s('handoffPlanCriteria')}: {step.acceptanceCriteria}
                            </div>
                          )}
                        </div>
                      )
                    })}
                  </div>

                  <div className="handoff-plan-auto-actions">
                    <button type="button" className="button small" onClick={() => setReviewMode(null)}>
                      {s('handoffPlanCancelBack')}
                    </button>
                    <button
                      type="button"
                      className="button small primary"
                      disabled={blocked || operatorBlocked || hasReviewSelectionIssue || remainingSteps.length === 0}
                      onClick={confirmReview}
                    >
                      {reviewMode === 'reapprove' ? s('handoffPlanAutoReapprove') : s('handoffPlanAutoEnable')}
                    </button>
                  </div>
                </div>
              )}
            </div>
          )}

          {plan.canToggleDeliveryPolicy === true && !withdrawn && !finished && (
            <div className="handoff-plan-auto-box">
              <label className="handoff-checkbox">
                <input type="checkbox" checked={onPlanBranch} disabled={blocked} onChange={(event) => setPlanBranch(event.target.checked)} />
                <span>{s('handoffPlanBranch')}</span>
              </label>
              <p className="handoff-plan-note muted">{s('handoffPlanBranchHint')}</p>
            </div>
          )}

          <div className="handoff-plan-steps-header">
            <div className="handoff-plan-steps-title">
              <strong>{s('handoffPlanStepsHeading')}</strong>
              <span className="muted">
                {t(`${plan.completedCount} из ${plan.totalSteps} готово`, `${plan.completedCount} of ${plan.totalSteps} done`)}
              </span>
            </div>
            {expandableStepIDs.length > 0 && (
              <button type="button" className="button small handoff-plan-expand-all" onClick={toggleExpandAll}>
                {allExpanded ? s('handoffPlanCollapseAll') : s('handoffPlanExpandAll')}
              </button>
            )}
          </div>

          <div className="handoff-plan-steps">
            {plan.steps.map((step) => {
              const stepProject = findProject(device, step.targetProjectID) ?? sourceProject
              const stepAgent = (step.agent || plan.autoAdvanceAgent || reconciledSelection.agent).toLowerCase()
              const stepModels = modelsForHandoffAgent(stepProject, sourceProject, stepAgent)
              const stepModelOpts = modelMenuOptions(stepProject, stepModels)
              const stepModelValue = step.model ?? ''
              const stepEffortInfo = effortsForHandoffModel(stepProject, stepModels, stepModelValue)
              const stepEffortOpts = effortMenuOptions(stepEffortInfo.efforts, stepEffortInfo.defaultEffort)
              const stepEffortValue = step.effort ?? ''
              const stepEffectiveAddOns = canonicalRoleAddOns(step.effectiveRoleAddOns ?? step.roleAddOns ?? [])
              const editablePending = !withdrawn && step.status === 'pending'
              const stepHasDetails = hasStepDetails(step)
              const expanded = stepHasDetails && expandedSteps.has(step.id)
              const detailsID = `handoff-step-details-${plan.id}-${step.id}`
              const isCurrent = activeStep?.id === step.id
              return (
                <div key={step.id} className={'handoff-plan-step status-' + step.status + (isCurrent ? ' current' : '') + (expanded ? ' expanded' : '')}>
                  {stepHasDetails ? (
                    <button
                      type="button"
                      className="handoff-plan-step-head handoff-plan-step-toggle"
                      aria-expanded={expanded}
                      aria-controls={detailsID}
                      onClick={() => toggleStepExpanded(step.id)}
                    >
                      <span className="handoff-plan-step-title">
                        <Icon name="chevronRight" size={13} className={'handoff-plan-step-chevron' + (expanded ? ' chevron-down' : '')} />
                        <strong>{step.position}. {step.title}</strong>
                      </span>
                      <span className={'handoff-plan-step-status' + (isNotDone(step) ? ' not-done' : '')}>{localizedStepStatus(step)}</span>
                    </button>
                  ) : (
                    <div className="handoff-plan-step-head">
                      <strong>{step.position}. {step.title}</strong>
                      <span className={'handoff-plan-step-status' + (isNotDone(step) ? ' not-done' : '')}>{localizedStepStatus(step)}</span>
                    </div>
                  )}
                  <div className="handoff-plan-step-meta">
                    <span>{step.targetProjectName}</span>
                    {step.useWorktree && <span className="handoff-plan-pill">worktree</span>}
                    {step.effectiveRoleName && (
                      <span className={step.isOperatorRole ? 'handoff-plan-warn' : undefined}>
                        · {step.effectiveRoleName}
                      </span>
                    )}
                    {!editablePending && (step.model || step.effort) && (
                      <span>
                        · {formatHandoffModelSummary({
                          agent: stepAgent,
                          model: stepModelValue,
                          effort: stepEffortValue,
                          targetProject: stepProject,
                          fallbackProject: sourceProject,
                        })}
                      </span>
                    )}
                    {!editablePending && stepEffectiveAddOns.map((id) => {
                      const entry = HANDOFF_ADD_ONS.find((item) => item.id === id)
                      return entry ? <span key={id} className="handoff-plan-pill">{s(entry.labelKey)}</span> : null
                    })}
                    {showVerifyBuildUI && !editablePending && step.skipVerifyBuild && (
                      <span className="handoff-plan-pill">{s('skipVerifyBuild')}</span>
                    )}
                    {step.commitSHA && <code>{step.commitSHA}</code>}
                  </div>
                  {step.selectionIssue && (
                    <p className="handoff-plan-warn">{handoffSelectionIssueText(step.selectionIssue)}</p>
                  )}
                  {step.summary && <p className="handoff-plan-step-summary">{step.summary}</p>}
                  {step.nextStepNotes && <p className="handoff-plan-step-summary">{s('handoffNextStepNotes')}: {step.nextStepNotes}</p>}
                  {expanded && (
                    <div id={detailsID} className="handoff-plan-step-details">
                      {step.prompt.trim() && (
                        <div className="handoff-plan-detail-block">
                          <div className="handoff-plan-detail-label">{s('handoffPlanStepPrompt')}</div>
                          <pre className="handoff-plan-step-prompt">{step.prompt}</pre>
                        </div>
                      )}
                      {step.acceptanceCriteria?.trim() && (
                        <div className="handoff-plan-detail-block">
                          <div className="handoff-plan-detail-label">{s('handoffPlanCriteria')}</div>
                          <pre className="handoff-plan-step-criteria">{step.acceptanceCriteria}</pre>
                        </div>
                      )}
                    </div>
                  )}
                  {editablePending && (
                    <div className="handoff-plan-review-controls">
                      <ChoiceMenu
                        icon="sparkle"
                        label={s('model')}
                        options={stepModelOpts}
                        value={stepModelValue}
                        onChange={(nextModel) => updatePendingStepConfig(step, { model: nextModel })}
                        disabled={blocked}
                        direction="up"
                      />
                      {stepEffortOpts.length > 0 && (
                        <ChoiceMenu
                          icon="diamond"
                          label={s('reasoning')}
                          options={stepEffortOpts}
                          value={stepEffortValue}
                          onChange={(nextEffort) => updatePendingStepConfig(step, { effort: nextEffort })}
                          disabled={blocked}
                          direction="up"
                        />
                      )}
                      {HANDOFF_ADD_ONS.map((addOn) => (
                        <label key={addOn.id} className="handoff-checkbox">
                          <input
                            type="checkbox"
                            checked={stepEffectiveAddOns.includes(addOn.id)}
                            disabled={blocked}
                            onChange={(event) => updatePendingStepConfig(step, {
                              roleAddOns: toggleAddOnList(stepEffectiveAddOns, addOn.id, event.target.checked),
                            })}
                          />
                          <span>{s(addOn.labelKey)}</span>
                        </label>
                      ))}
                      {showVerifyBuildUI && step.supportsVerifyBuild && (
                        <label className="handoff-checkbox">
                          <input
                            type="checkbox"
                            checked={step.skipVerifyBuild === true}
                            disabled={blocked}
                            onChange={(event) => updatePendingStepConfig(step, {
                              skipVerifyBuild: event.target.checked,
                            })}
                          />
                          <span>{s('skipVerifyBuild')}</span>
                        </label>
                      )}
                    </div>
                  )}
                  <div className="handoff-plan-step-actions">
                    {step.chatID && openChat && (compact || step.chatID !== chat.id) && (
                      <button type="button" className="button small" onClick={() => openChat(step.chatID!)}>{s('openChat')}</button>
                    )}
                    {step.canStageNext && !withdrawn && (
                      <button type="button" className="button small" disabled={blocked} onClick={() => stageNext(step.id)}>
                        {t(`Подготовить шаг ${step.position + 1}`, `Stage step ${step.position + 1}`)}
                      </button>
                    )}
                    {!withdrawn && !finished && stepActions(step).map(({ action, label, hint }) => (
                      <button key={action} type="button" className="button small" disabled={blocked} title={hint && s(hint)} onClick={() => stepAction(step, action)}>{s(label)}</button>
                    ))}
                  </div>
                </div>
              )
            })}
          </div>

          {(closable || (!withdrawn && !finished)) && (
            <div className="handoff-plan-footer">
              {finished ? null : confirmCancel ? (
                <div className="handoff-plan-auto-actions">
                  <button type="button" className="button small" onClick={() => setConfirmCancel(false)}>
                    {s('handoffPlanCancelBack')}
                  </button>
                  <button type="button" className="button small danger" disabled={blocked} onClick={cancelPlan}>
                    {s('handoffPlanCancelConfirm')}
                  </button>
                </div>
              ) : (
                <button type="button" className="button small" disabled={blocked} onClick={() => setConfirmCancel(true)}>
                  {s('handoffPlanCancel')}
                </button>
              )}
              {!confirmCancel && closeButton}
            </div>
          )}
        </SheetModal>
      )}
    </CardShell>
  )
}
