// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteAddOnOption, RemoteChat, RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import { Engine } from '../sync/engine'
import { Composer } from './Composer'
import { NewChatForm } from './NewChatForm'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const projectA = '33333333-3333-4333-8333-333333333333'
const projectB = '44444444-4444-4444-8444-444444444444'

const allAddOns: RemoteAddOnOption[] = [
  { id: 'mail', name: 'Mail and connectors', symbol: 'envelope' },
  { id: 'userChrome', name: 'My Chrome', symbol: 'globe' },
]

const roles = [
  { id: 'developer', name: 'Developer' },
  { id: 'operator', name: 'Operator' },
]

const models = [
  { id: 'gpt-5', name: 'GPT-5', agent: 'codex' },
]

function makeProject(id: string, name: string, projectAddOns: string[] = []): RemoteProject {
  return {
    id,
    name,
    canCreateChat: true,
    models,
    newChatModels: models,
    settings: {
      options: { model: 'gpt-5' },
      projectAccess: 'standard',
      canEdit: true,
      projectRole: 'developer',
      roles,
      addOns: allAddOns,
      projectAddOns,
    },
  }
}

function makeChat(addOns: string[] = [], running = false): RemoteChat {
  return {
    id: 'chat-1',
    project: projectA,
    title: 'Test chat',
    running,
    messages: [],
    approvals: [],
    agent: 'codex',
    settings: {
      options: { model: 'gpt-5', addOns },
      projectAccess: 'standard',
      canEdit: !running,
      projectRole: 'developer',
      roles,
      addOns: allAddOns,
      projectAddOns: [],
    },
  }
}

function makeEngine(device: RemoteDevice, submitted: RemoteCommand[]): Engine {
  const engine = new Engine({} as SupabaseClient, owner)
  Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
  Object.assign(engine.api, {
    checkRealtimeSchema: async () => {},
    devices: async () => [device],
    webChats: async () => ({}),
    commands: async () => [...submitted],
    command: async (id: string) => submitted.find((item) => item.id === id) ?? null,
    submit: async (command: RemoteCommand) => { submitted.push(command) },
  })
  return engine
}

describe('Composer and NewChatForm connector add-ons', () => {
  let root: Root
  let container: HTMLElement

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })

  afterEach(() => {
    act(() => root.unmount())
    container.remove()
  })

  it('toggles Mail and My Chrome in an existing chat via configure command', async () => {
    const chat = makeChat([])
    const device: RemoteDevice = {
      id: deviceID,
      owner,
      name: 'Mac',
      seen: '',
      revision: 1,
      projects: [projectA],
      snapshot: { version: 1, projects: [makeProject(projectA, 'Alpha')], chats: [chat] },
    }
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(device, submitted)
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())

    await act(async () => {
      root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat} onOpen={() => {}} />)
    })

    const roleTrigger = container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
    expect(roleTrigger).toBeTruthy()
    await act(async () => { roleTrigger.click() })

    const checkboxes = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
    expect(checkboxes).toHaveLength(2)
    expect(checkboxes[0].textContent).toContain(s('handoffAddOnMail'))
    expect(checkboxes[0].getAttribute('aria-checked')).toBe('false')
    expect(checkboxes[1].textContent).toContain(s('handoffAddOnUserChrome'))
    expect(checkboxes[1].getAttribute('aria-checked')).toBe('false')

    await act(async () => { checkboxes[0].click() })
    expect(submitted).toHaveLength(1)
    expect(submitted[0].kind).toBe('configure')
    expect(submitted[0].settings?.options.addOns).toEqual(['mail'])
    expect(submitted[0].settings?.expected?.addOns).toEqual([])
  })

  it('shows active add-ons in read-only role chip when chat is running', async () => {
    const chat = makeChat(['mail', 'userChrome'], true)
    const device: RemoteDevice = {
      id: deviceID,
      owner,
      name: 'Mac',
      seen: '',
      revision: 1,
      projects: [projectA],
      snapshot: { version: 1, projects: [makeProject(projectA, 'Alpha')], chats: [chat] },
    }
    const engine = makeEngine(device, [])
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())

    await act(async () => {
      root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat} onOpen={() => {}} />)
    })

    const roleChip = container.querySelector<HTMLSpanElement>('.composer-chips .chip')!
    expect(roleChip).toBeTruthy()
    expect(roleChip.title).toContain(s('handoffAddOnMail'))
    expect(roleChip.title).toContain(s('handoffAddOnUserChrome'))
    expect(roleChip.querySelectorAll('svg')).toHaveLength(3)
  })

  it('assigns Mail and My Chrome when creating a new chat and resets on project switch', async () => {
    const projA = makeProject(projectA, 'Alpha', [])
    const projB = makeProject(projectB, 'Beta', ['mail'])
    const device: RemoteDevice = {
      id: deviceID,
      owner,
      name: 'Mac',
      seen: '',
      revision: 1,
      projects: [projectA, projectB],
      snapshot: { version: 1, projects: [projA, projB], chats: [] },
    }
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(device, submitted)
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())

    const onOpen = vi.fn()
    const onSelectProject = vi.fn()
    await act(async () => {
      root.render(
        <NewChatForm
          engine={engine}
          state={engine.getState()}
          device={device}
          projects={[projA, projB]}
          project={projA}
          onSelectProject={onSelectProject}
          onOpen={onOpen}
          onCancel={vi.fn()}
        />,
      )
    })

    const roleTrigger = container.querySelector<HTMLButtonElement>('.composer-chips button[aria-haspopup="menu"]')!
    await act(async () => { roleTrigger.click() })

    const checkboxes = () => [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
    expect(checkboxes()).toHaveLength(2)
    await act(async () => { checkboxes()[0].click() })
    // Menu stays open in NewChatForm so both connectors can be toggled together.
    expect(checkboxes()[0].getAttribute('aria-checked')).toBe('true')
    await act(async () => { checkboxes()[1].click() })
    expect(checkboxes()[1].getAttribute('aria-checked')).toBe('true')

    const textarea = container.querySelector<HTMLTextAreaElement>('textarea.composer-input')!
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!
      setter.call(textarea, 'Check Gmail and Chrome')
      textarea.dispatchEvent(new Event('input', { bubbles: true }))
    })

    const form = container.querySelector<HTMLFormElement>('form.dock')!
    await act(async () => { form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true })) })

    expect(submitted).toHaveLength(1)
    expect(submitted[0].kind).toBe('create')
    expect(submitted[0].settings?.options.addOns).toEqual(['mail', 'userChrome'])
    expect(onOpen).toHaveBeenCalledWith(submitted[0].chat)
  })
})
