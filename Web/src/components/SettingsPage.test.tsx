// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteAppSettingsSummary, RemoteAutonomyState, RemoteBackupStatus, RemoteCommand, RemoteDevice } from '../protocol/types'
import { DirectActionsProvider, type DirectActionsClient } from './DirectActionsContext'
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

describe('SettingsPage autonomy', () => {
  let container: HTMLElement, root: Root, engine: FakeEngine, calls: unknown[][]
  const client = {
    confirmDangerousAction: async (action: string, target: string) => { calls.push(['confirm', action, target]); return { token: 't', expiresAt: '', action, target, title: 'Host title', effect: '' } },
    executeDangerousAction: async (...call: string[]) => { calls.push(['execute', ...call]); return { ok: true } },
  } as unknown as DirectActionsClient
  const off: RemoteAutonomyState = { enabled: false, breakerOpen: false, watchdogStatus: 'not_installed', watchdogCanInstall: true }

  beforeEach(() => {
    ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    engine = new FakeEngine()
    calls = []
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  const show = (autonomy?: RemoteAutonomyState, { direct = true, lang = 'en' as 'en' | 'ru' } = {}) => act(async () => {
    setLanguage(lang)
    const device = makeDevice()
    device.snapshot.projects[0]!.autonomy = autonomy
    const page = <SettingsPage engine={engine as unknown as EngineLike} lang={lang} theme={theme} connection="connected" error={null} device={device} devices={[]} online
      onChooseDevice={noop} onToggleLanguage={noop} onSignOut={noop} />
    root.render(direct ? <DirectActionsProvider transport={client}>{page}</DirectActionsProvider> : page)
  })
  const button = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label)
  const click = (label: string) => act(async () => button(label)!.click())
  const confirm = () => act(async () => document.querySelector<HTMLButtonElement>('.direct-confirm-button')!.click())

  it('is absent on an older Mac', async () => {
    await show(undefined)
    expect(button('Coordinator autonomy')).toBeUndefined()
  })

  it('turns off with a command, over the cloud too, and follows the Mac', async () => {
    const on = { ...off, enabled: true }
    await show(on, { direct: false })
    await click('Coordinator autonomy')
    expect(engine.state.commands.map(({ chat, text }) => [chat, JSON.parse(text)])).toEqual([['autonomy-enabled:' + projectID, { action: 'set_autonomy_enabled', enabled: false }]])
    expect(button('Coordinator autonomy')!.getAttribute('aria-checked')).toBe('false')
    await act(async () => engine.settle('rejected'))
    expect(button('Coordinator autonomy')!.getAttribute('aria-checked')).toBe('true')
    expect(container.textContent).toContain('The Mac did not change the setting.')
  })

  it('confirms turning on, clearing the pause and installing the Watchdog on the Mac', async () => {
    await show({ ...off, breakerOpen: true, pauseReason: 'Сбои', pauseReasons: { ru: 'Сбои', en: 'Failures' }, watchdogError: 'No access' })
    expect(container.textContent).toContain('Failures')
    expect(container.textContent).toContain('Not installed')
    expect(container.querySelector('[role="alert"]')!.textContent).toBe('No access')
    for (const [label, action, target] of [['Coordinator autonomy', 'enable_autonomy', 'autonomy'], ['Clear pause', 'clear_autonomy_pause', 'autonomy'], ['Install Watchdog', 'install_watchdog', 'watchdog']]) {
      calls = []
      await click(label!)
      await confirm()
      expect(calls).toEqual([['confirm', action, target], ['execute', action, target, 't']])
    }
    expect(engine.state.commands).toEqual([])
  })

  it('sends none of them over the cloud', async () => {
    await show({ ...off, breakerOpen: true }, { direct: false })
    for (const label of ['Coordinator autonomy', 'Clear pause', 'Install Watchdog']) {
      await click(label)
      expect(document.querySelector('[role="dialog"]')).not.toBeNull()
      expect(document.querySelector('.direct-confirm-button')).toBeNull()
      await click('Close')
    }
    expect(engine.state.commands).toEqual([])
  })

  it('offers only what the Mac can do, in Russian too', async () => {
    await show({ ...off, enabled: true, pauseReason: 'Quota', pauseReasons: { ru: 'Квота', en: 'Quota' }, watchdogStatus: 'changed', watchdogCanInstall: false }, { lang: 'ru' })
    expect(container.textContent).toContain('Квота')
    expect(container.textContent).toContain('Есть обновление')
    expect([button('Снять паузу'), button('Обновить Watchdog')]).toEqual([undefined, undefined])
    await show({ ...off, watchdogStatus: 'changed' }, { lang: 'ru' })
    expect(button('Обновить Watchdog')).toBeDefined()
    await show({ ...off, watchdogStatus: 'current' }, { lang: 'ru' })
    expect(container.textContent).toContain('Установлен')
    expect(button('Обновить Watchdog')).toBeUndefined()
  })
})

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

  it('has no switches for the theme of the system or the places of the backups', async () => {
    for (const status of [backup, drive]) {
      await show(status)
      expect([...container.querySelectorAll('[role="switch"]')].map((item) => item.getAttribute('aria-label'))).toEqual(['WebRemarq overlay'])
      for (const removed of ['Match system', 'Local nightly backups', 'Encrypted']) expect(container.textContent).not.toContain(removed)
    }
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

  const drive: RemoteBackupStatus = {
    ...backup, endpoint: '', bucket: '', credentialsConfigured: false, remoteProvider: 'google_drive', googleDriveRootPath: 'Switchboard', remoteRetentionDays: 14,
    rcloneInstalled: true, googleDriveConfigured: true, keyExportConfirmed: true,
  }

  it('shows Google Drive, its typed errors and what only the Mac can do', async () => {
    await show(drive)
    expect(container.querySelector('.backup-field-endpoint')).toBeNull()
    expect(container.querySelector<HTMLInputElement>('.backup-field-remoteRetentionDays input')!.value).toBe('14')
    const keys = () => container.querySelector('.backup-keys')!.textContent
    for (const text of ['rclone: installed', 'Google Drive: connected', 'Recovery key export: confirmed', 'Connect Google Drive and export the recovery key on the Mac']) expect(keys()).toContain(text)
    expect(keys()).not.toContain('brew install rclone')
    expect(container.textContent).toContain('4 in the cloud')

    await show({ ...drive, rcloneInstalled: false, googleDriveConfigured: false, keyExportConfirmed: false, remoteStatus: 'not_configured', lastErrorCode: 'rclone_not_installed', lastError: 'Не найден rclone' })
    for (const text of ['rclone: not found', 'brew install rclone', 'Google Drive: not connected', 'Recovery key export: not confirmed']) expect(keys()).toContain(text)
    expect(container.querySelector('.backup-problem')!.textContent).toContain('rclone was not found on the Mac')
    expect(container.querySelector('.backup-remote-status')!.textContent).toBe('Not connected')
    await show({ ...drive, lastErrorCode: 'from_the_future', lastError: 'Something new' })
    expect(container.querySelector('.backup-problem')!.textContent).toBe('Something new')
  })

  it('switches the storage and saves the Google Drive settings', async () => {
    await show({ ...drive, ...backup, remoteProvider: 's3' })
    await act(async () => {
      const select = container.querySelector<HTMLSelectElement>('.backup-field-provider select')!
      select.value = 'google_drive'
      select.dispatchEvent(new Event('change', { bubbles: true }))
    })
    expect(container.querySelector('.backup-field-bucket')).toBeNull()
    await type('remoteRetentionDays', '0')
    expect(container.querySelector('.backup-error')!.textContent).toContain('Retention')
    expect(saveButton().disabled).toBe(true)
    await type('remoteRetentionDays', '30')
    await type('googleDriveRootPath', '/My Mac/')
    await act(async () => saveButton().click())
    expect(JSON.parse(engine.state.commands[0]!.text).backupConfig).toMatchObject({ remoteProvider: 'google_drive', googleDriveRootPath: 'My Mac', remoteRetentionDays: 30, bucket: 'my-backups' })
  })

  const offload = { enabled: false, inactivityDays: 30, canEnable: true, running: false, completed: 0, total: 0, candidateCount: 7, coldCount: 3, skippedCount: 0, freedBytes: 6.8 * 1024 ** 3 }
  const section = () => container.querySelector('.cold-offload')
  const toggle = () => section()!.querySelector<HTMLButtonElement>('[role="switch"]')!
  const action = (label: string) => [...section()!.querySelectorAll<HTMLButtonElement>('.cold-offload-actions button')].find((button) => button.textContent!.startsWith(label))
  const last = () => engine.state.commands[0]!

  it('omits the offload on an older Mac and explains why it is locked', async () => {
    await show(drive)
    expect(section()).toBeNull()
    await show({ ...drive, coldOffload: { ...offload, canEnable: false } })
    expect(section()!.textContent).toContain('needs a connected Google Drive and an exported recovery key')
    expect(toggle().disabled).toBe(true)
    expect(action('Offload old now')!.disabled).toBe(true)
    // What is on can always be turned off.
    await show({ ...drive, coldOffload: { ...offload, canEnable: false, enabled: true } })
    expect(toggle().disabled).toBe(false)
    await show({ ...drive, coldOffload: offload }, { online: false })
    expect(action('Offload old now')!.disabled).toBe(true)
  })

  it('saves the offload settings with the backup settings', async () => {
    await show({ ...drive, coldOffload: offload })
    expect(section()!.textContent).not.toContain('needs a connected Google Drive')
    expect(container.querySelector<HTMLInputElement>('.backup-field-coldOffloadInactivityDays input')!.value).toBe('30')
    await act(async () => toggle().click())
    expect(toggle().getAttribute('aria-checked')).toBe('true')
    await type('coldOffloadInactivityDays', '0')
    expect(container.querySelector('.backup-error')!.textContent).toContain('from 1 to 3650')
    expect(saveButton().disabled).toBe(true)
    await type('coldOffloadInactivityDays', '45')
    await act(async () => saveButton().click())
    expect(JSON.parse(last().text).backupConfig).toMatchObject({ coldOffloadEnabled: true, coldOffloadInactivityDays: 45, remoteProvider: 'google_drive' })
    await act(async () => engine.settle('submitted'))
    await show({ ...drive, coldOffload: { ...offload, enabled: true, inactivityDays: 45 } })
    await show({ ...drive, coldOffload: { ...offload, enabled: false, inactivityDays: 60 } })
    expect(toggle().getAttribute('aria-checked')).toBe('false')
    expect(container.querySelector<HTMLInputElement>('.backup-field-coldOffloadInactivityDays input')!.value).toBe('60')
  })

  it('runs, follows and cancels an offload, and resets the skipped chats', async () => {
    await show({ ...drive, coldOffload: offload })
    for (const text of ['Sessions in Google Drive3', 'Ready to offload7', 'Freed on the Mac6.8 GB']) expect(section()!.textContent).toContain(text)
    expect(action('Reset skipped')).toBeUndefined()
    expect(action('Offload old now')!.textContent).toBe('Offload old now (7)')
    await act(async () => action('Offload old now')!.click())
    expect(last()).toMatchObject({ project: projectID, chat: 'cold-offload:run', kind: 'control' })
    expect(action('Offload old now')!.disabled).toBe(true)
    await act(async () => engine.settle('rejected'))
    expect(section()!.querySelector('[role="alert"]')!.textContent).toContain('The Mac did not run the command')
    expect(action('Offload old now')!.disabled).toBe(false)

    await show({ ...drive, coldOffload: { ...offload, running: true, completed: 2, total: 7, skippedCount: 1 } })
    expect(section()!.querySelector('[role="status"]')!.textContent).toContain('2 / 7')
    expect(action('Offload old now')).toBeUndefined()
    expect(action('Reset skipped')!.disabled).toBe(true)
    await act(async () => action('Cancel')!.click())
    expect(last().chat).toBe('cold-offload:cancel')
    await act(async () => engine.settle('submitted'))

    await show({ ...drive, coldOffload: { ...offload, candidateCount: 0, skippedCount: 2, lastErrorCode: 'quota_exceeded' } })
    expect(action('Offload old now')!.disabled).toBe(true)
    expect(section()!.querySelector('[role="alert"]')!.textContent).toBe('The Google Drive quota is exceeded.')
    await act(async () => action('Reset skipped')!.click())
    expect(last().chat).toBe('cold-offload:reset')
  })
})

describe('SettingsPage agent settings', () => {
  let container: HTMLElement, root: Root
  const appSettings: RemoteAppSettingsSummary = {
    codingWorker: { enabled: true, model: 'claude-opus', effort: 'high', maxTurns: 45, timeoutSeconds: 1800 }, visualTaskRouting: { enabled: false, model: 'claude-sonnet' },
    semanticMemory: true, turnProgressAutoSummary: false, autonomySelfHealing: 'shadow', sharedRootsCount: 2, backlogHubConfigured: true, autoArchive: { enabled: true, timeoutMinutes: 2880 },
  }
  const onChangeViaChat = vi.fn()
  beforeEach(() => {
    ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  const show = (settings?: RemoteAppSettingsSummary, lang: 'en' | 'ru' = 'en') => act(async () => {
    setLanguage(lang)
    const device = makeDevice()
    Object.assign(device.snapshot.projects[0]!, { appSettings: settings, turnProgressAutoSummary: true })
    root.render(<SettingsPage lang={lang} theme={theme} connection="connected" error={null} device={device} devices={[]} online
      onChooseDevice={noop} onToggleLanguage={noop} onSignOut={noop} onChangeViaChat={onChangeViaChat} />)
  })
  const group = () => [...container.querySelectorAll('.settings-group')].find((item) => item.querySelector('h2')!.textContent === s('settingsAgents'))
  const rows = () => [...group()!.querySelectorAll('.settings-row')].map((row) => [...row.querySelectorAll('strong, span')].map((item) => item.textContent))

  it('shows them read-only and changes them through a chat', async () => {
    await show(appSettings)
    expect(rows()).toEqual([
      ['Claude coding worker', 'claude-opus · High', 'Turn limit: 45 · time: 30 min', 'On'], ['Visual tasks through Claude', 'claude-sonnet', 'Off'],
      ['Folders for every project', '2'], ['Central backlog', 'Configured'],
    ])
    expect(group()!.querySelector('[role="switch"], input, select')).toBeNull()
    await act(async () => group()!.querySelector('button')!.click())
    expect(onChangeViaChat).toHaveBeenCalledOnce()
  })

  it('lists the folders that only the direct connection sends, in Russian too', async () => {
    await show({ ...appSettings, sharedRoots: [{ path: '/Users/me/docs', writable: false }, { path: '/Users/me/out', writable: true }], backlogHubPath: '/Users/me/wiki', backlogHubFile: 'backlog.md' }, 'ru')
    expect(rows().at(-2)).toEqual(['Папки для всех проектов', '/Users/me/docs · Только чтение', '/Users/me/out · Чтение и запись', '2'])
    expect(rows().at(-1)).toEqual(['Общий бэклог', '/Users/me/wiki', 'backlog.md', 'Настроен'])
  })

  it('is absent on an older Mac', async () => {
    await show(undefined)
    expect(group()).toBeUndefined()
    expect(container.textContent).not.toContain(s('codingWorker'))
  })
})
