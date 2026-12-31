import { Fragment, useState } from 'react'
import { folderRemoveLabel, folderWriteLabel, s, type StringKey } from '../i18n/strings'
import { autonomyModePrefix, commands, projectAutonomyModes, projectNarrowPrefix, type NarrowingOperation } from '../protocol/commands'
import { projectActionTarget, type DirectDangerousAction, type DirectExecuteActionResponse } from '../protocol/directTransport'
import { findProject, projectSSHTargets } from '../protocol/snapshot'
import type { ProjectAutonomyMode, RemoteDevice, RemoteProject } from '../protocol/types'
import { addOnSummary, addOnTitle, ChoiceMenu } from './ComposerMenus'
import { useControlCommand } from './ControlNotice'
import { DirectConfirmDialog, FolderPickerDialog, useDirectActions, useDirectProjectMeta } from './DirectActionsContext'
import { DeliveryNotice } from './Dock'
import { EmptyState } from './EmptyState'
import type { EngineLike } from './engineLike'
import { commandStatusText } from './format'
import { Icon } from './Icon'
import { Group, Row, Switch } from './SettingsPage'
import { Toolbar } from './Toolbar'

/** Each one names its project: the page may show another one, or none, before the dialog ends. */
type Dialog =
  | { kind: 'confirm'; action: DirectDangerousAction; target: string; title: string }
  | { kind: 'folder' | 'relocate'; project: string }

interface Props {
  engine: EngineLike
  device: RemoteDevice
  projectID: string
  online: boolean
  onOpenProject: (id: string) => void
}

/** What the agents of a project may do. Less access applies at once; more access needs a confirmation of the Mac. */
export function ProjectSettingsPage({ engine, device, projectID, online, onOpenProject }: Props) {
  const project = findProject(device, projectID)
  const [dialog, setDialog] = useState<Dialog | null>(null)
  /** What the Mac could not move along with the project folder. */
  const [warning, setWarning] = useState<{ project: string; text: string } | null>(null)
  const close = () => setDialog(null)
  const relocated = (from: string, { projectId = from, message }: DirectExecuteActionResponse) => {
    setWarning(message ? { project: projectId.toLowerCase(), text: message } : null)
    // The folder belonged to another project, which took the chats.
    if (projectId.toLowerCase() !== from.toLowerCase()) onOpenProject(projectId)
  }
  return (
    <section className="page">
      <Toolbar title={s('projectSettings')} subtitle={project?.name} />
      <div className="page-body">
        {!project ? <EmptyState icon="folder" title={s('projectSettingsMissing')} />
          : project.narrowerProjectRoles == null ? <EmptyState icon="desktop" title={s('projectSettingsUpdateMac')} />
            : <Settings key={project.id} engine={engine} device={device} project={project} online={online} onDialog={setDialog}
                warning={warning?.project === project.id.toLowerCase() ? warning.text : null} onDismissWarning={() => setWarning(null)} />}
      </div>
      {dialog?.kind === 'confirm' && <DirectConfirmDialog action={dialog.action} target={dialog.target} title={dialog.title} onClose={close} />}
      {dialog?.kind === 'folder' && <AddFolderDialog project={dialog.project} onClose={close} />}
      {dialog?.kind === 'relocate' && (
        <FolderPickerDialog mode="relocate" action="relocate_project" targetOf={(path) => projectActionTarget({ project: dialog.project, path })}
          title={s('projectFolder')} selectLabel={s('folderSelect')} onClose={close} onSuccess={(result) => relocated(dialog.project, result)} />
      )}
    </section>
  )
}

function AddFolderDialog({ project, onClose }: { project: string; onClose: () => void }) {
  const [writable, setWritable] = useState(false)
  return (
    <FolderPickerDialog mode="folder" action="add_project_folder" targetOf={(path) => projectActionTarget({ project, path, writable })}
      title={s('folderGrant')} selectLabel={s('folderSelect')} onClose={onClose} options={
        <div className="segmented" role="group" aria-label={s('folderAccess')}>
          <button type="button" aria-pressed={!writable} onClick={() => setWritable(false)}>{s('folderReadOnly')}</button>
          <button type="button" aria-pressed={writable} onClick={() => setWritable(true)}>{s('folderReadWrite')}</button>
        </div>
      } />
  )
}

const autonomyTexts: Record<ProjectAutonomyMode, { label: StringKey; hint: StringKey }> = {
  off: { label: 'autonomyModeOff', hint: 'autonomyModeOffHint' },
  groomingOnly: { label: 'autonomyModeGrooming', hint: 'autonomyModeGroomingHint' },
  branchOnly: { label: 'autonomyModeBranch', hint: 'autonomyModeBranchHint' },
  fullCycle: { label: 'autonomyModeFull', hint: 'autonomyModeFullHint' },
}

function Settings({ engine, device, project, online, warning, onDialog, onDismissWarning }: {
  engine: EngineLike
  device: RemoteDevice
  project: RemoteProject
  online: boolean
  warning: string | null
  onDialog: (dialog: Dialog) => void
  onDismissWarning: () => void
}) {
  const direct = useDirectActions() !== null
  const meta = useDirectProjectMeta(project.id)
  const control = useControlCommand(engine, device.id, projectNarrowPrefix + project.id.toLowerCase())
  const autonomyControl = useControlCommand(engine, device.id, autonomyModePrefix + project.id.toLowerCase())
  const [query, setQuery] = useState('')
  const locked = !online || control.busy

  const narrow = (operation: NarrowingOperation, value: string) => {
    void engine.perform((owner) => commands.narrowProjectAccess({ owner, device: device.id, project: project.id }, operation, value))
  }
  const widen = (action: DirectDangerousAction, title: string, change: { value?: string; path?: string; writable?: boolean }) =>
    onDialog({ kind: 'confirm', action, title, target: projectActionTarget({ project: project.id, ...change }) })

  const wanted = query.trim().toLowerCase()
  const matches = (...texts: Array<string | null | undefined>) => texts.some((text) => text?.toLowerCase().includes(wanted))

  const { settings, narrowerProjectRoles, accessPresets } = project
  const roles = settings?.roles ?? []
  const role = settings?.projectRole ?? ''
  const showRole = roles.length > 0 && matches(s('projectRole'), ...roles.map((item) => item.name))
  const addOns = (settings?.addOns ?? []).filter((item) => item.id !== 'ssh' && matches(s('projectAddOns'), addOnTitle(item), addOnSummary(item)))
  const showRoot = matches(s('projectFolders'), s('projectFolder'), s('folderRelocate'), meta?.projectRoot)
  const folders = (meta?.extraRoots ?? []).filter((folder) => matches(s('projectFolders'), folder.path))
  const showAddFolder = direct && matches(s('projectFolders'), s('folderGrant'))
  const catalog = device.snapshot.projects.find((item) => item.accessPresetCatalog != null)?.accessPresetCatalog ?? []
  const presets = catalog.filter((item) => matches(s('projectAccessSets'), item.name))
  const sshTargets = projectSSHTargets(project).filter((target) => matches(s('projectSSHTargets'), target))
  const showFolders = showRoot || folders.length > 0 || showAddFolder

  /** Undefined on an older Mac, and for a mode that this page does not know. */
  const mode = projectAutonomyModes.find((id) => id === project.autonomyMode)
  const showAutonomy = mode !== undefined && matches(s('autonomyTitle'), s('autonomyMode'), ...projectAutonomyModes.map((id) => s(autonomyTexts[id].label)))
  const setMode = (next: ProjectAutonomyMode) => {
    if (!mode || next === mode) return
    if (projectAutonomyModes.indexOf(next) > projectAutonomyModes.indexOf(mode)) return widen('raise_project_autonomy_mode', s('autonomyTitle'), { value: next })
    void engine.perform((owner) => commands.setProjectAutonomyMode({ owner, device: device.id, project: project.id }, next))
  }

  return (
    <div className="settings-page project-settings">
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

      {showRole && (
        <Group title={s('projectRole')}>
          <Row title={s('role')}>
            <ChoiceMenu label={s('projectRole')} options={roles.map((item) => ({ id: item.id, label: item.name }))} value={role} disabled={locked}
              direction="down" triggerClassName="select-trigger" onChange={(id) => {
                if (id === role) return
                if (narrowerProjectRoles?.includes(id)) narrow('role', id)
                else widen('widen_project_role', s('projectRole'), { value: id })
              }} />
          </Row>
        </Group>
      )}

      {showAutonomy && (
        <Group title={s('autonomyTitle')}>
          <Row title={s('autonomyMode')} detail={s(autonomyTexts[mode].hint)}>
            <ChoiceMenu label={s('autonomyTitle')} options={projectAutonomyModes.map((id) => ({ id, label: s(autonomyTexts[id].label) }))} value={mode}
              disabled={!online || autonomyControl.busy} direction="down" triggerClassName="select-trigger" onChange={(id) => setMode(id as ProjectAutonomyMode)} />
          </Row>
        </Group>
      )}

      {addOns.length > 0 && (
        <Group title={s('projectAddOns')}>
          {addOns.map((item) => {
            const on = settings?.projectAddOns?.includes(item.id) === true, title = addOnTitle(item)
            return (
              <Row key={item.id} title={title} detail={addOnSummary(item) ?? undefined}>
                <Switch label={title} on={on} disabled={locked}
                  onClick={() => on ? narrow('remove_add_on', item.id) : widen('enable_project_add_on', title, { value: item.id })} />
              </Row>
            )
          })}
        </Group>
      )}

      {showFolders && (
        <Group title={s('projectFolders')}>
          {showRoot && (
            <Row title={s('projectFolder')} detail={direct ? meta?.projectRoot : s('projectFoldersDirectOnly')}>
              {project.folderMissing === true && (
                <span className="settings-value project-folder-missing"><span className="dot bad" aria-hidden="true" />{s('projectFolderMissing')}</span>
              )}
              {direct && <button type="button" className="button" disabled={!online} onClick={() => onDialog({ kind: 'relocate', project: project.id })}>{s('folderRelocate')}</button>}
            </Row>
          )}
          {folders.map(({ path, writable }) => (
            <Row key={path} title={path} detail={s(writable ? 'folderReadWrite' : 'folderReadOnly')}>
              <span className="settings-value">
                <Switch label={folderWriteLabel(path)} on={writable} disabled={locked}
                  onClick={() => writable ? narrow('folder_read_only', path) : widen('grant_project_folder_write', s('folderAccess'), { path, writable: true })} />
                <button type="button" className="icon-button" disabled={locked} onClick={() => narrow('remove_folder', path)} aria-label={folderRemoveLabel(path)} title={folderRemoveLabel(path)}>
                  <Icon name="trash" size={16} />
                </button>
              </span>
            </Row>
          ))}
          {showAddFolder && (
            <div className="settings-block">
              <button type="button" className="button" disabled={!online} onClick={() => onDialog({ kind: 'folder', project: project.id })}>{s('folderGrant')}</button>
            </div>
          )}
        </Group>
      )}

      {presets.length > 0 && (
        <Group title={s('projectAccessSets')}>
          {presets.map((item) => {
            const on = accessPresets?.includes(item.id) === true
            return (
              <Row key={item.id} title={item.name}>
                <Switch label={item.name} on={on} disabled={locked}
                  onClick={() => on ? narrow('remove_access_preset', item.id) : widen('enable_project_access_preset', item.name, { value: item.id })} />
              </Row>
            )
          })}
        </Group>
      )}

      {sshTargets.length > 0 && (
        <Group title={s('projectSSHTargets')}>
          {sshTargets.map((target) => <Row key={target} title={target}>{null}</Row>)}
          <div className="settings-block"><p className="settings-hint">{s('projectSSHTargetsMacOnly')}</p></div>
        </Group>
      )}

      {!showRole && !showAutonomy && addOns.length === 0 && !showFolders && presets.length === 0 && sshTargets.length === 0 && <p className="settings-hint" role="status">{s('projectSettingsNothing')}</p>}

      <div className="project-settings-status">
        {warning && (
          <div className="settings-note" role="alert">
            <Icon name="warning" size={14} />
            <span>{warning}</span>
            <button type="button" className="icon-button small" onClick={onDismissWarning} aria-label={s('close')} title={s('close')}><Icon name="close" size={14} /></button>
          </div>
        )}
        {(control.busy || autonomyControl.busy) && <p className="status-line wait" role="status">{s('projectSettingsSaving')}</p>}
        {[control, autonomyControl].map(({ state, key, sent }) => (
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
