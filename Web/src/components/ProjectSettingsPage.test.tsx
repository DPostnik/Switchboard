// @vitest-environment happy-dom
import { act, type ReactNode } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { storeDirectCredentials } from '../direct'
import { setLanguage } from '../i18n'
import { folderRemoveLabel, folderWriteLabel, s } from '../i18n/strings'
import { commands, InvalidCommandError, validateCommand } from '../protocol/commands'
import { DirectTailscaleTransport, projectActionTarget } from '../protocol/directTransport'
import { Receipts } from '../protocol/receipts'
import type { RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import { idleVoice, type EngineState } from '../sync/engine'
import { DirectActionsProvider } from './DirectActionsContext'
import type { EngineLike } from './engineLike'
import { ProjectSettingsPage } from './ProjectSettingsPage'
import { hashOf, parseHash } from './routing'
import { Sidebar } from './Sidebar'

Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true })
const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const projectID = 'ABCDEF33-3333-4333-8333-333333333333'
const otherID = '44444444-4444-4444-8444-444444444444'

const project: RemoteProject = {
  id: projectID, name: 'switchboard', chatCount: 1, narrowerProjectRoles: ['reader'], accessPresets: ['xcode'],
  settings: {
    options: { model: 'm' }, projectAccess: 'standard', canEdit: true, projectRole: 'developer', projectAddOns: ['mail'],
    roles: [{ id: 'reader', name: 'Reader' }, { id: 'developer', name: 'Developer' }, { id: 'operator', name: 'Operator' }],
    addOns: [{ id: 'mail', name: 'Mail' }, { id: 'userChrome', name: 'Chrome' }],
  },
}
const first: RemoteProject = { id: otherID, name: 'first', accessPresetCatalog: [{ id: 'xcode', name: 'Xcode' }, { id: 'docker', name: 'Docker' }] }
const deviceWith = (projects: RemoteProject[]): RemoteDevice => ({
  id: deviceID, owner, name: 'Mac', seen: '2026-12-30T00:00:00.000Z', revision: 1, projects: projects.map((item) => item.id), snapshot: { version: 1, projects, chats: [] },
})

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })
const roots = (extraRoots: { path: string; writable: boolean }[], id = projectID) => ({ [id]: { projectRoot: '/Users/me/app', extraRoots } })

let state: EngineState
let listeners: Set<() => void>
let calls: Array<{ path: string; body: any }>
let result: object, delta: object | null
let root: Root, container: HTMLElement, transport: DirectTailscaleTransport
const onOpenProject = vi.fn()

const engine = {
  owner,
  subscribe: (listener: () => void) => { listeners.add(listener); return () => listeners.delete(listener) },
  getState: () => state,
  isBlocked: () => false,
  perform: async (make: (owner: string) => RemoteCommand) => {
    const command = make(owner)
    validateCommand(command)
    update({ commands: [command, ...state.commands], own: new Set([...state.own, command.id]) })
    return command
  },
} as unknown as EngineLike
const update = (patch: Partial<EngineState>) => {
  state = { ...state, ...patch }
  for (const listener of listeners) listener()
}
const settle = (status: string) => act(async () => update({ commands: state.commands.map((command, index) => index === 0 ? { ...command, status } : command) }))
const sentControl = () => ({ chat: state.commands[0]?.chat, ...JSON.parse(state.commands[0]?.text ?? '{}') })
const sent = (path: string) => calls.filter((call) => call.path === path).map((call) => call.body)

const show = (node: ReactNode, direct = true) => act(async () => root.render(direct ? <DirectActionsProvider transport={transport}>{node}</DirectActionsProvider> : node))
const page = (patch: Partial<RemoteProject> = {}, online = true) => (
  <ProjectSettingsPage engine={engine} device={deviceWith([first, { ...project, ...patch }])} projectID={projectID.toLowerCase()} online={online} onOpenProject={onOpenProject} />
)
const find = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label || item.querySelector('.ellipsis')?.textContent === label)
const press = (label: string) => act(async () => {
  const target = find(label)
  if (!target) throw new Error(`No button: ${label}`)
  target.click()
})
const confirm = () => act(async () => document.querySelector<HTMLButtonElement>('.direct-confirm-button')!.click())
const titles = () => [...container.querySelectorAll('h2')].map((item) => item.textContent)
const search = (value: string) => act(async () => {
  const input = container.querySelector<HTMLInputElement>('input[type="search"]')!
  Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(input, value)
  input.dispatchEvent(new Event('input', { bubbles: true }))
})

beforeEach(async () => {
  localStorage.clear()
  setLanguage('en')
  storeDirectCredentials('S-1', 'origin-1')
  calls = []
  listeners = new Set()
  result = { ok: true, projectId: projectID }
  delta = null
  state = {
    connection: 'connected', error: null, checkingConnection: false, checkResult: null, synced: true, devices: [], commands: [], own: new Set(), macs: new Map([[deviceID, null]]), macOfflineReason: new Map(), hostLoad: new Map(), linkFailure: null,
    receipts: new Receipts(), outgoing: [], settledCreations: new Set(), undelivered: new Set(), inFlight: new Set(), chatErrors: {}, web: {}, lastActive: {},
    webTables: true, readCompletions: {}, voice: idleVoice, live: {},
  }
  vi.stubGlobal('fetch', vi.fn(async (path: string, init: RequestInit = {}) => {
    const url = new URL(path, 'https://mac.ts.net'), body = init.body ? JSON.parse(String(init.body)) : undefined
    calls.push({ path, body })
    switch (url.pathname) {
      case '/api/v1/snapshot': return json({ device: deviceWith([project]), projects: roots([{ path: '/Users/me/docs', writable: false }, { path: '/Users/me/out', writable: true }]) })
      case '/api/v1/changes': return json(delta)
      case '/api/v1/confirm': return json({ token: 'token', expiresAt: '2026-12-30T10:01:00Z', action: body.action, target: body.target, title: 'Host title', effect: 'Host effect' })
      case '/api/v1/actions/execute': return json(result)
      case '/api/v1/fs/folders': return json({ path: '/Users/me/new', homePath: '/Users/me', canSelectCurrent: true, entries: [] })
      default: throw new TypeError(`no answer for ${path}`)
    }
  }))
  transport = new DirectTailscaleTransport({ bootstrap: { environmentId: deviceID, webBuildId: 'b' }, onRevoked: vi.fn(), onProtocolMismatch: vi.fn(), onWebBuildChanged: vi.fn() })
  await transport.devices()
  calls = []
  container = document.body.appendChild(document.createElement('div'))
  root = createRoot(container)
})
afterEach(async () => {
  await act(async () => root.unmount())
  container.remove()
  vi.unstubAllGlobals()
  vi.clearAllMocks()
})

describe('project autonomy mode', () => {
  const choose = async (from: string, to: string) => {
    await press(`${s('autonomyTitle')}: ${from}`)
    const rows = [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')]
    expect(rows.map((row) => row.textContent)).toEqual(['Off', 'Backlog grooming only', 'Work on branches', 'Full cycle'])
    await act(async () => rows.find((row) => row.textContent === to)!.click())
  }

  it('lowers the mode with a command and raises it with a confirmation', async () => {
    await show(page({ autonomyMode: 'branchOnly' }))
    await choose('Work on branches', 'Work on branches')
    expect(state.commands).toEqual([])
    await choose('Work on branches', 'Off')
    expect(sentControl()).toEqual({ chat: 'autonomy-mode:' + projectID.toLowerCase(), action: 'set_project_autonomy_mode', input: 'off' })
    expect(find(`${s('autonomyTitle')}: Work on branches`)!.disabled).toBe(true)
    await settle('rejected')
    expect(container.textContent).toContain(s('settingNotChanged'))

    await choose('Work on branches', 'Full cycle')
    const action = 'raise_project_autonomy_mode', target = JSON.stringify({ project: projectID, value: 'fullCycle' })
    expect(sent('/api/v1/confirm')).toEqual([{ action, target }])
    await confirm()
    expect(sent('/api/v1/actions/execute')).toEqual([{ action, target, confirmationToken: 'token' }])
    expect(state.commands).toHaveLength(1)
  })

  it('never raises it over the cloud', async () => {
    await show(page({ autonomyMode: 'off' }), false)
    await choose('Off', 'Full cycle')
    expect(document.body.textContent).toContain(s('directOnlyAction'))
    expect(state.commands).toEqual([])
  })

  it('is absent on an older Mac and is found by the search', async () => {
    await show(page())
    expect(titles()).not.toContain('Autonomy')
    await show(page({ autonomyMode: 'off' }))
    await search('full cycle')
    expect(titles()).toEqual(['Autonomy'])
  })
})

describe('project settings contract', () => {
  it('writes action targets as the Mac does', () => {
    expect(projectActionTarget({ project: 'p', writable: false, path: '/a' })).toBe('{"path":"/a","project":"p","writable":false}')
    expect(projectActionTarget({ value: 'developer', project: 'p' })).toBe('{"project":"p","value":"developer"}')
  })

  it('refuses a narrowing command that the Mac would not take', () => {
    const base = { owner, device: deviceID, project: projectID }
    const command = commands.narrowProjectAccess(base, 'remove_folder', '/a')
    validateCommand(command)
    const text = (patch: object) => ({ ...command, text: JSON.stringify({ ...JSON.parse(command.text), ...patch }) })
    for (const bad of [{ ...command, chat: 'project-narrow:' + projectID }, text({ cardAction: 'widen' }), text({ input: '' }), text({ input: '/a\n' }), text({ input: 'я'.repeat(2049) })]) {
      expect(() => validateCommand(bad)).toThrow(InvalidCommandError)
    }
  })

  it('keeps project folders until a delta brings new ones', async () => {
    const listener = vi.fn()
    transport.subscribeMetadata(listener)
    const device = deviceWith([project])
    const before = transport.getProjectMeta(projectID.toLowerCase())
    expect(before?.extraRoots).toHaveLength(2)
    delta = { device: { ...device, revision: 2 }, chats: [], order: [] }
    await transport.changes(deviceID, 1)
    expect(transport.getProjectMeta(projectID)).toBe(before)
    expect(listener).not.toHaveBeenCalled()
    delta = { device: { ...device, revision: 3 }, chats: [], order: [], projects: roots([]) }
    expect(await transport.changes(deviceID, 2)).not.toHaveProperty('projects')
    expect(transport.getProjectMeta(projectID)?.extraRoots).toEqual([])
    expect(listener).toHaveBeenCalledOnce()
  })

  it('names the mode of a folder list, except for a new project', async () => {
    await transport.listFolders('/a', 'project')
    await transport.listFolders(undefined, 'folder')
    await transport.listFolders('/a', 'relocate')
    expect(calls.map((call) => call.path)).toEqual(['/api/v1/fs/folders?path=%2Fa', '/api/v1/fs/folders?mode=folder', '/api/v1/fs/folders?path=%2Fa&mode=relocate'])
  })

  it('has an address of its own and an item in the project menu', async () => {
    const view = { kind: 'project-settings', id: projectID } as const
    expect(parseHash(hashOf(view))).toEqual(view)
    const onView = vi.fn()
    await show(<Sidebar engine={engine} device={deviceWith([project])} selectedProject="" onSelectProject={() => {}} view={{ kind: 'none' }} onView={onView} narrow={false} onCloseDrawer={() => {}} hidden={false} />)
    await press('Actions for switchboard')
    await press(s('projectSettings'))
    expect(onView).toHaveBeenCalledWith(view)
    expect(find(s('hideProject'))).toBeUndefined()
  })
})

describe('ProjectSettingsPage', () => {
  it('takes a narrower role at once and confirms any other one', async () => {
    await show(page())
    await press('Role for new chats: Developer')
    await press('Reader')
    expect(sentControl()).toEqual({ chat: 'project-narrow:' + projectID.toLowerCase(), action: 'narrow_project_access', cardAction: 'role', input: 'reader' })
    expect(calls).toEqual([])
    await settle('submitted')

    await press('Role for new chats: Developer')
    await press('Operator')
    expect(state.commands).toHaveLength(1)
    await confirm()
    expect(sent('/api/v1/actions/execute')).toEqual([{ action: 'widen_project_role', target: `{"project":"${projectID}","value":"operator"}`, confirmationToken: 'token' }])
    expect(document.querySelector('.modal-sheet')).toBeNull()
  })

  it('shows a waiting and a refused change', async () => {
    await show(page())
    await press(s('handoffAddOnMail'))
    expect(sentControl()).toMatchObject({ cardAction: 'remove_add_on', input: 'mail' })
    expect(container.textContent).toContain(s('projectSettingsSaving'))
    expect(find('Docker')!.disabled).toBe(true)
    await settle('rejected')
    expect(container.querySelector('[role="alert"]')!.textContent).toBe(s('settingNotChanged'))
    expect(find('Docker')!.disabled).toBe(false)
    await settle('uncertain')
    expect(container.querySelector('[role="alert"]')!.textContent).toBe(s('statusUncertain'))
  })

  it.each([
    ['userChrome', () => s('handoffAddOnUserChrome'), 'enable_project_add_on', { value: 'userChrome' }],
    ['docker', () => 'Docker', 'enable_project_access_preset', { value: 'docker' }],
    ['folder', () => folderWriteLabel('/Users/me/docs'), 'grant_project_folder_write', { path: '/Users/me/docs', writable: true }],
  ])('confirms more access: %s', async (_, label, action, change) => {
    await show(page())
    await press(label())
    expect(sent('/api/v1/confirm')).toEqual([{ action, target: projectActionTarget({ project: projectID, ...change }) }])
    expect(state.commands).toEqual([])
  })

  it.each([
    [() => 'Xcode', 'remove_access_preset', 'xcode'],
    [() => folderWriteLabel('/Users/me/out'), 'folder_read_only', '/Users/me/out'],
    [() => folderRemoveLabel('/Users/me/docs'), 'remove_folder', '/Users/me/docs'],
  ])('takes access away at once: %#', async (label, cardAction, input) => {
    await show(page())
    await press(label())
    expect(sentControl()).toMatchObject({ cardAction, input })
    expect(calls).toEqual([])
  })

  it('adds a folder read-only unless writing is chosen', async () => {
    await show(page())
    for (const writable of [false, true]) {
      await press(s('folderGrant'))
      if (writable) await press(s('folderReadWrite'))
      await press(s('folderSelect'))
      await confirm()
      expect(sent('/api/v1/actions/execute').at(-1)).toMatchObject({ action: 'add_project_folder', target: projectActionTarget({ project: projectID, path: '/Users/me/new', writable }) })
    }
    expect(calls[0]!.path).toBe('/api/v1/fs/folders?mode=folder')
  })

  it('moves the project folder, follows a merge and keeps the warning', async () => {
    result = { ok: true, projectId: otherID, message: 'Two chats stayed.' }
    await show(page({ folderMissing: true }))
    expect(container.textContent).toContain('/Users/me/app')
    expect(container.textContent).toContain(s('projectFolderMissing'))
    await press(s('folderRelocate'))
    await press(s('folderSelect'))
    // The merged project can leave the snapshot before the answer arrives.
    const merged = deviceWith([{ ...first, narrowerProjectRoles: [] }])
    await show(<ProjectSettingsPage engine={engine} device={merged} projectID={projectID} online onOpenProject={onOpenProject} />)
    expect(container.textContent).toContain(s('projectSettingsMissing'))
    await confirm()
    expect(sent('/api/v1/actions/execute')).toMatchObject([{ action: 'relocate_project', target: projectActionTarget({ project: projectID, path: '/Users/me/new' }) }])
    expect(onOpenProject).toHaveBeenCalledWith(otherID)
    await show(<ProjectSettingsPage engine={engine} device={merged} projectID={otherID} online onOpenProject={onOpenProject} />)
    expect(container.querySelector('[role="alert"]')!.textContent).toBe('Two chats stayed.')
  })

  it('stays on a moved project that was not merged', async () => {
    result = { ok: true, projectId: projectID.toLowerCase() }
    await show(page())
    await press(s('folderRelocate'))
    await press(s('folderSelect'))
    await confirm()
    expect(onOpenProject).not.toHaveBeenCalled()
    expect(container.querySelector('[role="alert"]')).toBeNull()
  })

  it('searches sections and their items', async () => {
    await show(page())
    expect(titles()).toEqual([s('projectRole'), s('projectAddOns'), s('projectFolders'), s('projectAccessSets')])
    await search('dock')
    expect(titles()).toEqual([s('projectAccessSets')])
    expect(find('Xcode')).toBeUndefined()
    await search('me/docs')
    expect(titles()).toEqual([s('projectFolders')])
    await search('access sets')
    expect(find('Xcode')).toBeDefined()
    await search('zzz')
    expect(container.textContent).toContain(s('projectSettingsNothing'))
  })

  it.each(['en', 'ru'] as const)('lists SSH targets read-only with a Mac-only note (%s)', async (lang) => {
    setLanguage(lang)
    await show(page({ sshTargets: ['ci@build.example.com', ' deploy@web.example.com:2222 ', ' '] }))
    const group = [...container.querySelectorAll('.settings-group')].find((item) => item.querySelector('h2')?.textContent === s('projectSSHTargets'))!
    expect([...group.querySelectorAll('.settings-row strong')].map((item) => item.textContent)).toEqual(['ci@build.example.com', 'deploy@web.example.com:2222'])
    expect(group.querySelector('.settings-hint')!.textContent).toBe(s('projectSSHTargetsMacOnly'))
    expect(group.querySelector('button, input, select, [role="switch"]')).toBeNull()

    await search('2222')
    expect(titles()).toEqual([s('projectSSHTargets')])
    expect(container.textContent).not.toContain('ci@build.example.com')
    expect(container.textContent).not.toContain(s('projectSettingsNothing'))
    await search(s('projectSSHTargets'))
    expect(container.textContent).toContain('ci@build.example.com')
  })

  it.each([undefined, null, [], [' ']])('hides the SSH section without targets (%j)', async (sshTargets) => {
    await show(page({ sshTargets }))
    expect(titles()).not.toContain(s('projectSSHTargets'))
  })

  it.each(['en', 'ru'] as const)('narrows but shows no folders on the cloud site (%s)', async (lang) => {
    setLanguage(lang)
    await show(page(), false)
    expect(container.textContent).toContain(s('projectFoldersDirectOnly'))
    expect(container.textContent).not.toContain('/Users/me')
    expect(find(s('folderGrant'))).toBeUndefined()
    await press('Docker')
    expect(document.querySelector('.modal-sheet')!.textContent).toContain(s('directOnlyAction'))
    await press(s('handoffAddOnMail'))
    expect(sentControl()).toMatchObject({ cardAction: 'remove_add_on' })
    expect(calls).toEqual([])
  })

  it('changes nothing offline and on an older Mac', async () => {
    await show(page({}, false))
    for (const item of container.querySelectorAll<HTMLButtonElement>('.settings-card button')) expect(item.disabled).toBe(true)
    await show(page({ narrowerProjectRoles: undefined }))
    expect(container.textContent).toContain(s('projectSettingsUpdateMac'))
    expect(titles()).toEqual([s('projectSettingsUpdateMac')])
  })
})
