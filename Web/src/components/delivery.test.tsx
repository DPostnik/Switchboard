// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'
import { setLanguage } from '../i18n'
import { RemoteError } from '../protocol/api'
import { commands } from '../protocol/commands'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteMessage } from '../protocol/types'
import { Engine } from '../sync/engine'
import { ChatView } from './ChatView'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'

/** The engine with a cloud in memory: `stored` is the command table, whose primary key is the command ID. */
class Cloud {
  stored = new Map<string, RemoteCommand>()
  submit: (command: RemoteCommand) => Promise<void> = async (command) => { this.stored.set(command.id, command) }
  chat: RemoteChat = { id: 'chat-delivery', project, title: 'Chat', running: false, canQueue: true, messages: [{ id: 'a1', role: 'assistant', text: 'ready' }], approvals: [] }
  attempts: string[] = []

  engine(): Engine {
    const engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, { stopped: false, requestUpdates() {}, loadWeb() {}, watch() {} })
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
    expect(status()).toBe('Sent · the Mac is offline')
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

  it('keeps a refused message with its error and sends it again under the same ID', async () => {
    await open()
    const stored = cloud.submit
    cloud.submit = async () => { throw new RemoteError('notStored', 403) }
    await send('hello')
    expect(bubbles()).toEqual(['hello'])
    expect(status()).toContain('Not sent')
    cloud.submit = stored
    await press('Send again')
    expect(new Set(cloud.attempts).size).toBe(1)
    expect(cloud.stored.size).toBe(1)
    expect(bubbles()).toEqual(['hello'])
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
    expect(status()).toContain('Sent')
    expect(cloud.attempts).toHaveLength(1)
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

  it('leaves the errors of other commands where they were', async () => {
    await open()
    cloud.submit = async () => { throw new RemoteError('notStored', 403) }
    await act(async () => { await engine.perform((id) => commands.setPinned({ owner: id, device: deviceID, project }, 'chat-delivery', true)) })
    expect(engine.getState().outgoing).toEqual([])
    expect(Object.keys(engine.getState().chatErrors)).toHaveLength(1)
  })
})
