// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { PreviewEngine } from '../preview/PreviewEngine'
import type { EngineState } from '../sync/engine'
import type { ThemeController } from './theme'
import { WorkspaceShell } from './Workspace'

const noop = () => {}
const theme: ThemeController = { preference: 'system', resolved: 'swiss-zinc', isDark: false, setPreference: noop }
const happyDOM = (window as unknown as { happyDOM: { setURL(url: string): void; setViewport(size: { width: number; height: number }): void } }).happyDOM

let host: HTMLElement
let root: Root
let engine: PreviewEngine
/** Every state of the drawer since the workspace appeared. */
let states: boolean[]
let observer: MutationObserver
const back = history.back

const isOpen = () => host.querySelector('.app')!.classList.contains('sidebar-shown')
const settle = () => act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)) })
async function tap(selector: string, text = '') {
  const target = [...host.querySelectorAll<HTMLElement>(selector)].find((element) => element.textContent!.trim().startsWith(text))
  expect(target, `${selector} ${text}`).toBeDefined()
  act(() => target!.click())
  await settle()
}
const toggle = () => tap('.toolbar .icon-button')

beforeEach(async () => {
  ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  localStorage.clear()
  setLanguage('en')
  happyDOM.setURL('http://localhost/')
  happyDOM.setViewport({ width: 390, height: 844 })
  // happy-dom reloads the document on `back()`; a browser keeps it and sends both events, asynchronously.
  history.back = () => {
    setTimeout(() => {
      history.replaceState({ switchboard: 'root' }, '', '/')
      window.dispatchEvent(new Event('popstate'))
      window.dispatchEvent(new Event('hashchange'))
    })
  }
  host = document.body.appendChild(document.createElement('div'))
  root = createRoot(host)
  engine = new PreviewEngine()
  act(() => root.render(<WorkspaceShell engine={engine} lang="en" theme={theme} onToggleLanguage={noop} onSignOut={noop} />))
  states = [isOpen()]
  observer = new MutationObserver(() => { if (isOpen() !== states.at(-1)) states.push(isOpen()) })
  observer.observe(host, { subtree: true, attributes: true, attributeFilter: ['class'] })
  await settle()
})
afterEach(() => {
  observer.disconnect()
  act(() => root.unmount())
  host.remove()
  history.back = back
})

it('changes the drawer only on a tap: home, sidebar, chat, sidebar, New chat, Cancel, Back', async () => {
  expect(states).toEqual([false])
  await toggle()
  await tap('.chat-row')
  expect(states).toEqual([false, true, false])
  await toggle()
  expect([...host.querySelectorAll('.sidebar .nav-row')].map((row) => row.textContent)).not.toContain('New chat')
  await tap('.project-row [aria-label^="New chat in "]')
  expect(location.hash).toBe('#/new')
  expect(states).toEqual([false, true, false, true, false])

  await tap('.main button', 'Cancel')
  expect(location.hash).toBe('')
  await toggle()
  await tap('.nav-row', 'Overview')
  act(() => history.back())
  await settle()
  expect(location.hash).toBe('')
  expect(states).toEqual([false, true, false, true, false, true, false])
})

it('keeps the drawer as the user left it when the server adds a Mac', async () => {
  const addMac = async () => {
    const { devices } = engine.getState()
    const patch: Partial<EngineState> = { devices: [...devices, { ...devices[0], id: `mac-${devices.length}` }] }
    act(() => (engine as unknown as { set(patch: Partial<EngineState>): void }).set(patch))
    await settle()
  }
  await addMac()
  expect(states).toEqual([false])
  await toggle()
  await addMac()
  expect(states).toEqual([false, true])
})

it('lands on Overview without a hash, and opens Settings from the drawer', async () => {
  expect(location.hash).toBe('')
  expect(host.querySelector('.attention-page')).not.toBeNull()
  await toggle()
  await tap(`.sidebar-footer [aria-label="${s('settings')}"]`)
  expect(location.hash).toBe('#/settings')
  expect(isOpen()).toBe(false)
  expect(host.querySelector('.settings-page')).not.toBeNull()
})

it('marks the button of a hidden sidebar when the Mac needs the user', async () => {
  const button = () => host.querySelector<HTMLElement>('.toolbar .sidebar-toggle')
  const notice = (hostNotices?: { error?: string; warning?: string }) => {
    const devices = engine.getState().devices.map((device) => ({ ...device, snapshot: { ...device.snapshot, projects: device.snapshot.projects.map((project, index) => (index === 0 ? { ...project, hostNotices } : project)) } }))
    act(() => (engine as unknown as { set(patch: Partial<EngineState>): void }).set({ devices }))
  }
  const dot = () => button()!.querySelector('.sidebar-toggle-dot')
  expect(dot()).toBeNull()
  notice({ warning: 'Old CLI' })
  expect(dot()!.classList.contains('attention')).toBe(true)
  notice({ error: 'Disk full' })
  expect(dot()!.classList.contains('bad')).toBe(true)
  expect(button()!.getAttribute('aria-label')).toBe(`${s('toggleSidebar')} · ${s('hostAlertsProblemLabel')}`)
  await toggle()
  expect(dot()).toBeNull()
  expect(button()!.getAttribute('aria-label')).toBe(s('toggleSidebar'))

  // happy-dom misses the first change of a query that matched from the start, so the wide window starts fresh.
  act(() => root.unmount())
  happyDOM.setViewport({ width: 1280, height: 800 })
  root = createRoot(host)
  act(() => root.render(<WorkspaceShell engine={engine} lang="en" theme={theme} onToggleLanguage={noop} onSignOut={noop} />))
  await settle()
  expect(host.querySelector('.app')!.classList.contains('wide')).toBe(true)
  expect(host.querySelector('.sidebar-toggle-dot')).toBeNull()
  await tap('.sidebar-head .sidebar-toggle')
  expect(dot()!.classList.contains('bad')).toBe(true)
  notice()
  expect(dot()).toBeNull()
})

it('keeps signing out within reach before the first sync', async () => {
  act(() => (engine as unknown as { set(patch: Partial<EngineState>): void }).set({ synced: false, devices: [] }))
  await toggle()
  await tap(`.sidebar-footer [aria-label="${s('settings')}"]`)
  expect(host.querySelector('.settings-sign-out')).not.toBeNull()
})

it('opens the sidebar drawer immediately when swiping back from a chat on mobile', async () => {
  await toggle()
  await tap('.chat-row')
  expect(location.hash.startsWith('#/chat/')).toBe(true)
  expect(isOpen()).toBe(false)

  act(() => history.back())
  await settle()
  expect(location.hash).toBe('')
  expect(isOpen()).toBe(true)

  await tap('.chat-row')
  expect(location.hash.startsWith('#/chat/')).toBe(true)
  expect(isOpen()).toBe(false)
})

it('gives the language chosen in the settings to the connected Mac', async () => {
  const chosen: unknown[] = []
  vi.spyOn(engine, 'perform').mockImplementation(async (make) => {
    const command = make(engine.owner)
    if (command.chat.startsWith('app-language:')) chosen.push(JSON.parse(command.text))
    return command
  })
  const show = (lang: 'en' | 'ru') => act(async () => root.render(<WorkspaceShell engine={engine} lang={lang} theme={theme} onToggleLanguage={noop} onSignOut={noop} />))
  const choose = (lang: string) => act(async () => host.querySelector<HTMLButtonElement>(`.segmented button[lang="${lang}"]`)!.click())
  act(() => { location.hash = '#/settings' })
  await settle()
  await show('en')
  await choose('ru')
  await show('ru')
  await choose('en')
  expect(chosen).toEqual([{ action: 'set_language', language: 'ru' }, { action: 'set_language', language: 'en' }])

  vi.spyOn(engine, 'getState').mockReturnValue({ ...engine.getState(), macs: new Map() })
  await show('en')
  await choose('ru')
  expect(chosen).toHaveLength(2)
})

it('opens the sidebar drawer when swiping back from a deep-linked chat on mobile', async () => {
  const chatID = engine.getState().devices[0].snapshot.chats[0].id
  act(() => root.unmount())
  happyDOM.setURL(`http://localhost/#/chat/${encodeURIComponent(chatID)}`)
  root = createRoot(host)
  act(() => root.render(<WorkspaceShell engine={engine} lang="en" theme={theme} onToggleLanguage={noop} onSignOut={noop} />))
  await settle()

  expect(location.hash).toBe(`#/chat/${encodeURIComponent(chatID)}`)
  expect(isOpen()).toBe(false)

  act(() => history.back())
  await settle()
  expect(location.hash).toBe('')
  expect(isOpen()).toBe(true)
})

it('does not open the mobile drawer when navigating back from a chat on desktop', async () => {
  act(() => happyDOM.setViewport({ width: 1280, height: 800 }))
  await settle()

  await tap('.chat-row')
  expect(location.hash.startsWith('#/chat/')).toBe(true)

  act(() => history.back())
  await settle()
  expect(location.hash).toBe('')

  act(() => happyDOM.setViewport({ width: 390, height: 844 }))
  await settle()
  expect(isOpen()).toBe(false)
})
