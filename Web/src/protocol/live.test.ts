import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { applyLiveText, clearLiveTexts, emptyLive, hasLiveGap, mergeLive, parseLivePacket, settleLive, withLiveActivity, withLiveWork, type LiveChat, type LiveTextPacket, type LiveWorkPacket } from './live'
import type { TranscriptMessage } from './messages'
import type { RemoteChat, WebMessage } from './types'

const device = '22222222-2222-4222-8222-222222222222'
// The Mac's packets for one message with emoji, combining marks and a split CRLF; RemoteLiveReplyTests.swift checks the same file.
const fixture = JSON.parse(readFileSync(new URL('../../../Tests/Fixtures/live-text.json', import.meta.url), 'utf8')) as {
  text: string
  packets: Record<string, string>[]
}
const parse = (packet: Record<string, string>) => parseLivePacket({ device, chat: 'c', ...packet }) as LiveTextPacket
const packets = fixture.packets.map(parse)
const apply = (values: LiveTextPacket[], live: LiveChat = emptyLive) => values.reduce(applyLiveText, live)
const part = (run: number, at: number, text: string, done = false, message = 'm1'): LiveTextPacket =>
  ({ kind: 'text', device, chat: 'c', message, run, at, text, done })
const row = (id: string, text: string, seq = 1): WebMessage => ({ id, seq, role: 'assistant', text })
const shown = (id: string, text: string, full = true): TranscriptMessage => ({ id, role: 'assistant', text, truncated: false, full })

describe('live text', () => {
  it('puts the text of the Mac together exactly', () => {
    const live = apply(packets)
    expect(live.texts).toEqual([{ message: 'm1', run: 7, text: fixture.text, done: true, startedAt: expect.any(String), early: [] }])
  })

  it('gives the same text for every order of the packets, with repeats', () => {
    const orders = [[...packets].reverse(), [...packets.slice(3), ...packets.slice(0, 3)], packets.flatMap((value) => [value, value])]
    for (let shift = 1; shift < packets.length; shift += 1) orders.push(packets.map((_, index) => packets[(index * 3 + shift) % packets.length]!))
    for (const order of orders) {
      const complete = apply([...order, ...packets])
      expect(complete.texts[0]).toMatchObject({ text: fixture.text, done: true })
      expect(hasLiveGap(complete)).toBe(false)
    }
  })

  it('stops before a lost packet and recovers with a repeat from the start', () => {
    const lost = apply(packets.filter((_, index) => index !== 2))
    expect(lost.texts[0]!.text).toBe(packets[0]!.text + packets[1]!.text)
    expect(lost.texts[0]!.done).toBe(false)
    expect(hasLiveGap(lost)).toBe(true)
    const repeated = apply([part(8, 0, fixture.text, true), packets[3]!], lost)
    expect(repeated.texts).toEqual([{ message: 'm1', run: 8, text: fixture.text, done: true, startedAt: expect.any(String), early: [] }])
  })

  it('shows a message the database lacks and hands over to its row', () => {
    const live = apply([part(1, 0, 'Hello '), part(1, 6, 'world')])
    const stored = [shown('old', 'Before')]
    expect(mergeLive(stored, live, true).map((message) => message.text)).toEqual(['Before', 'Hello world'])
    // An unfinished text continues an older row, but never replaces a longer or different one.
    expect(mergeLive([shown('m1', 'Hello')], live, true)[0]!.text).toBe('Hello world')
    expect(mergeLive([shown('m1', 'Hello world!')], live, true)[0]!.text).toBe('Hello world!')
    expect(mergeLive([shown('m1', 'Other')], live, true)[0]!.text).toBe('Other')
    expect(mergeLive([shown('m1', 'Hello')], live, false)[0]!.text).toBe('Hello')
    // The end of the message makes the live text final, also when it is shorter than the row.
    const done = applyLiveText(live, part(2, 0, 'Hi', true))
    expect(mergeLive([shown('m1', 'Hello')], done, true)[0]!.text).toBe('Hi')
    expect(settleLive(done, [row('m1', 'Hello')], true)).toBe(done)
    expect(settleLive(done, [row('m1', 'Hi')], true).texts).toEqual([])
  })

  it('trusts the database once the next message started or the turn ended', () => {
    // The last packet of m1 was lost, and its final text is shorter.
    const live = apply([part(1, 0, 'First  '), part(2, 0, 'Second', false, 'm2')])
    expect(mergeLive([shown('m1', 'First')], live, true).map((message) => message.text)).toEqual(['First', 'Second'])
    expect(settleLive(live, [row('m1', 'First')], true).texts.map((value) => value.message)).toEqual(['m2'])
    expect(settleLive(live, [row('m1', 'First'), row('m2', 'Second one')], false).texts).toEqual([])
    expect(settleLive(live, [], false)).toBe(live)
    const activity = { turn: 't', text: 'Bash', tool: '' }
    expect(clearLiveTexts({ ...live, activity })).toEqual({ texts: [], activity })
  })

  it('rejects malformed packets', () => {
    const good = { device, chat: 'c', ...fixture.packets[0] }
    expect(parseLivePacket(good)).not.toBeNull()
    for (const bad of [null, 'text', { ...good, device: 'x' }, { ...good, chat: '' }, { ...good, at: '-1' }, { ...good, at: '' }, { ...good, at: '1.5' },
      { ...good, run: 'x' }, { ...good, text: 5 }, { ...good, message: '' }, { ...good, kind: 'command' }]) expect(parseLivePacket(bad)).toBeNull()
  })

  it('shows the current action only for the turn it belongs to', () => {
    const chat = { id: 'c', running: true, turn: 't', activity: 'Old', progress: { turnID: 't', done: [], activeTool: 'Old' } } as unknown as RemoteChat
    const next = withLiveActivity(chat, { turn: 't', text: 'npm test', tool: 'Bash', at: '2026-12-29T12:00:00Z', stalledSince: '2026-12-29T11:58:00Z' })
    expect([next.activity, next.progress?.activeTool, next.lastActivityAt, next.stalledSince])
      .toEqual(['npm test', 'Bash', '2026-12-29T12:00:00Z', '2026-12-29T11:58:00Z'])
    const cleared = withLiveActivity(next, { turn: 't', text: 'npm test', tool: 'Bash', at: '2026-12-29T12:01:00Z', stalledSince: null })
    expect([cleared.lastActivityAt, cleared.stalledSince]).toEqual(['2026-12-29T12:01:00Z', null])
    const parsedActivity = parseLivePacket({ device, chat: 'c', kind: 'activity', turn: 't', text: 'Bash', tool: 'Bash', at: '2026-12-29T12:02:00Z', stalledSince: '' })
    expect(parsedActivity).toEqual({ kind: 'activity', device, chat: 'c', turn: 't', text: 'Bash', tool: 'Bash', at: '2026-12-29T12:02:00Z', stalledSince: null })
    expect(withLiveActivity(chat, { turn: 'earlier', text: 'x', tool: '' })).toBe(chat)
    expect(withLiveActivity({ ...chat, running: false }, { turn: 't', text: 'x', tool: '' }).activity).toBe('Old')
  })

  it('parses and merges live work and work_detail packets', () => {
    const phone = '33333333-3333-4333-8333-333333333333'
    const workData = JSON.stringify({
      subagents: [{ id: 's1', title: 'Audit', status: 'running', startedAt: '2026-12-29T10:00:00Z', activity: 'Reading live.ts' }],
      backgroundTasks: [{ id: 't1', kind: 'shell', title: 'Tests', status: 'running', startedAt: '2026-12-29T10:00:05Z', hasOutput: true }],
    })
    const parsedWork = parseLivePacket({ device, chat: 'c', kind: 'work', data: workData })
    expect(parsedWork?.kind).toBe('work')
    if (parsedWork?.kind === 'work') {
      const chat = { id: 'c', running: true, subagents: [{ id: 's1', title: 'Audit', status: 'running', startedAt: '2026-12-29T10:00:00Z', activity: 'Old' }] } as unknown as RemoteChat
      const merged = withLiveWork(chat, parsedWork)
      expect(merged.subagents?.[0]?.activity).toBe('Reading live.ts')
      expect(merged.backgroundTasks?.[0]?.id).toBe('t1')
      const cleared = withLiveWork(merged, { subagents: [], backgroundTasks: [] })
      expect(cleared.subagents).toBeNull()
      expect(cleared.backgroundTasks).toBeNull()
    }
    expect(parseLivePacket({ device, chat: 'c', kind: 'work', data: '' })).toEqual({
      kind: 'work', device, chat: 'c', subagents: [], backgroundTasks: [],
    })
    expect(parseLivePacket({ device, chat: 'c', kind: 'work', data: '{bad-json' })).toBeNull()

    const detailPacket = parseLivePacket({
      device, chat: 'c', kind: 'work_detail', phone, req: 'r1', target: 'task', id: 't1',
      data: JSON.stringify({ command: 'npm test', output: 'ok\n', outputTotalBytes: 3 }),
    })
    expect(detailPacket).toEqual({
      kind: 'work_detail', device, chat: 'c', phone, req: 'r1', target: 'task', id: 't1',
      detail: { command: 'npm test', output: 'ok\n', outputTotalBytes: 3 },
    })
    expect(parseLivePacket({ device, chat: 'c', kind: 'work_detail', phone: 'not-uuid', req: 'r1', target: 'task', id: 't1', data: '{}' })).toBeNull()
    expect(parseLivePacket({ device, chat: 'c', kind: 'work_detail', phone, req: 'r1', target: 'unknown', id: 't1', data: '{}' })).toBeNull()
  })

  it('parses queue_detail packets', () => {
    const packet = { device, chat: 'c', kind: 'queue_detail', phone: '33333333-3333-4333-8333-333333333333', req: 'r1', id: 'q-1' }
    const detail = { id: 'q-1', text: 'Full\ntext', baseHash: 'abc' }
    expect(parseLivePacket({ ...packet, data: JSON.stringify(detail) })).toEqual({ ...packet, detail })
    expect(parseLivePacket({ ...packet, data: '{"notFound":true}' })).toEqual({ ...packet, detail: { notFound: true } })
    expect(parseLivePacket({ ...packet, req: '', data: '{}' })).toBeNull()
    expect(parseLivePacket({ ...packet, phone: 'not-uuid', data: '{}' })).toBeNull()
    expect(parseLivePacket({ ...packet, data: '{bad-json' })).toBeNull()
    expect(parseLivePacket({ ...packet, data: JSON.stringify({ text: 'x'.repeat(48_000) }) })).toBeNull()
  })

  it('parses skills_list packets, which name a project instead of a chat', () => {
    const packet = { device, project: '44444444-4444-4444-8444-444444444444', kind: 'skills_list', phone: '33333333-3333-4333-8333-333333333333', req: 'r1' }
    const skill = { name: 'plan', invocation: '/plan ', description: 'Plan', origin: 'user' }
    expect(parseLivePacket({ ...packet, agent: 'claude', data: JSON.stringify({ skills: [skill, null, { name: 'broken' }], truncated: true }) }))
      .toEqual({ ...packet, detail: { skills: [skill], truncated: true } })
    expect(parseLivePacket({ ...packet, data: '{"skills":[]}' })).toEqual({ ...packet, detail: { skills: [] } })
    for (const bad of [{ data: '{}' }, { data: 'null' }, { data: '{bad' }, { data: '{"skills":[]}', project: 'p' }, { data: '{"skills":[]}', phone: 'p' }, { data: '{"skills":[]}', req: '' }]) {
      expect(parseLivePacket({ ...packet, ...bad })).toBeNull()
    }
  })

  it('parses archive_list and archive_chat packets and drops broken rows', () => {
    const packet = { device, phone: '33333333-3333-4333-8333-333333333333', req: 'r1' }
    const row = { id: 'a-1', project: 'P', title: 'Old', updated: '2026-12-01T00:00:00Z', agent: 'claude', snippet: 'found here', canSend: true, canDelete: false }
    const list = { ...packet, kind: 'archive_list', project: '' }
    expect(parseLivePacket({ ...list, data: JSON.stringify({ chats: [row, null, { id: 'x' }], offset: 0, total: 9, nextOffset: 1 }) }))
      .toEqual({ ...list, detail: { chats: [row], offset: 0, total: 9, nextOffset: 1 } })
    expect(parseLivePacket({ ...list, data: '{"chats":[],"offset":5,"total":5,"nextOffset":5}' })).toEqual({ ...list, detail: { chats: [], offset: 5, total: 5 } })

    const chat = { ...packet, kind: 'archive_chat', chat: 'a-1' }
    const message = { id: 'm', role: 'user', text: 'Hi' }
    expect(parseLivePacket({ ...chat, data: JSON.stringify({ chat: row, messages: [message, { id: 'n' }], before: 'm' }) }))
      .toEqual({ ...chat, detail: { chat: row, messages: [message], before: 'm' } })
    expect(parseLivePacket({ ...chat, data: '{"messages":[],"notFound":true}' })).toEqual({ ...chat, detail: { messages: [], notFound: true } })

    for (const bad of [{ data: 'null' }, { data: '{bad' }, { data: '{}' }, { phone: 'p' }, { req: '' }, { device: 'd' }]) {
      expect(parseLivePacket({ ...list, data: '{"chats":[],"offset":0,"total":0}', ...bad })).toBeNull()
      expect(parseLivePacket({ ...chat, data: '{"messages":[]}', ...bad })).toBeNull()
    }
  })

  it('parses backlog_cards packets and drops broken cards and fields', () => {
    const packet = { device, project: '', kind: 'backlog_cards', phone: '33333333-3333-4333-8333-333333333333', req: 'r1' }
    const card = { id: 'b-1', project: 'P', title: 'Fix it', source: 'hub', digest: 'd1', actions: ['defer'] }
    const full = { ...card, summary: 'Why', section: 'Web', file: 'BACKLOG.md', status: 'raw', effort: 'light', zone: 'green', added: '2026-12-01', phase: 'running', provenance: 'user', pendingInbox: true, needsAnswer: true, groomingFailed: true }
    expect(parseLivePacket({ ...packet, data: JSON.stringify({ cards: [full, null, { ...card, digest: '' }, { ...card, status: 5, pendingInbox: 'yes', actions: ['defer', 7] }], offset: 0, total: 9, nextOffset: 4 }) }))
      .toEqual({ ...packet, detail: { cards: [full, card], offset: 0, total: 9, nextOffset: 4 } })
    expect(parseLivePacket({ ...packet, data: '{"cards":[],"offset":5,"total":5,"nextOffset":5}' })).toEqual({ ...packet, detail: { cards: [], offset: 5, total: 5 } })
    for (const bad of [{ data: 'null' }, { data: '{bad' }, { data: '{}' }, { phone: 'p' }, { req: '' }, { device: 'd' }]) {
      expect(parseLivePacket({ ...packet, data: '{"cards":[],"offset":0,"total":0}', ...bad })).toBeNull()
    }
  })

  it('parses project_chats packets and drops broken rows', () => {
    const packet = { device, project: '44444444-4444-4444-8444-444444444444', kind: 'project_chats', phone: '33333333-3333-4333-8333-333333333333', req: 'r1' }
    const row = { id: 'c-1', project: 'P', title: 'Old', updated: '2026-12-01T00:00:00Z', running: false, restartWaiting: true, state: { section: 'progress', reason: 'restart' } }
    expect(parseLivePacket({ ...packet, data: JSON.stringify({ chats: [row, null, { id: 'x' }, { ...row, state: 'bad' }], offset: 0, total: 9, nextOffset: 4 }) }))
      .toEqual({ ...packet, detail: { chats: [row], offset: 0, total: 9, nextOffset: 4 } })
    expect(parseLivePacket({ ...packet, data: '{"chats":[],"offset":5,"total":5,"nextOffset":5}' })).toEqual({ ...packet, detail: { chats: [], offset: 5, total: 5 } })
    for (const bad of [{ data: 'null' }, { data: '{bad' }, { data: '{}' }, { project: 'p' }, { phone: 'p' }, { req: '' }, { device: 'd' }]) {
      expect(parseLivePacket({ ...packet, data: '{"chats":[],"offset":0,"total":0}', ...bad })).toBeNull()
    }
  })
})

describe('details of the Overview', () => {
  const target = { device, project: '44444444-4444-4444-8444-444444444444', phone: '33333333-3333-4333-8333-333333333333', req: 'r1' }
  const backlog = { project: target.project, item: 'b-1' }
  const body = { project: target.project, card: 'M-1', digest: 'd' }

  it('parses the source of a backlog task and drops what is empty', () => {
    const detail = { ...backlog, sourceText: 'Text', section: 'Later', file: 'docs/backlog.md', predictedFiles: ['a.swift'], protectedFiles: ['a.swift'], truncated: true }
    expect(parseLivePacket({ ...target, kind: 'backlog_detail', data: JSON.stringify(detail) })).toEqual({ kind: 'backlog_detail', ...target, detail })
    expect(parseLivePacket({ ...target, kind: 'backlog_detail', data: JSON.stringify({ ...backlog, sourceText: '', predictedFiles: [] }) })).toEqual({ kind: 'backlog_detail', ...target, detail: backlog })
  })

  it('parses the text of a card; without a text it has no body', () => {
    const packet = (value: object) => parseLivePacket({ ...target, kind: 'overview_card_body', data: JSON.stringify(value) })
    expect(packet({ ...body, body: 'Hello', truncated: false })).toEqual({ kind: 'overview_card_body', ...target, detail: { ...body, body: 'Hello' } })
    expect(packet({ ...body, body: '' })).toEqual({ kind: 'overview_card_body', ...target, detail: body })
  })

  it('refuses malformed details', () => {
    for (const bad of [{ data: '{bad' }, { data: 'null' }, { data: '{}' }, { project: 'p' }, { phone: 'p' }, { req: '' }, { device: 'd' }]) {
      expect(parseLivePacket({ ...target, kind: 'backlog_detail', data: JSON.stringify(backlog), ...bad })).toBeNull()
      expect(parseLivePacket({ ...target, kind: 'overview_card_body', data: JSON.stringify(body), ...bad })).toBeNull()
    }
  })
})

describe('details of a routine', () => {
  const target = { device, project: '44444444-4444-4444-8444-444444444444', phone: '33333333-3333-4333-8333-333333333333', req: 'r1' }
  const packet = (value: unknown, fields: object = {}) => parseLivePacket({ ...target, kind: 'routine_detail', job: 'j', data: JSON.stringify(value), ...fields })
  const empty = { project: target.project, job: 'j', runs: [], totalRuns: 0 }

  it('parses the settings and the runs, and drops broken rows and fields', () => {
    const run = { id: 'r-1', status: 'skipped', started: '2026-12-30T10:00:00Z', skippedCount: 3, skippedSince: '2026-12-29T10:00:00Z' }
    const detail = { ...empty, engineTitle: 'Codex', roleAudit: true, prompt: 'Text', browserSessionImport: '*', runs: [run], totalRuns: 3, hasMoreRuns: true }
    expect(packet({ ...detail, model: 5, runs: [{ ...run, chat: 1 }, null, { id: 'x' }] })).toEqual({ kind: 'routine_detail', ...target, detail })
    expect(packet({ ...empty, notFound: true })).toEqual({ kind: 'routine_detail', ...target, detail: { ...empty, notFound: true } })
  })

  it('refuses malformed details', () => {
    for (const bad of [{ data: '{bad' }, { data: 'null' }, { data: '{}' }, { project: 'p' }, { phone: 'p' }, { req: '' }, { device: 'd' }, { data: 'x'.repeat(200_000) }]) {
      expect(packet(empty, bad)).toBeNull()
    }
    expect(packet({ ...empty, runs: undefined })).toBeNull()
  })
})

describe('chat history and turn details', () => {
  const target = { device, chat: 'c', phone: '33333333-3333-4333-8333-333333333333', req: 'r1' }
  const history = { ...target, kind: 'chat_history' }
  const turn = { ...target, kind: 'turn_detail', turn: 'm2', section: 'actions' }
  const detailOf = (packet: object, data: object) => (parseLivePacket({ ...packet, data: JSON.stringify(data) }) as { detail: unknown } | null)?.detail

  it('parses a history page and drops broken rows and fields', () => {
    const message = { id: 'm1', role: 'user', text: 'Hi', at: '2026-12-01T10:00:00Z' }
    const answer = { id: 'm2', role: 'assistant', text: 'Hello', duration: 12, truncated: true }
    const summary = { id: 'm2', actions: 3, thinking: true, thinkingSeconds: 12, planDone: 1, planTotal: 2 }
    const page = { messages: [message, answer], turnSummaries: [summary, { id: 'm1', after: true }], compactions: [{ id: 'k', afterMessageID: 'm2', before: 10 }], before: 'm1', total: 60 }
    expect(parseLivePacket({ ...history, data: JSON.stringify(page) })).toEqual({ ...history, detail: page })
    expect(detailOf(history, { messages: [null, { id: 'x' }, { ...message, duration: -1 }], turnSummaries: [{ id: 'm2', actions: -3 }, {}], total: 1, before: '' }))
      .toEqual({ messages: [message], turnSummaries: [{ id: 'm2' }], total: 1 })
    expect(detailOf(history, { messages: [], total: 0, notFound: true })).toEqual({ messages: [], total: 0, notFound: true })
  })

  it('parses each section of a turn', () => {
    const step = { id: 's1', title: 'npm test', command: 'npm test', badge: 'Bash', status: 'failed', exitCode: -1, failed: true, seconds: 4, locations: ['a.ts:1'], hasDetail: true }
    const actions = { steps: [step], offset: 0, totalSteps: 50, nextOffset: 40 }
    expect(parseLivePacket({ ...turn, offset: '0', data: JSON.stringify(actions) })).toEqual({ ...turn, detail: actions })
    expect(detailOf(turn, { steps: [step, { id: 'x' }, null] })).toEqual({ steps: [step] })
    const output = { text: '', offset: 0, totalChars: 0, command: 'ls', status: 'completed', exitCode: 0, capped: true, archived: true }
    expect(detailOf({ ...turn, section: 'step', step: 's1' }, output)).toEqual(output)
    const plan = { plan: { explanation: 'Why', steps: [{ title: 'One', status: 'completed' }] } }
    expect(detailOf({ ...turn, section: 'plan' }, plan)).toEqual(plan)
  })

  it('drops a next page that does not come after this one', () => {
    for (const nextOffset of [0, 10, 9.5, -1, '20']) expect(detailOf({ ...turn, section: 'thinking' }, { text: 'a', offset: 10, nextOffset })).toEqual({ text: 'a', offset: 10 })
    expect(detailOf({ ...turn, section: 'thinking' }, { text: 'a', nextOffset: 0 })).toEqual({ text: 'a' })
    expect(detailOf({ ...turn, section: 'thinking' }, { text: 'a', offset: 10, nextOffset: 11 })).toEqual({ text: 'a', offset: 10, nextOffset: 11 })
  })

  it('refuses invalid packets', () => {
    const large = JSON.stringify({ messages: [], total: 0, text: 'x'.repeat(48_000) })
    for (const bad of [{ data: 'null' }, { data: '[]' }, { data: '{bad' }, { data: undefined }, { data: large }, { phone: 'p' }, { device: 'd' }, { chat: '' }, { req: '' }, { req: 'r'.repeat(65) }]) {
      expect(parseLivePacket({ ...history, data: '{"messages":[],"total":0}', ...bad })).toBeNull()
      expect(parseLivePacket({ ...turn, data: '{"steps":[]}', ...bad })).toBeNull()
    }
    for (const data of ['{"messages":[]}', '{"total":1}', '{"messages":[],"total":-1}']) expect(parseLivePacket({ ...history, data })).toBeNull()
    for (const bad of [{ turn: '' }, { turn: 't'.repeat(501) }, { section: 'diff' }, { section: 'step' }]) expect(parseLivePacket({ ...turn, data: '{}', ...bad })).toBeNull()
  })

  it('stamps an ISO timestamp on newly streamed assistant stage messages', () => {
    const live = applyLiveText(emptyLive, { kind: 'text', device, chat: 'c', message: 'stage-1', run: 1, at: 0, text: 'Inspecting files…', done: false })
    const merged = mergeLive([], live, true)
    expect(merged).toHaveLength(1)
    expect(merged[0]?.id).toBe('stage-1')
    expect(merged[0]?.at).toBeTruthy()
    expect(Number.isFinite(Date.parse(merged[0]!.at!))).toBe(true)
  })
})

describe('stuck turns, coding workers and a Mac that leaves', () => {
  const worker = { id: 'w1', goal: 'Fix', model: 'Opus', effort: 'high', status: 'running', currentTurn: 3, maxTurns: 45, startedAt: '2026-12-29T10:00:00Z' }

  it('carries whether the Mac can retry the stuck turn', () => {
    const packet = { device, chat: 'c', kind: 'activity', turn: 't', text: 'x', tool: '' }
    expect(parseLivePacket({ ...packet, canRetryStuckTurn: '1' })).toMatchObject({ canRetryStuckTurn: true })
    expect(parseLivePacket({ ...packet, canRetryStuckTurn: '' })).toMatchObject({ canRetryStuckTurn: false })
    expect(parseLivePacket(packet)).not.toHaveProperty('canRetryStuckTurn')
    const chat = { id: 'c', running: true, turn: 't', canRetryStuckTurn: true } as unknown as RemoteChat
    expect(withLiveActivity(chat, { turn: 't', text: '', tool: '', canRetryStuckTurn: false }).canRetryStuckTurn).toBe(false)
    expect(withLiveActivity(chat, { turn: 't', text: '', tool: '' }).canRetryStuckTurn).toBe(true)
  })

  it('merges coding workers and their details', () => {
    const work = parseLivePacket({ device, chat: 'c', kind: 'work', data: JSON.stringify({ subagents: [], backgroundTasks: [], codingWorkers: [worker] }) })
    expect(work).toMatchObject({ codingWorkers: [worker] })
    const chat = { id: 'c', codingWorkers: [{ ...worker, currentTurn: 1 }] } as unknown as RemoteChat
    expect(withLiveWork(chat, work as LiveWorkPacket).codingWorkers).toEqual([worker])
    expect(withLiveWork(chat, { subagents: [], backgroundTasks: [] }).codingWorkers).toBeNull()
    expect(parseLivePacket({ device, chat: 'c', kind: 'work_detail', phone: device, req: 'r', target: 'coding_worker', id: 'w1', data: '{"diffStat":"a | 1 +"}' }))
      .toMatchObject({ target: 'coding_worker', detail: { diffStat: 'a | 1 +' } })
  })

  it('parses why the Mac leaves', () => {
    const packet = { kind: 'host_status', device: device.toUpperCase(), reason: 'sleep', at: '2026-12-29T10:00:00Z' }
    expect(parseLivePacket(packet)).toEqual({ ...packet, device })
    expect(parseLivePacket({ ...packet, reason: 'bored' })).toBeNull()
    expect(parseLivePacket({ ...packet, device: 'x' })).toBeNull()
  })

  it('parses the load of the Mac and refuses impossible values', () => {
    const load = { cpuPercent: 70, memoryUsedBytes: 42 * 1024 ** 3, memoryTotalBytes: 64 * 1024 ** 3, heavyJobs: 1, buildRunning: true, queueCount: 2, at: '2026-12-31T10:00:00Z' }
    const parse = (change: Record<string, unknown> = {}) => parseLivePacket({ kind: 'host_load', device: device.toUpperCase(), data: JSON.stringify({ ...load, ...change }) })
    expect(parse()).toEqual({ kind: 'host_load', device, load })
    const { cpuPercent: _, ...first } = load
    expect(parse({ cpuPercent: undefined })).toEqual({ kind: 'host_load', device, load: first })
    expect(parse({ cpuPercent: null })).toEqual({ kind: 'host_load', device, load: first })
    for (const change of [{ cpuPercent: 101 }, { cpuPercent: -1 }, { cpuPercent: '70' }, { memoryUsedBytes: -1 }, { memoryUsedBytes: null }, { memoryTotalBytes: 0 },
      { heavyJobs: '1' }, { queueCount: -2 }, { buildRunning: 1 }, { at: undefined }]) expect(parse(change), JSON.stringify(change)).toBeNull()
    for (const packet of [{ device: 'x', data: JSON.stringify(load) }, { device, data: '{' }, { device, data: 'null' }, { device }]) {
      expect(parseLivePacket({ kind: 'host_load', ...packet })).toBeNull()
    }
  })
})
