// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteQueuedMessage, RemoteQueuedMessageDetail } from '../protocol/types'
import { Engine } from '../sync/engine'
import { Dock } from './Dock'
import type { EngineLike } from './engineLike'

const owner = '11111111-1111-4111-8111-111111111111'
const deviceID = '22222222-2222-4222-8222-222222222222'
const project = '33333333-3333-4333-8333-333333333333'
const cut = 'x'.repeat(500)
const full = cut + ' and the tail'

const messages = (count: number): RemoteQueuedMessage[] => Array.from({ length: count }, (_, index) => ({ id: `q-${index + 1}`, text: `Message ${index + 1}` }))

describe('Dock queue', () => {
  let container: HTMLElement
  let root: Root
  let sent: RemoteCommand[]

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    sent = []
    container = document.createElement('div')
    document.body.appendChild(container)
    root = createRoot(container)
  })
  afterEach(() => {
    act(() => root.unmount())
    container.remove()
  })

  async function render(patch: Partial<RemoteChat>, fetchQueueMessageText?: EngineLike['fetchQueueMessageText']) {
    const chat: RemoteChat = { id: 'chat-1', project, title: 'Work', running: false, messages: [], approvals: [], canQueue: true, ...patch }
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: new Date().toISOString(), revision: 1, projects: [project],
      snapshot: { version: 1, projects: [{ id: project, name: 'switchboard' }], chats: [chat] },
    }
    const base = new Engine({} as SupabaseClient, owner)
    const perform = vi.fn(async (make: (owner: string) => RemoteCommand) => {
      const command = make(owner)
      sent.push(command)
      return command
    })
    const engine: EngineLike = Object.assign(base, { perform, fetchQueueMessageText })
    await act(async () => root.render(<Dock engine={engine} state={{ ...base.getState(), devices: [device] }} device={device} chat={chat}>{null}</Dock>))
  }
  const buttons = (label: StringKey) => [...container.querySelectorAll('button')].filter((button) => (button.getAttribute('aria-label') ?? button.textContent?.trim()) === s(label))
  const click = (label: StringKey, index = 0) => act(async () => buttons(label)[index]!.click())
  const editor = () => container.querySelector<HTMLTextAreaElement>('.queue-edit-input')
  const type = (text: string) => act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(editor(), text)
    editor()!.dispatchEvent(new Event('input', { bubbles: true }))
  })
  const texts = () => sent.map(({ kind, text }) => ({ kind, text }))

  it('lists every published message and counts only the unpublished ones', async () => {
    await render({ queue: messages(10), queueCount: 12 })
    expect(container.querySelectorAll('.queue-row')).toHaveLength(10)
    expect(container.querySelector('.queue-more')?.textContent).toBe('+2 more')
    await render({ queue: messages(5) })
    expect(container.querySelectorAll('.queue-row')).toHaveLength(5)
    expect(container.querySelector('.queue-more')).toBeNull()
  })

  it('opens a cut message only with its full text and names the version it edits', async () => {
    let answer: (detail: RemoteQueuedMessageDetail) => void = () => {}
    const fetch = vi.fn(() => new Promise<RemoteQueuedMessageDetail>((resolve) => { answer = resolve }))
    await render({ queue: [{ id: 'q-1', text: cut, truncated: true }] }, fetch)
    await click('edit')
    expect(fetch).toHaveBeenCalledWith(deviceID, 'chat-1', 'q-1')
    expect(editor()).toBeNull()
    expect(buttons('queueTextLoading')[0]!.disabled).toBe(true)
    await act(async () => answer({ id: 'q-1', text: full, baseHash: 'hash' }))
    expect(editor()!.value).toBe(full)
    expect(container.querySelector('.queue-list.editing')).not.toBeNull()
    await type(full + '!')
    await click('save')
    expect(texts()).toEqual([{ kind: 'queue', text: `queue-edit-v2:q-1\nhash\n${full}!` }])
  })

  it.each<[string, () => Promise<RemoteQueuedMessageDetail>, StringKey]>([
    ['the Mac does not answer', async () => { throw new Error('timeout') }, 'queueTextFailed'],
    ['the message is gone', async () => ({ notFound: true }), 'queueTextGone'],
    ['the message is too long', async () => ({ truncated: true }), 'queueTextTooLong'],
    ['the version is absent', async () => ({ text: full }), 'queueTextFailed'],
  ])('keeps a cut message closed when %s', async (_name, fetch, message) => {
    await render({ queue: [{ id: 'q-1', text: cut, truncated: true }] }, fetch)
    await click('edit')
    expect(editor()).toBeNull()
    expect(container.querySelector('[role="alert"]')?.textContent).toBe(s(message))
    expect(sent).toEqual([])
  })

  it('edits a short message directly, but not after it grew on the Mac', async () => {
    const fetch = vi.fn()
    await render({ queue: messages(1) }, fetch)
    await click('edit')
    await type('Changed')
    await render({ queue: [{ id: 'q-1', text: cut, truncated: true }] }, fetch)
    await click('save')
    expect(sent).toEqual([])
    expect(editor()!.value).toBe('Changed')
    expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('queueTextChanged'))
    await render({ queue: messages(1) }, fetch)
    await click('save')
    expect(texts()).toEqual([{ kind: 'queue', text: 'queue-edit:q-1\nChanged' }])
    expect(fetch).not.toHaveBeenCalled()
  })

  it('resumes a paused idle queue and sends one message or all of them now', async () => {
    await render({ queue: messages(2), queuePaused: true, queueWaitReasonCode: 'queuePaused' })
    expect(buttons('retryQueue')).toHaveLength(0)
    expect(buttons('clearQueue')).toHaveLength(1)
    await click('resumeQueue')
    await click('sendQueuedNow', 1)
    await click('sendAllQueuedNow')
    expect(sent[0]).toMatchObject({ kind: 'control', chat: 'queue-retry:chat-1' })
    expect(texts().slice(1)).toEqual([{ kind: 'queue', text: 'queue-send-now:q-2' }, { kind: 'queue', text: 'queue-send-all-now' }])
  })

  it('keeps Retry while the agent is offline', async () => {
    await render({ queue: messages(2), queuePaused: true, queueWaitReasonCode: 'agentOffline', canQueue: false })
    expect(buttons('retryQueue')).toHaveLength(1)
    for (const label of ['resumeQueue', 'sendQueuedNow', 'sendAllQueuedNow'] as const) expect(buttons(label)).toHaveLength(0)
  })

  it('interrupts a working chat with one message or all of them', async () => {
    const busy = { running: true, turn: 'turn-1', canInterrupt: true }
    await render({ ...busy, queue: messages(3) })
    expect(buttons('sendQueuedNow')).toHaveLength(0)
    expect(buttons('interruptAndSend')).toHaveLength(3)
    await click('interruptAndSendAll')
    expect(sent[0]).toMatchObject({ kind: 'interrupt', text: 'queue-promote-all', turn: 'turn-1' })
    await render({ ...busy, queue: messages(1) })
    expect(buttons('interruptAndSendAll')).toHaveLength(0)
  })

  it('offers no immediate sending for a claimed or read-only queue', async () => {
    for (const patch of [{ queue: [{ id: 'q-0', text: 'Going out', claimed: true }, ...messages(2)] }, { queue: messages(2), readOnly: true }]) {
      await render(patch)
      for (const label of ['sendQueuedNow', 'sendAllQueuedNow', 'interruptAndSendAll'] as const) expect(buttons(label)).toHaveLength(0)
    }
  })
})
