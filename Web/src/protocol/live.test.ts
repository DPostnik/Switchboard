import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { applyLiveText, clearLiveTexts, emptyLive, hasLiveGap, mergeLive, parseLivePacket, settleLive, withLiveActivity, withLiveWork, type LiveChat, type LiveTextPacket } from './live'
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
    expect(live.texts).toEqual([{ message: 'm1', run: 7, text: fixture.text, done: true, early: [] }])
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
    expect(repeated.texts).toEqual([{ message: 'm1', run: 8, text: fixture.text, done: true, early: [] }])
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
