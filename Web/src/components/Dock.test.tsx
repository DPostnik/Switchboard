// @vitest-environment happy-dom
import type { SupabaseClient } from '@supabase/supabase-js'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s, type StringKey } from '../i18n/strings'
import { validateCommand } from '../protocol/commands'
import { chatKey, creationKey } from '../protocol/receipts'
import type { ColdSessionErrorCode, RemoteApproval, RemoteChat, RemoteColdSession, RemoteCommand, RemoteDevice, RemoteInteraction, RemoteQueuedMessage, RemoteQueuedMessageDetail } from '../protocol/types'
import { Engine } from '../sync/engine'
import { coldSessionErrorText } from './backupErrors'
import { Dock } from './Dock'
import type { EngineLike } from './engineLike'
import { clearDrafts, readDraft, writeDraft } from './storage'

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
    expect(container.querySelector('.queue-more')?.textContent).toBe('Show all (+2)')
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

describe('Dock requests', () => {
  const approvalID = 'AAAAAAAA-0000-4000-8000-000000000001'
  const formID = 'BBBBBBBB-0000-4000-8000-000000000001'
  const digest = 'd'.repeat(64)
  let container: HTMLElement
  let root: Root
  let engine: Engine
  let sent: RemoteCommand[]
  let requests: Record<string, string>[]
  /** What the Mac answers to a live request; null keeps it waiting. */
  let answer: (request: Record<string, string>) => object | null

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    sent = []
    requests = []
    answer = () => null
    engine = new Engine({} as SupabaseClient, owner)
    Object.assign(engine, {
      voiceSubscribed: true,
      state: { ...engine.getState(), macs: new Map([[deviceID, null]]) },
      api: {
        sendLive: async (request: Record<string, string>) => {
          requests.push(request)
          const detail = answer(request)
          if (detail) (engine as unknown as { receiveLive(payload: unknown): void }).receiveLive({ ...request, data: JSON.stringify(detail) })
        },
      },
      perform: async (make: (owner: string) => RemoteCommand) => {
        const command = make(owner)
        validateCommand(command)
        sent.push(command)
        return command
      },
    })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => {
    act(() => root.unmount())
    container.remove()
  })

  const render = (patch: Partial<RemoteChat>, commands: RemoteCommand[] = []) => act(async () => {
    const chat: RemoteChat = { id: 'chat-1', project, title: 'Work', running: false, messages: [], approvals: [], canQueue: true, ...patch }
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: new Date().toISOString(), revision: 1, projects: [project],
      snapshot: { version: 1, projects: [{ id: project, name: 'switchboard' }], chats: [chat] },
    }
    root.render(<Dock engine={engine} state={{ ...engine.getState(), commands, own: new Set(commands.map(({ id }) => id)) }} device={device} chat={chat}>{null}</Dock>)
  })
  const card = () => container.querySelector<HTMLElement>('.waiting-card:not([hidden])')!
  const button = (label: StringKey, scope: ParentNode = container) => [...scope.querySelectorAll('button')].find((item) => (item.getAttribute('aria-label') ?? item.textContent?.trim()) === s(label))
  const click = (label: StringKey, scope?: ParentNode) => act(async () => button(label, scope)!.click())
  const counter = () => container.querySelector('.card-switcher .card-counter')?.textContent
  const type = (field: HTMLTextAreaElement, text: string) => act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field, text)
    field.dispatchEvent(new Event('input', { bubbles: true }))
  })
  const approval = (patch: Partial<RemoteApproval> = {}): RemoteApproval => ({ id: approvalID, details: 'npm test', canAllow: true, ...patch })
  const form = (id: string, patch: Partial<RemoteInteraction> = {}): RemoteInteraction => ({
    id, kind: 'form', message: 'Form ' + id, questions: [{ id: 'q', text: 'Name?', options: [], allowsOther: true, required: true }], canAnswer: true, canDecline: true, ...patch,
  })
  const handoff = { id: 'card-1', sourceChatID: 'chat-1', targetProjectID: project, targetProjectName: 'switchboard', title: 'Next task', prompt: 'Do it', createdAt: '2026-12-30T10:00:00Z' }

  it('switches between all requests and keeps the shown one and its text across updates', async () => {
    const all = { interactions: [form('f1')], handoffs: [handoff] }
    await render({ approvals: [approval()], ...all })
    expect(counter()).toBe('1 / 3')
    expect(card().textContent).toContain('npm test')
    await click('nextCard')
    expect(card().textContent).toContain('Form f1')
    await type(card().querySelector('textarea')!, 'typed')
    await click('nextCard')
    expect(card().textContent).toContain('Next task')
    expect(button('nextCard')!.disabled).toBe(true)
    await click('previousCard')
    expect(card().querySelector('textarea')!.value).toBe('typed')
    // Another approval comes in front of it.
    await render({ approvals: [approval(), approval({ id: approvalID.replace('A', 'C'), details: 'rm x' })], ...all })
    expect(counter()).toBe('3 / 4')
    expect(card().querySelector('textarea')!.value).toBe('typed')
    // The Mac took the answer: the next request opens, and the last one needs no switcher.
    await render({ approvals: [approval()], interactions: [], handoffs: [handoff] })
    expect(card().textContent).toContain('Next task')
    await render({ approvals: [approval()] })
    expect(counter()).toBeUndefined()
    expect(card().textContent).toContain('npm test')
  })

  it('moves on when a request is answered and lets the user come back to it', async () => {
    const patch = { approvals: [approval()], interactions: [form('f1')] }
    await render(patch)
    await click('allowOnce')
    await render(patch, sent)
    expect(card().textContent).toContain('Form f1')
    await click('previousCard')
    expect(card().textContent).toContain('npm test')
    expect(button('allowOnce')!.disabled).toBe(true)
  })

  it('reaches more than four requests of one chat', async () => {
    await render({ interactions: Array.from({ length: 6 }, (_, index) => form(formID.replace(/1$/, String(index)))) })
    for (let index = 0; index < 5; index += 1) await click('nextCard')
    expect(counter()).toBe('6 / 6')
    await type(card().querySelector('textarea')!, 'last')
    await click('sendAnswer', card())
    expect(sent).toMatchObject([{ kind: 'answer', approval: formID.replace(/1$/, '5'), answers: { q: 'last' } }])
  })

  it('shows why the agent asks and why the Mac does, in the language of the page', async () => {
    const patch = { approvals: [approval({ reason: 'Need <b>tests</b>', explanation: 'Вне песочницы', explanationEn: 'Outside the sandbox' })] }
    await render(patch)
    expect(container.querySelector('.approval-reason')?.textContent).toBe(`${s('approvalReason')}: Need <b>tests</b>`)
    expect(container.querySelector('.approval-warning')?.textContent).toBe('Outside the sandbox')
    setLanguage('ru')
    await render({ approvals: [{ ...patch.approvals[0]! }] })
    expect(container.querySelector('.approval-warning')?.textContent).toBe('Вне песочницы')
  })

  it('shows a settings request as its changes, and as plain text from an older Mac', async () => {
    const plain = approval({ details: 'Role: reader', projectSettings: true })
    await render({ approvals: [plain] })
    expect(container.querySelector('.action-details')?.textContent).toBe('Role: reader')
    await click('applySettings')
    expect(sent).toMatchObject([{ kind: 'allow', text: 'project-settings' }])
    await render({ approvals: [{ ...plain, settingsProposal: {
      handle: approvalID, digest, risk: 'safe', directRequired: false, items: [{ scope: 'app', field: 'role', label: 'Role', before: 'Developer', after: 'Reader', risk: 'safe' }],
    } }] })
    expect(container.querySelector('.action-details')).toBeNull()
    expect(container.querySelector('.settings-proposal ins')?.textContent).toBe('Reader')
  })

  describe('a cut approval', () => {
    const cutApproval = approval({ details: 'start', canAllow: false, detailsTruncated: true, detailsLength: 40_000, canAllowAfterLoad: true, canAllowTurn: true, canAllowChat: true })
    const allows: StringKey[] = ['allowOnce', 'allowTurn', 'allowChat']
    const page = (request: Record<string, string>, patch: object) => ({ chat: 'chat-1', approval: request.approval, offset: Number(request.offset), totalChars: 40_000, ...patch })

    it('can be allowed only after all of its text is on screen, and names that text', async () => {
      answer = (request) => (request.offset === '0' ? page(request, { text: 'start ', nextOffset: 6 }) : page(request, { text: 'and the end', digest }))
      await render({ approvals: [cutApproval] })
      for (const label of allows) expect(button(label)!.disabled).toBe(true)
      await click('loadFullText')
      expect(requests.map(({ kind, chat, approval, offset }) => [kind, chat, approval, offset])).toEqual([['approval_detail', 'chat-1', approvalID, '0'], ['approval_detail', 'chat-1', approvalID, '6']])
      expect(container.querySelector('.action-details')?.textContent).toBe('start and the end')
      for (const label of allows) await click(label)
      expect(sent.map(({ kind, text }) => [kind, text])).toEqual([['allow', 'allow-full:' + digest], ['allow', 'allow-turn:' + digest], ['allow', 'allow-chat:' + digest]])
    })

    it.each<[string, (request: Record<string, string>) => object]>([
      ['has no digest', (request) => page(request, { text: 'all' })],
      ['skips a part', (request) => page(request, { offset: 5, text: 'all', digest })],
      ['is another request', (request) => page(request, { approval: formID, text: 'all', digest })],
    ])('stays locked when the answer %s', async (_, reply) => {
      answer = reply
      await render({ approvals: [cutApproval] })
      await click('loadFullText')
      expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('requestLoadFailed'))
      for (const label of allows) expect(button(label)!.disabled).toBe(true)
    })

    it('says that it is gone and offers no Allow', async () => {
      answer = (request) => page(request, { text: '', totalChars: 0, notFound: true })
      await render({ approvals: [cutApproval] })
      await click('loadFullText')
      expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('requestGone'))
      for (const label of allows) expect(button(label)).toBeUndefined()
    })

    it('can be read but not allowed when the provider does not let it', async () => {
      answer = (request) => page(request, { text: 'all', digest })
      await render({ approvals: [{ ...cutApproval, canAllowAfterLoad: false }] })
      await click('loadFullText')
      expect(container.querySelector('.action-details')?.textContent).toBe('all')
      for (const label of allows) expect(button(label)).toBeUndefined()
    })
  })

  describe('a large form', () => {
    const questions = Array.from({ length: 10 }, (_, index) => ({ id: `q${index}`, text: `Question ${index}`, options: [], allowsOther: true, required: true }))
    const cutForm = form(formID, { canAnswer: false, macOnly: 'tooLarge', questions: questions.slice(0, 8) })
    const reply = (whole: RemoteInteraction) => (request: Record<string, string>) => {
      const json = JSON.stringify(whole), offset = Number(request.offset), middle = 100
      const common = { chat: 'chat-1', interaction: request.interaction, offset, totalChars: json.length }
      return offset === 0 ? { ...common, chunk: json.slice(0, middle), nextOffset: middle } : { ...common, chunk: json.slice(middle), digest }
    }

    it('loads every question and answers with the digest of what was shown', async () => {
      answer = reply(form(formID, { questions }))
      await render({ interactions: [cutForm] })
      expect(button('sendAnswer')).toBeUndefined()
      await click('loadFullForm')
      const fields = [...container.querySelectorAll('textarea')]
      expect(fields).toHaveLength(10)
      for (const [index, field] of fields.entries()) await type(field, `A${index}`)
      await click('sendAnswer')
      expect(sent[0]).toMatchObject({ kind: 'control', chat: 'interaction-answer:chat-1' })
      expect(JSON.parse(sent[0]!.text)).toEqual({
        action: 'answer_interaction', chat: 'chat-1', interaction: formID, digest, answers: Object.fromEntries(questions.map(({ id }, index) => [id, `A${index}`])),
      })
      await render({ interactions: [cutForm] }, [{ ...sent[0]!, status: 'submitted' }])
      expect(container.querySelector('.status-line.ok')?.textContent).toBe(s('statusAnswered'))
      expect(button('sendAnswer')!.disabled).toBe(true)
    })

    it('never loads or answers a form with a secret', async () => {
      await render({ interactions: [form(formID, { canAnswer: false, macOnly: 'secret' })] })
      expect(button('loadFullForm')).toBeUndefined()
      expect(button('sendAnswer')).toBeUndefined()
      expect(container.textContent).toContain(s('macOnlySecret'))
      // A Mac must not send one either.
      answer = reply(form(formID, { questions: questions.map((question) => ({ ...question, secret: true })) }))
      await render({ interactions: [cutForm] })
      await click('loadFullForm')
      expect(button('sendAnswer')).toBeUndefined()
      expect(requests.length).toBeGreaterThan(0)
    })

    it('says that it is gone', async () => {
      answer = (request) => ({ chat: 'chat-1', interaction: request.interaction, offset: 0, chunk: '', totalChars: 0, notFound: true })
      await render({ interactions: [cutForm] })
      await click('loadFullForm')
      expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('requestGone'))
      expect(button('sendAnswer')).toBeUndefined()
    })
  })

  describe('a long queue', () => {
    let queue: RemoteQueuedMessage[]
    const rows = () => [...container.querySelectorAll('.queue-row')]
    const published = () => ({ queue: queue.slice(0, 10), queueCount: queue.length })
    beforeEach(() => {
      queue = messages(14)
      answer = ({ offset }) => {
        const start = Number(offset), end = start + 2
        return { chat: 'chat-1', offset: start, items: queue.slice(start, end), total: queue.length, ...(end < queue.length ? { nextOffset: end } : {}) }
      }
    })
    const showAll = () => act(async () => container.querySelector<HTMLButtonElement>('.queue-more')!.click())

    it('shows every message with the same actions', async () => {
      await render(published())
      expect(rows()).toHaveLength(10)
      await showAll()
      expect(requests.map(({ kind, offset }) => [kind, offset])).toEqual([['queue_list', '10'], ['queue_list', '12']])
      expect(rows().map((row) => row.querySelector('.queue-text')?.textContent)).toEqual(queue.map(({ text }) => text))
      expect(container.querySelector('.queue-more')).toBeNull()
      const last = () => rows()[13]!
      await click('sendQueuedNow', last())
      await click('removeFromQueue', last())
      await click('edit', last())
      await type(last().querySelector('textarea')!, 'Changed')
      await click('save', last())
      expect(sent.map(({ text }) => text)).toEqual(['queue-send-now:q-14', 'queue-remove:q-14', 'queue-edit:q-14\nChanged'])
      await render({ ...published(), running: true, turn: 'turn-1', canInterrupt: true })
      await click('interruptAndSend', last())
      expect(sent.at(-1)).toMatchObject({ kind: 'interrupt', text: 'queue-promote:q-14' })
    })

    it('reads the rest again when the queue changes, and forgets it when all of it is published', async () => {
      await render(published())
      await showAll()
      queue = queue.filter(({ id }) => id !== 'q-1' && id !== 'q-13')
      await render(published())
      expect(rows().map((row) => row.querySelector('.queue-text')?.textContent)).toEqual(queue.map(({ text }) => text))
      queue = queue.slice(0, 3)
      await render({ queue })
      expect(rows()).toHaveLength(3)
    })

    it('says when the Mac does not answer', async () => {
      Object.assign(engine, { fetchQueueList: async () => { throw new Error('timeout') } })
      await render(published())
      await showAll()
      expect(container.querySelector('[role="alert"]')?.textContent).toBe(s('queueLoadFailed'))
      expect(rows()).toHaveLength(10)
      expect(container.querySelector<HTMLButtonElement>('.queue-more')!.disabled).toBe(false)
    })
  })
})

describe('Dock cold session', () => {
  let container: HTMLElement, root: Root, sent: RemoteCommand[]
  const onNewChat = vi.fn()

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    clearDrafts()
    onNewChat.mockReset()
    sent = []
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => {
    act(() => root.unmount())
    container.remove()
    clearDrafts()
  })

  async function render(coldSession: RemoteColdSession | null, canCreateChat = true) {
    const chat: RemoteChat = { id: 'chat-1', project, title: 'Work', running: false, messages: [], approvals: [], coldSession }
    const device: RemoteDevice = {
      id: deviceID, owner, name: 'Mac', seen: '', revision: 1, projects: [project],
      snapshot: { version: 1, projects: [{ id: project, name: 'switchboard', canUseWeb: true, canCreateChat }], chats: [chat] },
    }
    const base = new Engine({} as SupabaseClient, owner)
    const engine: EngineLike = Object.assign(base, { perform: async (make: (owner: string) => RemoteCommand) => {
      sent.push(make(owner))
      return sent.at(-1)!
    } })
    await act(async () => root.render(<Dock engine={engine} state={base.getState()} device={device} chat={chat} onNewChat={onNewChat}>{null}</Dock>))
  }
  const banner = () => container.querySelector('.cold-session')
  const labels = () => [...banner()!.querySelectorAll('button')].map((button) => button.textContent)
  const click = (label: StringKey) => act(async () => [...banner()!.querySelectorAll('button')].find((button) => button.textContent === s(label))!.click())

  it('shows nothing for a session on the Mac', async () => {
    await render(null)
    expect(banner()).toBeNull()
  })

  it('offers to restore an idle cold session', async () => {
    await render({ state: 'cold' })
    expect(banner()!.querySelector('.cold-session-text')!.textContent).toBe(s('coldSessionIdle'))
    expect(labels()).toEqual([s('coldSessionRestore')])
    await click('coldSessionRestore')
    expect(sent).toHaveLength(1)
    expect(sent[0]).toMatchObject({ kind: 'control', chat: 'cold-restore:chat-1', text: JSON.stringify({ action: 'restore_cold_session', chat: 'chat-1' }) })
    validateCommand(sent[0]!)
  })

  it.each(['en', 'ru'] as const)('tells a restore from a starting chat (%s)', async (lang) => {
    setLanguage(lang)
    await render({ state: 'restoring' })
    expect(banner()!.textContent).toBe(s('coldSessionRestoring'))
    expect(banner()!.querySelector('.spinner')).not.toBeNull()
    expect(labels()).toEqual([])
    expect(container.textContent).not.toContain(s('chatStarting'))
    expect(container.querySelector('.working-row, .pulse-dot')).toBeNull()
  })

  it('retries a failed restore, or opens a new chat with a copy of the draft', async () => {
    writeDraft(chatKey(deviceID, 'chat-1'), 'My question')
    await render({ state: 'cold', errorCode: 'network' })
    expect(banner()!.className).toBe('cold-session failed')
    expect(banner()!.textContent).toContain(s('backupCodeNetwork'))
    expect(labels()).toEqual([s('coldSessionRetry'), s('coldSessionNewChat')])
    await click('coldSessionRetry')
    expect(sent[0]!.chat).toBe('cold-restore:chat-1')
    await click('coldSessionNewChat')
    expect(onNewChat).toHaveBeenCalledWith(project)
    expect(readDraft(chatKey(deviceID, 'chat-1'))).toBe('My question')
    expect(readDraft(creationKey(deviceID, project))).toBe('My question')
    // A second click adds nothing, and an older draft of the new chat stays.
    await click('coldSessionNewChat')
    expect(readDraft(creationKey(deviceID, project))).toBe('My question')
    writeDraft(creationKey(deviceID, project), 'Older')
    await click('coldSessionNewChat')
    expect(readDraft(creationKey(deviceID, project))).toBe('Older\n\nMy question')
  })

  it('offers no new chat where the project takes none', async () => {
    await render({ state: 'cold', errorCode: 'failed' }, false)
    expect(labels()).toEqual([s('coldSessionRetry')])
  })

  it('has its own text for every error code', () => {
    const codes: ColdSessionErrorCode[] = ['too_large', 'key_export_required', 'unsupported_provider', 'unsupported_agent', 'session_busy', 'session_missing', 'remote_missing', 'archive_damaged',
      'key_missing', 'cancelled', 'failed', 'auth_required', 'network', 'quota_exceeded', 'rclone_not_installed', 'checksum_mismatch', 'keychain_unavailable']
    expect(new Set(codes.map(coldSessionErrorText)).size).toBe(codes.length)
    expect(coldSessionErrorText('from_the_future')).toBe('coldCodeFailed')
  })
})
