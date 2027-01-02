// @vitest-environment happy-dom
import { act, type ReactNode } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { storeDirectCredentials } from '../direct'
import { setLanguage } from '../i18n'
import { folderMakeReadOnlyLabel, folderRemoveLabel, s } from '../i18n/strings'
import { commands, InvalidCommandError, validateCommand } from '../protocol/commands'
import { DirectTailscaleTransport, projectActionTarget } from '../protocol/directTransport'
import { Receipts } from '../protocol/receipts'
import type { RemoteAssistantStatus, RemoteCommand, RemoteDevice, RemoteProject, RemoteProjectSettingsSummary } from '../protocol/types'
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
let delta: object | null
let root: Root, container: HTMLElement, transport: DirectTailscaleTransport
const onConfigureViaChat = vi.fn()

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
const confirm = () => press(s('confirm'))

const show = (node: ReactNode, direct = true) => act(async () => root.render(direct ? <DirectActionsProvider transport={transport}>{node}</DirectActionsProvider> : node))
const page = (patch: Partial<RemoteProject> = {}, online = true) => (
  <ProjectSettingsPage engine={engine} device={deviceWith([first, { ...project, ...patch }])} projectID={projectID.toLowerCase()} online={online} onConfigureViaChat={onConfigureViaChat} />
)
const find = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label || item.querySelector('.ellipsis')?.textContent === label)
const press = (label: string) => act(async () => {
  const target = find(label)
  if (!target) throw new Error(`No button: ${label}`)
  target.click()
})
const titles = () => [...container.querySelectorAll('h2')].map((item) => item.textContent)
const tabs = () => [...container.querySelectorAll<HTMLButtonElement>('.project-settings-tabs button')]
const openTab = (title: string) => act(async () => {
  const tab = tabs().find((item) => item.textContent === title)
  if (!tab) throw new Error(`No tab: ${title}`)
  tab.click()
})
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
      case '/api/v1/fs/folders': return json({ path: '/Users/me/new', homePath: '/Users/me', canSelectCurrent: true, entries: [] })
      case '/api/v1/confirm': return json({ token: 'token', expiresAt: '2027-01-03T00:00:00.000Z', action: body.action, target: body.target, title: 'Confirm?', effect: 'Changes the setting.', details: [] })
      case '/api/v1/actions/execute': return json({ ok: true, projectId: projectID })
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
  it.each([true, false])('offers only lower modes and sends them as a command (direct: %s)', async (direct) => {
    await show(page({ autonomyMode: 'branchOnly' }), direct)
    await openTab(s('autonomyTitle'))
    const open = async () => {
      await press(`${s('autonomyTitle')}: Work on branches`)
      return [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')]
    }
    expect((await open()).map((row) => row.textContent)).toEqual(['Off', 'Backlog grooming only', 'Work on branches'])
    await press('Work on branches')
    expect(state.commands).toEqual([])
    const [off] = await open()
    await act(async () => off!.click())
    expect(sentControl()).toEqual({ chat: 'autonomy-mode:' + projectID.toLowerCase(), action: 'set_project_autonomy_mode', input: 'off' })
    expect(find(`${s('autonomyTitle')}: Work on branches`)!.disabled).toBe(true)
    await settle('rejected')
    expect(container.textContent).toContain(s('settingNotChanged'))
    expect(calls).toEqual([])
  })

  it('is absent on an older Mac, and has no menu when nothing is lower', async () => {
    await show(page())
    expect(titles()).not.toContain('Autonomy')
    expect(tabs().map((item) => item.textContent)).not.toContain('Autonomy')
    await show(page({ autonomyMode: 'off' }))
    await search(s('autonomyTitle'))
    expect(titles()).toEqual(['Autonomy'])
    expect(container.querySelector('.settings-card button')).toBeNull()
  })
})

describe('project delivery boundary', () => {
  const choose = async (from: string, to: string) => {
    await press(`${s('deliveryBoundary')}: ${from}`)
    await act(async () => [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')].find((row) => row.textContent === to)!.click())
  }

  it.each([
    ['en', 'Own project', 'Client project', 'works only on separate branches'],
    ['ru', 'Свой проект', 'Клиентский проект', 'только в отдельных ветках'],
  ] as const)('narrows with a command and widens with a confirmation in %s', async (lang, own, client, hint) => {
    setLanguage(lang)
    await show(page({ deliveryBoundary: 'own' }))
    await openTab(s('autonomyTitle'))
    await choose(own, own)
    expect(state.commands).toEqual([])
    await choose(own, client)
    expect(sentControl()).toEqual({ chat: 'project-delivery-boundary:' + projectID.toLowerCase(), action: 'set_project_delivery_boundary', deliveryBoundary: 'client' })
    expect(calls).toEqual([])
    expect(find(`${s('deliveryBoundary')}: ${own}`)!.disabled).toBe(true)
    await settle('rejected')
    expect(container.querySelector('[role="alert"]')!.textContent).toBe(s('settingNotChanged'))

    await show(page({ deliveryBoundary: 'client' }))
    expect(container.textContent).toContain(hint)
    await choose(client, own)
    const action = 'set_project_delivery_boundary', target = JSON.stringify({ project: projectID, value: 'own' })
    expect(sent('/api/v1/confirm')).toEqual([{ action, target }])
    await confirm()
    expect(sent('/api/v1/actions/execute')).toEqual([{ action, target, confirmationToken: 'token' }])
    expect(state.commands).toHaveLength(1)
  })

  it('never widens over the cloud', async () => {
    await show(page({ deliveryBoundary: 'client' }), false)
    await openTab(s('autonomyTitle'))
    await choose('Client project', 'Own project')
    expect(document.body.textContent).toContain(s('directOnlyAction'))
    expect(state.commands).toEqual([])
  })

  it.each([undefined, null, 'team'])('is absent for %j', async (deliveryBoundary) => {
    await show(page({ autonomyMode: 'off', deliveryBoundary }))
    await openTab(s('autonomyTitle'))
    expect(titles()).toContain(s('autonomyTitle'))
    expect(container.textContent).not.toContain(s('deliveryBoundary'))
  })

  it('is found by the search without the autonomy mode', async () => {
    await show(page({ autonomyMode: 'off', deliveryBoundary: 'own' }))
    await search('client project')
    expect(titles()).toEqual(['Autonomy'])
    expect([...container.querySelectorAll('.settings-row strong')].map((item) => item.textContent)).toEqual(['Delivery boundary'])
    expect(container.textContent).not.toContain(s('projectSettingsNothing'))
  })
})

describe('assistant settings', () => {
  const status = (patch: Partial<RemoteAssistantStatus> = {}): RemoteAssistantStatus => ({
    mode: 'shadow', enabledProjectIDs: [], shadowExtended: false, shadowDaysRemaining: 5, rampRaised: false, shadowEvaluatedCount: 3, shadowTotalCount: 9, shadowRecommendedTarget: 15,
    evalsPassed: false, canEnableEarlyLive: false, openRunsCount: 0, waitingUserPlansCount: 0, activeRedoCount: 0,
    budget: { investigationsLastHour: 1, investigationsPerHour: 6, investigationsToday: 2, investigationsPerDay: 40, reversibleDecisionsToday: 1, reversibleDecisionsPerDay: 3, nonUrgentFixesToday: 2, nonUrgentFixesPerDay: 4, urgentFixesToday: 0, urgentFixesPerDay: 2 },
    ...patch,
  })
  const withAssistant = (assistant: Partial<RemoteAssistantStatus> | null, patch: Partial<RemoteProject> = {}) => {
    const device = deviceWith([{ ...first, assistantStatus: assistant && status(assistant) }, { ...project, ...patch }])
    device.snapshot.remoteCapabilities = ['assistant_briefing_v1']
    return <ProjectSettingsPage engine={engine} device={device} projectID={projectID} online onConfigureViaChat={onConfigureViaChat} />
  }
  const group = () => [...container.querySelectorAll('.settings-group')].find((item) => item.querySelector('h2')!.textContent === s('assistantTitle'))

  it.each([['en', 'Turn off assistant', '3/15 rated'], ['ru', 'Выключить ассистента', '3/15 оценено']] as const)('shows the state and turns the assistant off at once in %s', async (lang, off, progress) => {
    setLanguage(lang)
    await show(withAssistant({}), false)
    await openTab(s('assistantTitle'))
    expect(group()!.textContent).toContain(progress)
    expect([...group()!.querySelectorAll('button:not([role="switch"])')].map((item) => item.textContent)).toEqual([off])
    await press(off)
    expect(sentControl()).toEqual({ chat: 'assistant-mode:' + projectID.toLowerCase(), action: 'set_assistant_mode', mode: 'off' })
    expect(find(off)!.disabled).toBe(true)
    await settle('rejected')
    expect(container.querySelector('[role="alert"]')!.textContent).toBe(s('settingNotChanged'))
  })

  it.each<[string, Partial<RemoteAssistantStatus>, string, string]>([
    ['off', {}, 'Start Shadow', '{"mode":"shadow"}'],
    ['off', { canEnableEarlyLive: true }, 'Enable Live now (ramp 3/4)', '{"earlyLive":true,"mode":"live"}'],
    ['shadow', { canEnableEarlyLive: true }, 'Enable Live now (ramp 3/4)', '{"earlyLive":true,"mode":"live"}'],
    ['shadow', { canEnableEarlyLive: true, shadowEvaluatedCount: 15 }, 'Enable Live', '{"mode":"live"}'],
  ])('raises the mode from %s only after a confirmation: %j', async (mode, patch, label, target) => {
    await show(withAssistant({ mode, ...patch }))
    await openTab(s('assistantTitle'))
    await press(label)
    expect(sent('/api/v1/confirm')).toEqual([{ action: 'set_assistant_mode', target }])
    await confirm()
    expect(sent('/api/v1/actions/execute')).toEqual([{ action: 'set_assistant_mode', target, confirmationToken: 'token' }])
    expect(state.commands).toEqual([])
  })

  it('takes the network from backlog tasks at once and gives it back after a confirmation', async () => {
    await show(withAssistant(null, { allowOfflineBacklogWorker: false }))
    await openTab(s('assistantTitle'))
    await press(s('offlineWorker'))
    expect(sentControl()).toEqual({ chat: 'offline-backlog-worker:' + projectID.toLowerCase(), action: 'set_offline_backlog_worker', enabled: true })
    expect(calls).toEqual([])
    await settle('submitted')
    await show(withAssistant(null, { allowOfflineBacklogWorker: true }))
    await press(s('offlineWorker'))
    expect(sent('/api/v1/confirm')).toEqual([{ action: 'set_offline_backlog_worker', target: projectActionTarget({ project: projectID, value: 'false' }) }])
    expect(state.commands).toHaveLength(1)
  })

  it.each([
    ['en', 'Assistant in this project', 'It is a client project'],
    ['ru', 'Ассистент в этом проекте', 'Проект клиентский'],
  ] as const)('leaves the project at once and enters it after a confirmation in %s', async (lang, label, clientHint) => {
    setLanguage(lang)
    await show(withAssistant({ enabledProjectIDs: [projectID.toLowerCase()] }, { deliveryBoundary: 'own' }))
    await openTab(s('assistantTitle'))
    expect(find(label)!.getAttribute('aria-checked')).toBe('true')
    expect(group()!.textContent).toContain(s('assistantProjectOptInHint'))
    await press(label)
    expect(sentControl()).toEqual({ chat: 'assistant-project:' + projectID.toLowerCase(), action: 'set_assistant_project_enabled', enabled: false })
    expect(calls).toEqual([])
    expect(find(label)!.disabled).toBe(true)
    await settle('submitted')

    await show(withAssistant({ enabledProjectIDs: [otherID] }, { deliveryBoundary: 'client' }))
    expect(find(label)!.getAttribute('aria-checked')).toBe('false')
    expect(group()!.textContent).toContain(clientHint)
    await press(label)
    const action = 'set_assistant_project_enabled', target = JSON.stringify({ project: projectID, value: 'true' })
    expect(sent('/api/v1/confirm')).toEqual([{ action, target }])
    await confirm()
    expect(sent('/api/v1/actions/execute')).toEqual([{ action, target, confirmationToken: 'token' }])
    expect(state.commands).toHaveLength(1)
  })

  it('finds the assistant of the project by the search and hides it without a status', async () => {
    await show(withAssistant({}))
    await search('in this project')
    expect([...container.querySelectorAll('.settings-row strong')].map((item) => item.textContent)).toEqual([s('assistantProjectOptIn')])
    expect(container.textContent).not.toContain(s('projectSettingsNothing'))
    await search('')
    await show(withAssistant(null, { allowOfflineBacklogWorker: true }))
    await openTab(s('assistantTitle'))
    expect(group()).toBeDefined()
    expect(find(s('assistantProjectOptIn'))).toBeUndefined()
  })

  it('is found by the search and absent on an older Mac', async () => {
    await show(page())
    expect(group()).toBeUndefined()
    expect(tabs().map((item) => item.textContent)).not.toContain(s('assistantTitle'))
    await show(withAssistant({ mode: 'live' }, { allowOfflineBacklogWorker: true }))
    await search('assistant')
    expect(titles()).toEqual(['Assistant'])
    expect(group()!.querySelectorAll('.settings-row')).toHaveLength(3)
    await search('without network')
    expect(group()!.querySelectorAll('.settings-row')).toHaveLength(1)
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
  const config: RemoteProjectSettingsSummary = {
    chatModels: { claude: { model: 'claude-opus', effort: 'high' }, codex: { effort: 'low' } }, codingWorker: { enabled: false, effort: 'max' }, jobRole: 'reader', commandSandbox: true,
    sandboxCommands: ['npm test', 'swift test'], developmentEnvFiles: true, memoryScope: 'shared:acedia', allowedDomains: ['a.com', 'b.com'], cookieSites: ['c.com'],
    keychainItems: [{ service: 'token' }, { service: 'sign', account: 'me' }], mcpServers: ['linear'], autonomyVerifyCommand: 'make check', autonomyPrepareCommand: 'make deps',
    autonomyHotspots: ['a.ts'], autonomyProtectedPaths: ['b.ts'], extraRootsCount: 2,
  }
  const group = (title: string) => [...container.querySelectorAll('.settings-group')].find((item) => item.querySelector('h2')?.textContent === title)!

  it('offers only narrower roles', async () => {
    await show(page())
    await press('Role for new chats: Developer')
    expect([...document.querySelectorAll('[role="menuitemradio"]')].map((row) => row.textContent)).toEqual(['Developer', 'Reader'])
    await press('Reader')
    expect(sentControl()).toEqual({ chat: 'project-narrow:' + projectID.toLowerCase(), action: 'narrow_project_access', cardAction: 'role', input: 'reader' })
    expect(calls).toEqual([])
    await show(page({ narrowerProjectRoles: [] }))
    expect(group(s('projectRole')).querySelector('button')).toBeNull()
    expect(group(s('projectRole')).textContent).toContain('Developer')
  })

  it('shows a waiting and a refused change', async () => {
    await show(page())
    await openTab(s('projectAddOns'))
    await press(s('handoffAddOnMail'))
    expect(sentControl()).toMatchObject({ cardAction: 'remove_add_on', input: 'mail' })
    expect(container.textContent).toContain(s('projectSettingsSaving'))
    await openTab(s('projectAccessSets'))
    expect(find('Xcode')!.disabled).toBe(true)
    await settle('rejected')
    expect(container.querySelector('[role="alert"]')!.textContent).toBe(s('settingNotChanged'))
    expect(find('Xcode')!.disabled).toBe(false)
    await settle('uncertain')
    expect(container.querySelector('[role="alert"]')!.textContent).toBe(s('statusUncertain'))
  })

  it.each([
    [() => 'Xcode', 'remove_access_preset', 'xcode'],
    [() => folderMakeReadOnlyLabel('/Users/me/out'), 'folder_read_only', '/Users/me/out'],
    [() => folderRemoveLabel('/Users/me/docs'), 'remove_folder', '/Users/me/docs'],
  ])('takes access away at once: %#', async (label, cardAction, input) => {
    await show(page())
    await openTab(s(cardAction === 'remove_access_preset' ? 'projectAccessSets' : 'projectExtraFolders'))
    await press(label())
    expect(sentControl()).toMatchObject({ cardAction, input })
    expect(calls).toEqual([])
  })

  it('offers nothing that widens access', async () => {
    await show(page())
    expect(tabs()).toHaveLength(4)
    for (const title of tabs().map((item) => item.textContent!)) {
      await openTab(title)
      for (const label of [s('handoffAddOnUserChrome'), 'Docker', folderMakeReadOnlyLabel('/Users/me/docs')]) expect(find(label)).toBeUndefined()
      for (const item of container.querySelectorAll('[role="switch"]')) expect(item.getAttribute('aria-checked')).toBe('true')
    }
  })

  it('configures the rest through a chat', async () => {
    await show(page())
    await press(s('configureViaChat'))
    expect(onConfigureViaChat).toHaveBeenCalledWith(projectID)
    await show(<ProjectSettingsPage engine={engine} device={deviceWith([project])} projectID={projectID} online />)
    expect(find(s('configureViaChat'))).toBeUndefined()
  })

  /** Every open section and a search for each value: nothing of the configuration is on the page. */
  const expectNoConfiguration = async (values: string[]) => {
    const sections = tabs().map((item) => item.textContent!)
    expect(sections).toEqual([s('projectRole'), s('projectAddOns'), s('projectExtraFolders'), s('projectAccessSets')])
    for (const title of sections) {
      await openTab(title)
      expect(titles()).toEqual([title])
      for (const value of values) expect(container.querySelector('.project-settings')!.textContent).not.toContain(value)
    }
    for (const value of values) {
      await search(value)
      expect(titles()).toEqual([])
      expect(container.textContent).toContain(s('projectSettingsNothing'))
    }
  }

  it('shows no configuration of the project', async () => {
    await show(page({ projectSettings: config, models: [{ id: 'claude-opus', name: 'Opus' }], sshTargets: ['ci@build.example.com', ' deploy@web.example.com:2222 ', ' '] }))
    await expectNoConfiguration([
      'Project configuration', 'Project folder', '/Users/me/app', 'Chat models', 'Opus', 'Claude coding worker', 'Role for routines', 'Command sandbox', 'npm test', '.env', 'Memory group', 'acedia',
      'Allowed domains', 'a.com', 'Cookie import', 'c.com', 'Keychain', 'sign (me)', 'MCP', 'linear', 'SSH targets', 'build.example', 'web.example', 'make check', 'make deps', 'a.ts', 'b.ts',
    ])
  })

  it('shows no configuration of a project without settings of its own', async () => {
    await show(page({ projectSettings: { jobRole: 'audit', commandSandbox: false, developmentEnvFiles: false, memoryScope: 'isolated', extraRootsCount: 0 } }))
    await expectNoConfiguration(['Project configuration', 'Chat models', 'Follows app settings', 'Role for routines', 'audit', 'Command sandbox', '.env', 'This project only'])
  })

  it.each(['en', 'ru'] as const)('opens one section at a time (%s)', async (lang) => {
    setLanguage(lang)
    await show(page())
    const sections = [s('projectRole'), s('projectAddOns'), s('projectExtraFolders'), s('projectAccessSets')]
    expect(tabs().map((item) => item.textContent)).toEqual(sections)
    expect(titles()).toEqual([s('projectRole')])
    for (const title of sections) {
      await openTab(title)
      expect(titles()).toEqual([title])
      expect(tabs().filter((item) => item.getAttribute('aria-pressed') === 'true').map((item) => item.textContent)).toEqual([title])
    }
  })

  it('opens the first section when the open one goes away, and has no tabs for a single section', async () => {
    await show(page())
    await openTab(s('projectAccessSets'))
    await show(page({ accessPresets: [] }))
    expect(titles()).toEqual([s('projectRole')])
    expect(tabs()).toHaveLength(3)
    await show(page({ accessPresets: [], settings: { ...project.settings!, projectAddOns: [] } }), false)
    expect(titles()).toEqual([s('projectRole')])
    expect(tabs()).toEqual([])
  })

  it('searches sections and their items', async () => {
    await show(page({ projectSettings: config, sshTargets: ['ci@build.example.com'] }))
    await openTab(s('projectAddOns'))
    await search('xco')
    expect(tabs()).toEqual([])
    expect(titles()).toEqual([s('projectAccessSets')])
    await search('o')
    expect(titles()).toEqual([s('projectRole'), s('projectAddOns'), s('projectExtraFolders'), s('projectAccessSets')])
    await search('me/docs')
    expect(titles()).toEqual([s('projectExtraFolders')])
    for (const missing of ['build.example', 'zzz']) {
      await search(missing)
      expect(titles()).toEqual([])
      expect(container.textContent).toContain(s('projectSettingsNothing'))
    }
    await search(' ')
    expect(titles()).toEqual([s('projectAddOns')])
  })

  it.each(['en', 'ru'] as const)('narrows but shows no folders on the cloud site (%s)', async (lang) => {
    setLanguage(lang)
    await show(page({ projectSettings: config, folderMissing: true }), false)
    expect(tabs().map((item) => item.textContent)).toEqual([s('projectRole'), s('projectAddOns'), s('projectAccessSets')])
    expect(container.textContent).not.toContain('/Users/me')
    await openTab(s('projectAddOns'))
    await press(s('handoffAddOnMail'))
    expect(sentControl()).toMatchObject({ cardAction: 'remove_add_on' })
    expect(calls).toEqual([])
  })

  it('changes nothing offline and on an older Mac', async () => {
    await show(page({}, false))
    expect(tabs()).toHaveLength(4)
    for (const title of tabs().map((item) => item.textContent!)) {
      await openTab(title)
      const buttons = [...container.querySelectorAll<HTMLButtonElement>('.settings-card button')]
      expect(buttons.length).toBeGreaterThan(0)
      for (const item of buttons) expect(item.disabled).toBe(true)
    }
    await show(page({ narrowerProjectRoles: undefined }))
    expect(container.textContent).toContain(s('projectSettingsUpdateMac'))
    expect(titles()).toEqual([s('projectSettingsUpdateMac')])
  })
})
