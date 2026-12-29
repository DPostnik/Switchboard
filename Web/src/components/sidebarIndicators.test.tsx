// @vitest-environment happy-dom
import { readFileSync } from 'node:fs'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { Receipts } from '../protocol/receipts'
import { replaceDevice } from '../protocol/snapshot'
import type { RemoteChat, RemoteDevice } from '../protocol/types'
import { idleVoice, type EngineState } from '../sync/engine'
import type { EngineLike } from './engineLike'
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
  const engine = {
    owner: '11111111-1111-4111-8111-111111111111',
    subscribe: (listener: () => void) => { listeners.add(listener); return () => listeners.delete(listener) },
    getState: () => state,
    isBlocked: () => false,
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
  })

  const show = (device: RemoteDevice) => {
    state = {
      connection: 'connected', error: null, checkingConnection: false, checkResult: null, synced: true, devices: [device], commands: [], own: new Set(), macs: new Map([[deviceID, null]]),
      receipts: new Receipts(), outgoing: [], settledCreations: new Set(), undelivered: new Set(), inFlight: new Set(), chatErrors: {}, web: {}, lastActive: {},
      webTables: true, readCompletions: {}, voice: idleVoice, live: {},
    }
    render()
  }
  let narrow = true
  let hidden = false
  const toggleSidebar = () => { hidden = !hidden; render() }
  const render = () => act(() => root.render(
    <ShellContext.Provider value={{ sidebarVisible: !hidden, toggleSidebar }}><Sidebar engine={engine} device={state.devices[0]} selectedProject={projectID} onSelectProject={noop} view={{ kind: 'none' }} onView={noop}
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
    expect(document.activeElement).toBe(host.querySelector('.sidebar-search input'))
    narrow = true
  })

  it('follows a chat that starts, leaves work in the background and finishes', () => {
    show(deviceWith(done))
    expect(spinner('.chat-row')).toBeNull()
    receive(running)
    expect(spinner('.chat-row')?.getAttribute('aria-label')).toBe('working')
    receive(background)
    expect(spinner('.chat-row')?.getAttribute('aria-label')).toBe('Waiting for background tasks')
    receive(done)
    expect(spinner('.chat-row')).toBeNull()
  })

  it('shows the same work on a collapsed project and on the collapsed hidden section', () => {
    localStorage.setItem('switchboard.expanded', JSON.stringify({ [projectID]: false }))
    act(() => root.unmount())
    root = createRoot(host)
    show(deviceWith(background))
    expect(spinner('.project-toggle')).not.toBeNull()
    receive(done)
    expect(spinner('.project-toggle')).toBeNull()
    show(deviceWith(background, true))
    expect(spinner('.section-toggle')).not.toBeNull()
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

  it('keeps an unread answer visible while background tasks run', () => {
    show(deviceWith({ ...background, unread: true, unreadCompletionID: 'c-1' }))
    expect(spinner('.chat-row')).not.toBeNull()
    expect(host.querySelector('.chat-row .dot.unread')).not.toBeNull()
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
