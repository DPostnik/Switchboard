// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { RemoteError } from '../protocol/api'
import { commands } from '../protocol/commands'
import { expandPastedTexts } from '../protocol/pastedText'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteMessage } from '../protocol/types'
import { Engine } from '../sync/engine'
import { ChatView } from './ChatView'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const approval = '44444444-4444-4444-8444-444444444444'

/** The engine with a cloud in memory: `stored` is the command table, whose primary key is the command ID. */
class Cloud {
  stored = new Map<string, RemoteCommand>()
  submit: (command: RemoteCommand) => Promise<void> = async (command) => { this.stored.set(command.id, command) }
  chat: RemoteChat = { id: 'chat-delivery', project, title: 'Chat', running: false, canQueue: true, messages: [{ id: 'a1', role: 'assistant', text: 'ready' }], approvals: [] }
  attempts: string[] = []
  watched: (string | null)[] = []

  engine(): Engine {
    const engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch: (_device: string | null, chat: string | null) => { this.watched.push(chat) } })
    Object.assign(engine.api, {
      checkRealtimeSchema: async () => {},
      devices: async (): Promise<RemoteDevice[]> => [{ id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project], snapshot: { version: 1, projects: [{ id: project, name: 'p' }], chats: [this.chat] } }],
      webChats: async () => ({}),
      commands: async () => [],
      command: async (id: string) => this.stored.get(id) ?? null,
      submit: (command: RemoteCommand) => { this.attempts.push(command.id); return this.submit(command) },
    })
    return engine
  }
  publish(messages: RemoteMessage[], status: string): void {
    this.chat = { ...this.chat, messages }
    for (const [id, command] of this.stored) this.stored.set(id, { ...command, status })
  }
}
const sync = (engine: Engine) => act(() => (engine as unknown as { synchronize(): Promise<void> }).synchronize())

describe('delivery of a message in the open chat', () => {
  let cloud: Cloud, root: Root, container: HTMLElement, engine: Engine
  const open = async () => {
    engine = cloud.engine()
    await sync(engine)
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
    const View = () => <ChatView engine={engine} device={engine.getState().devices[0]} chatID="chat-delivery" onOpen={() => {}} />
    await act(async () => root.render(<View />))
  }
  const refresh = async () => {
    await sync(engine)
    await act(async () => root.render(<ChatView engine={engine} device={engine.getState().devices[0]} chatID="chat-delivery" onOpen={() => {}} />))
  }
  const send = (text: string) => act(async () => {
    const field = container.querySelector('textarea')!
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field, text)
    field.dispatchEvent(new Event('input', { bubbles: true }))
    await Promise.resolve()
    container.querySelector<HTMLButtonElement>('button[aria-label="Send"]')!.click()
  })
  const press = (label: string) => act(async () => [...container.querySelectorAll('button')].find((button) => button.textContent === label)!.click())
  const bubbles = () => [...container.querySelectorAll('.bubble')].map((node) => node.textContent)
  const status = () => container.querySelector('.delivery')?.textContent ?? ''

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    localStorage.clear()
    setLanguage('en')
    cloud = new Cloud()
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  it('shows the message at once and until the transcript has it', async () => {
    await open()
    let finish = () => {}
    const stored = cloud.submit
    cloud.submit = (command) => new Promise((resolve) => { finish = () => { void stored(command); resolve() } })
    await send('hello')
    expect(bubbles()).toEqual(['hello'])
    expect(status()).toBe('Sending…')
    expect(container.querySelector('textarea')!.value).toBe('')
    await act(async () => finish())
    expect(status()).toBe('Waiting for the Mac')
    for (const value of ['claimed', 'submitted']) {
      cloud.publish(cloud.chat.messages, value)
      await refresh()
      expect(bubbles()).toEqual(['hello'])
    }
    cloud.publish([...cloud.chat.messages, { id: 'u1', role: 'user', text: 'hello' }], 'submitted')
    await refresh()
    expect(bubbles()).toEqual(['hello'])
    expect(status()).toBe('')
    expect(localStorage.getItem('switchboard.outgoing.' + owner)).toBeNull()
  })

  it('attaches a large paste without attachment support and sends it inside the text', async () => {
    await open()
    const paste = (text: string) => act(async () => {
      const event = new Event('paste', { bubbles: true, cancelable: true })
      Object.assign(event, { clipboardData: { types: ['text/plain'], files: [], items: [], getData: () => text } })
      container.querySelector('textarea')!.dispatchEvent(event)
      await vi.waitFor(() => expect(event.defaultPrevented).toBe(text.length > 1000))
    })
    const chips = () => [...container.querySelectorAll('.attachment-file-name')].map((node) => node.textContent)
    await paste('short')
    expect(chips()).toEqual([])
    const large = 'x'.repeat(20_000)
    await paste(large)
    await paste(large)
    expect(chips()).toEqual(['Text 1', 'Text 2'])
    await act(async () => container.querySelector<HTMLButtonElement>('button[aria-label="Remove text 2"]')!.click())
    expect(chips()).toEqual(['Text 1'])
    await vi.waitFor(async () => {
      await act(async () => {})
      expect(container.querySelector<HTMLButtonElement>('button[aria-label="Send"]')!.disabled).toBe(false)
    })
    await send('Look')
    expect(expandPastedTexts([...cloud.stored.values()][0].text)).toBe('Look\n\n' + large)
    expect(bubbles()[0]).toMatch(/^Look\s*\[Pasted text .*\.txt\]$/)
    expect(chips()).toEqual([])
  })

  it('waits for an absent Mac and is delivered once, however often the connection is checked', async () => {
    await open()
    const client = { realtime: { setAuth: async () => {}, disconnect: async () => 'ok' }, removeChannel: async () => 'ok', channel: () => {
      const channel = { on: () => channel, subscribe: () => channel }
      return channel
    } }
    Object.assign(engine.api, { client })
    Object.assign(engine, { channelState: 'subscribed' })
    await send('hello')
    expect(status()).toBe('Waiting for the Mac')
    for (let round = 0; round < 2; round += 1) {
      await act(() => engine.checkConnection(deviceID))
      expect(engine.getState().connection).toBe('connecting')
      await refresh()
      expect(status()).toBe('Waiting for the Mac')
      act(() => (engine as unknown as { finishCheck(): void }).finishCheck())
      Object.assign(engine, { channelState: 'disconnected' })
    }
    cloud.publish([...cloud.chat.messages], 'submitted')
    await refresh()
    expect(status()).toBe('Delivered to the agent')
    expect(bubbles()).toEqual(['hello'])
    expect(cloud.attempts).toHaveLength(1)
    expect(cloud.stored.size).toBe(1)
    act(() => engine.stop())
  })

  it('keeps a refused message with its error and sends it again under the same ID', async () => {
    await open()
    const stored = cloud.submit
    cloud.submit = async () => { throw new RemoteError('notStored', 403) }
    await send('hello')
    expect(bubbles()).toEqual(['hello'])
    expect(status()).toContain('Not sent')
    cloud.submit = stored
    expect(container.querySelector('textarea')!.value).toBe('hello')
    await press('Send again')
    expect(new Set(cloud.attempts).size).toBe(1)
    expect(cloud.stored.size).toBe(1)
    expect(bubbles()).toEqual(['hello'])
    expect(container.querySelector('textarea')!.value).toBe('')
  })

  it('returns an undelivered message to the message field', async () => {
    await open()
    cloud.submit = async () => { throw new RemoteError('notStored', 403) }
    await send('hello')
    await press('Move to the message field')
    expect(bubbles()).toEqual([])
    expect(container.querySelector('textarea')!.value).toBe('hello')
    await act(async () => engine.stop())
  })

  it('after a lost connection and a reload finds a stored message instead of sending it again', async () => {
    await open()
    cloud.submit = async (command) => { cloud.stored.set(command.id, command); throw new RemoteError('uncertain') }
    await send('hello')
    expect(status()).toContain('outcome is unknown')
    expect(container.textContent).not.toContain('Send again')
    act(() => root.unmount())
    container.remove()
    await open()
    expect(bubbles()).toEqual(['hello'])
    expect(status()).toBe('Waiting for the Mac')
    expect(cloud.attempts).toHaveLength(1)
    // The text was kept over the reload and goes once the cloud has the message.
    expect(container.querySelector('textarea')!.value).toBe('')
  })

  it('after a reload offers to send a message that never reached the queue', async () => {
    await open()
    const stored = cloud.submit
    cloud.submit = async () => { throw new RemoteError('uncertain') }
    await send('hello')
    act(() => root.unmount())
    container.remove()
    await open()
    expect(status()).toContain('Not sent')
    cloud.submit = stored
    await press('Send again')
    expect(cloud.stored.size).toBe(1)
    expect(new Set(cloud.attempts).size).toBe(1)
  })

  it('puts a second equal message into the Mac queue behind the first', async () => {
    await open()
    await send('hello')
    await send('hello')
    expect(bubbles()).toEqual(['hello', 'hello'])
    expect([...cloud.stored.values()].map((command) => command.kind)).toEqual(['send', 'queue'])
  })

  it('sends a message the Mac refused as a new command, once', async () => {
    await open()
    await send('hello')
    cloud.publish(cloud.chat.messages, 'rejected')
    await refresh()
    await press('Send again')
    expect(cloud.attempts).toHaveLength(2)
    expect(new Set(cloud.attempts).size).toBe(2)
    expect(bubbles()).toEqual(['hello'])
  })

  it('shows streamed text and the current action that the database does not have', async () => {
    cloud.chat = { ...cloud.chat, running: true, turn: 'turn-1', activity: 'Old action' }
    await open()
    Object.assign(engine, { watched: { device: deviceID, chat: 'chat-delivery' } })
    const receive = (packet: Record<string, string>) => act(async () => {
      (engine as unknown as { receiveLive(payload: unknown): void }).receiveLive({ device: deviceID, chat: 'chat-delivery', ...packet })
    })
    await receive({ kind: 'activity', turn: 'turn-1', text: 'npm test', tool: '' })
    await receive({ kind: 'text', message: 'a2', run: '1', at: '0', text: 'Streamed ' })
    await receive({ kind: 'text', message: 'a2', run: '1', at: '9', text: 'reply', done: '1' })
    expect(container.textContent).toContain('Streamed reply')
    expect(container.querySelector('.working-text')?.textContent).toBe('npm test')
    cloud.publish([...cloud.chat.messages, { id: 'a2', role: 'assistant', text: 'Streamed reply' }], 'submitted')
    await refresh()
    expect(container.textContent!.split('Streamed reply')).toHaveLength(2)
  })

  it('watches a chat only once the Mac publishes it', async () => {
    const published = cloud.chat
    cloud.chat = { ...published, id: 'another' }
    await open()
    expect(cloud.watched).toEqual([])
    cloud.chat = published
    await refresh()
    expect(cloud.watched).toEqual(['chat-delivery'])
  })

  it('shows a message whose resumed upload was refused once, under the resumed ID', async () => {
    await open()
    let row: { state: string; expires_at: string } | null = null
    const query = { select: () => query, eq: () => query, maybeSingle: async () => ({ data: row, error: null }), insert: async () => ({ error: null }) }
    let refuse = () => {}
    const listed = new Promise((resolve) => { refuse = () => resolve({ data: null, error: { status: 403 } }) })
    const storage = { from: () => ({ list: () => listed }) }
    Object.assign(engine.api, { client: { from: () => query, storage } })
    const file = new File([new Uint8Array(8)], 'meeting.m4a')
    const perform = engine.perform.bind(engine)
    engine.perform = (make) => perform(make, { file, progress: () => {} })
    const settled = () => act(() => vi.waitFor(() => expect(engine.getState().inFlight.size).toBe(0)))

    await send('hello')
    await act(() => vi.waitFor(() => expect(engine.getState().outgoing).toHaveLength(1)))
    expect(bubbles()).toEqual(['hello'])
    expect(container.querySelector('textarea')!.value).toBe('')
    refuse()
    await settled()
    expect(bubbles()).toEqual([])
    expect(container.querySelector('textarea')!.value).toBe('hello')
    const record = Object.keys(localStorage).find((key) => key.startsWith('switchboard.upload.'))!
    const { command: id } = JSON.parse(localStorage.getItem(record)!) as { command: string }

    row = { state: 'ready', expires_at: new Date(Date.now() + 60_000).toISOString() }
    cloud.submit = async () => { throw new RemoteError('notStored', 403) }
    await send('hello')
    await settled()
    expect(cloud.attempts).toEqual([id])
    expect(engine.getState().outgoing.map((item) => item.command.id)).toEqual([id])
    expect(bubbles()).toEqual(['hello'])
    expect(status()).toContain('Not sent')
    // The draft goes only after a confirmed send.
    expect(container.querySelector('textarea')!.value).toBe('hello')
  })

  it('offers a lost answer again only after the cloud proved it absent', async () => {
    cloud.chat = { ...cloud.chat, running: true, turn: 'turn-1', approvals: [{ id: approval, details: 'Run ls', canAllow: true }] }
    await open()
    const stored = cloud.submit
    cloud.submit = async () => { throw new RemoteError('uncertain') }
    await act(async () => { await engine.perform((id) => commands.allow({ owner: id, device: deviceID, project }, 'chat-delivery', approval, 'turn-1')) })
    const notice = () => container.querySelector('.banner.attention')?.textContent ?? ''
    expect(notice()).toContain(s('deliveryUnknown'))
    expect(notice()).not.toContain(s('sendAgain'))
    await refresh()
    expect(notice()).toContain(s('deliveryMissing'))
    expect(notice()).toContain(s('discard'))
    expect(cloud.attempts).toHaveLength(1)
    cloud.submit = stored
    await press(s('sendAgain'))
    expect(cloud.attempts).toHaveLength(2)
    expect(new Set(cloud.attempts).size).toBe(1)
    expect(notice()).toBe('')
  })

  it('finds every kind of lost command absent and lets the user discard it', async () => {
    await open()
    cloud.submit = async () => { throw new RemoteError('uncertain') }
    const base = { owner, device: deviceID, project }
    for (const make of [
      () => commands.deny(base, 'chat-delivery', approval, 'turn-1'),
      () => commands.dismissHandoff(base, 'chat-delivery', 'h1'),
      () => commands.create(base, 'New', { model: 'm', role: null }),
    ]) {
      const before = cloud.attempts.length
      await act(async () => { await engine.perform(make) })
      const [receipt] = engine.getState().receipts.commands
      expect(engine.getState().undelivered.size).toBe(0)
      await refresh()
      expect([...engine.getState().undelivered]).toEqual([receipt!.id])
      expect(cloud.attempts).toHaveLength(before + 1)
      act(() => engine.discard(receipt!))
      expect(engine.getState().receipts.commands).toEqual([])
    }
  })

  it('leaves the errors of other commands where they were', async () => {
    await open()
    cloud.submit = async () => { throw new RemoteError('notStored', 403) }
    await act(async () => { await engine.perform((id) => commands.setPinned({ owner: id, device: deviceID, project }, 'chat-delivery', true)) })
    expect(engine.getState().outgoing).toEqual([])
    expect(Object.keys(engine.getState().chatErrors)).toHaveLength(1)
  })

  const click = (element: Element | null | undefined) => act(async () => (element as HTMLButtonElement).click())
  const button = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label || item.getAttribute('aria-label') === label)
  const sent = () => [...cloud.stored.values()]

  it('collapses an approval into a pill, expands it and expands the next one by itself', async () => {
    const request = { id: approval, details: 'npm install\ncwd: ~/Web', canAllow: true, canAllowTurn: true, canAllowChat: true }
    cloud.chat = { ...cloud.chat, running: true, turn: 'turn-1', approvals: [request] }
    await open()
    expect([...container.querySelectorAll('.approval-row')].map((row) => [...row.querySelectorAll('button')].map((item) => item.textContent)))
      .toEqual([['Allow once', 'Decline'], ['Allow in chat', 'Allow for turn']])
    await press('Collapse')
    expect(container.querySelector('.approval-card')).toBeNull()
    expect(container.querySelector('.dock-pill.attention')!.textContent).toContain('npm install')
    expect(container.querySelector('.dock-pill.attention')!.textContent).not.toContain('cwd')
    await press('Expand')
    await press('Collapse')
    cloud.chat = { ...cloud.chat, approvals: [{ ...request, id: '55555555-5555-4555-8555-555555555555', details: 'rm file' }] }
    await refresh()
    expect(container.querySelector('.approval-card')!.textContent).toContain('rm file')
    expect(cloud.stored.size).toBe(0)
  })

  it('keeps a typed answer while its question is collapsed', async () => {
    cloud.chat = { ...cloud.chat, interactions: [{ id: 'q', kind: 'questions', message: '', canAnswer: true, canDecline: false,
      questions: [{ id: 'one', header: '', text: 'Which port?', options: [], allowsOther: true, required: true }] }] as unknown as RemoteChat['interactions'] }
    await open()
    const field = () => container.querySelector<HTMLTextAreaElement>('.action-card textarea')!
    await act(async () => {
      Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field(), '8080')
      field().dispatchEvent(new Event('input', { bubbles: true }))
    })
    await press('Collapse')
    expect(container.querySelector('.dock-pill.attention')!.textContent).toContain('Which port?')
    await press('Expand')
    expect(field().value).toBe('8080')
  })

  it('shows a handoff as a pill, edits it in a sheet and launches the edited version', async () => {
    cloud.chat = { ...cloud.chat, handoffs: [{ id: 'h1', targetProjectID: project, targetProjectName: 'p', title: 'Phase 2', prompt: 'Do it', createdAt: '' }] }
    await open()
    expect(container.querySelector('.handoff-card')!.textContent).toContain('Phase 2')
    expect(document.querySelector('.handoff-prompt')).toBeNull()
    await click(button(s('handoffConfigure')))
    const sheet = document.querySelector('.modal-sheet')!
    expect(sheet.contains(document.activeElement)).toBe(true)
    await act(async () => {
      const title = sheet.querySelector<HTMLInputElement>('.handoff-title-input')!
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')!.set!.call(title, 'Phase 3')
      title.dispatchEvent(new Event('input', { bubbles: true }))
    })
    await act(async () => { window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', cancelable: true })) })
    expect(document.querySelector('.modal-sheet')).toBeNull()
    expect(container.querySelector('.handoff-card')!.textContent).toContain('Phase 3')
    await click(button(s('handoffLaunch')))
    expect(sent()).toHaveLength(1)
    expect(sent()[0]!.text).toContain('"title":"Phase 3"')
  })

  it('hides and expands a handoff card without dismissing it, and keeps Dismiss separate', async () => {
    cloud.chat = { ...cloud.chat, handoffs: [{ id: 'h1', targetProjectID: project, targetProjectName: 'p', title: 'Phase 2', prompt: 'Do it', createdAt: '' }] }
    await open()
    expect(container.querySelector('.dock-pill.handoff-card')).not.toBeNull()
    expect(container.querySelector('.handoff-chip')).toBeNull()

    await click(button(s('handoffHide')))
    expect(container.querySelector('.handoff-chip')!.textContent).toContain('Phase 2')
    expect(container.querySelector('.dock-pill.handoff-card')).toBeNull()
    expect(sent()).toHaveLength(1)
    expect(sent()[0]!.kind).toBe('control')
    expect(JSON.parse(sent()[0]!.text)).toEqual({ action: 'set_handoff_hidden', chat: 'chat-delivery', proposalID: 'h1', hidden: true })

    await click(button(s('handoffShow')))
    expect(container.querySelector('.dock-pill.handoff-card')).not.toBeNull()
    expect(container.querySelector('.handoff-chip')).toBeNull()
    expect(sent()).toHaveLength(2)
    expect(JSON.parse(sent()[1]!.text)).toEqual({ action: 'set_handoff_hidden', chat: 'chat-delivery', proposalID: 'h1', hidden: false })

    // Remote hidden state from Mac collapses the card immediately.
    cloud.chat = { ...cloud.chat, handoffs: [{ id: 'h1', targetProjectID: project, targetProjectName: 'p', title: 'Phase 2', prompt: 'Do it', createdAt: '', hidden: true }] }
    await refresh()
    expect(container.querySelector('.handoff-chip')).not.toBeNull()

    // Expanding and clicking Dismiss sends dismissHandoff (queue), not set_handoff_hidden.
    await click(button(s('handoffShow')))
    await click(button(s('handoffDismiss')))
    expect(sent()[3]!.kind).toBe('queue')
    expect(sent()[3]!.text).toBe('handoff-dismiss:h1')
  })

  it('keeps a paused plan as a pill: Resume resumes, or opens the review when the plan needs approval', async () => {
    const plan = {
      id: '66666666-6666-4666-8666-666666666666', title: 'Redesign', sourceChatID: 'chat-delivery', completedCount: 1, totalSteps: 3,
      planImmutableDigest: 'a'.repeat(64), autoAdvanceEnabled: true, pausedReason: 'userPaused', pausedIsTransient: true,
      steps: [1, 2, 3].map((position) => ({ id: `77777777-7777-4777-8777-77777777777${position}`, position, title: `S${position}`, targetProjectID: project, targetProjectName: 'p', prompt: 'Do', status: position === 1 ? 'completed' : 'pending' })),
    }
    cloud.chat = { ...cloud.chat, handoffPlan: plan }
    await open()
    const pill = () => container.querySelector('.dock .handoff-plan')!
    expect(pill().textContent).toContain('Step 2/3')
    expect(document.querySelector('.modal-sheet')).toBeNull()
    await press(s('handoffPlanResume'))
    expect(sent()).toHaveLength(1)
    expect(sent()[0]!.text).toContain('"action":"resume"')

    cloud.chat = { ...cloud.chat, handoffPlan: { ...plan, pausedIsTransient: false, pausedRequiresReapproval: true } }
    cloud.publish(cloud.chat.messages, 'submitted')
    await refresh()
    await press(s('handoffPlanResume'))
    expect(document.querySelector('.modal-sheet .handoff-plan-review')).not.toBeNull()
    expect(sent()).toHaveLength(1)

    cloud.chat = { ...cloud.chat, handoffPlan: { ...plan, finished: true } }
    await refresh()
    expect(container.querySelector('.dock .handoff-plan')).toBeNull()
    expect(container.querySelector('.transcript .handoff-plan')).toBeNull()
    await act(async () => container.querySelector<HTMLButtonElement>(`.toolbar [aria-label="${s('endedPlan')}"]`)!.click())
    expect(document.querySelector('.modal-sheet .handoff-plan')).not.toBeNull()
  })
})
