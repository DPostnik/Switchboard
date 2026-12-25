// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteChat, RemoteCommand, RemoteDevice } from '../protocol/types'
import { Engine } from '../sync/engine'
import { ChatView } from './ChatView'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const archived = '44444444-4444-4444-8444-444444444444'

const chat = (id: string, text: string, chatSearch = false): RemoteChat =>
  ({ id, project, title: id, running: false, chatSearch, messages: [{ id: id + '-a', role: 'assistant', text }], approvals: [] })
const found = `[Old chat](switchboard-chat:${archived})`

describe('restoring a chat from an archive-search answer', () => {
  let stored: Map<string, RemoteCommand>, chats: RemoteChat[], engine: Engine, root: Root, container: HTMLElement
  const onOpen = vi.fn()

  const render = (chatID = 'search') => act(async () =>
    root.render(<ChatView engine={engine} device={engine.getState().devices[0]} chatID={chatID} onOpen={onOpen} />))
  const refresh = async (chatID?: string) => {
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await render(chatID)
  }
  const settle = (status: string) => { for (const [id, command] of stored) stored.set(id, { ...command, status }) }
  const button = () => container.querySelector<HTMLButtonElement>('button[data-restore]')!
  const press = () => act(async () => button().click())
  const list = () => { chats = [...chats, chat(archived, 'Old answer')] }

  beforeEach(async () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    onOpen.mockReset()
    stored = new Map()
    chats = [chat('search', found, true), chat('other', 'Something else')]
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
    Object.assign(engine.api, {
      checkRealtimeSchema: async () => {},
      devices: async (): Promise<RemoteDevice[]> => [{ id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
        snapshot: { version: 1, projects: [{ id: project, name: 'p' }], chats } }],
      webChats: async () => ({}),
      commands: async () => [...stored.values()],
      command: async (id: string) => stored.get(id) ?? null,
      submit: async (command: RemoteCommand) => { stored.set(command.id, command) },
    })
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
    await refresh()
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('opens the chat once, when the Mac lists it', async () => {
    await press()
    expect([...stored.values()].map((command) => [command.kind, command.chat])).toEqual([['restore', archived]])
    expect(button().textContent).toBe(s('opening'))
    settle('submitted')
    await refresh()
    expect(onOpen).not.toHaveBeenCalled()
    list()
    await refresh()
    expect(onOpen.mock.calls).toEqual([[archived]])
    await refresh()
    expect(onOpen).toHaveBeenCalledTimes(1)
  })

  it.each(['rejected', 'uncertain'])('does not open the chat later after a %s restore', async (status) => {
    await press()
    settle(status)
    await refresh()
    expect(button().textContent).toBe(s('restoreFailed'))
    list()
    await refresh()
    expect(onOpen).not.toHaveBeenCalled()
  })

  it('does not take the user back after they opened another chat', async () => {
    await press()
    await render('other')
    list()
    await refresh('other')
    await refresh()
    expect(onOpen).not.toHaveBeenCalled()
  })

  it.each(['', 'mobile:', 'web:'])('opens only listed %s chats from a normal chat and never restores', async (prefix) => {
    const listed = prefix + 'AAAAAAAA-4444-4444-8444-444444444444'
    const text = (id: string) => `[Link](switchboard-chat:${encodeURIComponent(id)}) switchboard-chat:${id}. \`switchboard-chat:${id}\``
    chats = [chat('search', found, true), chat('other', text(listed.toLowerCase())), chat('missing', text(prefix + archived)), chat(listed, 'Listed')]
    await refresh('other')
    const buttons = [...container.querySelectorAll<HTMLButtonElement>('button[data-restore]')]
    expect(buttons).toHaveLength(3)
    for (const link of buttons) await act(async () => link.click())
    expect(onOpen.mock.calls).toEqual([[listed], [listed], [listed]])
    onOpen.mockReset()

    await render('missing')
    expect(button()).toBeNull()
    expect(container.querySelectorAll(`[title="${s('chatLinkUnavailable')}"]`)).toHaveLength(3)
    // A button left from an earlier render still opens nothing.
    const stale = document.createElement('button')
    stale.dataset.restore = prefix + archived
    container.querySelector('.markdown')!.append(stale)
    await press()
    expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('chatLinkUnavailable'))
    expect(onOpen).not.toHaveBeenCalled()
    expect(stored.size).toBe(0)
  })

  it.each(['mobile:', 'web:'])('restores an archived %s chat from inline code in an archive-search answer', async (prefix) => {
    chats = [chat('search', `\`switchboard-chat:${prefix}${archived}\``, true)]
    await refresh()
    await press()
    expect([...stored.values()].map((command) => [command.kind, command.chat])).toEqual([['restore', prefix + archived]])
    expect(button().textContent).toBe(s('opening'))
  })
})
