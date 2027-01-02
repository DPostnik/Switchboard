// @vitest-environment happy-dom
import { readFileSync } from 'node:fs'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { APP_NAME } from '../identity'
import type { MacRestart } from '../protocol/realtime'
import { Receipts } from '../protocol/receipts'
import { replaceDevice } from '../protocol/snapshot'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteProject, RemoteProjectChatsPage, RemoteSidebarChat } from '../protocol/types'
import { idleVoice, type EngineState } from '../sync/engine'
import type { EngineLike } from './engineLike'
import { formatFullDateTime } from './format'
import { Sidebar } from './Sidebar'
import { ShellContext } from './Toolbar'

const deviceID = '22222222-2222-4222-8222-222222222222'
const projectID = '33333333-3333-4333-8333-333333333333'
const project = { id: projectID, name: 'switchboard' }
const noop = () => {}

function chat(patch: Partial<RemoteChat>): RemoteChat {
  return { id: 'chat-1', project: projectID, title: 'Chat', running: false, messages: [], approvals: [], state: { section: 'done' }, ...patch }
}
const running = chat({ running: true, state: { section: 'progress', reason: 'running' } })
const background = chat({ state: { section: 'progress', reason: 'background' } })
const done = chat({})

function deviceWith(value: RemoteChat, hidden = false): RemoteDevice {
  return {
    id: deviceID, owner: '11111111-1111-4111-8111-111111111111', name: 'Mac', seen: '2026-12-20T00:00:00.000Z', revision: 1, projects: [projectID],
    snapshot: { version: 1, projects: [{ ...project, hidden }], chats: [value] },
  }
}

describe('Sidebar indicators on a phone', () => {
  let host: HTMLElement
  let root: Root
  let state: EngineState
  const listeners = new Set<() => void>()
  const sent: RemoteCommand[] = []
  const fetchProjectChats = vi.fn<(device: string, project: string, offset?: number) => Promise<RemoteProjectChatsPage>>()
  const onView = vi.fn()
  const engine = {
    owner: '11111111-1111-4111-8111-111111111111',
    subscribe: (listener: () => void) => { listeners.add(listener); return () => listeners.delete(listener) },
    getState: () => state,
    isBlocked: () => false,
    perform: async (make: (owner: string) => RemoteCommand) => { const command = make('11111111-1111-4111-8111-111111111111'); sent.push(command); return command },
    fetchProjectChats,
  } as unknown as EngineLike

  beforeEach(() => {
    ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    host = document.body.appendChild(document.createElement('div'))
    root = createRoot(host)
  })
  afterEach(() => {
    act(() => root.unmount())
    host.remove()
    listeners.clear()
    sent.length = 0
    fetchProjectChats.mockReset()
    onView.mockReset()
  })

  const show = (device: RemoteDevice) => {
    state = {
      connection: 'connected', error: null, checkingConnection: false, checkResult: null, synced: true, devices: [device], commands: [], own: new Set(), macs: new Map([[deviceID, null]]), macOfflineReason: new Map(), hostLoad: new Map(), linkFailure: null,
      receipts: new Receipts(), outgoing: [], settledCreations: new Set(), undelivered: new Set(), inFlight: new Set(), chatErrors: {}, web: {}, lastActive: {},
      webTables: true, readCompletions: {}, voice: idleVoice, live: {},
    }
    render()
  }
  let narrow = true
  let hidden = false
  const toggleSidebar = () => { hidden = !hidden; render() }
  const render = () => act(() => root.render(
    <ShellContext.Provider value={{ sidebarVisible: !hidden, toggleSidebar }}><Sidebar engine={engine} device={state.devices[0]} selectedProject={projectID} onSelectProject={noop} view={{ kind: 'none' }} onView={onView}
      narrow={narrow} onCloseDrawer={noop} hidden={hidden} /></ShellContext.Provider>,
  ))
  /** The change as the Mac sends it: a delta with only the changed chat. */
  const receive = (value: RemoteChat) => {
    const previous = state.devices[0]
    const { projects: _, ...snapshot } = previous.snapshot
    const devices = replaceDevice(state.devices, deviceID, {
      device: { ...previous, revision: (previous.revision ?? 0) + 1, snapshot: { ...snapshot, chats: [] } }, chats: [value], order: [value.id],
    } as unknown as Parameters<typeof replaceDevice>[2])
    state = { ...state, devices }
    act(() => { for (const listener of listeners) listener() })
    render()
  }
  const spinner = (scope: string) => host.querySelector(`${scope} .spinner`)
  const marks = (scope: string) => [...host.querySelectorAll(`${scope} .row-mark`)].map((mark) => mark.getAttribute('aria-label'))
  const button = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label)
  const click = (label: string) => act(async () => button(label)!.click())
  const withProject = (device: RemoteDevice, patch: Partial<RemoteProject>): RemoteDevice =>
    ({ ...device, snapshot: { ...device.snapshot, projects: [{ ...device.snapshot.projects[0]!, ...patch }] } })

  it('finds chats by title, project and chat link, and returns to the projects when cleared', () => {
    const device = deviceWith(chat({ id: 'aaaa-1', title: 'Fix the queue' }))
    device.snapshot.chats.push(chat({ id: 'bbbb-2', title: 'Landing copy' }))
    show(device)
    const field = host.querySelector<HTMLInputElement>('.sidebar-search input')!
    const search = (text: string) => {
      act(() => {
        Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(field, text)
        field.dispatchEvent(new Event('input', { bubbles: true }))
      })
      return [...host.querySelectorAll('.chat-row-title')].map((row) => row.textContent)
    }
    expect(search('QUEUE switch')).toEqual(['Fix the queue'])
    expect(search('switchboard-chat:bbbb-2')).toEqual(['Landing copy'])
    expect(search('nothing')).toEqual([])
    expect(host.querySelector('.sidebar-search-note')?.textContent).toBe('No chats found')
    expect(host.querySelector('.project-row')).toBeNull()
    search('')
    expect(host.querySelector('.project-row')).not.toBeNull()
  })

  it('shows a hidden sidebar and focuses the search on Cmd+K, in any keyboard layout', () => {
    narrow = false
    hidden = true
    show(deviceWith(done))
    act(() => { window.dispatchEvent(new KeyboardEvent('keydown', { code: 'KeyK', key: 'л', metaKey: true })) })
    expect(hidden).toBe(false)
    const field = host.querySelector<HTMLInputElement>('.sidebar-search input')!
    expect(document.activeElement).toBe(field)
    act(() => { field.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true })) })
    expect(host.querySelector('.sidebar-search')).toBeNull()
    narrow = true
  })

  it('marks Overview when the Mac needs the user, beside the count of waiting chats', () => {
    const waiting = chat({ state: { section: 'waiting', reason: 'approval' } })
    const dot = () => host.querySelector('.sidebar-head .nav-trailing > .dot')
    const badge = () => host.querySelector('.sidebar-head .nav-trailing > .nav-badge')?.textContent
    show(deviceWith(waiting))
    const count = badge()
    expect(count).toBeDefined()
    expect(dot()).toBeNull()
    show(withProject(deviceWith(waiting), { hostNotices: { warning: 'Old CLI' } }))
    expect(dot()!.className).toBe('dot attention')
    expect(dot()!.getAttribute('aria-label')).toBe(s('hostAlertsAttentionLabel'))
    show(withProject(deviceWith(waiting), { hostNotices: { error: 'Disk full' } }))
    expect(dot()!.className).toBe('dot bad')
    expect(dot()!.getAttribute('aria-label')).toBe(s('hostAlertsProblemLabel'))
    expect(badge()).toBe(count)
    for (const phaseCode of ['building', 'soak']) {
      show(withProject(deviceWith(waiting), { readyPool: { phaseCode, readyCount: 1, canFlush: false } }))
      expect(dot()).toBeNull()
    }
    state = { ...state, macs: new Map([[deviceID, 'pending']]) }
    act(() => { for (const listener of listeners) listener() })
    expect(dot()).toBeNull()
  })

  it('follows a chat that starts, leaves work in the background and finishes', () => {
    show(deviceWith(done))
    expect(spinner('.chat-row')).toBeNull()
    receive(running)
    expect(spinner('.chat-row')?.getAttribute('aria-label')).toBe('working')
    receive(background)
    expect(spinner('.chat-row')).toBeNull()
    expect(marks('.chat-row')).toEqual(['Waiting for background tasks'])
    receive(done)
    expect(marks('.chat-row')).toEqual([])
  })

  it('shows the same work on a collapsed project and on the collapsed hidden section', () => {
    localStorage.setItem('switchboard.expanded', JSON.stringify({ [projectID]: false }))
    act(() => root.unmount())
    root = createRoot(host)
    show(deviceWith(background))
    expect(marks('.project-toggle')).toEqual(['Background tasks are running'])
    receive(running)
    expect(spinner('.project-toggle')).not.toBeNull()
    receive(done)
    expect(spinner('.project-toggle')).toBeNull()
    expect(marks('.project-toggle')).toEqual([])
    show(deviceWith(background, true))
    expect(marks('.section-toggle')).toEqual(['Background tasks are running'])
  })

  it('folds projects with nothing going on, and unfolds one as soon as it has something', () => {
    const quiet = { ...done, project: 'quiet', id: 'quiet-chat', updated: '2020-01-01T00:00:00Z' }
    const device = deviceWith(background)
    device.snapshot = { ...device.snapshot, projects: [...device.snapshot.projects, { id: 'quiet', name: 'Quiet one', canUseWeb: true }], chats: [...device.snapshot.chats, quiet] }
    show(device)
    expect(host.textContent).not.toContain('Quiet one')
    act(() => host.querySelector<HTMLButtonElement>('.section-toggle')!.click())
    // The folded project still starts a chat.
    expect(host.querySelector('[aria-label="New chat in Quiet one"]')).not.toBeNull()
    act(() => host.querySelector<HTMLButtonElement>('.section-toggle')!.click())
    receive({ ...quiet, running: true })
    expect(host.textContent).toContain('Quiet one')
  })

  it('keeps a pinned project in the active list, also after a reload, until it is unpinned', async () => {
    const device = deviceWith(background)
    device.snapshot = { ...device.snapshot, projects: [...device.snapshot.projects, { id: 'Quiet', name: 'Quiet one' }, { id: 'hidden', name: 'Hidden one', hidden: true }] }
    /** Headings and projects of the list, top to bottom. */
    const list = () => [...host.querySelectorAll('.sidebar-projects-head > span, .section-subheader, .project-name')].map((item) => item.textContent)
    show(device)
    expect(list()).toEqual(['Projects', 'Active', 'switchboard', 'Other1', 'Hidden'])
    await click('Other1')
    expect(button('Pin Quiet one')!.getAttribute('aria-pressed')).toBe('false')
    await click('Pin Quiet one')
    expect(list()).toEqual(['Projects', 'switchboard', 'Quiet one', 'Hidden'])

    act(() => root.unmount())
    root = createRoot(host)
    show(device)
    expect(list()).toEqual(['Projects', 'switchboard', 'Quiet one', 'Hidden'])
    await click('Hidden')
    expect(button('Pin Hidden one')).toBeUndefined()
    expect(button('Pin Quiet one')!.getAttribute('aria-pressed')).toBe('true')
    await click('Pin Quiet one')
    expect(list()).toEqual(['Projects', 'Active', 'switchboard', 'Other1', 'Quiet one', 'Hidden', 'Hidden one'])
  })

  it('ignores damaged pinned projects in the browser storage', () => {
    for (const value of ['{', '{"quiet":true}', '[1,null]']) {
      localStorage.setItem('switchboard.pinnedProjects', value)
      act(() => root.unmount())
      root = createRoot(host)
      show(deviceWith(done))
      expect(host.querySelector('.project-pin')!.getAttribute('aria-pressed')).toBe('false')
    }
  })

  it('keeps an unread answer visible while background tasks run', () => {
    show(deviceWith({ ...background, unread: true, unreadCompletionID: 'c-1' }))
    expect(marks('.chat-row')).toHaveLength(1)
    expect(host.querySelector('.chat-row .dot.unread')).not.toBeNull()
  })

  it('tells why a chat waits or stands still', () => {
    const at = new Date(Date.now() + 60_000)
    const time = at.toLocaleTimeString('en-US', { hour: '2-digit', minute: '2-digit' })
    show(deviceWith(done))
    const label = (patch: Partial<RemoteChat>) => { receive(chat(patch)); return marks('.chat-row') }
    const waiting = (reason: string, summary?: string) => label({ state: { section: 'waiting', reason, summary } })
    expect(waiting('approval')).toEqual(['Needs approval'])
    expect(waiting('question')).toEqual(['Needs an answer'])
    expect(waiting('browser')).toEqual(['Browser needs you'])
    expect(waiting('failed')).toEqual(['Failed'])
    expect(waiting('coordinatorPaused')).toEqual(['Paused by coordinator'])
    expect(waiting('reply', 'Keep the old name?')).toEqual(['Waits for your reply\nKeep the old name?'])
    expect(waiting('important')).toEqual(['Has an important message'])
    expect(waiting('new-reason')).toEqual(['Action required'])
    expect(label({ restartWaiting: true })).toEqual(['Waiting for the app restart'])
    expect(label({ state: { section: 'progress', reason: 'limit' } })).toEqual(['Waiting for the limit to reset'])
    expect(label({ state: { section: 'progress', reason: 'queued' } })).toEqual(['Queued'])
    expect(label({ limitContinueAt: at.toISOString() })[0]).toContain('Continues after the limit resets')
    expect(host.querySelector('.chat-row-time')!.textContent).toContain(time)
    expect(host.querySelector('.chat-row .provider-icon')).not.toBeNull()
  })

  it('marks a chat that a restart interrupted, until it runs again', () => {
    const at = '2026-12-20T10:15:30Z'
    show(deviceWith(chat({ restartInterruptedAt: at })))
    const label = `Interrupted by a ${APP_NAME} restart: ${formatFullDateTime(at)}`
    expect(marks('.chat-row')).toEqual([label])
    expect(host.querySelector('.chat-row .row-mark')!.getAttribute('title')).toBe(label)
    receive({ ...running, restartInterruptedAt: at })
    expect(marks('.chat-row')).toEqual([])
    expect(spinner('.chat-row')).not.toBeNull()
  })

  it('follows the restart of the Mac from the engine alone', () => {
    const mac = (value: MacRestart | null) => {
      state = { ...state, macs: new Map([[deviceID, value]]) }
      act(() => { for (const listener of listeners) listener() })
    }
    show(deviceWith(running))
    mac('restarting')
    expect(marks('.chat-row')).toEqual([`${APP_NAME} is restarting…`])
    expect(spinner('.chat-row')).toBeNull()
    mac(null)
    expect(spinner('.chat-row')).not.toBeNull()
    receive(chat({ restartWaiting: true }))
    expect(marks('.chat-row')).toEqual(['Waiting for the app restart'])
    mac('restarting')
    expect(marks('.chat-row')).toEqual([`${APP_NAME} is restarting…`])
    receive(done)
    expect(marks('.chat-row')).toEqual([])
  })

  it('leaves a project folded when its old chat was interrupted by a restart', () => {
    const old = { ...done, project: 'quiet', id: 'quiet-chat', updated: '2020-01-01T00:00:00Z', restartInterruptedAt: '2020-01-01T00:00:00Z' }
    const device = deviceWith(background)
    device.snapshot = { ...device.snapshot, projects: [...device.snapshot.projects, { id: 'quiet', name: 'Quiet one', canUseWeb: true }], chats: [...device.snapshot.chats, old] }
    show(device)
    expect(host.textContent).not.toContain('Quiet one')
  })

  it('shows the branch and a missing folder, and hides the project', async () => {
    show(withProject(deviceWith(done), { git: { branch: 'feature/x', ahead: 2, behind: 1, changed: 3 }, folderMissing: true, chatCount: 1 }))
    expect(host.querySelector('.git-badge')!.textContent).toBe('feature/x↑2 ↓1')
    expect(host.querySelector('.git-badge')!.getAttribute('title')).toBe('Branch: feature/x\nCommits ahead: 2\nCommits behind: 1\nChanged files: 3')
    expect(marks('.project-toggle')).toEqual(['The project folder is missing on the Mac'])
    await click('Actions for switchboard')
    expect(document.querySelectorAll('[role="menuitem"]')).toHaveLength(3)
    await click('Hide project')
    expect(JSON.parse(sent[0]!.text)).toEqual({ action: 'set_project_hidden', hidden: true })
    expect(document.querySelector('[role="menu"]')).toBeNull()

    show(withProject(deviceWith(done, true), { chatCount: 1 }))
    act(() => host.querySelector<HTMLButtonElement>('.section-toggle')!.click())
    act(() => { host.querySelector('.project-toggle')!.dispatchEvent(new MouseEvent('contextmenu', { bubbles: true, cancelable: true })) })
    await click('Show in list')
    expect(JSON.parse(sent[1]!.text)).toEqual({ action: 'set_project_hidden', hidden: false })
  })

  it('loads the other chats page by page, each once, and restores the one that is opened', async () => {
    const updated = (index: number) => new Date(Date.UTC(2026, 11, 1) - index * 3_600_000).toISOString()
    let all = Array.from({ length: 7 }, (_, index): RemoteSidebarChat => ({ id: 'c-' + index, project: projectID, title: 'Chat ' + index, updated: updated(index), running: false }))
    fetchProjectChats.mockImplementation(async (_device, _project, offset = 0) => {
      const chats = all.slice(offset, offset + 2), end = offset + chats.length
      return { chats, offset, total: all.length, ...(end < all.length ? { nextOffset: end } : {}) }
    })
    const live = [0, 1].map((index) => chat({ id: 'c-' + index, title: 'Live ' + index, updated: updated(index) }))
    const device = withProject(deviceWith(live[0]!), { chatCount: 7 })
    device.snapshot.chats.push(live[1]!)
    show(device)
    const titles = () => [...host.querySelectorAll('.project-chats .chat-row-title')].map((row) => row.textContent)
    expect(titles()).toEqual(['Live 0', 'Live 1'])

    // The first page brings nothing new, so the second one follows at once.
    await click('Show more')
    expect(fetchProjectChats.mock.calls.map((call) => call[2])).toEqual([0, 2])
    expect(titles()).toEqual(['Live 0', 'Live 1', 'Chat 2', 'Chat 3'])

    // A chat that left the list moves the positions; none is skipped.
    all = all.filter((row) => row.id !== 'c-2')
    await click('Show more')
    expect(titles()).toEqual(['Live 0', 'Live 1', 'Chat 3', 'Chat 4', 'Chat 5', 'Chat 6'])
    expect(button('Show more')).toBeUndefined()

    await act(async () => { [...host.querySelectorAll<HTMLButtonElement>('.project-chats .chat-row')].at(-1)!.click() })
    expect(sent.map((command) => [command.kind, command.chat])).toEqual([['restore', 'c-6']])
    expect(onView).toHaveBeenLastCalledWith({ kind: 'chat', id: 'c-6' })
    await act(async () => { host.querySelector<HTMLButtonElement>('.project-chats .chat-row')!.click() })
    expect(sent).toHaveLength(1)

    fetchProjectChats.mockRejectedValue(new Error('timeout'))
    show(withProject(device, { chatCount: 8 }))
    await act(async () => {})
    expect(titles()).toHaveLength(6)
  })

  it('keeps indicators moving with Reduce Motion, without rotation, and stops other animations', () => {
    const settings = (window as unknown as { happyDOM: { settings: { device: { prefersReducedMotion: string } } } }).happyDOM.settings
    const style = document.head.appendChild(document.createElement('style'))
    style.textContent = readFileSync('src/styles.css', 'utf8')
    settings.device.prefersReducedMotion = 'reduce'
    try {
      host.innerHTML = '<span class="spinner small"></span><span class="pulse-dot"></span><div class="page-body"></div>'
      const [ring, dot, page] = [...host.children].map((element) => getComputedStyle(element))
      for (const value of [ring, dot]) {
        expect(value.animation).toMatch(/^indicator-fade .*infinite/)
        expect(value.animationIterationCount).not.toBe('1')
      }
      expect(page.animationIterationCount).toBe('1')
    } finally {
      settings.device.prefersReducedMotion = 'no-preference'
      style.remove()
      host.innerHTML = ''
    }
  })
})
