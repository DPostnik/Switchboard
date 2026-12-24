import { describe, expect, it } from 'vitest'
import type { TranscriptMessage } from './messages'
import { advanceOutgoing, canRetry, deliveryPhase, matchOutgoing, parseOutgoing, retryCommand, serializeOutgoing, trackOutgoing, waitsInQueue, withOutgoing, type Outgoing } from './outgoing'
import { Receipts, chatKey } from './receipts'
import type { RemoteChat, RemoteCommand } from './types'

const device = '22222222-2222-4222-8222-222222222222'
let next = 0
const command = (text: string, fields: Partial<RemoteCommand> = {}): RemoteCommand => ({
  id: `aaaaaaaa-aaaa-4aaa-8aaa-${String(++next).padStart(12, '0')}`, owner: 'o', device, project: 'p', chat: 'c', kind: 'send', text, status: 'pending', ...fields,
})
const user = (id: string, text: string, truncated = false): TranscriptMessage => ({ id, role: 'user', text, truncated, full: true })
const reply = (id: string, text = 'answer'): TranscriptMessage => ({ id, role: 'assistant', text, truncated: false, full: true })
const chat = (fields: Partial<RemoteChat> = {}): RemoteChat => ({ id: 'c', project: 'p', title: 't', running: false, messages: [], approvals: [], canQueue: true, ...fields })
const quiet = { receipts: new Receipts(), undelivered: new Set<string>(), inFlight: new Set<string>() }
const texts = (list: readonly TranscriptMessage[]) => list.map((message) => message.text)
const show = (messages: TranscriptMessage[], list: readonly Outgoing[], value = chat()) => withOutgoing(messages, list, value, (item) => deliveryPhase(item, quiet))
const step = (list: readonly Outgoing[], messages: TranscriptMessage[], commands: RemoteCommand[], value = chat()) =>
  advanceOutgoing(list, commands, () => ({ chat: value, messages }))

describe('sent messages', () => {
  it('stays visible exactly once from send to the agent\'s own copy', () => {
    const history = [user('u1', 'hi'), reply('a1')]
    const sent = command('hi')
    let list: readonly Outgoing[] = trackOutgoing([], sent, history)
    const stages: [TranscriptMessage[], string, boolean][] = [
      [history, 'pending', false], [history, 'claimed', false], [history, 'submitted', false],
      [[...history, user('local-user:remote:' + sent.id, 'hi')], 'submitted', true],
      // The web table can hold both copies for a moment.
      [[...history, user('local-user:remote:' + sent.id, 'hi'), user('u2', 'hi')], 'submitted', true],
      [[...history, user('u2', 'hi'), reply('a2')], 'submitted', true],
    ]
    expect(texts(show(history, list))).toEqual(['hi', 'answer', 'hi'])
    for (const [messages, status, running] of stages) {
      list = step(list, messages, [{ ...sent, status }], chat({ running }))
      expect(texts(show(messages, list, chat({ running }))).filter((text) => text === 'hi')).toHaveLength(2)
    }
    expect(list).toEqual([])
  })

  it('does not take an older equal message, loaded later, for the new one', () => {
    const list = trackOutgoing([], command('go'), [reply('a5')])
    const full = [user('u1', 'go'), reply('a1'), user('u5', 'other'), reply('a5')]
    expect(texts(show(full, list))).toEqual(['go', 'answer', 'other', 'answer', 'go'])
  })

  it('keeps two equal messages apart while temporary IDs are replaced one by one', () => {
    const first = command('hi'), second = command('hi', { kind: 'queue' })
    const local = user('local-user:remote:' + first.id, 'hi')
    let list: readonly Outgoing[] = trackOutgoing([], first, [reply('a1')])
    list = trackOutgoing(list, second, [reply('a1'), local])
    const done = [{ ...first, status: 'submitted' }, { ...second, status: 'claimed' }]
    for (const messages of [[reply('a1'), local], [reply('a1'), user('u1', 'hi')], [reply('a1'), user('u1', 'hi'), reply('a2')]]) {
      list = step(list, messages, done)
      expect(texts(show(messages, list)).filter((text) => text === 'hi')).toHaveLength(2)
    }
    const messages = [reply('a1'), user('u1', 'hi'), reply('a2'), user('u2', 'hi')]
    list = step(list, messages, [{ ...second, status: 'submitted' }])
    expect(list).toEqual([])
    expect(show(messages, list)).toBe(messages)
  })

  it('does not count another client\'s equal message whose temporary ID changes', () => {
    const list = trackOutgoing([], command('hi'), [reply('a1'), user('local-user:mac', 'hi')])
    expect(texts(show([reply('a1'), user('u1', 'hi')], list))).toEqual(['answer', 'hi', 'hi'])
  })

  it('recognizes queued messages that the Mac joined into one', () => {
    const one = command('same', { kind: 'queue' }), two = command('same', { kind: 'queue' })
    const list = trackOutgoing(trackOutgoing([], one, []), two, [])
    expect(matchOutgoing(list, [user('u1', 'same\n\nsame')], true).size).toBe(2)
    expect(matchOutgoing(list, [user('local-user:phone:' + one.id, 'same\n\nsame')], true).size).toBe(2)
    expect(matchOutgoing(list, [user('u1', 'same')], true).size).toBe(1)
  })

  it('recognizes photo messages and clipped long messages', () => {
    const photo = command('', { photos: [{ id: 'x', data: 'AA==' }] })
    const long = command('word '.repeat(600))
    const messages = [user('u1', `Attached photos (open to process):\n/mobile-photos/${photo.id}/x.jpg`), user('u2', 'word '.repeat(300), true)]
    expect([...matchOutgoing(trackOutgoing(trackOutgoing([], photo, []), long, []), messages, true).values()].map((value) => value.id)).toEqual(['u1', 'u2'])
  })

  it('moves through the desktop queue without a gap, follows an edit and leaves when removed', () => {
    const sent = command('later', { kind: 'queue' })
    const busy = chat({ running: true, turn: 't1' })
    const listed = (text: string) => ({ ...busy, queue: [{ id: 'local-user:phone:' + sent.id, text, command: sent.id }] })
    let list: readonly Outgoing[] = trackOutgoing([], sent, [reply('a1')])
    expect(waitsInQueue(list[0], 'sending', busy)).toBe(true)
    list = step(list, [reply('a1')], [{ ...sent, status: 'submitted' }], listed('edited'))
    expect(show([reply('a1')], list, listed('edited'))).toHaveLength(1)
    expect(step(list, [reply('a1')], [], busy)).toEqual([])
    const following = chat({ running: true, turn: 't2' })
    list = step(list, [reply('a1')], [], following)
    expect(texts(show([reply('a1')], list, following))).toEqual(['answer', 'edited'])
    expect(step(list, [reply('a1'), user('u2', 'edited')], [], following)).toEqual([])
  })

  it('leaves when removed from a paused queue, and stays when the Mac takes it from there', () => {
    const sent = command('later', { kind: 'queue' })
    const paused = chat({ queue: [{ id: 'local-user:phone:' + sent.id, text: 'later', command: sent.id }] })
    const list = step(trackOutgoing([], sent, [reply('a1')]), [reply('a1')], [{ ...sent, status: 'submitted' }], paused)
    expect(list).toHaveLength(1)
    expect(step(list, [reply('a1')], [], chat())).toEqual([])
    expect(step(list, [reply('a1')], [], chat({ running: true, turn: 't2' }))).toMatchObject([{ released: true, listed: null }])
  })

  it('retries with the same ID only when nothing was stored', () => {
    const [failed] = trackOutgoing([], command('x', { turn: 'old' }), [], 'failed')
    const refused = { ...failed, status: 'rejected' }
    expect(retryCommand(failed, chat({ running: true })).id).toBe(failed.command.id)
    expect(retryCommand(refused, chat()).id).not.toBe(failed.command.id)
    expect(retryCommand(refused, chat({ canQueue: null, turn: 't9' }))).toMatchObject({ kind: 'send', turn: 't9' })
    expect((['unknown', 'pending', 'claimed', 'submitted', 'uncertain'] as const).some((phase) => canRetry(failed, phase))).toBe(false)
    expect(canRetry({ ...failed, photoCount: 1 }, 'failed')).toBe(false)
  })

  it('survives a reload without photo data and without sends that never started', () => {
    const photo = command('p', { photos: [{ id: 'x', data: 'AA==' }] }), idle = command('q')
    const list = trackOutgoing(trackOutgoing([], photo, []), idle, [])
    const restored = parseOutgoing(serializeOutgoing(list, new Receipts([photo])))
    expect(restored).toHaveLength(1)
    expect(restored[0]).toMatchObject({ photoCount: 1, command: { id: photo.id, photos: null } })
    expect(deliveryPhase(restored[0], { ...quiet, receipts: new Receipts([photo]) })).toBe('unknown')
    expect(deliveryPhase(restored[0], { receipts: new Receipts([photo]), undelivered: new Set(), inFlight: new Set([chatKey(device, 'c')]) })).toBe('sending')
    expect(parseOutgoing('not json')).toEqual([])
  })
})
