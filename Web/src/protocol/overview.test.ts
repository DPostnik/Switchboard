// @vitest-environment happy-dom
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { act, createElement } from 'react'
import { createRoot } from 'react-dom/client'
import { renderToStaticMarkup } from 'react-dom/server'
import { describe, expect, it } from 'vitest'
import { HandoffPlanCard } from '../components/HandoffPlanCard'
import { setLanguage } from '../i18n'
import type { EngineLike } from '../components/engineLike'
import { actionBlocker, autonomyEvents, backlogItems, chatState, doneChats, isDoneEvent, isOpenEvent, isStale, needsYouCount, progressChats, safeLink, waitingCount, waitingEntries } from './overview'
import type { RemoteAutonomyEvent, RemoteBacklogItem, RemoteChat, RemoteDevice, RemoteHandoffPlan, RemoteOverview } from './types'

/** Also read by RemoteOverviewTests.swift: the Mac must publish exactly this. */
const overview = JSON.parse(readFileSync(resolve(__dirname, '../../../Tests/Fixtures/overview/overview-v1-published.json'), 'utf8')) as RemoteOverview
const now = Date.parse('2026-12-23T13:00:00Z')

function chat(id: string, extra: Partial<RemoteChat> = {}): RemoteChat {
  return { id, project: 'P1', title: id, running: false, messages: [], approvals: [], ...extra }
}

const device: RemoteDevice = {
  id: 'mac', owner: 'o', name: 'Mac', seen: '2026-12-23T13:00:00Z', projects: ['p1', 'p2'], revision: 1,
  snapshot: {
    version: 1,
    projects: [
      { id: 'p1', name: 'Jobs', overview, waiting: [{ id: 'pr', kind: 'pullRequest', title: '#1 Fix', state: 'checksFailed' }] },
      { id: 'p2', name: 'Hidden', hidden: true },
    ],
    chats: [
      chat('done-old', { state: { section: 'done', summary: 'All good' }, updated: '2026-12-23T10:00:00Z' }),
      chat('done-new', { state: { section: 'done' }, updated: '2026-12-23T12:00:00Z' }),
      chat('failed', { state: { section: 'waiting', reason: 'failed' }, updated: '2026-12-23T12:30:00Z' }),
      chat('approval', { state: { section: 'waiting', reason: 'approval' }, updated: '2026-12-23T09:00:00Z' }),
      chat('has-card', { state: { section: 'waiting', reason: 'pullRequest', ownCard: true } }),
      chat('queued', { state: { section: 'progress', reason: 'queued' } }),
      chat('routine', { state: { section: 'done', routine: true } }),
      chat('hidden', { project: 'P2', state: { section: 'waiting', reason: 'question' } }),
    ],
  },
}

describe('overview data', () => {
  it('lists cards, other items and chats by urgency, each thing once', () => {
    const entries = waitingEntries(device, now)
    expect(entries.map((entry) => (entry.kind === 'card' ? entry.card.id : entry.kind === 'chat' ? entry.chat.id : entry.item.id)))
      .toEqual(['R-0172', 'V-1521', 'M-0008', 'pr', 'approval', 'failed'])
    expect(progressChats(device).map((entry) => entry.chat.id)).toEqual(['queued'])
    expect(doneChats(device).map((entry) => entry.chat.id)).toEqual(['done-new', 'done-old'])
  })

  it('keeps everything of a hidden project out of the page and its count', () => {
    const attention = [{ id: 'att', kind: 'blocker', jobName: 'Job', text: 'Text', created: '2026-12-23T10:00:00Z', lastSeen: '2026-12-23T10:00:00Z', occurrences: 1 }]
    const waiting = [{ id: 'pr', kind: 'pullRequest', title: '#2', state: 'checksFailed' }]
    const [shown] = device.snapshot.projects
    const project = (hidden: boolean) => ({ ...device, snapshot: { ...device.snapshot, projects: [shown!, { id: 'p2', name: 'Other', hidden, overview, waiting, attention }] } }) as RemoteDevice
    expect(waitingEntries(project(true), now)).toEqual(waitingEntries(device, now))
    expect(waitingCount(project(true), now)).toBe(waitingCount(device, now))
    // The cards, the pull request, the important message and the question of the same project once it is shown.
    expect(waitingCount(project(false), now)).toBe(waitingCount(device, now) + overview.cards!.length + 3)
  })

  it('lists the latest autonomy events once and counts only the open ones', () => {
    const event = (id: string, minute: number): RemoteAutonomyEvent =>
      ({ id, kind: id === 'e0' ? 'userDecision' : 'digest', tone: 'success', title: id, needsAttention: id === 'e0', occurrences: 1, at: new Date(now - minute * 60_000).toISOString() })
    const many = Array.from({ length: 40 }, (_, index) => event(`e${index}`, index + 1))
    const shown = { ...device, snapshot: { ...device.snapshot, projects: [
      { id: 'a', name: 'A', autonomyEvents: many, waiting: [{ id: 'e0', kind: 'autonomyEvent', title: 'e0', state: 'warning' }] },
      { id: 'b', name: 'B', autonomyEvents: [event('latest', 0), event('e0', 1)] },
      { id: 'c', name: 'C', hidden: true, autonomyEvents: [event('hidden', 0)] },
    ], chats: [] } } as RemoteDevice
    const listed = autonomyEvents(shown).map(({ event }) => event.id)
    expect(listed).toEqual(['latest', ...many.slice(0, 29).map(({ id }) => id)])
    expect(autonomyEvents(shown, 'b').map(({ event }) => event.id)).toEqual(['latest', 'e0'])
    expect(waitingCount(shown, now)).toBe(1)
  })

  it('leaves operational events of a cached or older snapshot out of what waits', () => {
    const event = (id: string, kind: string): RemoteAutonomyEvent => ({ id, kind, tone: 'warning', title: id, needsAttention: true, occurrences: 1, at: '2026-12-23T12:00:00Z' })
    const events = ['queueBlocked', 'routineFailed', 'breakerOpened', 'userDecision'].map((kind) => event(kind, kind))
    const item = (id: string, kind = 'autonomyEvent') => ({ id, kind, title: id })
    const shown = { ...device, snapshot: { ...device.snapshot, chats: [], projects: [
      { id: 'a', name: 'A', autonomyEvents: events, waiting: [...events.map(({ id }) => item(id)), item('unlisted'), item('queueBlocked', 'notice')] },
    ] } } as RemoteDevice
    expect(waitingEntries(shown, now).map((entry) => entry.kind === 'item' && [entry.item.kind, entry.item.id]))
      .toEqual([['autonomyEvent', 'userDecision'], ['autonomyEvent', 'unlisted'], ['notice', 'queueBlocked']])
    expect(autonomyEvents(shown).filter(({ event }) => isOpenEvent(event)).map(({ event }) => event.id)).toEqual(['userDecision'])
    expect(autonomyEvents(shown)).toHaveLength(4)
  })

  it('counts what a release asks for and a kind of a newer Mac once, and only reports as done', () => {
    const event = (kind: string, fields: Partial<RemoteAutonomyEvent> = {}): RemoteAutonomyEvent => ({ id: kind, kind, tone: 'warning', title: kind, needsAttention: true, occurrences: 1, at: '2026-12-23T12:00:00Z', ...fields })
    const open = ['userDecision', 'manualLiveRequired', 'batchFailure', 'kindOfTomorrow'].map((kind) => event(kind))
    const settled = [event('resolvedFailure', { kind: 'batchFailure', resolved: true }), event('toldOnly', { kind: 'kindOfTomorrow', needsAttention: false })]
    const shown = { ...device, snapshot: { ...device.snapshot, chats: [], projects: [
      { id: 'a', name: 'A', autonomyEvents: [...open, ...settled], waiting: [...open, ...settled].map(({ id, title }) => ({ id, kind: 'autonomyEvent', title })) },
    ] } } as RemoteDevice
    expect(waitingEntries(shown, now).map((entry) => entry.kind === 'item' && entry.item.id)).toEqual(open.map(({ id }) => id))
    expect(needsYouCount(shown, now)).toBe(4)
    expect([...open, ...settled].filter(isDoneEvent)).toEqual([])
    const kinds = ['digest', 'deliverables', 'queueBlocked', 'queueWaiting', 'dailyLimit', 'routineFailed', 'breakerOpened', 'userDecision', 'manualLiveRequired', 'batchFailure', 'unknown']
    expect(kinds.filter((kind) => isDoneEvent(event(kind, { resolved: true })))).toEqual(['digest', 'deliverables'])
  })

  it('drops an expired card and calls day-old data out of date', () => {
    const later = Date.parse('2026-12-26T10:20:00Z')
    expect(waitingCount(device, later)).toBe(waitingCount(device, now) - 1)
    expect(isStale(overview, now)).toBe(false)
    expect(isStale(overview, later)).toBe(true)
  })

  it('works out the state of chats from a Mac that publishes none', () => {
    expect(chatState(chat('a', { running: true, approvals: [{ id: 'x', details: '', canAllow: true }] }))).toEqual({ section: 'waiting', reason: 'approval' })
    expect(chatState(chat('b', { running: true })).section).toBe('progress')
    expect(chatState(chat('c')).section).toBe('done')
  })

  it('keeps a button off when the Mac or a hidden text forbids it', () => {
    const [reply, captcha, meeting] = overview.cards!
    const reasons = (card: typeof reply, bodyVisible: boolean) => card.actions!.map((action) => actionBlocker(card, action, bodyVisible))
    // The form of `send_reply` shows the whole body itself.
    expect(reasons(reply, false)).toEqual([null, null])
    expect(reasons({ ...reply, body: null, bodyOnMac: true }, true)).toEqual(['bodyOnMac', null])
    expect(reasons(captcha, true)).toEqual(['mac', null])
    expect(reasons(meeting, true)).toEqual([null])
    const [send] = reply.actions!
    expect(actionBlocker(reply, { ...send, input: null }, false)).toBe('bodyHidden')
    expect(actionBlocker(reply, { ...send, input: null }, true)).toBeNull()
    expect(actionBlocker(reply, { ...send, input: { type: 'file' } }, true)).toBe('unknown')
    expect(actionBlocker(reply, { ...send, blocker: 'later' }, true)).toBe('unknown')
    expect(captcha.run?.state).toBe('notConfirmed')
  })

  it('opens https links only', () => {
    expect(safeLink(overview.cards![0].url)?.hostname).toBe('example.com')
    for (const url of ['http://example.com', 'javascript:alert(1)', 'file:///etc/passwd', 'nonsense', '', null]) expect(safeLink(url)).toBeNull()
  })
})

it('shows a closed handoff plan as closed, not as active', () => {
  setLanguage('en')
  const plan: RemoteHandoffPlan = {
    id: 'plan', title: 'Review', sourceChatID: 'done-old', completedCount: 1, totalSteps: 3, planImmutableDigest: 'd',
    autoAdvanceEnabled: true, steps: [],
  }
  const engine = { owner: 'o', isBlocked: () => false } as unknown as EngineLike
  const render = (extra: Partial<RemoteHandoffPlan>) => renderToStaticMarkup(
    createElement(HandoffPlanCard, { engine, device, chat: chat('done-old'), plan: { ...plan, ...extra } }))
  expect(render({})).toContain('Auto')
  const closed = render({ closed: true, finished: true })
  expect(closed).toContain('>closed</span>')
  expect(closed).not.toMatch(/Auto|1\/3/)
})

it('shows a step as not done only when the agent reported it', () => {
  ;(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true
  const engine = { owner: 'o', isBlocked: () => false } as unknown as EngineLike
  const step = (id: string, result?: string) => ({
    id, position: 1, title: id, targetProjectID: 'p', targetProjectName: 'p', prompt: 'p', status: 'completed', summary: 'not done', result,
  })
  const plan: RemoteHandoffPlan = {
    id: 'plan', title: 'Review', sourceChatID: 'done-old', completedCount: 2, totalSteps: 3, planImmutableDigest: 'd',
    autoAdvanceEnabled: true, pausedReason: 'userPaused', steps: [step('old'), step('done', 'done'), step('refused', 'not_done')],
  }
  for (const [language, done, notDone] of [['en', 'Done', 'Not done'], ['ru', 'Готов', 'Не выполнен']] as const) {
    setLanguage(language)
    const container = document.body.appendChild(document.createElement('div'))
    const root = createRoot(container)
    act(() => root.render(createElement(HandoffPlanCard, { engine, device, chat: chat('done-old'), plan })))
    act(() => container.querySelector<HTMLButtonElement>('button[aria-haspopup="dialog"]')!.click())
    const labels = [...document.querySelectorAll('.handoff-plan-step-status')].map((node) => [node.className, node.textContent])
    act(() => root.unmount())
    container.remove()
    expect(labels).toEqual([['handoff-plan-step-status', done], ['handoff-plan-step-status', done], ['handoff-plan-step-status not-done', notDone]])
  }
})

it('collects backlog items from visible projects and filters by project', () => {
  const item = (id: string, title: string): RemoteBacklogItem => ({ id, title, source: 'hub', readiness: 'ready', effort: 'light' })
  const withBacklog: RemoteDevice = {
    ...device,
    snapshot: {
      version: 1,
      chats: [],
      projects: [
        { id: 'p1', name: 'Switchboard', backlogItems: [item('i1', 'First')] },
        { id: 'p2', name: 'Hidden', hidden: true, backlogItems: [item('i2', 'Hidden item')] },
        { id: 'p3', name: 'Wiki', backlogItems: [item('i3', 'Second')] },
      ],
    },
  }
  expect(backlogItems(withBacklog).map(({ item: entry, project: owner }) => [owner.id, entry.id])).toEqual([['p1', 'i1'], ['p3', 'i3']])
  expect(backlogItems(withBacklog, 'p3').map(({ item: entry }) => entry.id)).toEqual(['i3'])
})
