// @vitest-environment happy-dom
import { act } from 'react'
import { createRoot, type Root } from 'react-dom/client'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { setLanguage } from '../i18n'
import { s } from '../i18n/strings'
import type { RemoteBacklogCard, RemoteOverviewAction, RemoteOverviewCard, RemoteVerificationTrain } from '../protocol/types'
import { DirectActionsProvider, type DirectActionsClient } from './DirectActionsContext'
import { BacklogActions, ItemCard, ProjectCardForm, VerificationTrainStrip } from './OverviewCards'

const project = '33333333-3333-4333-8333-333333333333'
const digest = 'd'.repeat(64)
const macAction: RemoteOverviewAction = { id: 'sync', label: 'Sync it', confirm: true, blocker: 'mac' }

describe('A card action meant for the Mac', () => {
  let container: HTMLElement
  let root: Root
  const onAction = vi.fn()
  const confirm = vi.fn(async (action: string, target: string) => ({
    token: 'token', expiresAt: '2026-12-30T18:00:00Z', action, target: 'canonical:' + target, title: 'Run “Sync it” on the Mac?', effect: 'Effect', details: ['Card: Task'],
  }))
  const execute = vi.fn(async () => ({ ok: true }))
  const client = { confirmDangerousAction: confirm, executeDangerousAction: execute, listFolders: vi.fn() } as unknown as DirectActionsClient

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    setLanguage('en')
    vi.clearAllMocks()
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove() })

  const render = (patch: Partial<RemoteOverviewCard>, direct: boolean) => act(async () => {
    const card: RemoteOverviewCard = { id: 'M-1', kind: 'task', title: 'Task', digest, actions: [macAction], ...patch }
    const item = {
      key: 'k', category: 'questions' as const, kind: 'Task', title: 'Task', project: { id: project, name: 'switchboard' },
      actions: () => <ProjectCardForm card={card} online blocked={false} send="idle" submittedID={null} onAction={onAction} onUnlock={() => {}}>{null}</ProjectCardForm>,
    }
    const view = <ItemCard item={item} projectName={null} now={0} />
    root.render(direct ? <DirectActionsProvider transport={client}>{view}</DirectActionsProvider> : view)
  })
  const button = (label: string) => [...document.querySelectorAll('button')].find((item) => item.textContent === label)
  const click = (label: string) => act(async () => button(label)!.click())

  it('runs over Direct after the confirmation that the Mac wrote', async () => {
    await render({}, true)
    await click('Sync it')
    expect(confirm.mock.calls).toEqual([['run_overview_card_action', JSON.stringify({ actionID: 'sync', bodyVisible: true, cardID: 'M-1', digest, projectID: project })]])
    expect(document.body.textContent).toContain('Run “Sync it” on the Mac?')
    expect(execute).not.toHaveBeenCalled()
    await click(s('directConfirm'))
    expect(execute.mock.calls).toEqual([['run_overview_card_action', 'canonical:' + confirm.mock.calls[0]![1], 'token']])
    expect(onAction).not.toHaveBeenCalled()
  })

  it.each([
    ['choice', { choiceID: 'b' }],
    ['text', { inputText: 'Hello' }],
  ])('sends a %s in its own field', async (type, field) => {
    await render({ body: 'Hello', actions: [{ ...macAction, input: { type, prefillsBody: type === 'text', required: true, options: [{ id: 'a', label: 'A' }, { id: 'b', label: 'B' }] } }] }, true)
    await click('Sync it')
    if (type === 'choice') await act(async () => container.querySelectorAll<HTMLInputElement>('input[type="radio"]')[1]!.click())
    await click('Sync it')
    expect(JSON.parse(confirm.mock.calls[0]![1])).toEqual({ actionID: 'sync', bodyVisible: true, cardID: 'M-1', digest, projectID: project, ...field })
  })

  it.each([
    ['without Direct', {}, false, 'cardDirectOrMac'],
    ['for a parked browser tab without Direct', { kind: 'browser_assist' }, false, 'cardOnlyMac'],
    ['for a parked browser tab over Direct', { kind: 'browser_assist' }, true, 'cardOnlyMac'],
  ] as const)('stays locked %s', async (_, patch, direct, hint) => {
    await render(patch, direct)
    expect(button('Sync it')!.disabled).toBe(true)
    expect(container.textContent).toContain(s(hint))
  })

  it('still needs the whole text of the card', async () => {
    await render({ bodyOnMac: true, actions: [{ ...macAction, usesBody: true }] }, true)
    expect(button('Sync it')!.disabled).toBe(true)
  })
})

describe('An abandoned verification train', () => {
  let container: HTMLElement
  let root: Root
  const confirm = vi.fn(async (action: string, target: string) => ({
    token: 'token', expiresAt: '2027-01-01T18:00:00Z', action, target, title: 'Cancel the abandoned verification batch?', effect: 'Effect', details: [],
  }))
  const execute = vi.fn(async () => ({ ok: true }))
  const client = { confirmDangerousAction: confirm, executeDangerousAction: execute, listFolders: vi.fn() } as unknown as DirectActionsClient

  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    vi.clearAllMocks()
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  const render = (patch: Partial<RemoteVerificationTrain> | null, direct = true) => act(async () => {
    const entries = patch ? [{ id: project, projectName: 'Shop', train: { id: 'train-1', state: 'awaiting_install', taskCount: 2, ...patch } }] : []
    const view = <VerificationTrainStrip entries={entries} />
    root.render(direct ? <DirectActionsProvider transport={client}>{view}</DirectActionsProvider> : view)
  })
  const buttons = (label: string) => [...document.querySelectorAll('button')].filter((item) => item.textContent === label)

  it.each([['en', 'Cancel batch'], ['ru', 'Отменить пачку']] as const)('is cancelled after the confirmation of the Mac in %s', async (lang, label) => {
    setLanguage(lang)
    for (const canCancelOrphanTrain of [undefined, null, false]) {
      await render({ canCancelOrphanTrain })
      expect(buttons(label)).toEqual([])
    }
    await render({ canCancelOrphanTrain: true })
    await act(async () => buttons(label)[0]!.click())
    const target = JSON.stringify({ project, value: 'train-1' })
    expect(confirm.mock.calls).toEqual([['cancel_orphan_train', target]])
    expect(execute).not.toHaveBeenCalled()
    // The queue ended the train meanwhile; the open dialog stays.
    await render(null)
    await act(async () => document.querySelector<HTMLButtonElement>('.direct-confirm-button')!.click())
    expect(execute.mock.calls).toEqual([['cancel_orphan_train', target, 'token']])
    expect(container.querySelector('.verification-train-strip')).toBeNull()
    expect(document.querySelector('.direct-confirm-button')).toBeNull()
  })

  it('only says where the action works on the cloud site', async () => {
    setLanguage('en')
    await render({ canCancelOrphanTrain: true }, false)
    await act(async () => buttons('Cancel batch')[0]!.click())
    expect(document.body.textContent).toContain(s('directOnlyAction'))
    expect(confirm).not.toHaveBeenCalled()
  })
})

describe('The actions of a run card', () => {
  let container: HTMLElement
  let root: Root
  const onAction = vi.fn()
  beforeEach(() => {
    ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
    vi.clearAllMocks()
    container = document.body.appendChild(document.createElement('div'))
    root = createRoot(container)
  })
  afterEach(() => { act(() => root.unmount()); container.remove(); setLanguage('en') })

  it.each([['en', 'Take over', 'Already handling'], ['ru', 'Взять в работу', 'Уже делаю сам']] as const)('hand the work over at once and ask before a discard in %s', async (lang, takeOver, release) => {
    setLanguage(lang)
    const card: RemoteBacklogCard = { id: 'run-stopped:1', category: 'attention', tag: 'Stopped', title: 'Run', chips: [], questions: [], digest, actions: ['takeOver', 'releaseToUser', 'of_tomorrow'], secondaryActions: ['discard'] }
    await act(async () => root.render(<BacklogActions card={card} review={false} unavailable={false} send="idle" onAction={onAction} onReview={() => {}}>{null}</BacklogActions>))
    const buttons = () => [...container.querySelectorAll<HTMLButtonElement>('.attention-card-actions > button')]
    expect(buttons().map((item) => [item.textContent, item.classList.contains('primary')])).toEqual([[takeOver, true], [release, false]])
    for (const item of buttons()) await act(async () => item.click())
    expect(onAction.mock.calls).toEqual([['takeOver'], ['releaseToUser']])
    await act(async () => container.querySelector<HTMLButtonElement>('.action-overflow-trigger')!.click())
    await act(async () => document.querySelector<HTMLButtonElement>('[role="menuitem"]')!.click())
    expect(onAction).toHaveBeenCalledTimes(2)
    expect(container.querySelector('.item-confirm')!.textContent).toContain(s('backlogDiscardConfirmMessage'))
    await act(async () => buttons()[0]!.click())
    expect(onAction.mock.calls[2]).toEqual(['discard'])
  })
})
