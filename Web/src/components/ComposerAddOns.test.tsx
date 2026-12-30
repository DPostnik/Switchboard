// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteAddOnOption, RemoteChat, RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import { Engine } from '../sync/engine'
import { configureSnapshotTimeoutMs } from './chatSettingsSync'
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

    // 2. Submit failure (perform returns null) shows settingsSendFailed alert instead of silent drop.
    vi.spyOn(engine, 'perform').mockResolvedValueOnce(null)
    await act(async () => { roleTrigger.click() })
    const operatorAgain = [...document.body.querySelectorAll<HTMLButtonElement>('button[role="menuitemradio"]')]
      .find((item) => item.textContent?.includes('Operator'))!
    await act(async () => { operatorAgain.click() })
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
})
