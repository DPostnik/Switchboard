// @vitest-environment happy-dom
import { act, type ReactNode } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { DIRECT_ORIGIN_TOKEN_HEADER, storeDirectCredentials } from '../direct'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { DirectTailscaleTransport } from '../protocol/directTransport'
import { Receipts } from '../protocol/receipts'
import type { RemoteChat, RemoteDevice, RemoteHandoffPlan } from '../protocol/types'
import { idleVoice, type EngineState } from '../sync/engine'
import { AddProjectDialog, DirectActionsProvider, DirectConfirmDialog } from './DirectActionsContext'
import type { EngineLike } from './engineLike'
import { HandoffPlanCard } from './HandoffPlanCard'
import { Sidebar } from './Sidebar'

Object.assign(globalThis, { IS_REACT_ACT_ENVIRONMENT: true })
const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const projectID = '33333333-3333-4333-8333-333333333333'

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })
const confirmation = (body: { action: string; target: string }, token = 'token') => ({
  token, expiresAt: '2026-12-30T10:01:00Z', action: body.action, target: 'canonical:' + body.target, title: 'Host title', effect: 'Host effect', details: ['Host detail'],
})
const folder = (path: string, names: string[], patch = {}) => ({
  path, parentPath: path === '/Users/me' ? null : '/Users/me', homePath: '/Users/me', canSelectCurrent: true,
  entries: names.map((name) => ({ name, path: `${path}/${name}`, canSelect: true, isAlreadyProject: name === 'known' })), ...patch,
})

type Handler = (body: any, url: URL) => Response | Promise<Response>
let confirm: Handler, execute: Handler, folders: Handler
let calls: Array<{ path: string; body: any; headers: Headers }>
const sent = (path: string) => calls.filter((call) => call.path.startsWith(path)).map((call) => call.body)

let root: Root, container: HTMLElement, transport: DirectTailscaleTransport
const onClose = vi.fn(), onSuccess = vi.fn()
/** Without `direct` the page is the cloud site, which has no provider. */
const show = (node: ReactNode, direct = true) => act(async () => root.render(direct ? <DirectActionsProvider transport={transport}>{node}</DirectActionsProvider> : node))
const button = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label || item.querySelector('.ellipsis')?.textContent === label)
const press = (label: string) => act(async () => {
  const target = button(label)
  if (!target) throw new Error(`No button: ${label}`)
  target.click()
})
const text = () => document.querySelector('.modal-sheet')?.textContent ?? ''
const alert = () => document.querySelector('.modal-sheet [role="alert"]')?.textContent

beforeEach(() => {
  localStorage.clear()
  setLanguage('en')
  storeDirectCredentials('S-1', 'origin-1')
  calls = []
  confirm = (body) => json(confirmation(body))
  execute = () => json({ ok: true })
  folders = (_, url) => {
    const path = url.searchParams.get('path') ?? '/Users/me'
    return json(path === '/Users/me' ? folder(path, ['code', 'known'], { canSelectCurrent: false, currentRefusalReason: 'Not the home folder.' }) : folder(path, []))
  }
  vi.stubGlobal('fetch', vi.fn(async (path: string, init: RequestInit = {}) => {
    const url = new URL(path, 'https://mac.ts.net'), body = init.body ? JSON.parse(String(init.body)) : undefined
    calls.push({ path, body, headers: new Headers(init.headers) })
    const handler = { '/api/v1/confirm': confirm, '/api/v1/actions/execute': execute, '/api/v1/fs/folders': folders }[url.pathname]
    if (!handler) throw new TypeError(`no answer for ${path}`)
    return handler(body, url)
  }))
  transport = new DirectTailscaleTransport({ bootstrap: { environmentId: deviceID, webBuildId: 'b' }, onRevoked: vi.fn(), onProtocolMismatch: vi.fn(), onWebBuildChanged: vi.fn() })
  container = document.body.appendChild(document.createElement('div'))
  root = createRoot(container)
})
afterEach(async () => {
  await act(async () => root.unmount())
  container.remove()
  vi.unstubAllGlobals()
  vi.clearAllMocks()
})

describe('DirectConfirmDialog', () => {
  const dialog = <DirectConfirmDialog action="delete_project" target="raw" title="Delete" danger confirmLabel="Do it" onClose={onClose} onSuccess={onSuccess} />

  it('shows what the Mac confirms and sends back its canonical target and token', async () => {
    execute = () => json({ ok: true, projectId: 'p' })
    await show(dialog)
    expect(sent('/api/v1/confirm')).toEqual([{ action: 'delete_project', target: 'raw' }])
    for (const part of ['Host title', 'Host effect', 'Host detail']) expect(text()).toContain(part)
    expect(button('Do it')!.className).toContain('danger')
    expect(sent('/api/v1/actions/execute')).toEqual([])
    await press('Do it')
    expect(sent('/api/v1/actions/execute')).toEqual([{ action: 'delete_project', target: 'canonical:raw', confirmationToken: 'token' }])
    expect(calls.every((call) => call.headers.get(DIRECT_ORIGIN_TOKEN_HEADER) === 'origin-1')).toBe(true)
    expect(onSuccess).toHaveBeenCalledWith({ ok: true, projectId: 'p' })
    expect(onClose).toHaveBeenCalledOnce()
  })

  it('shows a refusal, with its own text when the Mac sent none, and offers no execution', async () => {
    confirm = () => json({ errorCode: 'project_has_jobs', message: 'The project has jobs.' }, 409)
    await show(dialog)
    expect(alert()).toBe('The project has jobs.')
    expect(button('Do it')).toBeUndefined()
    expect(button(s('directConfirmAgain'))).toBeUndefined()

    confirm = () => json({ errorCode: 'something' }, 400)
    await show(<DirectConfirmDialog action="future_action" target="x" title="Future" onClose={onClose} />)
    expect(alert()).toBe(s('directActionRefused'))
  })

  it.each([['stale_confirm_digest', 'directConfirmStale'], ['manual_live_unavailable', 'directManualLiveUnavailable'], ['unpublished_unavailable', 'directUnpublishedUnavailable']] as const)(
    'names %s in both languages when the Mac sent no text', async (errorCode, key) => {
      confirm = () => json({ errorCode }, 409)
      for (const language of ['en', 'ru'] as const) {
        setLanguage(language)
        await show(<DirectConfirmDialog key={language} action="confirm_manual_live" target="x" title="Publish" onClose={onClose} />)
        expect(alert()).toBe(s(key))
      }
      expect(button(s('directConfirmAgain'))).toBeUndefined()
      expect(sent('/api/v1/actions/execute')).toEqual([])
    })

  it.each([['confirmation_expired', 'directConfirmExpired'], ['confirmation_reused', 'directConfirmReused']] as const)('asks for a fresh token after %s', async (errorCode, key) => {
    let issued = 0
    confirm = (body) => json(confirmation(body, `token-${++issued}`))
    execute = (body) => body.confirmationToken === 'token-1' ? json({ errorCode }, 403) : json({ ok: true })
    await show(dialog)
    await press('Do it')
    expect(alert()).toBe(s(key))
    expect(onSuccess).not.toHaveBeenCalled()
    await press(s('directConfirmAgain'))
    await press('Do it')
    expect(sent('/api/v1/actions/execute').map((body) => body.confirmationToken)).toEqual(['token-1', 'token-2'])
    expect(onSuccess).toHaveBeenCalledOnce()
  })

  it('never offers to repeat an execution with an unknown outcome', async () => {
    execute = () => { throw new TypeError('connection lost') }
    await show(dialog)
    await press('Do it')
    expect(alert()).toBe(s('directActionUnknown'))
    expect(button(s('directConfirmAgain'))).toBeUndefined()
    expect(button('Do it')).toBeUndefined()
    expect(onSuccess).not.toHaveBeenCalled()
  })

  it('only explains itself on the cloud site, in both languages', async () => {
    await show(dialog, false)
    expect(text()).toContain('Direct Tailscale')
    expect(button('Do it')).toBeUndefined()
    await act(async () => setLanguage('ru'))
    await show(<DirectConfirmDialog action="delete_project" target="raw" title="Удалить" onClose={onClose} />, false)
    expect(text()).toContain('прямой Tailscale')
    expect(calls).toEqual([])
  })
})

describe('AddProjectDialog', () => {
  const onAdded = vi.fn()

  it('walks through folders, explains a refused one and adds the chosen one', async () => {
    execute = () => json({ ok: true, projectId: 'new-project' })
    await show(<AddProjectDialog onClose={onClose} onAdded={onAdded} />)
    expect(calls.map((call) => call.path)).toEqual(['/api/v1/fs/folders'])
    expect([...document.querySelectorAll('.folder-picker-row')].map((row) => row.textContent)).toEqual(['code', 'known' + s('folderIsProject')])
    expect(text()).toContain('Not the home folder.')
    expect(button(s('folderAdd'))!.disabled).toBe(true)
    expect(button(s('folderUp'))!.disabled).toBe(true)

    await press('code')
    expect(calls.at(-1)!.path).toBe('/api/v1/fs/folders?path=%2FUsers%2Fme%2Fcode')
    expect(text()).toContain(s('folderEmpty'))
    await press(s('folderUp'))
    expect(document.querySelector('.folder-picker-path')!.textContent).toBe('/Users/me')
    await press('code')

    await press(s('folderAdd'))
    expect(sent('/api/v1/confirm')).toEqual([{ action: 'add_project', target: '/Users/me/code' }])
    await press(s('back'))
    expect(document.querySelector('.folder-picker-path')!.textContent).toBe('/Users/me/code')
    await press(s('folderAdd'))
    await press(s('addProject'))
    expect(sent('/api/v1/actions/execute')).toEqual([{ action: 'add_project', target: 'canonical:/Users/me/code', confirmationToken: 'token' }])
    expect(onAdded).toHaveBeenCalledWith('new-project')
    expect(onClose).toHaveBeenCalledOnce()
  })

  it('keeps the last folder when another one cannot be read', async () => {
    await show(<AddProjectDialog onClose={onClose} />)
    folders = () => json({ errorCode: 'folder_unreadable', message: 'Not readable.' }, 403)
    await press('code')
    expect(alert()).toBe('Not readable.')
    expect(document.querySelector('.folder-picker-path')!.textContent).toBe('/Users/me')
  })

  it('only explains itself on the cloud site', async () => {
    await show(<AddProjectDialog onClose={onClose} />, false)
    expect(text()).toContain(s('directOnlyAddProject'))
    expect(button(s('folderAdd'))).toBeUndefined()
    expect(calls).toEqual([])
  })
})

describe('Places that start a dangerous action', () => {
  const chat: RemoteChat = { id: 'chat-1', project: projectID, title: 'Chat', running: false, messages: [], approvals: [] }
  const deviceWith = (projects: RemoteDevice['snapshot']['projects']): RemoteDevice => ({
    id: deviceID, owner, name: 'Mac', seen: '2026-12-30T00:00:00.000Z', revision: 1, projects: [projectID], snapshot: { version: 1, projects, chats: [chat] },
  })
  const project = { id: projectID, name: 'switchboard', chatCount: 1 }
  const state: EngineState = {
    connection: 'connected', error: null, checkingConnection: false, checkResult: null, synced: true, devices: [], commands: [], own: new Set(), macs: new Map([[deviceID, null]]), macOfflineReason: new Map(), linkFailure: null,
    receipts: new Receipts(), outgoing: [], settledCreations: new Set(), undelivered: new Set(), inFlight: new Set(), chatErrors: {}, web: {}, lastActive: {},
    webTables: true, readCompletions: {}, voice: idleVoice, live: {},
  }
  const engine = { owner, subscribe: () => () => {}, getState: () => state, isBlocked: () => false, perform: vi.fn() } as unknown as EngineLike
  const onSelectProject = vi.fn(), onOpen = vi.fn()
  const sidebar = (projects: RemoteDevice['snapshot']['projects']) => (
    <Sidebar engine={engine} device={deviceWith(projects)} selectedProject="" onSelectProject={onSelectProject} view={{ kind: 'none' }} onView={() => {}} narrow={false} onCloseDrawer={() => {}} hidden={false} />
  )
  const plan = (autoAdvanceEnabled: boolean): RemoteHandoffPlan => ({
    id: 'plan-1', title: 'Plan', sourceChatID: 'chat-1', completedCount: 0, totalSteps: 1, planImmutableDigest: 'd', autoAdvanceEnabled, pausedReason: 'narrowAccessBlocked',
    steps: [{ id: 'step-1', position: 1, title: 'Deploy', targetProjectID: projectID, targetProjectName: 'switchboard', prompt: 'Deploy it.', status: 'pending' }],
  })
  const card = (autoAdvanceEnabled: boolean) => <HandoffPlanCard engine={engine} device={deviceWith([project])} chat={chat} plan={plan(autoAdvanceEnabled)} onOpen={onOpen} />

  it('adds the first project from the sidebar and selects it', async () => {
    folders = () => json(folder('/Users/me/code', []))
    execute = () => json({ ok: true, projectId: 'new-project' })
    await show(sidebar([]))
    await press(s('addProject'))
    await press(s('folderAdd'))
    await act(async () => document.querySelector<HTMLButtonElement>('.direct-confirm-button')!.click())
    expect(onSelectProject).toHaveBeenCalledWith('new-project')
    expect(document.querySelector('.modal-sheet')).toBeNull()
  })

  it('deletes a project from its menu', async () => {
    await show(sidebar([project]))
    await press('Actions for switchboard')
    await press(s('deleteProject'))
    expect(sent('/api/v1/confirm')).toEqual([{ action: 'delete_project', target: projectID }])
    await act(async () => document.querySelector<HTMLButtonElement>('.direct-confirm-button.danger')!.click())
    expect(sent('/api/v1/actions/execute')).toHaveLength(1)
    expect(document.querySelector('.modal-sheet')).toBeNull()
  })

  it.each([true, false])('launches a blocked plan step with full access and opens its chat (auto-advance %s)', async (enabled) => {
    execute = () => json({ ok: true, chatId: 'new-chat' })
    await show(card(enabled))
    await press(s('progressSteps'))
    expect(document.querySelector('.handoff-plan-paused')!.textContent).toContain(s('handoffPlanPauseNarrowAccessBlocked'))
    await press(s('handoffPlanLaunchFullAccess'))
    expect(document.querySelectorAll('.modal-sheet')).toHaveLength(1)
    expect(sent('/api/v1/confirm')).toEqual([{ action: 'launch_plan_step_full_access', target: 'plan-1' }])
    await press(s('handoffPlanLaunchFullAccess'))
    expect(onOpen).toHaveBeenCalledWith('new-chat')
    expect(document.querySelector('.modal-sheet')).toBeNull()
  })

  it('does not launch the step from the cloud site and returns to the plan', async () => {
    await show(card(false), false)
    await press(s('progressSteps'))
    await press(s('handoffPlanLaunchFullAccess'))
    expect(text()).toContain(s('directOnlyAction'))
    await act(async () => document.querySelector<HTMLButtonElement>('.modal-sheet-footer button')!.click())
    expect(document.querySelector('.handoff-plan-paused')).not.toBeNull()
    expect(calls).toEqual([])
    expect(engine.perform).not.toHaveBeenCalled()
  })
})
