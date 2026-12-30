// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { creationKey } from '../protocol/receipts'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import { Engine } from '../sync/engine'
import { PreviewEngine } from '../preview/PreviewEngine'
import { NewChatForm } from './NewChatForm'
import { clearDrafts, clearNewChatDrafts, readNewChatDraft, writeNewChatDraft } from './storage'
import type { ThemeController } from './theme'
import { Workspace, WorkspaceShell } from './Workspace'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const projectA = '33333333-3333-4333-8333-333333333333'
const projectB = '44444444-4444-4444-8444-444444444444'

const theme: ThemeController = {
  preference: 'swiss-zinc',
  resolved: 'swiss-zinc',
  isDark: false,
  setPreference: () => {},
}

function makeEngine(submitted: RemoteCommand[]): Engine {
  const existingChat: RemoteChat = {
    id: 'chat-existing',
    project: projectA,
    title: 'Existing chat',
    running: false,
    messages: [{ id: 'm1', role: 'assistant', text: 'hello' }],
    approvals: [],
  }
  const models = [{ id: 'model-1', name: 'Model 1' }]
  const device: RemoteDevice = {
    id: deviceID,
    owner,
    name: 'Mac',
    seen: new Date().toISOString(),
    revision: 1,
    projects: [projectA, projectB],
    snapshot: {
      version: 1,
      projects: [
        { id: projectA, name: 'Alpha', canUseWeb: true, newChatModels: models, models },
        { id: projectB, name: 'Beta', canUseWeb: true, newChatModels: models, models },
      ],
      chats: [existingChat],
    },
  }
  const engine = new Engine({} as SupabaseClient, owner)
  Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
  Object.assign(engine.api, {
    checkRealtimeSchema: async () => {},
    devices: async () => [device],
    webChats: async () => ({}),
    commands: async () => [],
    command: async (id: string) => submitted.find((c) => c.id === id) ?? null,
    submit: async (command: RemoteCommand) => { submitted.push(command) },
  })
  return engine
}

const synchronize = (engine: Engine) => act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())

describe('per-project new-chat composer drafts', () => {
  let root: Root
  let container: HTMLElement

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    clearNewChatDrafts()
    localStorage.clear()
    location.hash = ''
    setLanguage('en')
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })

  afterEach(() => {
    act(() => root.unmount())
    container.remove()
    location.hash = ''
    clearNewChatDrafts()
  })

  const renderShell = async (engine: Engine) => {
    await act(async () => {
      root.render(
        <WorkspaceShell
          engine={engine}
          lang="en"
          theme={theme}
          onToggleLanguage={() => {}}
          onSignOut={() => {}}
        />,
      )
    })
  }

  const field = () => container.querySelector<HTMLTextAreaElement>('textarea.composer-input')!
  const typeText = async (value: string) => {
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field(), value)
      field().dispatchEvent(new Event('input', { bubbles: true }))
    })
  }
  const clickNewChatIn = async (projectName: string) => {
    await act(async () => {
      const btn = container.querySelector<HTMLButtonElement>(`button[aria-label="New chat in ${projectName}"]`)
      expect(btn).not.toBeNull()
      btn!.click()
    })
  }

  it('persists separate drafts per project across sidebar navigation, chats, overview, and reloads', async () => {
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(submitted)
    await synchronize(engine)
    ;(engine as unknown as { state: { macs: Map<string, null> } }).state.macs = new Map([[deviceID.toLowerCase(), null]])
    await renderShell(engine)

    // Open New chat for Alpha and type a draft.
    await clickNewChatIn('Alpha')
    expect(field().value).toBe('')
    await typeText('Alpha unsent draft')

    // Switch to New chat for Beta: field starts empty; type Beta's draft.
    await clickNewChatIn('Beta')
    expect(field().value).toBe('')
    await typeText('Beta unsent draft')

    // Switch to an existing chat, then to Overview.
    await act(async () => {
      const chatBtn = [...container.querySelectorAll<HTMLButtonElement>('button.chat-row')]
        .find((el) => el.textContent?.includes('Existing chat'))
      expect(chatBtn).toBeDefined()
      chatBtn!.click()
    })
    await act(async () => {
      const overviewBtn = [...container.querySelectorAll<HTMLButtonElement>('.sidebar-head button')]
        .find((el) => el.textContent?.includes('Overview'))
      expect(overviewBtn).toBeDefined()
      overviewBtn!.click()
    })

    // Return to Alpha's New chat and Beta's New chat: both drafts are restored.
    await clickNewChatIn('Alpha')
    expect(field().value).toBe('Alpha unsent draft')
    await clickNewChatIn('Beta')
    expect(field().value).toBe('Beta unsent draft')

    // Simulate a full page reload (unmount + remount fresh WorkspaceShell).
    act(() => root.unmount())
    root = createRoot(container)
    await renderShell(engine)
    expect(field().value).toBe('Beta unsent draft')
    await clickNewChatIn('Alpha')
    expect(field().value).toBe('Alpha unsent draft')
  })

  it('clears a project draft only when deleted manually or sent', async () => {
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(submitted)
    await synchronize(engine)
    ;(engine as unknown as { state: { macs: Map<string, null> } }).state.macs = new Map([[deviceID.toLowerCase(), null]])
    await renderShell(engine)

    await clickNewChatIn('Alpha')
    await typeText('Send me')
    await clickNewChatIn('Beta')
    await typeText('Delete me')

    // Manually clear Beta's draft: Alpha's draft remains intact.
    await typeText('')
    expect(readNewChatDraft(creationKey(deviceID, projectB))).toBe('')
    expect(readNewChatDraft(creationKey(deviceID, projectA))).toBe('Send me')

    // Return to Alpha and send the message: Alpha's draft is cleared.
    await clickNewChatIn('Alpha')
    expect(field().value).toBe('Send me')
    await act(async () => {
      container.querySelector<HTMLButtonElement>('button[type="submit"]')!.click()
    })
    const created = submitted.filter((command) => command.kind === 'create')
    expect(created).toHaveLength(1)
    expect(created[0]!.text).toBe('Send me')
    expect(readNewChatDraft(creationKey(deviceID, projectA))).toBe('')
    expect(localStorage.getItem('switchboard.newChatDrafts')).toBeNull()

    // Returning to Alpha's New chat starts empty.
    await clickNewChatIn('Alpha')
    expect(field().value).toBe('')
  })

  it('preserves both drafts when switching via in-form project picker if target already has a draft', async () => {
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(submitted)
    await synchronize(engine)
    ;(engine as unknown as { state: { macs: Map<string, null> } }).state.macs = new Map([[deviceID.toLowerCase(), null]])
    await renderShell(engine)

    await clickNewChatIn('Alpha')
    await typeText('Draft A')
    await clickNewChatIn('Beta')
    await typeText('Draft B')

    // Switch from Beta to Alpha using the in-form project picker: Alpha keeps Draft A, Beta keeps Draft B.
    const picker = () => container.querySelector<HTMLButtonElement>('.project-picker')!
    await act(async () => picker().click())
    await act(async () => {
      [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')]
        .find((item) => item.textContent === 'Alpha')!.click()
    })
    expect(field().value).toBe('Draft A')
    expect(readNewChatDraft(creationKey(deviceID, projectB))).toBe('Draft B')
  })

  it('moves text to an empty target project and erases the source draft when switching via in-form picker', async () => {
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(submitted)
    await synchronize(engine)
    ;(engine as unknown as { state: { macs: Map<string, null> } }).state.macs = new Map([[deviceID.toLowerCase(), null]])
    await renderShell(engine)

    await clickNewChatIn('Alpha')
    await typeText('Move to Beta')
    expect(readNewChatDraft(creationKey(deviceID, projectA))).toBe('Move to Beta')

    const picker = () => container.querySelector<HTMLButtonElement>('.project-picker')!
    await act(async () => picker().click())
    await act(async () => {
      [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')]
        .find((item) => item.textContent === 'Beta')!.click()
    })
    expect(field().value).toBe('Move to Beta')
    expect(readNewChatDraft(creationKey(deviceID, projectA))).toBe('')
    expect(readNewChatDraft(creationKey(deviceID, projectB))).toBe('Move to Beta')
  })

  it('prefers the newer in-memory fallback when writes fail while reads still return an older stored draft', () => {
    const keyA = creationKey(deviceID, projectA)
    const keyB = creationKey(deviceID, projectB)
    writeNewChatDraft(keyA, 'Old stored draft')
    writeNewChatDraft(keyB, 'Unaffected draft')

    const setSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => { throw new Error('QuotaExceededError') })
    try {
      // Write fails, reads still work: newer edit must win over stale localStorage value.
      writeNewChatDraft(keyA, 'Newer edited draft')
      expect(readNewChatDraft(keyA)).toBe('Newer edited draft')
      expect(readNewChatDraft(keyB)).toBe('Unaffected draft')

      // Clearing while writes fail must also shadow the stale localStorage value.
      writeNewChatDraft(keyA, '')
      expect(readNewChatDraft(keyA)).toBe('')
    } finally {
      setSpy.mockRestore()
    }

    // Once writes recover, localStorage is updated again.
    writeNewChatDraft(keyA, 'Recovered draft')
    expect(readNewChatDraft(keyA)).toBe('Recovered draft')
    expect(JSON.parse(localStorage.getItem('switchboard.newChatDrafts')!)[keyA]).toBe('Recovered draft')
  })

  it('falls back to in-memory storage when localStorage throws for both reads and writes', () => {
    const getSpy = vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => { throw new Error('blocked') })
    const setSpy = vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => { throw new Error('blocked') })
    try {
      const key = creationKey(deviceID, projectA)
      writeNewChatDraft(key, 'Private mode draft')
      expect(readNewChatDraft(key)).toBe('Private mode draft')
      writeNewChatDraft(key, '')
      expect(readNewChatDraft(key)).toBe('')
    } finally {
      getSpy.mockRestore()
      setSpy.mockRestore()
    }
  })

  it('clears persisted new-chat drafts on sign-out', async () => {
    const keyA = creationKey(deviceID, projectA)
    writeNewChatDraft(keyA, 'Sensitive draft')
    expect(localStorage.getItem('switchboard.newChatDrafts')).not.toBeNull()

    const signOutMock = vi.fn().mockResolvedValue({ error: null })
    const fakeChannel = {
      on: () => fakeChannel,
      subscribe: () => fakeChannel,
      presenceState: () => ({}),
    }
    const fakeClient = {
      auth: { signOut: signOutMock },
      from: () => ({ select: () => ({ eq: () => Promise.resolve({ data: [], error: null }) }) }),
      channel: () => fakeChannel,
      removeChannel: () => Promise.resolve('ok'),
    } as unknown as SupabaseClient

    location.hash = '#/settings'
    await act(async () => {
      root.render(
        <Workspace
          client={fakeClient}
          owner={owner}
          lang="en"
          theme={theme}
          onToggleLanguage={() => {}}
        />,
      )
    })

    const signOutButton = [...container.querySelectorAll<HTMLButtonElement>('button')]
      .find((button) => button.textContent?.includes('Sign out'))
    expect(signOutButton).toBeDefined()
    await act(async () => {
      signOutButton!.click()
    })

    expect(signOutMock).toHaveBeenCalledWith({ scope: 'local' })
    expect(localStorage.getItem('switchboard.newChatDrafts')).toBeNull()
    expect(readNewChatDraft(keyA)).toBe('')
  })

  it('ignores a late voice append from a previous project in the active form UI while saving it to the previous project', async () => {
    const submitted: RemoteCommand[] = []
    const engine = makeEngine(submitted)
    let capturedAppend: ((words: string) => void) | null = null
    Object.assign(engine, {
      toggleVoice: async (_deviceID: string, _chatID: string, append: (words: string) => void) => {
        capturedAppend = append
      },
    })
    await synchronize(engine)
    ;(engine as unknown as { state: { macs: Map<string, null> } }).state.macs = new Map([[deviceID.toLowerCase(), null]])
    await renderShell(engine)

    await clickNewChatIn('Alpha')
    await typeText('Alpha base')
    const voiceBtn = container.querySelector<HTMLButtonElement>('button.voice-button')
    expect(voiceBtn).not.toBeNull()
    await act(async () => { voiceBtn!.click() })
    expect(capturedAppend).not.toBeNull()

    // Switch to Beta via in-form picker after Beta already has its own draft.
    writeNewChatDraft(creationKey(deviceID, projectB), 'Beta draft')
    const picker = () => container.querySelector<HTMLButtonElement>('.project-picker')!
    await act(async () => picker().click())
    await act(async () => {
      [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')]
        .find((item) => item.textContent === 'Beta')!.click()
    })
    expect(field().value).toBe('Beta draft')

    // Late dictation callback for Alpha must update Alpha's draft without overwriting Beta's visible textarea.
    await act(async () => { capturedAppend!('late words') })
    expect(field().value).toBe('Beta draft')
    expect(readNewChatDraft(creationKey(deviceID, projectA))).toBe('Alpha base late words')
    expect(readNewChatDraft(creationKey(deviceID, projectB))).toBe('Beta draft')
  })
})

describe('a role the agent refuses', () => {
  let root: Root
  let container: HTMLElement
  const models = [{ id: 'gemini', name: 'Gemini', agent: 'antigravity' }, { id: 'opus', name: 'Opus', agent: 'claude' }]
  const render = async (model: string, language: 'ru' | 'en') => {
    setLanguage(language)
    clearDrafts()
    const engine = new PreviewEngine()
    const project = {
      id: projectA, name: 'Alpha', canUseWeb: true, models, newChatModels: models,
      settings: { options: { model, role: 'reader' }, projectAccess: 'standard', projectRole: 'reader', canEdit: true, roles: [{ id: 'reader', name: 'Reader' }] },
      roleRefusals: { antigravity: { reader: ['fileWrites', 'shell'] } },
    } as unknown as RemoteProject
    writeNewChatDraft(creationKey(deviceID, projectA), 'Hello')
    const device = { ...engine.getState().devices[0]!, id: deviceID }
    await act(async () => root.render(
      <NewChatForm engine={engine} state={engine.getState()} device={device} projects={[project]} project={project} onSelectProject={() => {}} onOpen={() => {}} onCancel={() => {}} />,
    ))
    return engine
  }
  const alert = () => container.querySelector('.composer-note.bad')?.textContent
  const submit = () => container.querySelector<HTMLButtonElement>('button[type="submit"]')!

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en'); clearDrafts() })

  it.each([
    ['ru', 'Antigravity не работает с ролью «Reader»: роли нужны запись файлов, команды. Выбери другую роль, например «Разработчик».'],
    ['en', 'Antigravity does not run with the Reader role: the role needs file writes, shell. Choose another role, for example Developer.'],
  ] as const)('is named before sending (%s)', async (language, notice) => {
    const engine = await render('gemini', language)
    expect(alert()).toBe(notice)
    expect(submit().disabled).toBe(true)
    const perform = vi.spyOn(engine, 'perform')
    await act(async () => { container.querySelector('form')!.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true })) })
    expect(perform).not.toHaveBeenCalled()
  })

  it('does not stop an agent that takes the role', async () => {
    await render('opus', 'en')
    expect(alert()).toBeUndefined()
    expect(submit().disabled).toBe(false)
  })

  it('applies the chosen model immediately when saving it as default', async () => {
    const engine = await render('opus', 'en')
    const perform = vi.spyOn(engine, 'perform')
    const trigger = () => container.querySelector<HTMLButtonElement>('.composer-model-trigger')!
    expect(trigger().textContent).toContain('Opus')
    await act(async () => { trigger().click() })
    const tabs = [...document.querySelectorAll<HTMLButtonElement>('.provider-segment')]
    await act(async () => { tabs.find((tab) => tab.textContent?.includes('Antigravity'))!.click() })
    const rows = [...document.querySelectorAll<HTMLButtonElement>('.default-model-row')]
    await act(async () => { rows[1]!.click() })
    expect(perform).toHaveBeenCalledTimes(1)
    expect(trigger().textContent).toContain('Gemini')
  })
})
