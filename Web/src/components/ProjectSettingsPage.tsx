import { Fragment, useState } from 'react'
import { assistantInvestigationBudget, assistantLiveBudget, assistantShadowProgress, folderMakeReadOnlyLabel, folderRemoveLabel, s, type StringKey } from '../i18n/strings'
import { autonomyModePrefix, commands, projectAutonomyModes, projectDeliveryBoundaries, projectNarrowPrefix, setAssistantModePrefix, setAssistantProjectEnabledPrefix, setOfflineBacklogWorkerPrefix, setProjectDeliveryBoundaryPrefix, type NarrowingOperation } from '../protocol/commands'
import { projectActionTarget, type DirectDangerousAction } from '../protocol/directTransport'
import { assistantStatus } from '../protocol/overview'
import { findProject } from '../protocol/snapshot'
import type { ProjectAutonomyMode, ProjectDeliveryBoundary, RemoteDevice, RemoteProject } from '../protocol/types'
import { addOnSummary, addOnTitle, ChoiceMenu } from './ComposerMenus'
import { useControlCommand } from './ControlNotice'
import { DirectConfirmDialog, useDirectProjectMeta } from './DirectActionsContext'
import { DeliveryNotice } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { commandStatusText } from './format'
import { Icon } from './Icon'
import { Group, Row, Switch } from './SettingsPage'
import { assistantEscalations, assistantModeText } from './ShadowReviewBar'
import { Toolbar } from './Toolbar'

interface Props {
  engine: EngineLike
  device: RemoteDevice
  projectID: string
  online: boolean
  /** Opens a chat where an agent proposes the change; absent when the project takes no new chat. */
  onConfigureViaChat?: (projectID: string) => void
}

/** What the agents of a project may do. The page only takes access away, which applies at once; every other change goes through a chat. */
export function ProjectSettingsPage({ engine, device, projectID, online, onConfigureViaChat }: Props) {
  const project = findProject(device, projectID)
  return (
    <section className="page">
      <Toolbar title={s('projectSettings')} subtitle={project?.name} />
      <div className="page-body">
        {!project ? <EmptyState icon="folder" title={s('projectSettingsMissing')} />
          : project.narrowerProjectRoles == null ? <EmptyState icon="desktop" title={s('projectSettingsUpdateMac')} />
            : <Settings key={project.id} engine={engine} device={device} project={project} online={online} onConfigureViaChat={onConfigureViaChat} />}
      </div>
    </section>
  )
}

const autonomyTexts: Record<ProjectAutonomyMode, { label: StringKey; hint: StringKey }> = {
  off: { label: 'autonomyModeOff', hint: 'autonomyModeOffHint' },
  groomingOnly: { label: 'autonomyModeGrooming', hint: 'autonomyModeGroomingHint' },
  branchOnly: { label: 'autonomyModeBranch', hint: 'autonomyModeBranchHint' },
  fullCycle: { label: 'autonomyModeFull', hint: 'autonomyModeFullHint' },
}

const boundaryTexts: Record<ProjectDeliveryBoundary, { label: StringKey; hint: StringKey }> = {
  own: { label: 'deliveryBoundaryOwn', hint: 'deliveryBoundaryOwnHint' },
  client: { label: 'deliveryBoundaryClient', hint: 'deliveryBoundaryClientHint' },
}

function Settings({ engine, device, project, online, onConfigureViaChat }: Omit<Props, 'projectID'> & { project: RemoteProject }) {
  const meta = useDirectProjectMeta(project.id)
  const control = useControlCommand(engine, device.id, projectNarrowPrefix + project.id.toLowerCase())
  const autonomyControl = useControlCommand(engine, device.id, autonomyModePrefix + project.id.toLowerCase())
  const assistantControl = useControlCommand(engine, device.id, setAssistantModePrefix + project.id.toLowerCase())
  const offlineControl = useControlCommand(engine, device.id, setOfflineBacklogWorkerPrefix + project.id.toLowerCase())
  const boundaryControl = useControlCommand(engine, device.id, setProjectDeliveryBoundaryPrefix + project.id.toLowerCase())
  const assistantProjectControl = useControlCommand(engine, device.id, setAssistantProjectEnabledPrefix + project.id.toLowerCase())
  const controls = [control, autonomyControl, boundaryControl, assistantControl, assistantProjectControl, offlineControl]
  const [query, setQuery] = useState('')
  const [tab, setTab] = useState<StringKey | null>(null)
  const [dialog, setDialog] = useState<{ action: DirectDangerousAction; target: string; title: string } | null>(null)
  const locked = !online || control.busy
  const widen = (action: DirectDangerousAction, title: string, fields: { value?: string } = {}) => {
    setDialog({ action, target: projectActionTarget({ project: project.id, ...fields }), title })
  }

  const narrow = (operation: NarrowingOperation, value: string) => {
    void engine.perform((owner) => commands.narrowProjectAccess({ owner, device: device.id, project: project.id }, operation, value))
  }

  const wanted = query.trim().toLowerCase()
  const matches = (...texts: Array<string | null | undefined>) => texts.some((text) => text?.toLowerCase().includes(wanted))

  const { settings, narrowerProjectRoles, accessPresets } = project
  const role = settings?.projectRole ?? ''
  const roleName = settings?.roles?.find((item) => item.id === role)?.name ?? role
  const narrowerRoles = (settings?.roles ?? []).filter((item) => item.id !== role && narrowerProjectRoles?.includes(item.id))
  const showRole = roleName !== '' && matches(s('projectRole'), roleName, ...narrowerRoles.map((item) => item.name))
  const addOns = (settings?.addOns ?? []).filter((item) => item.id !== 'ssh' && settings?.projectAddOns?.includes(item.id)
    && matches(s('projectAddOns'), addOnTitle(item), addOnSummary(item)))
  const folders = (meta?.extraRoots ?? []).filter((folder) => matches(s('projectExtraFolders'), folder.path))
  const catalog = device.snapshot.projects.find((item) => item.accessPresetCatalog != null)?.accessPresetCatalog ?? []
  const presets = catalog.filter((item) => accessPresets?.includes(item.id) && matches(s('projectAccessSets'), item.name))

  /** Undefined on an older Mac, and for a mode that this page does not know. */
  const mode = projectAutonomyModes.find((id) => id === project.autonomyMode)
  const modes = mode ? projectAutonomyModes.slice(0, projectAutonomyModes.indexOf(mode) + 1) : []
  const showAutonomy = mode !== undefined && matches(s('autonomyTitle'), s('autonomyMode'), ...modes.map((id) => s(autonomyTexts[id].label)))

  /** Undefined on an older Mac, and for a boundary that this page does not know. */
  const boundary = projectDeliveryBoundaries.find((id) => id === project.deliveryBoundary)
  const showBoundary = boundary !== undefined && matches(s('autonomyTitle'), s('deliveryBoundary'), ...projectDeliveryBoundaries.map((id) => s(boundaryTexts[id].label)))
  const setBoundary = (next: ProjectDeliveryBoundary) => {
    if (next === boundary) return
    if (next === 'own') return widen('set_project_delivery_boundary', s('deliveryBoundary'), { value: next })
    void engine.perform((owner) => commands.setProjectDeliveryBoundary({ owner, device: device.id, project: project.id }, next))
  }

  const assistant = assistantStatus(device), escalations = assistant ? assistantEscalations(assistant) : []
  const showAssistant = assistant !== null && matches(s('assistantTitle'), s('assistantMode'), assistantModeText(assistant.mode), s('assistantTurnOff'), ...escalations.map(({ label }) => s(label)))
  const projectEnabled = assistant?.enabledProjectIDs.some((id) => id.toLowerCase() === project.id.toLowerCase()) === true
  const assistantProjectHint = s(boundary === 'client' ? 'assistantProjectOptInClientHint' : 'assistantProjectOptInHint')
  const showAssistantProject = assistant !== null && matches(s('assistantTitle'), s('assistantProjectOptIn'), assistantProjectHint)
  const toggleAssistantProject = () => {
    if (!projectEnabled) return widen('set_assistant_project_enabled', s('assistantProjectOptIn'), { value: 'true' })
    void engine.perform((owner) => commands.setAssistantProjectEnabled({ owner, device: device.id, project: project.id }, false))
  }
  const offlineWorker = project.allowOfflineBacklogWorker
  const showOffline = offlineWorker != null && matches(s('assistantTitle'), s('offlineWorker'), s('offlineWorkerHint'))
  const toggleOffline = () => {
    if (offlineWorker) return widen('set_offline_backlog_worker', s('offlineWorker'), { value: 'false' })
    void engine.perform((owner) => commands.setOfflineBacklogWorker({ owner, device: device.id, project: project.id }, true))
  }

  const availability: Array<[title: StringKey, available: boolean]> = [
    ['projectRole', showRole], ['autonomyTitle', showAutonomy || showBoundary], ['assistantTitle', showAssistant || showAssistantProject || showOffline],
    ['projectAddOns', addOns.length > 0], ['projectExtraFolders', folders.length > 0], ['projectAccessSets', presets.length > 0],
  ]
  const sections = availability.filter(([, available]) => available).map(([title]) => title)
  /** The chosen section can go away, for example with its last folder. */
  const current = sections.find((title) => title === tab) ?? sections[0]
  /** A search shows the matches of every section; otherwise one section is open. */
  const shown = (title: StringKey) => wanted ? sections.includes(title) : title === current

  return (
    <div className="settings-page project-settings">
      {onConfigureViaChat && (
        <button type="button" className="button primary settings-via-chat" onClick={() => onConfigureViaChat(project.id)}>
          <Icon name="pencil" size={14} />{s('configureViaChat')}
        </button>
      )}
      <div className="sidebar-search archive-search">
        <Icon name="search" size={14} />
        <input type="search" value={query} placeholder={s('projectSettingsSearch')} aria-label={s('projectSettingsSearch')} autoComplete="off" spellCheck={false}
          onChange={(event) => setQuery(event.target.value)} />
        {query && (
          <button type="button" className="icon-button small" onClick={() => setQuery('')} aria-label={s('searchClear')} title={s('searchClear')}>
            <Icon name="close" size={12} />
          </button>
        )}
      </div>

      {!wanted && sections.length > 1 && (
        <div className="segmented project-settings-tabs" role="group" aria-label={s('projectSettingsSections')}>
          {sections.map((title) => (
            <button key={title} type="button" aria-pressed={title === current} onClick={() => setTab(title)}>{s(title)}</button>
          ))}
        </div>
      )}

      {shown('projectRole') && (
        <Group title={s('projectRole')}>
          <Row title={s('role')}>
            {narrowerRoles.length === 0 ? <span className="settings-value">{roleName}</span> : (
              <ChoiceMenu label={s('projectRole')} options={[{ id: role, label: roleName }, ...narrowerRoles.map((item) => ({ id: item.id, label: item.name }))]} value={role}
                disabled={locked} direction="down" triggerClassName="select-trigger" onChange={(id) => { if (id !== role) narrow('role', id) }} />
            )}
          </Row>
        </Group>
      )}

      {shown('autonomyTitle') && (
        <Group title={s('autonomyTitle')}>
          {showAutonomy && (
            <Row title={s('autonomyMode')} detail={s(autonomyTexts[mode].hint)}>
              {modes.length === 1 ? <span className="settings-value">{s(autonomyTexts[mode].label)}</span> : (
                <ChoiceMenu label={s('autonomyTitle')} options={modes.map((id) => ({ id, label: s(autonomyTexts[id].label) }))} value={mode}
                  disabled={!online || autonomyControl.busy} direction="down" triggerClassName="select-trigger" onChange={(id) => {
                    if (id !== mode) void engine.perform((owner) => commands.setProjectAutonomyMode({ owner, device: device.id, project: project.id }, id as ProjectAutonomyMode))
                  }} />
              )}
            </Row>
          )}
          {showBoundary && (
            <Row title={s('deliveryBoundary')} detail={s(boundaryTexts[boundary].hint)}>
              <ChoiceMenu label={s('deliveryBoundary')} options={projectDeliveryBoundaries.map((id) => ({ id, label: s(boundaryTexts[id].label) }))} value={boundary}
                disabled={!online || boundaryControl.busy} direction="down" triggerClassName="select-trigger" onChange={(id) => setBoundary(id as ProjectDeliveryBoundary)} />
            </Row>
          )}
        </Group>
      )}

      {shown('assistantTitle') && (
        <Group title={s('assistantTitle')}>
          {showAssistant && (
            <Row title={`${s('assistantMode')}: ${assistantModeText(assistant.mode)}`}
              detail={[assistant.mode === 'shadow' && assistantShadowProgress(assistant), assistantInvestigationBudget(assistant.budget), assistant.mode === 'live' && assistantLiveBudget(assistant.budget),
                assistant.mode === 'live' && s(assistant.rampRaised ? 'assistantRampRaised' : 'assistantRampInitial')].filter(Boolean).join(' · ')}>
              <div className="assistant-mode-actions">
                {escalations.map(({ label, target }) => (
                  <button key={target} type="button" className="button" disabled={!online || assistantControl.busy}
                    onClick={() => setDialog({ action: 'set_assistant_mode', target, title: s(label) })}>{s(label)}</button>
                ))}
                {assistant.mode !== 'off' && (
                  <button type="button" className="button danger" disabled={!online || assistantControl.busy}
                    onClick={() => void engine.perform((owner) => commands.setAssistantMode({ owner, device: device.id, project: project.id }, 'off'))}>{s('assistantTurnOff')}</button>
                )}
              </div>
            </Row>
          )}
          {showAssistantProject && (
            <Row title={s('assistantProjectOptIn')} detail={assistantProjectHint}>
              <Switch label={s('assistantProjectOptIn')} on={projectEnabled} disabled={!online || assistantProjectControl.busy} onClick={toggleAssistantProject} />
            </Row>
          )}
          {showOffline && (
            <Row title={s('offlineWorker')} detail={s('offlineWorkerHint')}>
              <Switch label={s('offlineWorker')} on={offlineWorker} disabled={!online || offlineControl.busy} onClick={toggleOffline} />
            </Row>
          )}
        </Group>
      )}

      {shown('projectAddOns') && (
        <Group title={s('projectAddOns')}>
          {addOns.map((item) => (
            <Row key={item.id} title={addOnTitle(item)} detail={addOnSummary(item) ?? undefined}>
              <Switch label={addOnTitle(item)} on disabled={locked} onClick={() => narrow('remove_add_on', item.id)} />
            </Row>
          ))}
        </Group>
      )}

      {shown('projectExtraFolders') && (
        <Group title={s('projectExtraFolders')}>
          {folders.map(({ path, writable }) => (
            <Row key={path} title={path} detail={s(writable ? 'folderReadWrite' : 'folderReadOnly')}>
              <span className="settings-value">
                {writable && (
                  <button type="button" className="button" disabled={locked} onClick={() => narrow('folder_read_only', path)} aria-label={folderMakeReadOnlyLabel(path)}>{s('folderMakeReadOnly')}</button>
                )}
                <button type="button" className="icon-button" disabled={locked} onClick={() => narrow('remove_folder', path)} aria-label={folderRemoveLabel(path)} title={folderRemoveLabel(path)}>
                  <Icon name="trash" size={16} />
                </button>
              </span>
            </Row>
          ))}
        </Group>
      )}

      {shown('projectAccessSets') && (
        <Group title={s('projectAccessSets')}>
          {presets.map((item) => (
            <Row key={item.id} title={item.name}>
              <Switch label={item.name} on disabled={locked} onClick={() => narrow('remove_access_preset', item.id)} />
            </Row>
          ))}
        </Group>
      )}

      {sections.length === 0 && <p className="settings-hint" role="status">{s('projectSettingsNothing')}</p>}

      {dialog && <DirectConfirmDialog action={dialog.action} target={dialog.target} title={dialog.title} onClose={() => setDialog(null)} onSuccess={() => setDialog(null)} />}

      <div className="project-settings-status">
        {controls.some(({ busy }) => busy) && <p className="status-line wait" role="status">{s('projectSettingsSaving')}</p>}
        {controls.map(({ state, key, sent }) => (
          <Fragment key={key}>
            {(sent?.status === 'rejected' || sent?.status === 'uncertain') && (
              <p className="status-line bad" role="alert">{sent.status === 'rejected' ? s('settingNotChanged') : commandStatusText(sent)}</p>
            )}
            <DeliveryNotice engine={engine} state={state} keyValue={key} />
          </Fragment>
        ))}
      </div>
    </div>
  )
}
