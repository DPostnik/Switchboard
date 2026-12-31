// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { limits } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import type { RemoteAddOnOption, RemoteChat, RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import { Engine } from '../sync/engine'
import { configurePendingTimeoutMs, configureSnapshotTimeoutMs } from './chatSettingsSync'
import { Composer } from './Composer'
import { NewChatForm } from './NewChatForm'
import { readDraft } from './storage'
import { attachedToDraft } from './useAttachments'

vi.mock('../protocol/photos', async (original) => ({
  ...await original<typeof import('../protocol/photos')>(),
  preparePhoto: async () => ({ id: crypto.randomUUID(), data: 'AAAA' }),
}))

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

  describe('SSH access', () => {
    const terminalPath = 'path[d^="M2.2 3.2h11.6"]'
    const mount = async (addOns: string[]) => {
      const chat = makeChat(addOns)
      const chatModels = [...models, { id: 'gpt-6', name: 'GPT-6', agent: 'codex' }]
      chat.settings!.addOns = [...allAddOns, { id: 'ssh', name: 'Host name', symbol: 'terminal', summary: 'Host summary' }]
      const project = { ...makeProject(projectA, 'Alpha'), models: chatModels }
      const device: RemoteDevice = {
        id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [projectA],
        snapshot: { version: 1, projects: [project], chats: [chat] },
      }
      const submitted: RemoteCommand[] = []
      const engine = makeEngine(device, submitted)
      await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
      await act(async () => {
        root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat} onOpen={() => {}} />)
      })
      return submitted
    }
    const triggers = () => [...container.querySelectorAll<HTMLButtonElement>('button[aria-haspopup]')]
    const openRole = async () => {
      await act(async () => { triggers()[0].click() })
      return [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')].find((item) => item.textContent?.includes(s('addOnSSH')))!
    }

    it.each(['en', 'ru'] as const)('shows active SSH with its summary and turns it off (%s)', async (lang) => {
      setLanguage(lang)
      const submitted = await mount(['mail', 'ssh'])
      expect(triggers()[0].querySelector(terminalPath)).not.toBeNull()
      const row = await openRole()
      expect(row.getAttribute('aria-checked')).toBe('true')
      expect(row.disabled).toBe(false)
      expect(row.querySelector(terminalPath)).not.toBeNull()
      expect(row.textContent).toContain(s('addOnSSHSummary'))
      expect(row.textContent).not.toContain('Host')
      await act(async () => { row.click() })
      expect(submitted).toHaveLength(1)
      expect(submitted[0].kind).toBe('configure')
      expect(submitted[0].settings?.options.addOns).toEqual(['mail'])
      expect(submitted[0].settings?.expected?.addOns).toEqual(['mail', 'ssh'])
    })

    it('turns SSH on like mail and userChrome', async () => {
      const submitted = await mount([])
      const row = await openRole()
      expect(row.getAttribute('aria-checked')).toBe('false')
      expect(row.disabled).toBe(false)
      await act(async () => { row.click() })
      expect(submitted).toHaveLength(1)
      expect(submitted[0].kind).toBe('configure')
      expect(submitted[0].settings?.options.addOns).toEqual(['ssh'])
    })

    it('keeps SSH when the model changes', async () => {
      const submitted = await mount(['ssh'])
      await act(async () => { triggers()[1].click() })
      const model = [...document.body.querySelectorAll<HTMLButtonElement>('.composer-popover button, [role="menuitemradio"]')].find((item) => item.textContent?.includes('GPT-6'))!
      await act(async () => { model.click() })
      const apply = [...document.body.querySelectorAll<HTMLButtonElement>('button')].find((item) => item.textContent === s('confirm'))!
      await act(async () => { apply.click() })
      expect(submitted).toHaveLength(1)
      expect(submitted[0].settings?.options.model).toBe('gpt-6')
      // Absent means unchanged for the Mac.
      expect(submitted[0].settings?.options.addOns ?? ['ssh']).toEqual(['ssh'])
      expect((await openRole()).getAttribute('aria-checked')).toBe('true')
    })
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

  it('coalesces consecutive role and add-on changes without sending stale expected settings', async () => {
    let currentChat = makeChat([])
    const makeDevice = (chat: RemoteChat): RemoteDevice => ({
      id: deviceID,
      owner,
      name: 'Mac',
      seen: '',
      revision: 1,
      projects: [projectA],
      snapshot: { version: 1, projects: [makeProject(projectA, 'Alpha')], chats: [chat] },
    })
    let device = makeDevice(currentChat)
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(device, submitted)
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())

    const rerender = async () => {
      await act(async () => {
        root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={currentChat} onOpen={() => {}} />)
      })
    }
    await rerender()

    // Open RoleMenu and click Operator, then immediately toggle My Chrome before Mac confirms or publishes snapshot.
    const roleTrigger = container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
    await act(async () => { roleTrigger.click() })
    const operatorItem = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemradio"]')]
      .find((item) => item.textContent?.includes('Operator'))!
    await act(async () => { operatorItem.click() })

    // Reopen RoleMenu and toggle My Chrome while command #1 is still pending.
    await act(async () => { roleTrigger.click() })
    const chromeCheckbox = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
      .find((item) => item.textContent?.includes(s('handoffAddOnUserChrome')))!
    await act(async () => { chromeCheckbox.click() })

    // Only one configure command is sent initially — no racing second command against stale settings.
    expect(submitted).toHaveLength(1)
    expect(submitted[0].kind).toBe('configure')
    expect(submitted[0].settings?.options.role).toBe('operator')
    expect(submitted[0].settings?.options.addOns).toBeUndefined()

    // Mac confirms command #1 and publishes updated snapshot with role='operator'.
    submitted[0] = { ...submitted[0], status: 'submitted' }
    currentChat = {
      ...currentChat,
      settings: {
        ...currentChat.settings!,
        options: { ...currentChat.settings!.options, role: 'operator', access: 'fullAccess', addOns: [] },
      },
    }
    device = makeDevice(currentChat)
    Object.assign(engine.api, { devices: async () => [device], commands: async () => [...submitted] })
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await rerender()

    // Now the coalesced second configure is sent against the fresh expected settings.
    expect(submitted).toHaveLength(2)
    expect(submitted[1].kind).toBe('configure')
    expect(submitted[1].settings?.options.role).toBe('operator')
    expect(submitted[1].settings?.options.addOns).toEqual(['userChrome'])
    expect(submitted[1].settings?.expected?.role).toBe('operator')
    expect(submitted[1].settings?.expected?.addOns).toEqual([])
  })

  it('waits for pending configure confirmation before sending a message', async () => {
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

    const rerender = async () => {
      await act(async () => {
        root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat} onOpen={() => {}} />)
      })
    }
    await rerender()

    // Toggle My Chrome (configure stays pending).
    const roleTrigger = container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
    await act(async () => { roleTrigger.click() })
    const chromeCheckbox = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
      .find((item) => item.textContent?.includes(s('handoffAddOnUserChrome')))!
    await act(async () => { chromeCheckbox.click() })
    expect(submitted).toHaveLength(1)
    expect(submitted[0].kind).toBe('configure')

    // Type a message and click Send while configure is still pending.
    const textarea = container.querySelector<HTMLTextAreaElement>('textarea.composer-input')!
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(textarea, 'Open Chrome now')
      textarea.dispatchEvent(new Event('input', { bubbles: true }))
    })
    const sendButton = container.querySelector<HTMLButtonElement>('button[aria-label="Send"]')!
    await act(async () => { sendButton.click() })

    // Send has not fired yet while configure is pending.
    expect(submitted).toHaveLength(1)
    expect(container.textContent).toContain(s('settingsApplyingBeforeSend'))

    // Mac confirms configure -> send fires automatically.
    submitted[0] = { ...submitted[0], status: 'submitted' }
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await rerender()

    expect(submitted).toHaveLength(2)
    expect(submitted[1].kind).toBe('send')
    expect(submitted[1].text).toBe('Open Chrome now')
  })

  it('aborts send, preserves draft, and shows an alert when pending configure is rejected', async () => {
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

    const rerender = async () => {
      await act(async () => {
        root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat} onOpen={() => {}} />)
      })
    }
    await rerender()

    const roleTrigger = container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
    await act(async () => { roleTrigger.click() })
    const chromeCheckbox = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
      .find((item) => item.textContent?.includes(s('handoffAddOnUserChrome')))!
    await act(async () => { chromeCheckbox.click() })

    const textarea = container.querySelector<HTMLTextAreaElement>('textarea.composer-input')!
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(textarea, 'Need Chrome access')
      textarea.dispatchEvent(new Event('input', { bubbles: true }))
    })
    const sendButton = container.querySelector<HTMLButtonElement>('button[aria-label="Send"]')!
    await act(async () => { sendButton.click() })

    // Mac rejects configure.
    submitted[0] = { ...submitted[0], status: 'rejected' }
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await rerender()

    // Message was NOT sent, draft is intact, and alert explains the failure.
    expect(submitted).toHaveLength(1)
    expect(textarea.value).toBe('Need Chrome access')
    const alert = container.querySelector('[role="alert"]')
    expect(alert?.textContent).toContain(s('settingsFailedNotSent'))
  })

  it('surfaces a dismissible alert when standalone role update fails or is rejected', async () => {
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

    const rerender = async () => {
      await act(async () => {
        root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat} onOpen={() => {}} />)
      })
    }
    await rerender()

    // 1. Rejection from Mac shows settingsRejected alert.
    const roleTrigger = container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
    await act(async () => { roleTrigger.click() })
    const operatorItem = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemradio"]')]
      .find((item) => item.textContent?.includes('Operator'))!
    await act(async () => { operatorItem.click() })

    submitted[0] = { ...submitted[0], status: 'rejected' }
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await rerender()

    expect(container.querySelector('[role="alert"]')?.textContent).toContain(s('settingsRejected'))
    const dismissButton = container.querySelector<HTMLButtonElement>('[role="alert"] button[aria-label="Dismiss"]')!
    await act(async () => { dismissButton.click() })
    expect(container.querySelector('[role="alert"]')).toBeNull()

    // The rejected role stays selected.
    expect(roleTrigger.textContent).toContain('Operator')

    // 2. Submit failure (perform returns null) shows settingsSendFailed alert instead of silent drop.
    vi.spyOn(engine, 'perform').mockResolvedValueOnce(null)
    await act(async () => { roleTrigger.click() })
    const chromeCheckbox = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
      .find((item) => item.textContent?.includes(s('handoffAddOnUserChrome')))!
    await act(async () => { chromeCheckbox.click() })
    expect(container.querySelector('[role="alert"]')?.textContent).toContain(s('settingsSendFailed'))
  })

  it('keeps optimistic role after submitted until snapshot catches up so a follow-up click never sends stale expected', async () => {
    let currentChat = makeChat([])
    const makeDevice = (chat: RemoteChat): RemoteDevice => ({
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [projectA],
      snapshot: { version: 1, projects: [makeProject(projectA, 'Alpha')], chats: [chat] },
    })
    let device = makeDevice(currentChat)
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(device, submitted)
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    const rerender = async () => {
      await act(async () => {
        root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={currentChat} onOpen={() => {}} />)
      })
    }
    await rerender()

    // Click Operator -> Mac marks command #1 submitted BEFORE snapshot updates.
    const roleTrigger = container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
    await act(async () => { roleTrigger.click() })
    const operatorItem = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemradio"]')]
      .find((item) => item.textContent?.includes('Operator'))!
    await act(async () => { operatorItem.click() })
    submitted[0] = { ...submitted[0], status: 'submitted' }
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await rerender()

    // Chip still shows Operator (no revert to Developer) and a follow-up click queues until snapshot catches up.
    expect(roleTrigger.textContent).toContain('Operator')
    await act(async () => { roleTrigger.click() })
    const chromeCheckbox = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
      .find((item) => item.textContent?.includes(s('handoffAddOnUserChrome')))!
    await act(async () => { chromeCheckbox.click() })
    expect(submitted).toHaveLength(1)

    // Snapshot updates -> queued add-on configure fires against fresh expected.role === 'operator'.
    currentChat = {
      ...currentChat,
      settings: { ...currentChat.settings!, options: { ...currentChat.settings!.options, role: 'operator', access: 'fullAccess', addOns: [] } },
    }
    device = makeDevice(currentChat)
    Object.assign(engine.api, { devices: async () => [device], commands: async () => [...submitted] })
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await rerender()

    expect(submitted).toHaveLength(2)
    expect(submitted[1].settings?.expected?.role).toBe('operator')
    expect(submitted[1].settings?.options.addOns).toEqual(['userChrome'])
  })

  it('flushes a queued add-on change even after switching to another chat', async () => {
    let chat1 = makeChat([])
    const chat2: RemoteChat = { ...makeChat([]), id: 'chat-2', title: 'Other chat' }
    const makeDevice = (c1: RemoteChat): RemoteDevice => ({
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [projectA],
      snapshot: { version: 1, projects: [makeProject(projectA, 'Alpha')], chats: [c1, chat2] },
    })
    let device = makeDevice(chat1)
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(device, submitted)
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())

    await act(async () => {
      root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat1} onOpen={() => {}} />)
    })

    // Click Operator, then My Chrome (queued), then switch to chat-2.
    const roleTrigger = container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
    await act(async () => { roleTrigger.click() })
    await act(async () => {
      [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemradio"]')]
        .find((item) => item.textContent?.includes('Operator'))!.click()
    })
    await act(async () => { roleTrigger.click() })
    await act(async () => {
      [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
        .find((item) => item.textContent?.includes(s('handoffAddOnUserChrome')))!.click()
    })
    expect(submitted).toHaveLength(1)

    await act(async () => {
      root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat2} onOpen={() => {}} />)
    })

    // While viewing chat-2, Mac confirms command #1 and updates chat-1 snapshot -> queued command #2 still fires.
    submitted[0] = { ...submitted[0], status: 'submitted' }
    chat1 = {
      ...chat1,
      settings: { ...chat1.settings!, options: { ...chat1.settings!.options, role: 'operator', access: 'fullAccess', addOns: [] } },
    }
    device = makeDevice(chat1)
    Object.assign(engine.api, { devices: async () => [device], commands: async () => [...submitted] })
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())

    expect(submitted).toHaveLength(2)
    expect(submitted[1].chat).toBe('chat-1')
    expect(submitted[1].settings?.options.addOns).toEqual(['userChrome'])
  })

  it('shows a rejected configure alert after remounting or switching back to the chat', async () => {
    const chat = makeChat([])
    const rejected: RemoteCommand = {
      id: '99999999-9999-4999-8999-999999999999',
      owner, device: deviceID, project: projectA, chat: chat.id,
      kind: 'configure', text: '', status: 'rejected',
    }
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [projectA],
      snapshot: { version: 1, projects: [makeProject(projectA, 'Alpha')], chats: [chat] },
    }
    const engine = makeEngine(device, [rejected])
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    const state = { ...engine.getState(), own: new Set([rejected.id]), commands: [rejected] }

    await act(async () => {
      root.render(<Composer engine={engine} state={state} device={device} chat={chat} onOpen={() => {}} />)
    })
    expect(container.querySelector('[role="alert"]')?.textContent).toContain(s('settingsRejected'))
  })

  it('recovers from a stalled snapshot when a follow-up change is queued and surfaces an alert', async () => {
    vi.useFakeTimers()
    try {
      const chat = makeChat([])
      const device: RemoteDevice = {
        id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [projectA],
        snapshot: { version: 1, projects: [makeProject(projectA, 'Alpha')], chats: [chat] },
      }
      const submitted: RemoteCommand[] = []
      const engine = makeEngine(device, submitted)
      await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
      const rerender = async () => {
        await act(async () => {
          root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat} onOpen={() => {}} />)
        })
      }
      await rerender()

      const roleTrigger = container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
      await act(async () => { roleTrigger.click() })
      await act(async () => {
        [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemradio"]')]
          .find((item) => item.textContent?.includes('Operator'))!.click()
      })
      await act(async () => { roleTrigger.click() })
      await act(async () => {
        [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
          .find((item) => item.textContent?.includes(s('handoffAddOnUserChrome')))!.click()
      })

      // Command #1 is submitted, but snapshot never changes -> snapshot timeout clears busy state and shows alert.
      submitted[0] = { ...submitted[0], status: 'submitted' }
      await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
      await rerender()
      expect(container.textContent).toContain(s('settingsApplying'))

      await act(async () => { vi.advanceTimersByTime(configureSnapshotTimeoutMs + 100) })
      await rerender()

      expect(container.textContent).not.toContain(s('settingsApplying'))
      expect(container.querySelector('[role="alert"]')?.textContent).toContain(s('settingsUncertain'))
    } finally {
      vi.useRealTimers()
    }
  })

  it('sends text typed while waiting for pending configure confirmation', async () => {
    const chat = makeChat([])
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [projectA],
      snapshot: { version: 1, projects: [makeProject(projectA, 'Alpha')], chats: [chat] },
    }
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(device, submitted)
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    const rerender = async () => {
      await act(async () => {
        root.render(<Composer engine={engine} state={engine.getState()} device={device} chat={chat} onOpen={() => {}} />)
      })
    }
    await rerender()

    const roleTrigger = container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
    await act(async () => { roleTrigger.click() })
    await act(async () => {
      [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemcheckbox"]')]
        .find((item) => item.textContent?.includes(s('handoffAddOnUserChrome')))!.click()
    })

    const textarea = container.querySelector<HTMLTextAreaElement>('textarea.composer-input')!
    const setText = async (value: string) => {
      await act(async () => {
        Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(textarea, value)
        textarea.dispatchEvent(new Event('input', { bubbles: true }))
      })
    }
    await setText('First part')
    await act(async () => { container.querySelector<HTMLButtonElement>('button[aria-label="Send"]')!.click() })
    expect(submitted).toHaveLength(1)

    // User keeps typing while waiting for configure confirmation.
    await setText('First part + second part')

    submitted[0] = { ...submitted[0], status: 'submitted' }
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await rerender()

    expect(submitted).toHaveLength(2)
    expect(submitted[1].kind).toBe('send')
    expect(submitted[1].text).toBe('First part + second part')
  })

  describe('kept selections and deferred sends', () => {
    /** One device with editable chats; `show` renders one of them with the current engine state. */
    async function mount(chats: RemoteChat[], submitted: RemoteCommand[] = []) {
      const makeDevice = (): RemoteDevice => ({
        id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [projectA],
        snapshot: { version: 1, projects: [makeProject(projectA, 'Alpha')], chats: [...chats] },
      })
      const engine = makeEngine(makeDevice(), submitted)
      Object.assign(engine.api, { devices: async () => [makeDevice()] })
      let shown = chats[0].id
      const show = async (id = shown) => {
        shown = id
        const chat = chats.find((item) => item.id === id)!
        await act(async () => {
          root.render(<Composer engine={engine} state={engine.getState()} device={makeDevice()} chat={chat} onOpen={() => {}} />)
        })
      }
      const sync = async () => {
        await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
        await show()
      }
      await sync()
      return {
        engine, submitted, show, sync,
        setChat: (id: string, change: (chat: RemoteChat) => RemoteChat) => {
          chats = chats.map((item) => (item.id === id ? change(item) : item))
        },
        setStatus: (index: number, status: string) => { submitted[index] = { ...submitted[index], status } },
      }
    }
    const roleTrigger = () => container.querySelector<HTMLButtonElement>('button[aria-haspopup="menu"]')!
    const pick = async (kind: 'menuitemradio' | 'menuitemcheckbox', label: string) => {
      await act(async () => { roleTrigger().click() })
      await act(async () => {
        [...document.body.querySelectorAll<HTMLButtonElement>(`button[role="${kind}"]`)]
          .find((item) => item.textContent?.includes(label))!.click()
      })
    }
    const pickOperator = () => pick('menuitemradio', 'Operator')
    const field = () => container.querySelector<HTMLTextAreaElement>('textarea.composer-input')!
    const type = async (value: string) => {
      await act(async () => {
        Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field(), value)
        field().dispatchEvent(new Event('input', { bubbles: true }))
      })
    }
    const send = async () => {
      await act(async () => { container.querySelector<HTMLButtonElement>('button[aria-label="Send"]')!.click() })
    }
    const alertText = () => container.querySelector('[role="alert"]')?.textContent ?? ''
    const operatorOptions = (chat: RemoteChat): RemoteChat => ({
      ...chat, settings: { ...chat.settings!, options: { ...chat.settings!.options, role: 'operator', access: 'fullAccess' } },
    })
    const pendingOperator = (status = 'pending'): RemoteCommand => ({
      id: '99999999-9999-4999-8999-999999999999', owner, device: deviceID, project: projectA, chat: 'chat-1',
      kind: 'configure', text: '', status,
      settings: {
        options: { model: 'gpt-5', role: 'operator', access: 'fullAccess' },
        expected: { model: 'gpt-5' }, expectedProjectAccess: 'standard',
      },
    })

    it('keeps the draft and alerts in the original chat when another chat opens during the wait', async () => {
      const view = await mount([makeChat(), { ...makeChat(), id: 'chat-2' }])
      await pickOperator()
      await type('For the first chat')
      await send()
      await view.show('chat-2')
      view.setStatus(0, 'submitted')
      await view.sync()

      expect(view.submitted).toHaveLength(1)
      expect(alertText()).toBe('')
      await view.show('chat-1')
      expect(alertText()).toContain(s('settingsSendSwitchedChat'))
      expect(field().value).toBe('For the first chat')
    })

    it.each([
      ['read-only', (chat: RemoteChat): RemoteChat => ({ ...chat, readOnly: true })],
      ['busy without a queue', (chat: RemoteChat): RemoteChat => ({ ...chat, running: true })],
    ])('alerts when the chat becomes %s during the wait', async (_name, change) => {
      const view = await mount([makeChat()])
      await pickOperator()
      await type('Not sent')
      await send()
      view.setChat('chat-1', change)
      await view.sync()
      view.setStatus(0, 'submitted')
      await view.sync()

      expect(view.submitted).toHaveLength(1)
      expect(alertText()).toContain(s('settingsSendAborted'))
      expect(readDraft(chatKey(deviceID, 'chat-1'))).toBe('Not sent')
    })

    it.each([
      ['blocked', 'settingsSendAborted'],
      ['empty', 'settingsSendAborted'],
      ['too long', 'settingsSendTooLong'],
    ] as const)('alerts when the message becomes %s during the wait', async (name, error) => {
      const view = await mount([makeChat()])
      await pickOperator()
      await type('Text')
      await send()
      if (name === 'blocked') vi.spyOn(view.engine, 'isBlocked').mockReturnValue(true)
      else await type(name === 'empty' ? '' : 'x'.repeat(limits.textBytes + 1))
      await view.show()
      view.setStatus(0, 'submitted')
      await view.sync()

      expect(view.submitted).toHaveLength(1)
      expect([...container.querySelectorAll('[role="alert"]')].map((item) => item.textContent)).toContain(s(error))
    })

    it('clears the sent photo of the original chat and keeps the photo of the chat opened meanwhile', async () => {
      const photoChat = { ...makeChat(), supportsPhotos: true }
      const view = await mount([{ ...photoChat, id: 'photo-1' }, { ...photoChat, id: 'photo-2' }])
      const attach = async () => {
        const picker = container.querySelector<HTMLInputElement>('input[type="file"]')!
        Object.defineProperty(picker, 'files', { configurable: true, value: [new File(['x'], 'a.jpg', { type: 'image/jpeg' })] })
        await act(async () => { picker.dispatchEvent(new Event('change', { bubbles: true })) })
      }
      const attached = (id: string) => attachedToDraft(chatKey(deviceID, id)).photos
      await attach()
      await type('With a photo')
      let confirm!: () => void
      vi.spyOn(view.engine, 'perform').mockImplementationOnce((make) => {
        const command = make(owner)
        return new Promise((resolve) => { confirm = () => resolve(command) })
      })
      await send()

      await view.show('photo-2')
      await attach()
      expect([attached('photo-1'), attached('photo-2')]).toEqual([1, 1])
      await act(async () => { confirm() })
      expect([attached('photo-1'), attached('photo-2')]).toEqual([0, 1])
      expect(container.querySelectorAll('.composer img')).toHaveLength(1)
      await view.show('photo-1')
      expect(container.querySelectorAll('.composer img')).toHaveLength(0)
      expect(field().value).toBe('')
    })

    it.each(['pending', 'claimed'])('waits for a %s configure sent before a page reload', async (status) => {
      const view = await mount([makeChat(['mail'])], [pendingOperator(status)])
      expect(container.textContent).toContain(s('settingsApplying'))
      expect(roleTrigger().textContent).toContain('Operator')

      await type('After the reload')
      await send()
      expect(view.submitted).toHaveLength(1)
      expect(container.textContent).toContain(s('settingsApplyingBeforeSend'))

      view.setStatus(0, 'submitted')
      view.setChat('chat-1', operatorOptions)
      await view.sync()
      expect(view.submitted.map((item) => item.kind)).toEqual(['configure', 'send'])
      expect(container.textContent).not.toContain(s('settingsApplying'))
    })

    it('waits again for a timed out configure that is still pending instead of sending a second one', async () => {
      vi.useFakeTimers()
      try {
        const view = await mount([makeChat()], [pendingOperator()])
        await act(async () => { vi.advanceTimersByTime(configurePendingTimeoutMs + 100) })
        expect(alertText()).toContain(s('settingsUncertain'))
        expect(container.textContent).not.toContain(s('settingsApplying'))
        expect(roleTrigger().textContent).toContain('Operator')

        await type('Later')
        await send()
        expect(view.submitted).toHaveLength(1)
        expect(container.textContent).toContain(s('settingsApplyingBeforeSend'))
        view.setStatus(0, 'submitted')
        await view.sync()
        expect(view.submitted.map((item) => item.kind)).toEqual(['configure', 'send'])
      } finally {
        vi.useRealTimers()
      }
    })

    it('keeps the selection and alerts when the snapshot never shows a submitted change', async () => {
      vi.useFakeTimers()
      try {
        const view = await mount([makeChat()])
        await pickOperator()
        view.setStatus(0, 'submitted')
        await view.sync()
        await act(async () => { vi.advanceTimersByTime(configureSnapshotTimeoutMs + 100) })
        expect(alertText()).toContain(s('settingsUncertain'))
        expect(roleTrigger().textContent).toContain('Operator')

        // The late snapshot settles both the selection and the alert.
        view.setChat('chat-1', operatorOptions)
        await view.sync()
        expect(alertText()).toBe('')
        await type('Go')
        await send()
        expect(view.submitted.map((item) => item.kind)).toEqual(['configure', 'send'])
      } finally {
        vi.useRealTimers()
      }
    })

    it('retries a rejected selection against fresh settings before the next send', async () => {
      const view = await mount([makeChat()])
      await pickOperator()
      view.setStatus(0, 'rejected')
      view.setChat('chat-1', () => makeChat(['mail']))
      await view.sync()
      expect(roleTrigger().textContent).toContain('Operator')

      await type('Use the new role')
      await send()
      expect(view.submitted.map((item) => item.kind)).toEqual(['configure', 'configure'])
      expect(view.submitted[1].settings?.options.role).toBe('operator')
      expect(field().value).toBe('Use the new role')

      view.setStatus(1, 'submitted')
      view.setChat('chat-1', operatorOptions)
      await view.sync()
      expect(view.submitted.map((item) => item.kind)).toEqual(['configure', 'configure', 'send'])
      expect(alertText()).toBe('')
    })

    it('does not send while a kept selection cannot be applied, and forgets it once reverted', async () => {
      const view = await mount([makeChat()])
      await pickOperator()
      view.setStatus(0, 'rejected')
      view.setChat('chat-1', (chat) => ({ ...chat, settings: { ...chat.settings!, canEdit: false } }))
      await view.sync()
      await type('Text')
      await send()
      expect(view.submitted).toHaveLength(1)
      expect(alertText()).toContain(s('settingsFailedNotSent'))

      view.setChat('chat-1', (chat) => ({ ...chat, settings: { ...chat.settings!, canEdit: true } }))
      await view.sync()
      await pick('menuitemradio', 'Developer')
      await send()
      expect(view.submitted.map((item) => item.kind)).toEqual(['configure', 'send'])
    })
  })
})
