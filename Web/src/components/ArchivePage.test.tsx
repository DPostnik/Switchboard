// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act, useSyncExternalStore } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteArchiveChat, RemoteChat, RemoteCommand, RemoteDevice } from '../protocol/types'
import { Engine } from '../sync/engine'
import { ArchivePage } from './ArchivePage'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const other = '44444444-4444-4444-8444-444444444444'

const row = (id: string, fields: Partial<RemoteArchiveChat> = {}): RemoteArchiveChat =>
  ({ id, project, title: 'Chat ' + id, updated: '2026-12-01T00:00:00Z', canSend: true, canDelete: true, ...fields })
const message = (id: string, role = 'assistant') => ({ id, role, text: 'Text ' + id })

describe('Archive page', () => {
  let stored: Map<string, RemoteCommand>, listed: RemoteChat[], engine: Engine, root: Root, container: HTMLElement, chatID: string | undefined
  const onOpen = vi.fn()
  const fetchList = vi.fn<Engine['fetchArchiveList']>()
  const fetchChat = vi.fn<Engine['fetchArchiveChat']>()

  function Page() {
    const state = useSyncExternalStore(engine.subscribe, engine.getState)
    return <ArchivePage engine={engine} state={state} device={state.devices[0]} chatID={chatID} onOpen={onOpen} onShow={(id) => { chatID = id; render() }} />
  }
  const render = () => root.render(<Page />)
  const show = async (id?: string) => { chatID = id; await act(async () => render()) }
  const setMac = (online: boolean) => {
    const internal = engine as unknown as { set(patch: object): void }
    internal.set({ macs: online ? new Map([[deviceID, null]]) : new Map() })
  }
  const synchronize = () => act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
  const settle = (status: string) => { for (const [id, command] of stored) stored.set(id, { ...command, status }) }
  const button = (label: string) => [...document.querySelectorAll<HTMLButtonElement>('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label)
  const press = (label: string) => act(async () => button(label)!.click())
  const titles = () => [...container.querySelectorAll('.archive-row-title')].map((item) => item.textContent)
  const texts = () => [...container.querySelectorAll('.message .markdown, .message .bubble')].map((item) => item.textContent?.trim())
  const type = (field: HTMLInputElement | HTMLTextAreaElement, value: string) => act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field) as object, 'value')!.set!.call(field, value)
    field.dispatchEvent(new Event('input', { bubbles: true }))
  })
  const send = async (text: string) => {
    await type(container.querySelector('textarea')!, text)
    await act(async () => container.querySelector('form')!.requestSubmit())
  }

  beforeEach(async () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    vi.clearAllMocks()
    stored = new Map()
    listed = []
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {}, fetchArchiveList: fetchList, fetchArchiveChat: fetchChat })
    Object.assign(engine.api, {
      checkRealtimeSchema: async () => {},
      devices: async (): Promise<RemoteDevice[]> => [{ id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project, other],
        snapshot: { version: 1, projects: [{ id: project, name: 'One' }, { id: other, name: 'Two' }], chats: listed } }],
      webChats: async () => ({}),
      commands: async () => [...stored.values()],
      command: async (id: string) => stored.get(id) ?? null,
      submit: async (command: RemoteCommand) => { stored.set(command.id, command) },
    })
    fetchList.mockResolvedValue({ chats: [row('a'), row('b', { project: other })], offset: 0, total: 2 })
    fetchChat.mockResolvedValue({ chat: row('a'), messages: [message('m3', 'user'), message('m4')], before: 'm3' })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
    await synchronize()
    setMac(true)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); vi.useRealTimers() })

  it('lists chats page by page and filters them by project', async () => {
    fetchList.mockResolvedValueOnce({ chats: [row('a')], offset: 0, total: 2, nextOffset: 1 })
    await show()
    expect(titles()).toEqual(['Chat a'])
    fetchList.mockResolvedValueOnce({ chats: [row('a'), row('b')], offset: 1, total: 2 })
    await press(s('archiveLoadMore'))
    expect(fetchList).toHaveBeenLastCalledWith(deviceID, { project: '', query: '', offset: 1 })
    expect(titles()).toEqual(['Chat a', 'Chat b'])
    expect(button(s('archiveLoadMore'))).toBeUndefined()

    fetchList.mockResolvedValueOnce({ chats: [row('b', { project: other })], offset: 0, total: 1 })
    await press(`${s('project')}: ${s('allProjects')}`)
    await act(async () => [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')].find((item) => item.textContent?.includes('Two'))!.click())
    expect(fetchList).toHaveBeenLastCalledWith(deviceID, { project: other, query: '', offset: 0 })
    expect(titles()).toEqual(['Chat b'])
  })

  it('searches the messages on the Mac after a pause and ignores an outdated answer', async () => {
    let answerOld!: (value: Awaited<ReturnType<Engine['fetchArchiveList']>>) => void
    fetchList.mockImplementationOnce(() => new Promise((resolve) => { answerOld = resolve }))
    await show()
    vi.useFakeTimers()
    const field = container.querySelector<HTMLInputElement>('.archive-search input')!
    fetchList.mockResolvedValueOnce({ chats: [row('hit', { snippet: 'the deploy key' })], offset: 0, total: 1 })
    await type(field, 'dep')
    await type(field, 'deploy ')
    expect(fetchList).toHaveBeenCalledTimes(1)
    await act(async () => { await vi.advanceTimersByTimeAsync(300) })
    expect(fetchList).toHaveBeenCalledTimes(2)
    expect(fetchList).toHaveBeenLastCalledWith(deviceID, { project: '', query: 'deploy', offset: 0 })
    expect(container.querySelector('.archive-row-snippet')!.textContent).toBe('the deploy key')
    await act(async () => answerOld({ chats: [row('old')], offset: 0, total: 1 }))
    expect(titles()).toEqual(['Chat hit'])
  })

  it('shows the empty, failed and offline states', async () => {
    fetchList.mockResolvedValueOnce({ chats: [], offset: 0, total: 0 })
    await show()
    expect(container.textContent).toContain(s('archiveEmptyTitle'))
    act(() => root.unmount())
    root = createRoot(container)
    fetchList.mockRejectedValueOnce(new Error('timeout'))
    await show()
    expect(container.textContent).toContain(s('archiveFailedTitle'))
    await press(s('tryAgain'))
    expect(titles()).toEqual(['Chat a', 'Chat b'])
    act(() => root.unmount())
    root = createRoot(container)
    fetchList.mockClear()
    setMac(false)
    await show()
    expect(container.textContent).toContain(s('archiveOfflineTitle'))
    expect(fetchList).not.toHaveBeenCalled()
  })

  it('reads a chat and its earlier messages without any command, then returns to the same list', async () => {
    await show()
    await act(async () => container.querySelector<HTMLButtonElement>('.archive-row')!.click())
    expect(fetchChat).toHaveBeenCalledWith(deviceID, 'a', null)
    expect(texts()).toEqual(['Text m3', 'Text m4'])
    fetchChat.mockResolvedValueOnce({ chat: row('a'), messages: [message('m1', 'user'), message('m2')] })
    await press(s('archiveLoadEarlier'))
    expect(fetchChat).toHaveBeenLastCalledWith(deviceID, 'a', 'm3')
    expect(texts()).toEqual(['Text m1', 'Text m2', 'Text m3', 'Text m4'])
    expect(button(s('archiveLoadEarlier'))).toBeUndefined()
    expect(stored.size).toBe(0)
    expect(onOpen).not.toHaveBeenCalled()

    fetchList.mockClear()
    await press(s('back'))
    expect(titles()).toEqual(['Chat a', 'Chat b'])
    expect(fetchList).not.toHaveBeenCalled()
  })

  it('restores the chat with a message and opens it once the Mac lists it', async () => {
    await show('a')
    await send('Continue')
    expect([...stored.values()].map((command) => [command.kind, command.chat, command.project, command.text])).toEqual([['send', 'a', project, 'Continue']])
    expect(container.textContent).toContain(s('archiveRestoring'))
    expect(onOpen).not.toHaveBeenCalled()
    settle('submitted')
    listed = [{ id: 'a', project, title: 'Chat a', running: true, messages: [], approvals: [] }]
    await synchronize()
    expect(onOpen.mock.calls).toEqual([['a']])
  })

  it('keeps a refused message on the page and takes none when the Mac cannot restore the chat', async () => {
    await show('a')
    await send('Continue')
    settle('rejected')
    await synchronize()
    expect(texts().at(-1)).toBe('Continue')
    expect(button(s('sendAgain'))).toBeDefined()
    expect(container.textContent).not.toContain(s('archiveRestoring'))
    expect(onOpen).not.toHaveBeenCalled()

    fetchChat.mockResolvedValueOnce({ chat: row('b', { canSend: false }), messages: [message('m')] })
    await show('b')
    expect(container.querySelector('textarea')!.disabled).toBe(true)
    expect(container.textContent).toContain(s('archiveCannotSend'))
  })

  it('deletes a chat only after a confirmation and takes it off the list', async () => {
    await show()
    await act(async () => container.querySelector<HTMLButtonElement>('.archive-row')!.click())
    await press(s('deleteChat'))
    expect(stored.size).toBe(0)
    await press(s('deleteChatConfirm'))
    expect([...stored.values()].map((command) => [command.chat, JSON.parse(command.text)])).toEqual([['delete-chat:a', { action: 'delete_chat', chat: 'a', confirmed: true }]])
    settle('submitted')
    await synchronize()
    expect(chatID).toBeUndefined()
    expect(titles()).toEqual(['Chat b'])
  })

  it.each(['en', 'ru'] as const)('says that a chat left the archive (%s)', async (lang) => {
    setLanguage(lang)
    fetchChat.mockResolvedValueOnce({ messages: [], notFound: true })
    await show('gone')
    expect(container.textContent).toContain(s('archiveChatMissing'))
    expect(container.querySelector('form')).toBeNull()
  })
})
