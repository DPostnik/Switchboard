// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import DOMPurify from 'dompurify'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s, sourcesTitle } from '../i18n/strings'
import { mergeTranscript } from '../protocol/messages'
import { commands } from '../protocol/commands'
import type { RemoteChat, RemoteCommand, RemoteDevice } from '../protocol/types'
import { Engine, creationListingMs } from '../sync/engine'
import { ChatView } from './ChatView'
import { clearMarkdownCache, imageRefHash } from './markdown'
import { pendingCreations } from './selectors'
import type { ThemeController } from './theme'
import { WorkspaceShell } from './Workspace'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const archived = '44444444-4444-4444-8444-444444444444'

const chat = (id: string, text: string, chatSearch = false): RemoteChat =>
  ({ id, project, title: id, running: false, chatSearch, messages: [{ id: id + '-a', role: 'assistant', text }], approvals: [] })
/** An engine that reads `chats()` and keeps submitted commands in `stored`. */
const testEngine = (chats: () => RemoteChat[], stored: Map<string, RemoteCommand>) => {
  const engine = new Engine({} as SupabaseClient, owner)
  Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
  Object.assign(engine.api, {
    checkRealtimeSchema: async () => {},
    devices: async (): Promise<RemoteDevice[]> => [{ id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, projects: [{ id: project, name: 'p' }], chats: chats() } }],
    webChats: async () => ({}),
    commands: async () => [...stored.values()],
    command: async (id: string) => stored.get(id) ?? null,
    submit: async (command: RemoteCommand) => { stored.set(command.id, command) },
  })
  return engine
}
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
    engine = testEngine(() => chats, stored)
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

  it.each(['', 'mobile:', 'web:'])('opens listed and restores archived %s chats from a normal chat', async (prefix) => {
    const listed = prefix + 'AAAAAAAA-4444-4444-8444-444444444444'
    const target = prefix + archived
    const text = (id: string) => `[Link](switchboard-chat:${encodeURIComponent(id)}) switchboard-chat:${id}. \`switchboard-chat:${id}\``
    chats = [chat('search', found, true), chat('other', text(listed.toLowerCase())), chat('missing', text(target)), chat(listed, 'Listed')]
    await refresh('other')
    const buttons = [...container.querySelectorAll<HTMLButtonElement>('button[data-restore]')]
    expect(buttons).toHaveLength(3)
    for (const link of buttons) await act(async () => link.click())
    expect(onOpen.mock.calls).toEqual([[listed], [listed], [listed]])
    expect(stored.size).toBe(0)
    onOpen.mockReset()

    await render('missing')
    const archivedButtons = [...container.querySelectorAll<HTMLButtonElement>('button[data-restore]')]
    expect(archivedButtons).toHaveLength(3)
    await act(async () => archivedButtons[0]!.click())
    // A second click does not repeat the command.
    await act(async () => archivedButtons[0]!.click())
    expect([...stored.values()].map((command) => [command.kind, command.chat])).toEqual([['restore', target]])
    expect(container.querySelector('.transcript-note[role="status"]')?.textContent).toContain(s('openingChat'))
    for (const link of container.querySelectorAll<HTMLButtonElement>('button[data-restore]')) {
      expect(link.disabled).toBe(true)
      expect(link.getAttribute('aria-busy')).toBe('true')
      expect(link.title).toBe(s('opening'))
    }
    settle('submitted')
    await refresh('missing')
    expect(onOpen).not.toHaveBeenCalled()
    chats = [...chats, chat(target, 'Old answer')]
    await refresh('missing')
    expect(onOpen.mock.calls).toEqual([[target]])
    await refresh('missing')
    expect(onOpen).toHaveBeenCalledTimes(1)
  })

  it('says so when the Mac refuses a link of a normal chat', async () => {
    chats = [chat('other', found)]
    await refresh('other')
    await press()
    settle('rejected')
    await refresh('other')
    expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('chatLinkUnavailable'))
    expect(button()).toBeNull()
    expect(container.querySelector(`[title="${s('chatLinkUnavailable')}"]`)).not.toBeNull()
  })

  it('shows a clear status when restoring an unavailable link in a normal chat is uncertain', async () => {
    const target = 'web:' + archived
    chats = [chat('other', `See [Old chat](switchboard-chat:${target})`)]
    await refresh('other')
    await press()
    expect([...stored.values()].map((command) => [command.kind, command.chat])).toEqual([['restore', target]])
    settle('uncertain')
    await refresh('other')
    expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('restoreFailed'))
    expect(button().disabled).toBe(false)
    expect(button().title).toBe(s('restoreFailed'))
    chats = [...chats, chat(target, 'Later')]
    await refresh('other')
    expect(onOpen).not.toHaveBeenCalled()
  })

  it('restores an archived chat reference from a user message', async () => {
    const target = 'web:' + archived
    chats = [{ id: 'other', project, title: 'other', running: false, messages: [{ id: 'u1', role: 'user', text: `Open switchboard-chat:${target}` }], approvals: [] }]
    await refresh('other')
    await press()
    expect([...stored.values()].map((command) => [command.kind, command.chat])).toEqual([['restore', target]])
    expect(button().disabled).toBe(true)
    expect(button().getAttribute('aria-busy')).toBe('true')
  })

  it('shows a chat that is still being restored as opening, not as missing', async () => {
    await render(archived)
    expect(container.textContent).toContain(s('chatMissing'))
    await act(async () => { await engine.perform((value) => commands.restore({ owner: value, device: deviceID, project }, archived)) })
    await refresh(archived)
    for (const status of ['pending', 'claimed', 'submitted']) {
      settle(status)
      await refresh(archived)
      expect(container.querySelector('.working-row')?.textContent).toBe(s('openingChat'))
      expect(container.textContent).not.toContain(s('chatMissing'))
    }
    settle('rejected')
    await refresh(archived)
    expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('chatLinkUnavailable'))
    list()
    await refresh(archived)
    expect(container.textContent).toContain('Old answer')
  })

  it.each(['mobile:', 'web:'])('restores an archived %s chat from inline code in an archive-search answer', async (prefix) => {
    chats = [chat('search', `\`switchboard-chat:${prefix}${archived}\``, true)]
    await refresh()
    await press()
    expect([...stored.values()].map((command) => [command.kind, command.chat])).toEqual([['restore', prefix + archived]])
    expect(button().textContent).toBe(s('opening'))
  })
})

describe('a chat created from this page', () => {
  let stored: Map<string, RemoteCommand>, chats: RemoteChat[], engine: Engine, root: Root, container: HTMLElement
  let creation: RemoteCommand

  const sync = () => act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
  const render = () => act(async () =>
    root.render(<ChatView engine={engine} device={engine.getState().devices[0]} chatID={creation.chat} onOpen={() => {}} />))
  const refresh = async (status?: string) => {
    if (status) stored.set(creation.id, { ...creation, status })
    await sync()
    await render()
  }
  const starting = () => container.textContent!.includes(s('chatStarting'))
  const inSidebar = () => pendingCreations(engine.getState(), engine.getState().devices[0]).length

  beforeEach(async () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    vi.useFakeTimers()
    localStorage.clear()
    setLanguage('en')
    stored = new Map()
    chats = []
    engine = testEngine(() => chats, stored)
    // The engine reads by itself here.
    delete (engine as unknown as { requestUpdates?: unknown }).requestUpdates
    engine.api.changes = async () => {
      const [device] = await engine.api.devices()
      return { device: { ...device, snapshot: { ...device.snapshot, chats: [] } }, chats, order: chats.map((value) => value.id) }
    }
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
    await sync()
    await act(async () => { creation = (await engine.perform((id) => commands.create({ owner: id, device: deviceID, project }, 'Build it', { model: 'm' })))! })
    await render()
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); engine.stop(); vi.useRealTimers() })

  it('stops waiting as soon as a chat that was listed leaves the list', async () => {
    expect([starting(), inSidebar()]).toEqual([true, 1])
    chats = [chat(creation.chat, 'Done')]
    await refresh('submitted')
    expect(container.textContent).toContain('Done')
    chats = []
    await refresh()
    expect([starting(), inSidebar()]).toEqual([false, 0])
    expect(container.textContent).toContain(s('chatNoLongerListed'))
  })

  it('stops waiting for a created chat that this page never saw listed', async () => {
    await refresh('submitted')
    expect([starting(), inSidebar()]).toEqual([true, 1])
    await act(() => vi.advanceTimersByTimeAsync(creationListingMs + 100))
    expect([starting(), inSidebar()]).toEqual([false, 0])
    expect(container.textContent).toContain(s('chatNoLongerListed'))
    expect(engine.getState().outgoing).toEqual([])

    chats = [chat(creation.chat, 'Late answer')]
    await refresh()
    expect(container.textContent).toContain('Late answer')
  })

  it('shows the reply when the broadcasts about the chat were lost', async () => {
    stored.set(creation.id, { ...creation, status: 'submitted' })
    chats = [chat(creation.chat, 'Already answered')]
    await act(() => vi.advanceTimersByTimeAsync(creationListingMs + 100))
    await render()
    expect(container.textContent).toContain('Already answered')
    expect([starting(), inSidebar()]).toEqual([false, 0])
  })

  it('keeps waiting while the Mac has not run the command', async () => {
    await refresh('claimed')
    await act(() => vi.advanceTimersByTimeAsync(creationListingMs * 10))
    expect([starting(), inSidebar()]).toEqual([true, 1])
  })

  it('shows an unknown outcome instead of waiting', async () => {
    await refresh('uncertain')
    expect(starting()).toBe(false)
    expect(container.textContent).toContain(s('statusUncertain'))
  })
})

describe('messages from the coordinator', () => {
  let stored: Map<string, RemoteCommand>, chats: RemoteChat[], engine: Engine, root: Root, container: HTMLElement

  const refresh = () => act(async () => {
    await (engine as unknown as { synchronize(): Promise<void> }).synchronize()
    root.render(<ChatView engine={engine} device={engine.getState().devices[0]} chatID="c" onOpen={() => {}} />)
  })
  const message = (id: string) => container.querySelector(`[data-message-id="${id}"]`)!
  const queueRow = (index: number) => container.querySelectorAll('.queue-row')[index]
  const copied = async (id: string) => {
    const write = vi.spyOn(navigator.clipboard, 'writeText').mockResolvedValue()
    await act(async () => message(id).querySelector<HTMLButtonElement>('.message-tools button')!.click())
    const text = write.mock.calls[0][0]
    write.mockRestore()
    return text
  }

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    chats = [{
      ...chat('c', 'Done'), queue: [{ id: 'q1', text: 'Next', origin: 'coordinator' }, { id: 'q2', text: 'Mine' }], queueCount: 2,
      messages: [{ id: 'sent', role: 'user', text: 'Go', origin: 'coordinator' }, { id: 'own', role: 'user', text: 'Go' },
        { id: 'answer', role: 'assistant', text: 'Done', origin: 'coordinator' }],
    }]
    stored = new Map()
    engine = testEngine(() => chats, stored)
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  it.each([['en', 'Coordinator', 'You'], ['ru', 'Координатор', 'Ты']] as const)('names the coordinator in the transcript, queue and copies (%s)', async (language, name, you) => {
    setLanguage(language)
    await refresh()
    expect(message('sent').querySelector('.message-origin')?.textContent).toBe(name)
    expect(message('sent').querySelector('h3')?.textContent).toBe(name)
    expect(message('sent').querySelector('.bubble')?.textContent).toBe('Go')
    expect(message('own').querySelector('h3')?.textContent).toBe(you)
    for (const id of ['own', 'answer']) expect(message(id).querySelector('.message-origin')).toBeNull()

    expect(queueRow(0).querySelector('.tag')?.textContent).toBe(name)
    expect(queueRow(0).querySelector('.queue-text')?.textContent).toBe('Next')
    expect(queueRow(1).querySelector('.tag')).toBeNull()

    expect(await copied('sent')).toBe(`${name}: Go`)
    expect(await copied('own')).toBe('Go')
    expect(await copied('answer')).toBe('Done')
  })

  it('shows the badge when only the origin of a shown message changes', async () => {
    const [current] = chats
    chats = [{ ...current, messages: current.messages.map((row) => ({ ...row, origin: null })) }]
    await refresh()
    expect(container.querySelector('.message-origin')).toBeNull()
    chats = [current]
    await refresh()
    expect(message('sent').querySelector('.message-origin')).not.toBeNull()
  })

  it('keeps the origin when the full transcript and the snapshot are merged', () => {
    const row = { id: 'm', seq: 1, role: 'user', text: 'Go' }
    const sent = { id: 'm', role: 'user', text: 'Go', origin: 'coordinator' as const }
    const merged = [
      mergeTranscript(null, [sent]),
      mergeTranscript([{ ...row, origin: 'coordinator' }], []),
      mergeTranscript([{ ...row, origin: null }], [sent]),
      // The longer live text wins, whichever side knows the origin.
      mergeTranscript([{ ...row, origin: 'coordinator' }], [{ id: 'm', role: 'user', text: 'Go on' }]),
      mergeTranscript([row], [{ ...sent, text: 'Go on' }]),
    ]
    expect(merged.map(([message]) => [message.text, message.origin])).toEqual(
      [['Go', 'coordinator'], ['Go', 'coordinator'], ['Go', 'coordinator'], ['Go on', 'coordinator'], ['Go on', 'coordinator']])
    expect(mergeTranscript([row], [])[0]).not.toHaveProperty('origin')
  })

  it.each(['en', 'ru'] as const)('shows the Coordinator auto-reply badge without a Don\'t answer for me button (%s)', async (lang) => {
    setLanguage(lang)
    chats = [{
      id: 'c', project, title: 'c', running: false, approvals: [], disableIdleTakeover: false,
      messages: [
        { id: 'auto', role: 'user', text: 'Choose option 1: JSON config', origin: 'coordinatorAutoReply' },
        { id: 'own', role: 'user', text: 'Manual reply' },
      ],
    }]
    await refresh()
    const autoBadge = message('auto').querySelector('.message-origin')
    expect(autoBadge?.textContent).toBe(s('coordinatorAutoReply'))
    expect(message('auto').querySelector('h3')?.textContent).toBe(s('coordinatorAutoReply'))
    expect(message('own').querySelector('.message-origin')).toBeNull()

    // The opt-out is a Mac setting; the web shows its result only.
    expect(container.textContent).not.toMatch(/Don't answer for me|Не отвечать за меня/)
    expect(container.querySelector('.toolbar [aria-pressed]')).toBeNull()
  })
})

describe('a queue that does not move', () => {
  let stored: Map<string, RemoteCommand>, current: RemoteChat, engine: Engine, root: Root, container: HTMLElement
  const refresh = async () => {
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await act(async () => root.render(<ChatView engine={engine} device={engine.getState().devices[0]} chatID="c" onOpen={() => {}} />))
  }
  const labels = () => [...container.querySelectorAll('.queue-wait-actions button')].map((item) => item.textContent)
  const press = (label: string) => act(async () => [...container.querySelectorAll('button')].find((item) => item.textContent === label)!.click())
  const waiting = (reason: string | null, fields: Partial<RemoteChat> = {}): RemoteChat =>
    ({ ...chat('c', 'Done'), queue: [{ id: 'q', text: 'Next' }], queueCount: 1, queueWaitReasonCode: reason, ...fields })

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    stored = new Map()
    engine = testEngine(() => [current], stored)
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  const hints: [string, string, string, boolean][] = [
    ['codingWorkerHoldsChat', 'кодер закончит', 'coding worker finishes', false],
    ['chatUnavailable', 'нет доступной сессии', 'no available agent session', false],
    ['isChangingChat', 'пока чат архивируется', 'while the chat is being archived', false],
    ['chatNotAcceptingMessages', 'из архива', 'from the archive', false],
    ['queuePaused', 'Повтори отправку', 'Retry the queue', true],
    ['missingProject', 'Проекта этого сообщения', 'project of this message', false],
    ['agentConnecting', 'Агент подключается', 'agent is connecting', false],
    ['agentOffline', 'Агент не подключён', 'agent is not connected', true],
    ['authRequired', 'Войди в аккаунт', 'Sign in to the agent', true],
    ['queueWaiting', 'ещё не отправлено', 'has not been sent yet', true],
    ['restoringSession', 'возвращается из Google Drive', 'being restored from Google Drive', false],
    ['futureReason', 'Очередь ждёт', 'queue is waiting', false],
  ]
  it.each(hints)('explains %s in both languages', async (reason, ru, en, retry) => {
    current = waiting(reason)
    for (const [language, text, actions] of [['ru', ru, ['Повторить', 'Отменить очередь']], ['en', en, ['Retry', 'Clear queue']]] as const) {
      setLanguage(language)
      await refresh()
      expect(container.querySelector('.queue-wait-hint')?.textContent).toContain(text)
      expect(labels()).toEqual(retry ? actions : actions.slice(1))
    }
  })

  it('explains a missing worktree once, in the card that replaces the composer', async () => {
    current = waiting('worktreeMissing')
    for (const [language, text] of [['ru', 'Рабочая папка этого чата'], ['en', "This chat's working folder"]] as const) {
      setLanguage(language)
      await refresh()
      expect(container.querySelector('.worktree-missing-hint')?.textContent).toContain(text)
      expect(container.querySelector('.queue-wait')).toBeNull()
      expect(container.querySelector('.composer')).toBeNull()
    }
  })

  it('shows no hint for a moving queue and one for a paused queue without a code', async () => {
    current = waiting(null)
    await refresh()
    expect(container.querySelector('.queue-wait')).toBeNull()
    current = waiting(null, { queuePaused: true })
    await refresh()
    expect(container.querySelector('.queue-wait-hint')?.textContent).toBe(s('queueWaitPaused'))
    current = waiting('queueWaiting', { queue: [{ id: 'q', text: 'Next', claimed: true }] })
    await refresh()
    expect(labels()).toEqual(['Retry'])
  })

  it.each([['Retry', 'retry_queue', 'queue-retry:c'], ['Clear queue', 'clear_queue', 'queue-clear:c']])('sends %s once and shows its status', async (label, action, column) => {
    current = waiting('agentOffline')
    await refresh()
    await press(label)
    await press(label)
    expect([...stored.values()].map((command) => [command.kind, command.chat, JSON.parse(command.text)])).toEqual([['control', column, { action, chat: 'c' }]])
    expect(container.querySelector('.queue-wait .status-line')?.textContent).toBe(`${label}: ${s('statusPending')}`)
    for (const [id, command] of stored) stored.set(id, { ...command, status: 'rejected' })
    await refresh()
    expect(container.querySelector('.queue-wait .status-line')?.textContent).toBe(`${label}: ${s('statusRejected')}`)
    expect([...container.querySelectorAll<HTMLButtonElement>('.queue-wait-actions button')].some((item) => item.disabled)).toBe(false)
  })

  it('moves a refused message into the recovery card and offers no way to send it again', async () => {
    current = { ...chat('c', 'Done'), canQueue: true }
    await refresh()
    await act(async () => { await engine.perform((id) => commands.send({ owner: id, device: deviceID, project }, 'c', 'Refused text')) })
    for (const [id, command] of stored) stored.set(id, { ...command, status: 'rejected' })
    await refresh()
    const texts = () => [...container.querySelectorAll('button')].map((item) => item.textContent)
    expect(texts()).toContain(s('sendAgain'))
    current = { ...current, canQueue: false, queueWaitReasonCode: 'worktreeMissing', worktreeMissing: true, worktreeMissingText: 'Refused text' }
    await refresh()
    expect(container.querySelector('textarea')!.value).toBe('Refused text')
    expect(texts()).not.toContain(s('sendAgain'))
    expect(texts()).not.toContain(s('returnToComposer'))
    expect(stored.size).toBe(1)
  })
})

describe('clean chat and explicit project of a new chat', () => {
  let root: Root, container: HTMLElement
  const matchMedia = window.matchMedia

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); location.hash = ''; window.matchMedia = matchMedia })

  const synchronize = (engine: Engine) => act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())

  it('shows activity, elapsed and last-activity timestamps, progress timestamp, and one menu in the phone toolbar', async () => {
    const since = new Date(Date.now() - 510_000).toISOString()
    const running: RemoteChat = { ...chat('c', 'Done'), running: true, runningSince: since, activity: 'npm test', disableIdleTakeover: false,
      progress: { turnID: 't', current: 'Checking', done: [], startedAt: since, updatedAt: since } as unknown as RemoteChat['progress'] }
    const engine = testEngine(() => [running], new Map())
    await synchronize(engine)
    const render = () => act(async () => root.render(<ChatView engine={engine} device={engine.getState().devices[0]} chatID="c" onOpen={() => {}} />))
    await render()
    expect(container.querySelector('.working-text')!.textContent).toBe('npm test')
    expect(container.querySelector('.working-elapsed')!.textContent).toMatch(/8m 3\ds/)
    expect(container.querySelector('.working-activity-time')!.classList.contains('attention')).toBe(true)
    expect(container.querySelector('.working-activity-time')!.textContent).toContain('quiet')
    expect(container.querySelector('.turn-progress-headline')!.textContent).toBe('Checking')
    expect(container.querySelector('.turn-progress-time')?.getAttribute('datetime')).toBe(since)

    act(() => root.unmount())
    window.matchMedia = ((query: string) => ({ matches: query === '(max-width: 640px)', addEventListener() {}, removeEventListener() {} })) as unknown as typeof window.matchMedia
    root = createRoot(container)
    await render()
    const tools = container.querySelectorAll<HTMLButtonElement>('.toolbar-trailing button')
    expect([...tools].map((item) => item.getAttribute('aria-label'))).toEqual([s('chatActions')])
    await act(async () => tools[0]!.click())
    const menu = document.querySelector('[role="menu"]')!.textContent
    expect(menu).toContain(s('copyChatID'))
    expect(menu).not.toContain('Copy chat reference')
    expect(menu).toContain(s('keepFromAutoArchive'))
    expect(menu).not.toContain("Don't answer for me")
  })

  it.each(['en', 'ru'] as const)('shows message timestamps, reply duration, stalled indicator, and progress history timestamps (%s)', async (lang) => {
    setLanguage(lang)
    const now = Date.now()
    const userAt = new Date(now - 180_000).toISOString()
    const stageAt = new Date(now - 150_000).toISOString()
    const replyAt = new Date(now - 120_000).toISOString()
    const runStart = new Date(now - 95_000).toISOString()
    const stalledAt = new Date(now - 65_000).toISOString()
    const runningChat: RemoteChat = {
      id: 'c', project, title: 'Chat', running: true, turn: 't2', approvals: [],
      runningSince: runStart, lastActivityAt: stalledAt, stalledSince: stalledAt, activity: 'Bash · swift test',
      messages: [
        { id: 'u1', role: 'user', text: 'Check tests', at: userAt },
        { id: 'a0', role: 'assistant', text: 'Running unit tests…', at: stageAt },
        { id: 'a1', role: 'assistant', text: 'All green', at: replyAt, duration: 60 },
      ],
      progress: {
        turnID: 't2', current: 'Running tests', done: ['Built'], startedAt: runStart, updatedAt: stalledAt,
        history: [
          { id: 'h1', current: 'Compiling', done: [], elapsedSeconds: 15, generatedAt: runStart },
          { id: 'h2', current: 'Running tests', done: ['Built'], elapsedSeconds: 30, generatedAt: stalledAt },
        ],
      },
    }
    const engine = testEngine(() => [runningChat], new Map())
    await synchronize(engine)
    await act(async () => root.render(<ChatView engine={engine} device={engine.getState().devices[0]} chatID="c" onOpen={() => {}} />))

    const userMsg = container.querySelector('[data-message-id="u1"]')!
    expect(userMsg.querySelector('.message-time')?.getAttribute('datetime')).toBe(userAt)
    expect(userMsg.querySelector('.message-duration')).toBeNull()

    const stageMsg = container.querySelector('[data-message-id="a0"]')!
    expect(stageMsg.querySelector('.message-time')?.getAttribute('datetime')).toBe(stageAt)
    expect(stageMsg.querySelector('.message-duration')).toBeNull()

    const replyMsg = container.querySelector('[data-message-id="a1"]')!
    expect(replyMsg.querySelector('.message-time')?.getAttribute('datetime')).toBe(replyAt)
    expect(replyMsg.querySelector('.message-duration')?.textContent).toBe(lang === 'ru' ? 'Работал 1 мин 0 с' : 'Worked for 1m 0s')

    const working = container.querySelector('.working-row')!
    expect(working.classList.contains('stalled')).toBe(true)
    expect(working.querySelector('.working-activity-time.stalled')?.textContent).toContain(lang === 'ru' ? 'Нет активности с' : 'No activity since')

    await act(async () => container.querySelector<HTMLButtonElement>('.turn-progress-toggle')!.click())
    expect(container.querySelector('.turn-progress-updated')?.textContent).toContain(lang === 'ru' ? 'Обновлено в' : 'Updated at')
    const historyTimes = [...container.querySelectorAll('.turn-progress-history-time')].map((el) => el.getAttribute('datetime'))
    expect(historyTimes).toEqual([stalledAt, runStart])
  })

  it('preserves message timestamps and reply durations when merging web transcript with snapshot', () => {
    const oldAt = '2026-12-29T12:30:00.000Z'
    const at = '2026-12-29T12:34:00.000Z'
    const merged = mergeTranscript(
      [
        { id: 'm0', seq: 0, role: 'user', text: 'Earlier message outside snapshot', at: oldAt },
        { id: 'm1', seq: 1, role: 'assistant', text: 'Full text from web table' },
      ],
      [{ id: 'm1', role: 'assistant', text: 'Full text', truncated: true, at, duration: 42 }],
    )
    expect(merged[0]).toMatchObject({ id: 'm0', text: 'Earlier message outside snapshot', full: true, at: oldAt })
    expect(merged[1]).toMatchObject({ id: 'm1', text: 'Full text from web table', full: true, at, duration: 42 })
  })

  it('changes the project inside the new chat form and keeps the typed text', async () => {
    const other = '55555555-5555-4555-8555-555555555555'
    const engine = testEngine(() => [], new Map())
    const devices = await engine.api.devices()
    const models = [{ id: 'm', name: 'M' }]
    devices[0]!.snapshot.projects = [project, other].map((id, index) =>
      ({ id, name: ['super-wiki', 'switchboard'][index]!, canUseWeb: true, newChatModels: models, models })) as RemoteDevice['snapshot']['projects']
    Object.assign(engine.api, { devices: async () => devices })
    await synchronize(engine)
    location.hash = '#/new'
    const theme: ThemeController = { preference: 'swiss-zinc', resolved: 'swiss-zinc', isDark: false, setPreference: () => {} }
    await act(async () => root.render(<WorkspaceShell engine={engine} lang="en" theme={theme} onToggleLanguage={() => {}} onSignOut={() => {}} />))
    const picker = () => container.querySelector<HTMLButtonElement>('.project-picker')!
    expect(picker().textContent).toBe('super-wiki')
    expect(container.querySelector('.new-chat-empty')!.textContent).toBe(s('newChatHeadline') + 'super-wiki')
    expect(container.querySelectorAll('.new-chat-empty button')).toHaveLength(1)
    const field = () => container.querySelector<HTMLTextAreaElement>('textarea.composer-input')!
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field(), 'Fix it')
      field().dispatchEvent(new Event('input', { bubbles: true }))
    })
    await act(async () => picker().click())
    await act(async () => [...document.querySelectorAll<HTMLButtonElement>('[role="menuitemradio"]')].find((item) => item.textContent === 'switchboard')!.click())
    expect(picker().textContent).toBe('switchboard')
    expect(field().value).toBe('Fix it')
    expect(localStorage.getItem('switchboard.project')).toBe(other)
  })
})

describe('agent plan checklist', () => {
  let root: Root, container: HTMLElement, engine: Engine, chats: RemoteChat[]

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    engine = testEngine(() => chats, new Map())
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  const planned = (id: string, steps: [string, string][], extra: Partial<RemoteChat> = {}): RemoteChat =>
    ({ ...chat(id, 'Working'), plan: { turnID: 't', steps: steps.map(([title, status]) => ({ title, status })) }, ...extra })
  const show = async (value: RemoteChat) => {
    chats = [value]
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await act(async () => root.render(<ChatView engine={engine} device={{ ...engine.getState().devices[0], snapshot: { ...engine.getState().devices[0].snapshot, chats } }} chatID={value.id} onOpen={() => {}} />))
  }
  const card = () => container.querySelector('.agent-plan')
  const toggle = () => card()!.querySelector('button')!
  const rows = () => [...card()!.querySelectorAll('li')].map((row) => [row.querySelector('[role="img"]')!.getAttribute('aria-label'), row.textContent])

  it('shows every step status and the explanation in both languages', async () => {
    const value = planned('plan-all', [['A', 'completed'], ['B', 'in_progress'], ['C', 'pending'], ['D', 'skipped'], ['E', 'failed'], ['F', 'from-the-future']])
    value.plan!.explanation = 'Small steps'
    await show(value)
    expect(toggle().textContent).toBe('Plan · 1 of 6')
    expect(card()!.querySelector('.agent-plan-explanation')!.textContent).toBe('Small steps')
    expect(rows()).toEqual([['done', 'A'], ['in progress', 'B'], ['to do', 'C'], ['skipped', 'D'], ['failed', 'E'], ['to do', 'F']])
    setLanguage('ru')
    await show(value)
    expect(toggle().textContent).toBe('План · 1 из 6')
    expect(rows().map(([label]) => label)).toEqual(['выполнено', 'в работе', 'впереди', 'пропущено', 'ошибка', 'впереди'])
  })

  it('follows live steps, stays after the turn and collapses when nothing is left', async () => {
    await show(planned('plan-live', [['A', 'in_progress'], ['B', 'pending']], { running: true }))
    expect(rows()).toEqual([['in progress', 'A'], ['to do', 'B']])
    await show(planned('plan-live', [['A', 'completed'], ['B', 'in_progress']], { running: true }))
    expect(rows()).toEqual([['done', 'A'], ['in progress', 'B']])
    await show(planned('plan-live', [['A', 'completed'], ['B', 'in_progress']]))
    expect(toggle().getAttribute('aria-expanded')).toBe('true')
    await show(planned('plan-live', [['A', 'completed'], ['B', 'skipped']]))
    expect(toggle().getAttribute('aria-expanded')).toBe('false')
    expect(toggle().textContent).toBe('Plan · 1 of 2')
    await show(planned('plan-live', []))
    expect(card()).toBeNull()
  })

  it('previews the active step when collapsed and keeps the choice of each chat', async () => {
    const one = planned('plan-one', [['A', 'completed'], ['B', 'in_progress']])
    await show(one)
    await act(async () => toggle().click())
    expect(toggle().getAttribute('aria-expanded')).toBe('false')
    expect(toggle().title).toBe('Expand plan')
    expect(card()!.querySelector('.agent-plan-active')!.textContent).toBe('B')
    expect(rows()).toEqual([])
    await show(planned('plan-two', [['C', 'pending']]))
    expect(toggle().getAttribute('aria-expanded')).toBe('true')
    await show(chat('plan-none', 'No plan'))
    expect(card()).toBeNull()
    await show(one)
    expect(toggle().getAttribute('aria-expanded')).toBe('false')
    await act(async () => toggle().click())
    expect(rows()).toHaveLength(2)
  })

  it('leaves the steps to the progress card only when the host sends no plan', async () => {
    const steps = [{ title: 'A', status: 'completed' }, { title: 'B', status: 'failed' }]
    const progress = { turnID: 't', current: 'Checking', done: [], steps }
    const value = planned('plan-progress', [['A', 'completed'], ['B', 'failed']], { running: true, progress })
    await show(value)
    await act(async () => container.querySelector<HTMLButtonElement>('.turn-progress .turn-progress-toggle')!.click())
    expect(container.querySelectorAll('.turn-progress-step')).toHaveLength(0)
    expect(container.querySelector('.turn-progress .turn-progress-badge')).toBeNull()
    expect(rows()).toHaveLength(2)
    await show({ ...value, plan: undefined })
    expect(card()).toBeNull()
    expect(container.querySelector('.turn-progress .turn-progress-badge')!.textContent).toBe('1/2')
    expect([...container.querySelectorAll('.turn-progress-step')].map((step) => step.className)).toEqual(['turn-progress-step completed', 'turn-progress-step failed'])
  })
})

describe('inline local markdown images and gallery parity', () => {
  it('renders inline local markdown images and opens the gallery lightbox across message and chat', async () => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    const urls = { n: 0 }
    const createSpy = vi.spyOn(URL, 'createObjectURL').mockImplementation(() => `blob:test-${urls.n++}`)
    const revokeSpy = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {})
    try {
      const p1 = '/Users/me/proj/docs/01-overview.png'
      const p2 = 'file:///Users/me/proj/docs/02-sidebar.png'
      const multiChat: RemoteChat = {
        id: 'mockups',
        project,
        title: 'Mockups',
        running: false,
        approvals: [],
        messages: [
          {
            id: 'm1',
            role: 'assistant',
            text: `Here are the mockups:\n\n![Overview](${p1})\n\nSee also [Sidebar](${p2}).`,
            images: [
              { id: 'img-1', name: '01-overview.png', mimeType: 'image/png', data: btoa('png1'), refs: [imageRefHash(p1)] },
              { id: 'img-2', name: '02-sidebar.png', mimeType: 'image/png', data: btoa('png2'), refs: [imageRefHash(p2)] },
            ],
          },
        ],
      }
      const singlePairChat: RemoteChat = {
        id: 'pair',
        project,
        title: 'Pair',
        running: false,
        approvals: [],
        messages: [
          { id: 's1', role: 'assistant', text: 'First', images: [{ id: 'a1', name: 'first.png', mimeType: 'image/png', data: btoa('a1') }] },
          { id: 's2', role: 'assistant', text: 'Second', images: [{ id: 'a2', name: 'second.png', mimeType: 'image/png', data: btoa('a2') }] },
        ],
      }
      const localStored = new Map<string, RemoteCommand>()
      const longChat: RemoteChat = {
        ...singlePairChat,
        id: 'long',
        messages: Array.from({ length: 20 }, (_, i) => ({
          id: `l${i + 1}`, role: 'assistant', text: `Screen ${i + 1}`,
          images: [{ id: `l${i + 1}`, name: `screen-${i + 1}.png`, mimeType: 'image/png', data: btoa(`screen ${i + 1}`) }],
        })),
      }
      const localChats = [multiChat, singlePairChat, longChat]
      const localEngine = testEngine(() => localChats, localStored)
      await act(() => (localEngine as unknown as { synchronize(): Promise<void> }).synchronize())
      const host = document.createElement('div')
      document.body.appendChild(host)
      const localRoot = createRoot(host)
      try {
        await act(async () => {
          localRoot.render(<ChatView engine={localEngine} device={localEngine.getState().devices[0]} chatID="mockups" onOpen={() => {}} />)
        })
        // Inline image is hydrated inside .markdown and not duplicated in footer gallery.
        const inlineImg = host.querySelector<HTMLImageElement>('.markdown img.md-inline-img')
        expect(inlineImg).not.toBeNull()
        expect(inlineImg!.getAttribute('src')).toMatch(/^blob:test-/)
        expect(host.querySelector('.message-image img')?.getAttribute('alt')).toBe('02-sidebar.png')

        // Clicking inline image opens gallery lightbox at 1 / 2.
        await act(async () => { host.querySelector<HTMLButtonElement>('button.md-image-button')!.click() })
        expect(document.querySelector('.lightbox-count')?.textContent).toBe('1 / 2')
        await act(async () => { window.dispatchEvent(new KeyboardEvent('keydown', { code: 'ArrowRight', key: 'ArrowRight', cancelable: true })) })
        expect(document.querySelector('.lightbox-count')?.textContent).toBe('2 / 2')
        await act(async () => { window.dispatchEvent(new KeyboardEvent('keydown', { code: 'Escape', key: 'Escape', cancelable: true })) })
        expect(document.querySelector('.lightbox')).toBeNull()

        // Clicking the image file link opens the lightbox directly at 2 / 2.
        await act(async () => { host.querySelector<HTMLButtonElement>('button.md-image-link')!.click() })
        expect(document.querySelector('.lightbox-count')?.textContent).toBe('2 / 2')
        await act(async () => { window.dispatchEvent(new KeyboardEvent('keydown', { code: 'Escape', key: 'Escape', cancelable: true })) })

        // Single-image messages step through all images in the chat (macOS parity).
        await act(async () => {
          localRoot.render(<ChatView engine={localEngine} device={localEngine.getState().devices[0]} chatID="pair" onOpen={() => {}} />)
        })
        const frames = host.querySelectorAll<HTMLButtonElement>('.message-image-frame')
        expect(frames).toHaveLength(2)
        await act(async () => { frames[0].click() })
        expect(document.querySelector('.lightbox-count')?.textContent).toBe('1 / 2')
        await act(async () => { window.dispatchEvent(new KeyboardEvent('keydown', { code: 'ArrowRight', key: 'ArrowRight', cancelable: true })) })
        expect(document.querySelector('.lightbox-count')?.textContent).toBe('2 / 2')

        // A chat with more images than one message may hold still opens the clicked one.
        await act(async () => {
          localRoot.render(<ChatView engine={localEngine} device={localEngine.getState().devices[0]} chatID="long" onOpen={() => {}} />)
        })
        await act(async () => { host.querySelector<HTMLButtonElement>('[data-message-id="l19"] .message-image-frame')!.click() })
        expect(document.querySelector('.lightbox-title')?.textContent).toBe('screen-19.png')
        expect(document.querySelector('.lightbox-count')?.textContent).toBe('19 / 20')
      } finally {
        act(() => localRoot.unmount())
        host.remove()
      }
    } finally {
      createSpy.mockRestore()
      revokeSpy.mockRestore()
    }
  })
})

describe('answer formatting actions', () => {
  const text = [
    '# Plan', '```sh\n$ ls\nfile\n```', '## Data', '```\n+---+----+\n| a | b  |\n+---+----+\n| x | 10 |\n+---+----+\n```',
    '> first\n>\n> second', '# Links', '[One](https://www.one.example/a), https://two.example and https://three.example.',
  ].join('\n\n')
  let root: Root, host: HTMLElement
  const written: string[] = []

  const open = async (running: boolean) => {
    const engine = testEngine(() => [{ ...chat('format', text), running }], new Map())
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await act(async () => root.render(<ChatView engine={engine} device={engine.getState().devices[0]} chatID="format" onOpen={() => {}} />))
  }
  const press = (selector: string) => act(async () => host.querySelector<HTMLButtonElement>(selector)!.click())

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    written.length = 0
    // happy-dom makes DOMPurify drop the outermost tag of every block, and the actions need these wrappers.
    vi.spyOn(DOMPurify, 'sanitize').mockImplementation(((html: string) => html) as never)
    vi.spyOn(navigator.clipboard, 'writeText').mockImplementation(async (value) => { written.push(value) })
    clearMarkdownCache()
    host = document.createElement('div')
    document.body.appendChild(host)
    root = createRoot(host)
  })
  afterEach(() => {
    act(() => root.unmount())
    host.remove()
    vi.restoreAllMocks()
    clearMarkdownCache()
    setLanguage('en')
  })

  it('copies a section, commands, a table and a quote', async () => {
    setLanguage('en')
    await open(false)
    await press('h2 [data-copy-section]')
    await press('[data-copy="commands"]')
    await press('[data-copy-table="md"]')
    await press('[data-copy-table="tsv"]')
    await press('[data-copy-quote]')
    expect(written).toEqual([
      text.slice(text.indexOf('## Data'), text.indexOf('# Links')).trim(), 'ls',
      '| a | b |\n| --- | --- |\n| x | 10 |', 'a\tb\nx\t10', 'first\n\nsecond',
    ])
  })

  it('switches a drawn table to its text and opens it unwrapped', async () => {
    setLanguage('en')
    await open(false)
    const block = host.querySelector<HTMLElement>('.drawn-table-block')!
    await press('.drawn-table-view [data-toggle-drawn]')
    expect(block.dataset.view).toBe('code')
    await press('[data-open-unwrapped]')
    expect(document.querySelector('.lightbox pre')!.textContent).toContain('| x | 10 |')
    // The viewer takes focus, and Tab goes through its buttons and the text in both directions without leaving it.
    const viewer = document.querySelector<HTMLElement>('.lightbox')!
    expect(document.activeElement).toBe(viewer)
    const stops = [...viewer.querySelectorAll<HTMLElement>('button'), viewer.querySelector<HTMLElement>('pre')!]
    const tab = (shiftKey: boolean) => act(async () => { window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', shiftKey, cancelable: true })) })
    for (const stop of [...stops, stops[0]]) {
      await tab(false)
      expect(document.activeElement).toBe(stop)
    }
    await tab(true)
    expect(document.activeElement).toBe(stops.at(-1))
    await act(async () => { window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })) })
    expect(document.querySelector('.lightbox')).toBeNull()
    await press('[data-open-unwrapped]')
    await act(async () => { document.querySelector<HTMLElement>('.diagram-lightbox-body')!.click() })
    expect(document.querySelector('.lightbox')).toBeNull()
    await press('.drawn-code-view [data-toggle-drawn]')
    expect(block.dataset.view).toBe('table')
  })

  it.each(['ru', 'en'] as const)('lists sources of a finished answer, collapsed (%s)', async (lang) => {
    setLanguage(lang)
    await open(true)
    expect(host.querySelector('.message-sources')).toBeNull()
    await open(false)
    const toggle = host.querySelector<HTMLButtonElement>('.message-sources-toggle')!
    expect(toggle.textContent).toBe('▸ ' + sourcesTitle(3))
    expect(host.querySelector('.message-sources a')).toBeNull()
    await press('.message-sources-toggle')
    expect([...host.querySelectorAll('.message-sources li')].map((item) => item.textContent)).toEqual(['one.example — One', 'two.example', 'three.example'])
    expect(host.querySelector('.message-sources a')!.getAttribute('rel')).toBe('noopener noreferrer nofollow')
  })
})

describe('the chat menu', () => {
  let stored: Map<string, RemoteCommand>, chats: RemoteChat[], engine: Engine, root: Root, container: HTMLElement
  const refresh = async () => {
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await act(async () => root.render(<ChatView engine={engine} device={engine.getState().devices[0]} chatID="c" onOpen={() => {}} />))
  }
  const row = (label: string) => [...document.querySelectorAll<HTMLButtonElement>('[role="menu"] button')].find((item) => item.textContent?.includes(label))
  const open = () => act(async () => container.querySelector<HTMLButtonElement>(`.toolbar [aria-label="${s('chatActions')}"]`)!.click())
  const show = async (fields: Partial<RemoteChat>) => {
    chats = [{ ...chat('c', 'Done'), keepActive: false, pinned: false, canArchive: true, canDelete: true, ...fields }]
    await refresh()
    await open()
  }
  const controls = () => [...stored.values()].filter((item) => item.kind === 'control').map((item) => [item.chat, JSON.parse(item.text)])

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    stored = new Map()
    engine = testEngine(() => chats, stored)
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  it('archives any idle chat, and tells why a busy one stays', async () => {
    await show({ canArchive: false, archiveBlockReason: 'A background task runs' })
    expect(row(s('archiveChat'))!.disabled).toBe(true)
    expect(row(s('archiveChat'))!.textContent).toContain('A background task runs')
    act(() => root.unmount())
    root = createRoot(container)
    await show({})
    await act(async () => row(s('archiveChat'))!.click())
    expect(controls()).toEqual([['archive-chat:c', { action: 'archive_chat', chat: 'c' }]])
    expect(document.querySelector('[role="menu"]')).toBeNull()
  })

  it.each([
    [{ running: true }, true], [{ canArchive: false, canDelete: false }, true], [{ canArchive: null, canDelete: null }, false],
  ] as const)('locks archive and delete for %o: %s', async (fields, locked) => {
    await show(fields)
    expect([row(s('archiveChat'))!.disabled, row(s('deleteChat'))!.disabled]).toEqual([locked, locked])
  })

  it.each([
    ['reply', true, true], ['failed', true, true], ['coordinatorPaused', true, true], ['important', true, false], ['approval', false, false],
  ])('settles a chat that waits with %s', async (reason, resolves, dismisses) => {
    await show({ state: { section: 'waiting', reason } })
    expect([Boolean(row(s('markResolved'))), Boolean(row(s('markNotRelevant')))]).toEqual([resolves, dismisses])
    if (!resolves) return
    await act(async () => row(s(dismisses ? 'markNotRelevant' : 'markResolved'))!.click())
    expect(controls()).toEqual([['chat-waiting:c', { action: 'dismiss_chat_waiting', chat: 'c', resolved: !dismisses }]])
  })

  it('has no settling actions for a chat that does not wait', async () => {
    await show({ state: { section: 'done', reason: 'reply' } })
    expect(row(s('markResolved'))).toBeUndefined()
    expect(row(s('markNotRelevant'))).toBeUndefined()
  })

  it.each(['en', 'ru'] as const)('deletes only after a confirmation, and once (%s)', async (lang) => {
    setLanguage(lang)
    const sheet = () => document.querySelector('.modal-sheet')
    const button = (label: string) => [...sheet()!.querySelectorAll<HTMLButtonElement>('button')].find((item) => item.textContent === label)
    await show({})
    await act(async () => row(s('deleteChat'))!.click())
    expect(sheet()!.textContent).toContain(s('deleteChatText'))
    await act(async () => button(s('cancel'))!.click())
    expect(sheet()).toBeNull()
    expect(stored.size).toBe(0)

    await open()
    await act(async () => row(s('deleteChat'))!.click())
    await act(async () => button(s('deleteChatConfirm'))!.click())
    expect(controls()).toEqual([['delete-chat:c', { action: 'delete_chat', chat: 'c', confirmed: true }]])
    expect(button(s('deletingChat'))!.disabled).toBe(true)

    for (const [id, command] of stored) stored.set(id, { ...command, status: 'uncertain' })
    await refresh()
    expect(sheet()!.textContent).toContain(s('deleteChatUncertain'))
    expect(button(s('deleteChatConfirm'))).toBeUndefined()
    expect(stored.size).toBe(1)
  })
})

describe('refusals, stops and limits of a chat', () => {
  let stored: Map<string, RemoteCommand>, engine: Engine, root: Root, container: HTMLElement
  const show = async (value: Partial<RemoteChat>) => {
    engine = testEngine(() => [{ ...chat('c', 'Hello'), ...value }], stored)
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    await act(async () => root.render(<ChatView key={JSON.stringify(value)} engine={engine} device={engine.getState().devices[0]} chatID="c" onOpen={() => {}} />))
  }
  const button = (label: string) => [...container.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label)
  const press = (label: string) => act(async () => button(label)!.click())
  const sent = () => [...stored.values()].map((command) => [command.chat, JSON.parse(command.text)])

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    stored = new Map()
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('keeps the refusal role from the snapshot and shows it as a notice without Copy', async () => {
    const refusal = { id: 'r', role: 'refusal', text: 'I cannot help with **that**.' }
    expect(mergeTranscript([{ ...refusal, seq: 1, role: 'assistant' }], [refusal])[0]!.role).toBe('refusal')
    await show({ messages: [{ id: 'u', role: 'user', text: 'Do it' }, refusal] })
    const card = container.querySelector('[data-message-id="r"]')!
    expect(card.querySelector('[role="note"]')?.textContent).toBe(s('refusalTitle') + refusal.text)
    expect(card.querySelector('button')).toBeNull()
  })

  it('stops a cross-review that the Mac can stop, also while the author does not run', async () => {
    const stage = (kind: string, status: string) => ({ kind, status })
    const review = {
      id: 'x', task: '', totalRounds: 1, currentRound: 1, status: 'running', defaultReviewerModel: 'm', defaultReviewerModelTitle: 'M', defaultReviewerEffort: 'high', startedAt: '', updatedAt: '',
      resumable: false, canStop: true, rounds: [{ number: 1, draft: stage('draft', 'completed'), review: stage('review', 'in_progress'), feedback: stage('feedback', 'pending') }],
    } as unknown as RemoteChat['crossReview']
    await show({ crossReview: review })
    expect(button(s('crossReviewDismiss'))).toBeUndefined()
    await press(s('crossReviewStop'))
    expect(sent()).toEqual([['cross-review-stop:c', { action: 'stop_cross_review', chat: 'c' }]])
    await show({ crossReview: { ...review!, canStop: null } })
    expect(button(s('crossReviewStop'))).toBeUndefined()
    expect(button(s('crossReviewDismiss'))).toBeDefined()
  })

  it('retries a stuck turn once', async () => {
    const stuck = { running: true, turn: 't', stalledSince: new Date().toISOString() }
    await show(stuck)
    expect(button(s('retryStuckTurn'))).toBeUndefined()
    await show({ ...stuck, canRetryStuckTurn: true })
    await press(s('retryStuckTurn'))
    expect(sent()).toEqual([['retry-stuck-turn:c', { action: 'retry_stuck_turn', chat: 'c', digest: 't' }]])
    for (const [id, command] of stored) stored.set(id, { ...command, status: 'submitted' })
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    expect((button(s('retryStuckTurn')) as HTMLButtonElement).disabled).toBe(true)
  })

  it('offers, cancels and hides the continuation after a limit', async () => {
    await show({ limitResume: { canArm: false } })
    expect(container.querySelector('.limit-resume')?.textContent).toContain(s('limitReached'))
    expect(button(s('limitContinue'))).toBeUndefined()
    await show({ limitResume: { resetsAt: '2027-01-01T10:00:00Z', canArm: true } })
    await press(s('limitContinue'))
    await show({ limitResume: { continueAt: '2027-01-01T10:01:00Z', canArm: false } })
    await press(s('cancel'))
    await show({ limitResume: { resetsAt: null, canArm: false } })
    await act(async () => container.querySelector<HTMLButtonElement>('.limit-resume .icon-button')!.click())
    expect(sent().map(([column, control]) => [column, (control as { input: string }).input])).toEqual([['limit-resume:c', 'arm'], ['limit-resume:c', 'cancel'], ['limit-resume:c', 'dismiss']])
    await show({ running: true, limitResume: { canArm: true } })
    expect(container.querySelector('.limit-resume')).toBeNull()
  })

  it('restores a cold session above the composer and shows only a refusal of the command', async () => {
    const restore = () => button(s('coldSessionRestore')) as HTMLButtonElement
    await show({ coldSession: { state: 'cold' } })
    expect(container.querySelector('.composer-area')).not.toBeNull()
    await press(s('coldSessionRestore'))
    expect(sent()).toEqual([['cold-restore:c', { action: 'restore_cold_session', chat: 'c' }]])
    expect(restore().disabled).toBe(true)
    for (const [id, command] of stored) stored.set(id, { ...command, status: 'rejected' })
    await act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())
    expect(restore().disabled).toBe(false)
    expect(container.querySelector('.cold-session .status-line.bad')).not.toBeNull()
  })

  it('stops a running chat that has no turn', async () => {
    await show({ running: true, turn: null })
    await press(s('stopResponse'))
    expect([...stored.values()].map((command) => [command.kind, command.chat, command.turn ?? null])).toEqual([['stop', 'c', null]])
  })

  it('shows a one-click Continue button on a stopped chat and hides it when busy or superseded', async () => {
    await show({ stopped: false })
    expect(container.querySelector('.stopped-chat')).toBeNull()
    await show({ stopped: true })
    expect(container.querySelector('.stopped-chat')?.textContent).toContain(s('responseStopped'))
    await press(s('continueStopped'))
    expect([...stored.values()].map((command) => [command.kind, command.chat, command.text])).toEqual([['send', 'c', s('continueStoppedPrompt')]])
    await show({ stopped: true, running: true })
    expect(container.querySelector('.stopped-chat')).toBeNull()
    await show({ stopped: true, limitResume: { canArm: true } })
    expect(container.querySelector('.stopped-chat')).toBeNull()
    await show({ stopped: true, readOnly: true })
    expect(container.querySelector('.stopped-chat')).toBeNull()
    await show({ stopped: true, queue: [{ id: 'q1', text: 'next' }] })
    expect(container.querySelector('.stopped-chat')).toBeNull()
  })
})
