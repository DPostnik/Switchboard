// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import type { RemoteBackupStatus, RemoteCommand, RemoteDevice } from '../protocol/types'
import type { EngineLike } from './engineLike'
import { SettingsPage } from './SettingsPage'
import type { ThemeController } from './theme'

const owner = '11111111-1111-4111-8111-111111111111'
const projectID = '33333333-3333-4333-8333-333333333333'
const theme = { preference: 'system', resolved: 'swiss-zinc', setPreference: () => {} } as unknown as ThemeController
const noop = () => {}

const backup: RemoteBackupStatus = {
  running: false, localEnabled: true, remoteEnabled: true, endpoint: 'https://account.r2.cloudflarestorage.com', bucket: 'my-backups', region: 'auto',
  prefix: 'switchboard-backups/', nightlyHour: 3, credentialsConfigured: true, encryptionKeyConfigured: true, lastBackupAt: new Date().toISOString(),
  lastBackupTier: 'weekly', lastCompressedBytes: 5 * 1024 * 1024, localCount: 5, remoteStatus: 'ok', lastRemoteUploadAt: new Date().toISOString(), remoteCount: 4, canControl: true,
}

function makeDevice(backupStatus?: RemoteBackupStatus): RemoteDevice {
  return {
    id: '22222222-2222-4222-8222-222222222222', owner, name: 'Mac', seen: '2026-12-29T12:00:00Z', revision: 1, projects: [projectID],
    snapshot: { version: 1, projects: [{ id: projectID, name: 'Switchboard', backupStatus }], chats: [] },
  }
}

/** Keeps the sent commands; `settle` reports what the Mac did with the last one. */
class FakeEngine {
  state: { commands: RemoteCommand[] } = { commands: [] }
  private listeners = new Set<() => void>()
  subscribe = (listener: () => void) => {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }
  getState = () => this.state
  perform = async (make: (owner: string) => RemoteCommand) => {
    const command = make(owner)
    this.state = { commands: [command, ...this.state.commands] }
    return command
  }
  settle(status: string) {
    const [last, ...rest] = this.state.commands
    this.state = { commands: [{ ...last!, status }, ...rest] }
    for (const listener of this.listeners) listener()
  }
}

describe('SettingsPage backups', () => {
  let container: HTMLElement
  let root: Root
  let engine: FakeEngine

  beforeEach(() => {
    ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    engine = new FakeEngine()
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => {
    act(() => root.unmount())
    container.remove()
  })

  const show = (status?: RemoteBackupStatus, options: { online?: boolean; engine?: boolean } = {}) => act(async () => root.render(
    <SettingsPage engine={options.engine === false ? undefined : engine as unknown as EngineLike} lang="en" theme={theme} connection="connected" error={null}
      device={makeDevice(status)} devices={[]} online={options.online ?? true} onChooseDevice={noop} onToggleLanguage={noop} onSignOut={noop} />,
  ))
  const runButton = () => container.querySelector<HTMLButtonElement>('.backup-summary button')!
  const saveButton = () => container.querySelector<HTMLButtonElement>('.backup-save')!
  const dot = () => container.querySelector('.backup-summary .dot')!.className
  const type = (field: string, value: string) => act(async () => {
    const input = container.querySelector<HTMLInputElement>(`.backup-field-${field} input`)!
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, value)
    input.dispatchEvent(new Event('input', { bubbles: true }))
  })

  it('omits the section for a Mac without backup status', async () => {
    await show(undefined)
    expect(container.textContent).not.toContain('Backups')
  })

  it('shows the status, an error and an unknown cloud state', async () => {
    await show(backup)
    expect(container.textContent).toContain('just now · weekly')
    expect(container.textContent).toContain('5.0 MB · 5 / 7 on the Mac')
    expect(container.textContent).toContain('uploaded just now · 4 / 7 in the cloud')
    expect(dot()).toBe('dot ok')

    await show({ ...backup, running: true })
    expect(dot()).toBe('dot wait')
    expect(runButton().disabled).toBe(true)

    await show({ ...backup, lastBackupAt: null })
    expect(dot()).toBe('dot wait')
    expect(container.textContent).toContain('No backups yet')

    await show({ ...backup, lastError: 'S3: 403', remoteStatus: 'paused' })
    expect(dot()).toBe('dot bad')
    expect(container.querySelector('[role="alert"]')!.textContent).toBe('S3: 403')
    expect(container.querySelector('.backup-remote-status')!.textContent).toBe('Unknown state')
  })

  it('runs a backup once and reports a refusal', async () => {
    await show(backup)
    await act(async () => runButton().click())
    expect(engine.state.commands).toHaveLength(1)
    expect(engine.state.commands[0]).toMatchObject({ project: projectID, chat: 'backup:now', kind: 'control' })
    expect(runButton().disabled).toBe(true)
    await act(async () => engine.settle('rejected'))
    expect(container.textContent).toContain('Could not start the backup')
    expect(runButton().disabled).toBe(false)
  })

  it('cannot run offline, without control, without an engine or with both places off', async () => {
    await show(backup, { online: false })
    expect(runButton().disabled).toBe(true)
    await show({ ...backup, canControl: null })
    expect(runButton().disabled).toBe(true)
    expect(container.textContent).toContain('update Switchboard on the Mac')
    await show({ ...backup, localEnabled: false, remoteEnabled: false })
    expect(runButton().disabled).toBe(true)
    await show(backup, { engine: false })
    expect(runButton().disabled).toBe(true)
  })

  it('saves valid changes only and follows the Mac afterwards', async () => {
    await show(backup)
    expect(saveButton().disabled).toBe(true)
    await type('bucket', 'Bad')
    expect(container.querySelector('.backup-error')!.textContent).toContain('Bucket name')
    expect(saveButton().disabled).toBe(true)

    await type('bucket', 'other-bucket')
    expect(saveButton().disabled).toBe(false)
    await act(async () => saveButton().click())
    const { localEnabled, remoteEnabled, endpoint, region, prefix, nightlyHour } = backup
    expect(engine.state.commands[0]!.chat).toBe('backup:config')
    expect(JSON.parse(engine.state.commands[0]!.text)).toEqual({
      action: 'configure_backup', backupConfig: { localEnabled, remoteEnabled, endpoint, bucket: 'other-bucket', region, prefix, nightlyHour },
    })
    expect(saveButton().disabled).toBe(true)

    // A refused change can be sent again.
    await act(async () => engine.settle('rejected'))
    expect(container.textContent).toContain('Could not save the backup settings')
    expect(saveButton().disabled).toBe(false)

    await act(async () => saveButton().click())
    await act(async () => engine.settle('submitted'))
    expect(saveButton().disabled).toBe(true)
    await show({ ...backup, bucket: 'other-bucket' })
    await show({ ...backup, bucket: 'changed-on-mac' })
    expect(container.querySelector<HTMLInputElement>('.backup-field-bucket input')!.value).toBe('changed-on-mac')
  })
})

describe('SettingsPage automatic summary', () => {
  it('follows the Mac, shows the wanted state while it is sent and returns after a refusal', async () => {
    ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    const engine = new FakeEngine()
    const container = document.body.appendChild(document.createElement('div'))
    const root = createRoot(container)
    const show = (value?: boolean) => {
      const device = makeDevice()
      if (value !== undefined) device.snapshot.projects[0]!.turnProgressAutoSummary = value
      return act(async () => root.render(<SettingsPage engine={engine as unknown as EngineLike} lang="en" theme={theme} connection="connected" error={null}
        device={device} devices={[]} online onChooseDevice={noop} onToggleLanguage={noop} onSignOut={noop} />))
    }
    const toggle = () => container.querySelector<HTMLButtonElement>('[aria-label="Automatic summary of long turns"]')
    await show()
    expect(toggle()).toBeNull()
    await show(true)
    await act(async () => toggle()!.click())
    expect(JSON.parse(engine.state.commands[0]!.text)).toEqual({ action: 'set_turn_progress_auto_summary', enabled: false })
    expect([toggle()!.getAttribute('aria-checked'), toggle()!.disabled]).toEqual(['false', true])
    await act(async () => engine.settle('rejected'))
    expect([toggle()!.getAttribute('aria-checked'), toggle()!.disabled]).toEqual(['true', false])
    expect(container.textContent).toContain('The Mac did not change the setting.')
    act(() => root.unmount())
    container.remove()
  })
})
