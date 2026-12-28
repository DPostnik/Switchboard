// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, expect, it } from 'vitest'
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
  await tap('.nav-row', 'New chat')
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
  await tap('.nav-row', s('settings'))
  expect(location.hash).toBe('#/settings')
  expect(isOpen()).toBe(false)
  expect(host.querySelector('.settings-page')).not.toBeNull()
})

it('keeps signing out within reach before the first sync', async () => {
  act(() => (engine as unknown as { set(patch: Partial<EngineState>): void }).set({ synced: false, devices: [] }))
  await toggle()
  await tap('.nav-row', s('settings'))
  expect(host.querySelector('.settings-sign-out')).not.toBeNull()
})
