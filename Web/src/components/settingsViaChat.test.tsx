// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { projectSettingsChatPrompt, s } from '../i18n/strings'
import { PreviewEngine } from '../preview/PreviewEngine'
import { chatKey, creationKey } from '../protocol/receipts'
import { newChatProjects } from '../protocol/snapshot'
import type { RemoteAppSettingsSummary } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { readDraft, writeDraft } from './storage'
import type { ThemeController } from './theme'
import { WorkspaceShell } from './Workspace'

const noop = () => {}
const theme: ThemeController = { preference: 'system', resolved: 'swiss-zinc', isDark: false, setPreference: noop }
const happyDOM = (window as unknown as { happyDOM: { setURL(url: string): void } }).happyDOM
const appSettings: RemoteAppSettingsSummary = {
  codingWorker: { enabled: true, model: 'm', effort: 'high', maxTurns: 45, timeoutSeconds: 1800 }, visualTaskRouting: { enabled: false, model: 'm' }, semanticMemory: true,
  turnProgressAutoSummary: false, autonomySelfHealing: 'off', sharedRootsCount: 0, backlogHubConfigured: false, autoArchive: { enabled: false, timeoutMinutes: 60 },
}
let host: HTMLElement, root: Root, engine: PreviewEngine

beforeEach(() => {
  ;(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  localStorage.clear()
  setLanguage('en')
  engine = new PreviewEngine()
  host = document.body.appendChild(document.createElement('div'))
  root = createRoot(host)
})
afterEach(() => {
  act(() => root.unmount())
  host.remove()
  happyDOM.setURL('http://localhost/')
})

/** The first Mac with the app's settings, and with or without a coordinator chat. */
function setUp(coordinator: boolean) {
  const [first, ...rest] = engine.getState().devices
  const chats = first!.snapshot.chats.map((chat, index) => ({ ...chat, coordinator: coordinator && index === 0 }))
  const projects = first!.snapshot.projects.map((project, index) => ({ ...project, narrowerProjectRoles: [], ...(index === 0 && { appSettings }) }))
  const device = { ...first!, snapshot: { ...first!.snapshot, chats, projects } }
  ;(engine as unknown as { set(patch: Partial<EngineState>): void }).set({ devices: [device, ...rest] })
  return device
}
async function open(hash: string, label: string) {
  happyDOM.setURL('http://localhost/' + hash)
  await act(async () => root.render(<WorkspaceShell engine={engine} lang="en" theme={theme} onToggleLanguage={noop} onSignOut={noop} />))
  const button = [...host.querySelectorAll('button')].find((item) => item.textContent === label)
  expect(button, label).toBeDefined()
  await act(async () => button!.click())
}

it('asks the coordinator about the app settings, and keeps a draft that is already there', async () => {
  const device = setUp(true), chat = device.snapshot.chats[0]!, key = chatKey(device.id, chat.id)
  await open('#/settings', s('changeViaChat'))
  expect(location.hash).toContain(encodeURIComponent(chat.id))
  expect(readDraft(key)).toBe(s('settingsChatPromptApp'))
  act(() => root.unmount())
  root = createRoot(host)
  writeDraft(key, 'mine')
  await open('#/settings', s('changeViaChat'))
  expect(readDraft(key)).toBe('mine')
})

it('starts a new chat without a coordinator, and for a project', async () => {
  const device = setUp(false), projects = newChatProjects(device)
  await open('#/settings', s('changeViaChat'))
  expect(location.hash).toBe('#/new')
  expect(readDraft(creationKey(device.id, projects[0]!.id))).toBe(s('settingsChatPromptApp'))
  act(() => root.unmount())
  root = createRoot(host)
  const project = projects.at(-1)!
  localStorage.clear()
  await open('#/project-settings/' + project.id, s('configureViaChat'))
  expect(location.hash).toBe('#/new')
  expect(readDraft(creationKey(device.id, project.id))).toBe(projectSettingsChatPrompt(project.name))
  expect(host.querySelector('textarea')!.value).toBe(projectSettingsChatPrompt(project.name))
})
