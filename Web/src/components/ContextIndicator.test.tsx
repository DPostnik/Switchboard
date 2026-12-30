// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { PreviewEngine } from '../preview/PreviewEngine'
import { validateCommand } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import type { RemoteChat, RemoteChatContext, RemoteCommand, RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { ChatView } from './ChatView'
import { Composer } from './Composer'
import { ModelMenu } from './ComposerMenus'
import { compactionCaption, compactionDetail, compactionsByMessage, promptCache } from './ContextIndicator'

const projectID = '33333333-3333-4333-8333-333333333333'
const deviceID = '22222222-2222-4222-8222-222222222222'
const context = (fields: Partial<RemoteChatContext> = {}): RemoteChatContext => ({
  percent: 40, last: 80_000, window: 200_000, input: 1_000_000, cached: 900_000, cachedPercent: 90, output: 5_000, measuredAt: '2026-12-30T10:00:00Z', canCompact: true, ...fields,
})

let container: HTMLElement, root: Root, engine: PreviewEngine, sent: RemoteCommand[]
const onNewChat = vi.fn()

const chatOf = (id: string, fields: Partial<RemoteChat>): RemoteChat => ({ id, project: projectID, title: 'Chat', running: false, messages: [], approvals: [], ...fields })
const deviceOf = (chat: RemoteChat): RemoteDevice => ({
  ...engine.getState().devices[0]!, id: deviceID, snapshot: { version: 1, projects: [{ id: projectID, name: 'Project', models: [], canUseWeb: true }], chats: [chat] },
})
const render = (chat: RemoteChat, state: Partial<EngineState> = {}) => act(async () => {
  root.render(<Composer engine={engine} state={{ ...engine.getState(), ...state }} device={deviceOf(chat)} chat={chat} onOpen={() => {}} onNewChat={onNewChat} />)
})
const one = <T extends HTMLElement = HTMLElement>(selector: string) => document.querySelector<T>(selector)
const compact = () => one<HTMLButtonElement>('.context-compact-btn')
const click = (element: HTMLElement | null) => act(async () => element!.click())

beforeEach(() => {
  ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  setLanguage('en')
  onNewChat.mockReset()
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
afterEach(() => { act(() => root.unmount()); container.remove(); vi.restoreAllMocks(); setLanguage('en') })

describe('context indicator', () => {
  it.each([undefined, null])('shows nothing without context (%s)', async (value) => {
    await render(chatOf('none', { context: value }))
    expect(one('.context-bar')).toBeNull()
    expect(one('.high-context-nudge')).toBeNull()
  })

  it('shows what the Mac flags, not thresholds of its own', async () => {
    await render(chatOf('flags', { context: context({ percent: 95 }) }))
    expect(one('.context-chip')!.textContent).toBe('Context 95%')
    expect(one('.context-chip.high')).toBeNull()
    expect(compact()).toBeNull()
    expect(one('.context-warn')).toBeNull()

    await render(chatOf('flags', { context: context({ suggestCompact: true }) }))
    expect(compact()!.disabled).toBe(false)
    expect(one('.context-warn')).toBeNull()

    await render(chatOf('flags', { context: context({ suggestCompact: true, high: true, canCompact: null }) }))
    expect(compact()).toBeNull()
    expect(one('.context-chip.high')).not.toBeNull()
    expect(one('.context-warn')!.textContent).toBe('Auto-compact soon')

    await render(chatOf('flags', { context: { last: 45_000, measuredAt: '2026-12-30T10:00:00Z' } }))
    expect(one('.context-chip')!.textContent).toBe('Context 45\u00a0000')
  })

  it('opens the details and compacts from them', async () => {
    await render(chatOf('details', { context: context({ high: true, lastRequestAt: new Date(Date.now() - 3_400_000).toISOString(), cacheTTL: 3_600 }) }))
    expect(one('.context-dot')).not.toBeNull()
    await click(one('.context-chip'))
    const text = one('.context-popover')!.textContent!
    for (const part of ['Context and tokens', '40%', 'In use80\u00a0000', 'Window200\u00a0000', 'cached · 90%900\u00a0000', 'Left4 of 60 min', 'Updated at', 'Auto-compact soon']) expect(text).toContain(part)
    await click(one('.context-popover .button.wide'))
    expect(one('.context-popover')).toBeNull()
    expect(sent.map((command) => [command.chat, JSON.parse(command.text)])).toEqual([['compact-chat:details', { action: 'compact_chat', chat: 'details' }]])
  })

  it('never offers a second compaction while one is on its way', async () => {
    const chat = chatOf('busy', { context: context({ suggestCompact: true }) })
    const key = chatKey(deviceID, 'compact-chat:busy')
    const command = (status: string): RemoteCommand => ({ id: '1', owner: 'o', device: deviceID, project: projectID, chat: 'compact-chat:busy', kind: 'control', text: '{"action":"compact_chat","chat":"busy"}', status })
    for (const status of ['pending', 'claimed']) {
      await render(chat, { commands: [command(status)] })
      expect(compact()!.disabled).toBe(true)
    }
    await render(chat, { commands: [command('submitted')] })
    expect(compact()!.disabled).toBe(false)
    await render({ ...chat, running: true })
    expect(compact()!.disabled).toBe(true)
    await render({ ...chat, compactions: [{ id: 'c', inProgress: true }] })
    expect(compact()!.disabled).toBe(true)
    vi.spyOn(engine, 'isBlocked').mockImplementation((value) => value === key)
    await render({ ...chat })
    expect(compact()!.disabled).toBe(true)
    await click(one('.context-chip'))
    expect(one<HTMLButtonElement>('.context-popover .button.wide')!.disabled).toBe(true)
    await click(compact())
    expect(sent).toEqual([])
  })

  it('advises a new chat until dismissed', async () => {
    const chat = chatOf('nudge', { context: context({ nudgeNewChat: true, nudgeTokensText: '260k' }) })
    await render(chat)
    expect(one('.high-context-nudge')!.textContent).toContain('Context is at 260k tokens — start the next task in a new chat.')
    await click(one('.high-context-nudge .button'))
    expect(onNewChat).toHaveBeenCalledWith(projectID)
    await click(one('.high-context-nudge .icon-button'))
    expect(one('.high-context-nudge')).toBeNull()
    await render(chatOf('other', { context: chat.context }))
    expect(one('.high-context-nudge')).not.toBeNull()
    await render(chat)
    expect(one('.high-context-nudge')).toBeNull()
  })

  it('reads the prompt cache as the Mac does', () => {
    const at = Date.parse('2026-12-30T10:00:00Z')
    const state = (seconds: number, cacheTTL: number) => promptCache({ lastRequestAt: '2026-12-30T10:00:00Z', cacheTTL }, at + seconds * 1000)?.state
    expect([state(3_299, 3_600), state(3_300, 3_600), state(3_600, 3_600)]).toEqual(['warm', 'expiring', 'cold'])
    expect([state(239, 300), state(240, 300)]).toEqual(['warm', 'expiring'])
    expect(state(0, 0)).toBeUndefined()
    expect(promptCache({ cacheTTL: 300 }, at)).toBeNull()
  })
})

describe('default model', () => {
  it('saves the chosen model and effort and clears the check after another choice', async () => {
    const onMakeDefault = vi.fn()
    const models = [{ id: 'opus', name: 'Opus', agent: 'claude', efforts: ['low', 'high'], defaultEffort: 'low' }, { id: 'haiku', name: 'Haiku', agent: 'claude' }]
    await act(async () => root.render(<ModelMenu models={models} value="opus" onApply={() => {}} defaultScope={{ projectName: 'Wiki', onMakeDefault }} />))
    await click(one('.composer-model-trigger'))
    await click([...document.querySelectorAll<HTMLElement>('.effort-option')][1]!)
    const rows = () => [...document.querySelectorAll<HTMLElement>('.default-model-row')]
    expect(rows().map((row) => row.textContent)).toEqual(['Make default in project “Wiki”', 'Make default in all projects'])
    await click(rows()[0]!)
    expect(onMakeDefault).toHaveBeenLastCalledWith(true, 'opus', 'claude', 'high')
    expect(rows().map((row) => row.querySelector('svg') !== null)).toEqual([true, false])
    await click([...document.querySelectorAll<HTMLElement>('.composer-popover-list .composer-menu-row')][1]!)
    expect(rows().some((row) => row.querySelector('svg'))).toBe(false)
    await click(rows()[1]!)
    expect(onMakeDefault).toHaveBeenLastCalledWith(false, 'haiku', 'claude', null)
  })
})

describe('compaction divider', () => {
  it('words the caption as the Mac does', () => {
    expect(compactionCaption({ id: 'a', before: 120_000, after: 30_000, trigger: 'auto' })).toBe('Context compacted: 120k → 30k · automatic')
    expect(compactionCaption({ id: 'a', before: 1_234_000, after: 9_500, trigger: 'manual' })).toBe('Context compacted: 1.2M → 9.5k · manual')
    expect(compactionCaption({ id: 'a', before: 999_500 })).toBe('Context compacted · was 1M')
    expect(compactionCaption({ id: 'a', trigger: 'new-value' })).toBe('Context compacted')
    expect(compactionCaption({ id: 'a', inProgress: true })).toBe('Compacting context…')
    expect(compactionDetail({ id: 'a', before: 120_400, after: 30_000, trigger: 'auto' })).toBe('Tokens before: 120\u00a0400\nTokens after: 30\u00a0000\nTrigger: automatic')
    expect(compactionDetail({ id: 'a' })).toBeUndefined()
    setLanguage('ru')
    expect(compactionCaption({ id: 'a', before: 9_500, after: 950, trigger: 'auto' })).toBe('Контекст сжат: 9,5k → 950 · автоматически')
    expect(compactionCaption({ id: 'a', before: 120_000 })).toBe('Контекст сжат · было 120k')
  })

  it('places markers only where their message is shown', () => {
    const markers = [{ id: 'start' }, { id: 'gone', afterMessageID: 'old' }, { id: 'one', afterMessageID: 'm1' }, { id: 'two', afterMessageID: 'm1' }, { id: 'end', afterMessageID: 'm2' }]
    const placed = compactionsByMessage(markers, ['m1', 'm2'], true)
    expect(placed.leading.map((marker) => marker.id)).toEqual(['start'])
    expect([...placed.after].map(([id, list]) => [id, list.map((marker) => marker.id)])).toEqual([['m1', ['one', 'two']], ['m2', ['end']]])
    expect(compactionsByMessage(markers, ['m1'], false).leading).toEqual([])
    expect(compactionsByMessage(null, ['m1'], true).after.size).toBe(0)
  })

  it('stands between the messages of the chat', async () => {
    const chat = chatOf('divided', {
      messages: [{ id: 'm1', role: 'user', text: 'First' }, { id: 'm2', role: 'assistant', text: 'Second' }],
      compactions: [{ id: 'c0' }, { id: 'c1', afterMessageID: 'm1', before: 120_000 }, { id: 'c2', afterMessageID: 'm2', inProgress: true }],
    })
    const order = () => [...container.querySelectorAll<HTMLElement>('[data-message-id], .compaction-divider')].map((item) => item.dataset.messageId ?? item.textContent)
    const show = (value: RemoteChat) => act(async () => root.render(<ChatView engine={engine} state={engine.getState()} device={deviceOf(value)} chatID="divided" onOpen={() => {}} />))
    await show(chat)
    expect(order()).toEqual(['Context compacted', 'm1', 'Context compacted · was 120k', 'm2', 'Compacting context…'])
    await show({ ...chat, webMessages: 30 })
    expect(order()).toEqual(['m1', 'Context compacted · was 120k', 'm2', 'Compacting context…'])
  })
})
