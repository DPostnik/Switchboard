// @vitest-environment happy-dom
import { readFileSync } from 'node:fs'
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import { validateCommand } from '../protocol/commands'
import { trackOutgoing } from '../protocol/outgoing'
import { PreviewEngine } from '../preview/PreviewEngine'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteProject } from '../protocol/types'
import { Composer, returnToDraft } from './Composer'

describe('Composer chips', () => {
  let container: HTMLElement
  let style: HTMLStyleElement
  let root: Root

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    style = document.head.appendChild(document.createElement('style'))
    style.textContent = readFileSync('src/styles.css', 'utf8')
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })

  afterEach(() => {
    act(() => root.unmount())
    container.remove()
    style.remove()
  })

  it.each([['editable', true], ['read-only', false]])('keeps the %s role and model in one row that never wraps', (_name, canEdit) => {
    const engine = new PreviewEngine()
    const state = engine.getState()
    const models = [{ id: 'opus', name: 'Opus 5.6', agent: 'claude', efforts: ['low', 'medium'], defaultEffort: 'medium' }]
    const roles = [{ id: 'developer', name: 'Developer' }, { id: 'routine-operator', name: 'Routine operator' }]
    const settings = {
      options: { model: 'opus', effort: 'medium', access: 'standard', role: 'routine-operator' },
      projectAccess: 'standard', projectRole: 'developer', canEdit, roles,
    } as RemoteChat['settings']
    const chat = { id: 'c', project: 'p', title: 'Chat', running: false, web: true, messages: [], approvals: [], settings } as unknown as RemoteChat
    const device: RemoteDevice = {
      ...state.devices[0]!,
      snapshot: { version: 1, projects: [{ id: 'p', name: 'Project', models, canUseWeb: true, supportsVerifyBuild: true }], chats: [chat] },
    }
    act(() => root.render(<Composer engine={engine} state={state} device={device} chat={chat} onOpen={() => {}} />))

    const pair = container.querySelector('.composer-chip-pair')!
    expect([...pair.children].map((item) => item.textContent)).toEqual(['Routine operator', 'Opus 5.6 · Medium'])
    expect(getComputedStyle(pair).display).toBe('flex')
    expect(getComputedStyle(pair).flexWrap).not.toBe('wrap')
    // The extra chip stays outside, so it can move to the next row on its own.
    expect(pair.nextElementSibling?.textContent).toBe('Skip verify build')
  })
})

describe('a chat whose worktree is gone', () => {
  const deviceID = '22222222-2222-4222-8222-222222222222'
  const projectID = '33333333-3333-4333-8333-333333333333'
  const models = [{ id: 'gpt', name: 'GPT' }, { id: 'opus', name: 'Opus', agent: 'claude', efforts: ['low', 'high'] }]
  const project = { id: projectID, name: 'Project', models, newChatModels: models, canUseWeb: true } as RemoteProject
  let container: HTMLElement, root: Root, engine: PreviewEngine, sent: RemoteCommand[]
  const onOpen = vi.fn()

  // Drafts live as long as the tab, so every test has its own chat.
  const missing = (id: string, fields: Partial<RemoteChat> = {}) => ({
    id, project: projectID, title: 'Chat', running: false, messages: [], approvals: [], queueWaitReasonCode: 'worktreeMissing', worktreeMissing: true, ...fields,
  }) as RemoteChat
  const render = (chat: RemoteChat, refused: string[] = [], target = project) => act(async () => {
    const preview = engine.getState()
    const device: RemoteDevice = { ...preview.devices[0]!, id: deviceID, snapshot: { version: 1, projects: [target], chats: [chat] } }
    const outgoing = refused.flatMap((text, index) => trackOutgoing([], {
      id: `44444444-4444-4444-8444-44444444444${index}`, owner: engine.owner, device: deviceID, project: projectID, chat: chat.id, kind: index ? 'queue' : 'send', text, status: 'rejected',
    }, [], 'rejected'))
    root.render(<Composer engine={engine} state={{ ...preview, outgoing }} device={device} chat={chat} onOpen={onOpen} />)
  })
  const field = () => container.querySelector('textarea')!
  const button = (label: string) => [...container.querySelectorAll('button')].find((item) => item.textContent === label)!
  const type = (text: string) => act(async () => {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')!.set!.call(field(), text)
    field().dispatchEvent(new Event('input', { bubbles: true }))
  })

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    onOpen.mockReset()
    sent = []
    engine = new PreviewEngine()
    vi.spyOn(engine, 'perform').mockImplementation(async (make) => {
      const command = make(engine.owner)
      validateCommand(command)
      sent.push(command)
      return command
    })
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  it.each([
    ['en', "The chat's folder was deleted", 'Archive', 'New chat with this message'],
    ['ru', 'Рабочая папка чата удалена', 'Архивировать', 'Новый чат с этим сообщением'],
  ] as const)('offers only the two safe actions (%s)', async (language, title, archive, create) => {
    setLanguage(language)
    // Either field alone marks the chat, also when it is read-only.
    await render(missing('two-' + language, { worktreeMissing: null, readOnly: true }))
    expect(container.querySelector('.action-title')?.textContent).toBe(title)
    expect(container.textContent).toContain(s('worktreeMissingHint'))
    expect([...container.querySelectorAll('button')].map((item) => item.textContent)).toEqual([archive, create])
    expect(button(create).disabled).toBe(true)
    expect(container.textContent).toContain(s('worktreeMissingEmpty'))
    await act(async () => button(archive).click())
    expect(sent.map((command) => [command.kind, command.chat, JSON.parse(command.text)])).toEqual(
      [['control', 'archive-chat:two-' + language, { action: 'archive_chat', chat: 'two-' + language }]])
    expect(onOpen).not.toHaveBeenCalled()
  })

  it('keeps the draft, refused messages and the text from the Mac once each', async () => {
    returnToDraft(deviceID + '|sources', 'Good draft')
    // "Go" is a message of its own, not a part of "Good draft"; the Mac repeats the refused texts.
    await render(missing('sources', { worktreeMissingText: 'Go\n\nSecond' }), ['Go', 'Second'])
    expect(field().value).toBe('Good draft\n\nGo\n\nSecond')
    await type('Edited')
    await render(missing('sources', { worktreeMissingText: 'Go\n\nSecond' }), ['Go', 'Second'])
    expect(field().value).toBe('Edited')
    await render(missing('sources', { worktreeMissingText: 'From the phone' }))
    expect(field().value).toBe('Edited\n\nFrom the phone')
  })

  it('starts a new chat with the text and the old chat\'s model, and sends nothing to the old chat', async () => {
    const settings = { options: { model: 'opus', effort: 'high', addOns: [] }, projectAccess: 'standard', canEdit: true } as RemoteChat['settings']
    const chat = missing('fresh', { worktreeMissingText: 'Do it', settings })
    await render(chat)
    await act(async () => button('New chat with this message').click())
    expect(sent).toHaveLength(1)
    expect(sent[0]).toMatchObject({ kind: 'create', project: projectID, chat: 'web:' + sent[0]!.id, text: 'Do it', settings: { options: { model: 'opus', effort: 'high', addOns: [] } } })
    expect(onOpen.mock.calls).toEqual([[sent[0]!.chat]])
    await render(chat)
    expect(field().value).toBe('')
  })

  it('keeps the text when the new chat is not accepted or no model is ready', async () => {
    const chat = missing('failed', { worktreeMissingText: 'Keep me' })
    await render(chat)
    vi.spyOn(engine, 'perform').mockResolvedValue(null)
    await act(async () => button('New chat with this message').click())
    expect(field().value).toBe('Keep me')
    expect(onOpen).not.toHaveBeenCalled()
    await render(chat, [], { ...project, models: [], newChatModels: [] })
    expect(button('New chat with this message').disabled).toBe(true)
    expect(container.textContent).toContain(s('noModels'))
  })
})
