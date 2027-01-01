import { describe, expect, it } from 'vitest'
import { mergeTranscript } from './messages'
import { Receipts, chatKey, creationKey, receiptKey } from './receipts'
import { parseInvalidation, presentMacs } from './realtime'
import { commands } from './commands'
import { waitingCount } from './overview'
import { agentTitle, applyDelta, changedChats, chatModels, chatRoles, compareSidebarChats, elapsedSeconds, expiryDate, favoriteChats, isChatUnread, listedChats, mergeFetched, newChatModels, newChatRoles, openAttentionItems, pruneReadCompletions, replaceDevice } from './snapshot'
import type { RemoteChat, RemoteDevice, RemoteSnapshotDelta } from './types'

const deviceID = '0a1b2c3d-1111-4222-8333-444455556666'

function chat(id: string, extra: Partial<RemoteChat> = {}): RemoteChat {
  return { id, project: 'p', title: id, running: false, messages: [], approvals: [], ...extra }
}

function device(revision: number, chats: RemoteChat[]): RemoteDevice {
  return { id: deviceID, owner: 'o', name: 'Mac', seen: '2026-11-06T10:00:00Z', projects: ['p'], revision, snapshot: { version: 1, projects: [], chats } }
}

function delta(revision: number, chats: RemoteChat[], order: string[]): RemoteSnapshotDelta {
  return { device: device(revision, []), chats, order }
}

describe('favorites', () => {
  it('lists pinned chats of shown projects only, like the Mac sidebar', () => {
    const value = device(1, [chat('a', { pinned: true, project: 'P' }), chat('b', { pinned: true, project: 'h' }), chat('c')])
    value.snapshot.projects = [{ id: 'p', name: 'Shown' }, { id: 'h', name: 'Hidden', hidden: true }]
    expect(favoriteChats(value).map((item) => item.id)).toEqual(['a'])
    expect(favoriteChats(undefined)).toEqual([])
  })
})

describe('snapshot delta merge', () => {
  it('keeps the project list when the Mac did not change it', () => {
    const previous = device(5, [chat('a')])
    previous.snapshot.projects = [{ id: 'p', name: 'Demo' }]
    const unchanged = delta(6, [], ['a'])
    delete unchanged.device.snapshot.projects
    expect(applyDelta(unchanged, previous).snapshot.projects).toEqual([{ id: 'p', name: 'Demo' }])
    expect(applyDelta(delta(7, [], ['a']), previous).snapshot.projects).toEqual([])
  })

  it('overlays changed chats on the previous ones in the published order', () => {
    const previous = device(5, [chat('a', { title: 'old a' }), chat('b')])
    const result = applyDelta(delta(6, [chat('a', { title: 'new a' }), chat('c')], ['c', 'a', 'b']), previous)
    expect(result.revision).toBe(6)
    expect(result.snapshot.chats.map((value) => value.id)).toEqual(['c', 'a', 'b'])
    expect(result.snapshot.chats[1].title).toBe('new a')
  })

  it('takes a new plan from a delta, keeps it for unchanged chats and drops a cleared one', () => {
    const plan = (status: string) => ({ turnID: 't', explanation: 'Why', steps: [{ title: 'Build', status }] })
    const first = applyDelta(JSON.parse(JSON.stringify(delta(1, [chat('a', { plan: plan('in_progress') }), chat('b')], ['a', 'b']))), undefined)
    expect(first.snapshot.chats[0].plan).toEqual(plan('in_progress'))
    const kept = applyDelta(delta(2, [chat('b', { running: true })], ['a', 'b']), first)
    expect(kept.snapshot.chats[0].plan).toEqual(plan('in_progress'))
    const advanced = applyDelta(delta(3, [chat('a', { plan: plan('failed') })], ['a', 'b']), kept)
    expect(advanced.snapshot.chats[0].plan).toEqual(plan('failed'))
    expect(applyDelta(delta(4, [chat('a')], ['a', 'b']), advanced).snapshot.chats[0].plan).toBeUndefined()
  })

  it('drops chats missing from the order and ignores order IDs without a payload', () => {
    const previous = device(5, [chat('a'), chat('b')])
    const result = applyDelta(delta(6, [], ['b', 'ghost']), previous)
    expect(result.snapshot.chats.map((value) => value.id)).toEqual(['b'])
  })

  it('never lets an older revision replace a newer one', () => {
    const previous = device(9, [chat('a', { title: 'newest' })])
    expect(applyDelta(delta(8, [chat('a', { title: 'stale' })], ['a']), previous)).toBe(previous)
  })

  it('applies a first delta without a previous state', () => {
    const result = applyDelta(delta(1, [chat('a')], ['a']), undefined)
    expect(result.snapshot.chats).toHaveLength(1)
  })

  it('replaces, adds and removes devices', () => {
    const one = replaceDevice([], deviceID, delta(1, [chat('a')], ['a']))
    expect(one).toHaveLength(1)
    const two = replaceDevice(one, deviceID, delta(2, [chat('b')], ['a', 'b']))
    expect(two[0].snapshot.chats.map((value) => value.id)).toEqual(['a', 'b'])
    expect(replaceDevice(two, deviceID, null)).toEqual([])
  })

  it('keeps a newer delta state over an older full fetch and filters unknown versions', () => {
    const current = [device(7, [chat('a')])]
    const fetched = [device(6, [])]
    expect(mergeFetched(current, fetched)[0].revision).toBe(7)
    expect(mergeFetched(current, [device(8, [])])[0].revision).toBe(8)
    expect(mergeFetched(current, [{ ...device(8, []), snapshot: { version: 2, projects: [], chats: [] } }])).toEqual([])
  })

  it('fills in the lists that the cloud carries only on the first project', () => {
    const roles = (name: string) => [{ id: 'reader', name: 'Reader' }, { id: 'developer', name }]
    const settings = (extra: object) => ({ options: { model: 'a' }, projectAccess: 'standard' as const, canEdit: true, ...extra })
    const projects = (name: string, model: string) => [
      { id: 'p', name: 'First', models: [{ id: 'a', name: model }], newChatModels: [{ id: 'b', name: model, agent: 'claude' }], settings: settings({ roles: roles(name) }) },
      { id: 'q', name: 'Second', sharesModels: true, settings: settings({ sharesRoles: true }) },
      { id: 'r', name: 'Older host' },
    ]
    const own = [{ id: 'reader', name: 'Strict' }]
    const fetched = device(5, [chat('a', { project: 'q', settings: settings({ sharesRoles: true }) }), chat('b', { settings: settings({ roles: own }) })])
    fetched.snapshot.projects = projects('Developer', 'One')
    const [full] = mergeFetched([], [fetched])
    expect(newChatModels(full.snapshot.projects[1]).map((model) => model.name)).toEqual(['One'])
    expect(full.snapshot.projects[1].models).toEqual(full.snapshot.projects[0].models)
    expect(full.snapshot.projects[1].settings?.roles).toEqual(roles('Developer'))
    expect(full.snapshot.projects[2].models).toBeUndefined()
    expect(full.snapshot.chats.map((value) => value.settings?.roles)).toEqual([roles('Developer'), own])

    const kept = delta(6, [], ['a', 'b'])
    delete kept.device.snapshot.projects
    const same = applyDelta(kept, full)
    expect(same.snapshot.projects).toBe(full.snapshot.projects)
    expect(same.snapshot.chats[0]).toBe(full.snapshot.chats[0])

    // The Mac sends only the project list when a list changes: the chats did not change in the cloud.
    const renamed = delta(7, [], ['a', 'b'])
    renamed.device.snapshot.projects = projects('Coder', 'Two')
    const next = applyDelta(renamed, same)
    expect(newChatModels(next.snapshot.projects[1]).map((model) => model.name)).toEqual(['Two'])
    expect(next.snapshot.chats.map((value) => value.settings?.roles)).toEqual([roles('Coder'), own])
    expect(next.snapshot.chats[1]).toBe(same.snapshot.chats[1])
  })

  it('reports changed chats and skips identical references', () => {
    const unchanged = chat('a')
    const before = device(1, [unchanged, chat('b')])
    const after = device(2, [unchanged, chat('b', { running: true }), chat('c')])
    expect([...changedChats(before, after)].sort()).toEqual(['b', 'c'])
  })

  it('lists all macOS and web chats, optionally filtered by project in macOS sidebar order', () => {
    const value = device(1, [
      chat('a', { web: true, project: 'p', updated: '2026-12-18T10:00:00Z', sidebarOrder: 2 }),
      chat('b', { project: 'p', updated: '2026-12-18T09:00:00Z', sidebarOrder: 0 }),
      chat('c', { project: 'p', updated: '2026-12-18T11:00:00Z' }),
      chat('d', { web: true, project: 'q', updated: '2026-12-18T08:00:00Z' }),
    ])
    expect(listedChats(value).map((item) => item.id)).toEqual(['a', 'b', 'c', 'd'])
    // Within a project: unordered chats first (newest first), then saved sidebarOrder ascending.
    expect(listedChats(value, 'P').map((item) => item.id)).toEqual(['c', 'b', 'a'])
    expect(listedChats(value, 'Q').map((item) => item.id)).toEqual(['d'])
    expect(compareSidebarChats(chat('x', { updated: '2026-12-18T12:00:00Z' }), chat('y', { updated: '2026-12-18T11:00:00Z' }))).toBeLessThan(0)
  })

  it('lists more than 20 macOS and web chats without truncation', () => {
    const many = Array.from({ length: 35 }, (_, index) =>
      chat(`chat-${index}`, {
        project: 'p',
        web: index % 5 === 0 ? true : undefined,
        updated: new Date(Date.UTC(2026, 11, 18, 12, 0, 0) - index * 60_000).toISOString(),
      }),
    )
    const value = device(1, many)
    expect(listedChats(value, 'p')).toHaveLength(35)
    expect(listedChats(value, 'p')[0].id).toBe('chat-0')
    expect(listedChats(value, 'p')[34].id).toBe('chat-34')
  })

  it('collects open attention items sorted by lastSeen and waiting chats including non-web chats', () => {
    const value: RemoteDevice = {
      ...device(1, [
        chat('web-idle', { web: true, project: 'p1' }),
        chat('desk-approval', { project: 'p1', approvals: [{ id: 'a1', details: 'Run ls', canAllow: true }] }),
        chat('web-question', {
          web: true,
          project: 'p2',
          interactions: [{ id: 'q1', kind: 'questions', questions: [], canAnswer: true, canDecline: false }],
        }),
      ]),
      snapshot: {
        version: 1,
        projects: [
          {
            id: 'p1',
            name: 'Alpha',
            attention: [{
              id: 'att-older', kind: 'runProblem', jobName: 'Nightly', text: 'Failed',
              created: '2026-12-16T08:00:00Z', lastSeen: '2026-12-16T09:00:00Z', occurrences: 1,
            }],
          },
          {
            id: 'p2',
            name: 'Beta',
            attention: [{
              id: 'att-newer', kind: 'blocker', jobName: 'Job search', text: 'Need decision',
              threadID: 'desk-approval', canRestoreChat: true,
              created: '2026-12-16T10:00:00Z', lastSeen: '2026-12-16T11:00:00Z', occurrences: 2,
            }],
          },
        ],
        chats: [
          chat('web-idle', { web: true, project: 'p1' }),
          chat('desk-approval', { project: 'p1', approvals: [{ id: 'a1', details: 'Run ls', canAllow: true }] }),
          chat('web-question', {
            web: true,
            project: 'p2',
            interactions: [{ id: 'q1', kind: 'questions', questions: [], canAnswer: true, canDecline: false }],
          }),
          chat('desk-handoff', {
            project: 'p1',
            handoffs: [{
              id: 'h1', targetProjectID: 'p2', targetProjectName: 'Beta',
              title: 'Follow up', prompt: 'Do the thing', createdAt: '2026-12-16T12:00:00Z',
            }],
          }),
        ],
      },
    }
    expect(listedChats(value).map((c) => c.id)).toEqual(['web-idle', 'desk-approval', 'web-question', 'desk-handoff'])
    expect(openAttentionItems(value).map((entry) => entry.item.id)).toEqual(['att-newer', 'att-older'])
    expect(waitingCount(value)).toBe(5)
    value.snapshot.projects[1]!.hidden = true
    expect(openAttentionItems(value).map((entry) => entry.item.id)).toEqual(['att-older'])
  })

  it('keeps acknowledged unread completions cleared across chat switches and re-shows newer turns', () => {
    const first = chat('c1', { unread: true, unreadCompletionID: 'turn:c1:1' })
    const second = chat('c2', { unread: true, unreadCompletionID: 'turn:c2:1' })
    const legacy = chat('c3', { unread: true })
    const key1 = chatKey(deviceID, first.id)

    expect(isChatUnread(first, undefined)).toBe(true)
    expect(isChatUnread(second, undefined)).toBe(true)
    expect(isChatUnread(legacy, 'turn:c3:1')).toBe(true)

    // Reading c1 optimistically clears its unread dot even after switching to c2 before Mac publishes.
    const acked: Record<string, string> = { [key1]: 'turn:c1:1' }
    expect(isChatUnread(first, acked[key1])).toBe(false)
    expect(isChatUnread(second, acked[chatKey(deviceID, second.id)])).toBe(true)

    // Unrelated snapshot update while Mac still reports turn:c1:1 retains the acknowledgement (no flicker).
    const beforeMacClear = [device(2, [first, second])]
    expect(pruneReadCompletions(acked, beforeMacClear)).toBe(acked)

    // Once Mac confirms c1 is read, the optimistic entry is pruned cleanly and c1 remains read.
    const afterMacClear = [device(3, [chat('c1'), second])]
    const prunedAfterClear = pruneReadCompletions(acked, afterMacClear)
    expect(prunedAfterClear).toEqual({})
    expect(isChatUnread(afterMacClear[0].snapshot.chats[0], prunedAfterClear[key1])).toBe(false)

    // If a newer assistant turn finishes later, c1 shows unread again even before pruning.
    const newerTurn = chat('c1', { unread: true, unreadCompletionID: 'turn:c1:2' })
    expect(isChatUnread(newerTurn, acked[key1])).toBe(true)
    expect(pruneReadCompletions(acked, [device(4, [newerTurn, second])])).toEqual({})
  })
})

describe('project choices', () => {
  it('prefers new-chat models and falls back to models', () => {
    expect(newChatModels({ id: 'p', name: 'P', models: [{ id: 'a', name: 'A' }] }).map((model) => model.id)).toEqual(['a'])
    expect(newChatModels({ id: 'p', name: 'P', models: [{ id: 'a', name: 'A' }], newChatModels: [{ id: 'b', name: 'B', agent: 'claude' }] }).map((model) => model.id)).toEqual(['b'])
  })

  it('maps agent tags to display titles', () => {
    expect(agentTitle({ agent: 'codex' })).toBe('Codex')
    expect(agentTitle({ agent: null })).toBe('Codex')
    expect(agentTitle({ agent: 'claude' })).toBe('Claude')
    expect(agentTitle({ agent: 'antigravity' })).toBe('Antigravity')
  })

  it('defaults the role to the project role and narrows standard catalogs to developer and operator', () => {
    const settings = { options: { model: 'm' }, projectAccess: 'standard' as const, canEdit: true, projectRole: 'dev', roles: [{ id: 'read', name: 'Read' }, { id: 'dev', name: 'Dev' }] }
    expect(newChatRoles({ id: 'p', name: 'P', settings }).defaultRole).toBe('dev')
    expect(newChatRoles({ id: 'p', name: 'P' })).toEqual({ roles: [], defaultRole: null })

    const fullCatalog = {
      options: { model: 'm' },
      projectAccess: 'standard' as const,
      canEdit: true,
      projectRole: 'reader',
      roles: [
        { id: 'reader', name: 'Reader' },
        { id: 'editor', name: 'Editor' },
        { id: 'developer', name: 'Developer' },
        { id: 'operator', name: 'Operator' },
      ],
    }
    expect(newChatRoles({ id: 'p', name: 'P', settings: fullCatalog })).toEqual({
      roles: [{ id: 'developer', name: 'Developer' }, { id: 'operator', name: 'Operator' }],
      defaultRole: 'developer',
    })

    const multiProject = {
      id: 'p',
      name: 'P',
      models: [
        { id: 'gpt-5', name: 'GPT-5' },
        { id: 'claude-sonnet', name: 'Sonnet', agent: 'claude' },
        { id: 'claude-opus', name: 'Opus', agent: 'claude' },
        { id: 'gemini-4', name: 'Gemini 4', agent: 'antigravity' },
      ],
    }
    expect(chatModels(multiProject, { agent: 'claude', settings: { ...fullCatalog, options: { model: 'claude-sonnet' } } }).map((m) => m.id))
      .toEqual(['claude-sonnet', 'claude-opus'])
    expect(chatModels(multiProject, { agent: null, settings: { ...fullCatalog, options: { model: 'gpt-5' } } }).map((m) => m.id))
      .toEqual(['gpt-5'])
    expect(chatRoles({ ...fullCatalog, options: { model: 'm', role: 'reader' } })).toEqual({
      roles: [{ id: 'reader', name: 'Reader' }, { id: 'developer', name: 'Developer' }, { id: 'operator', name: 'Operator' }],
      activeRole: 'reader',
    })
  })
})

describe('times', () => {
  it('computes elapsed time only while running', () => {
    const now = Date.parse('2026-11-06T10:01:05Z')
    expect(elapsedSeconds({ running: true, runningSince: '2026-11-06T10:00:00Z' }, now)).toBe(65)
    expect(elapsedSeconds({ running: false, runningSince: '2026-11-06T10:00:00Z' }, now)).toBeNull()
    expect(elapsedSeconds({ running: true, runningSince: 'garbage' }, now)).toBeNull()
  })

  it('expires a web chat 15 days after its last activity', () => {
    expect(expiryDate('2026-11-06T10:00:00Z')?.toISOString()).toBe('2026-11-21T10:00:00.000Z')
    expect(expiryDate(null)).toBeNull()
  })
})

describe('transcript merge', () => {
  it('keeps delivered images when full history replaces snapshot text and when live text advances', () => {
    const image = { id: 'photo', name: 'result.jpg', mimeType: 'image/jpeg', data: 'aW1hZ2U=' }
    const full = [{ id: 'm', seq: 1, role: 'assistant', text: 'full answer', images: [image] }]
    expect(mergeTranscript(full, [{ id: 'm', role: 'assistant', text: 'full' }])[0].images).toEqual([image])
    expect(mergeTranscript(full, [{ id: 'm', role: 'assistant', text: 'full answer and more' }])[0].images).toEqual([image])
    expect(mergeTranscript([{ ...full[0], images: undefined }], [{ id: 'm', role: 'assistant', text: 'full', images: [image], imageError: true }])[0])
      .toMatchObject({ images: [image], imageError: true })
  })

  it('uses full texts and appends newer snapshot messages', () => {
    const full = [{ id: 'm2', seq: 2, role: 'assistant', text: 'full answer' }, { id: 'm1', seq: 1, role: 'user', text: 'question' }]
    const snapshot = [{ id: 'm2', role: 'assistant', text: 'full…', truncated: true }, { id: 'm3', role: 'assistant', text: 'live' }]
    expect(mergeTranscript(full, snapshot).map((message) => [message.id, message.text])).toEqual([['m1', 'question'], ['m2', 'full answer'], ['m3', 'live']])
  })

  it('lets a longer complete streamed text win and falls back to the snapshot', () => {
    const full = [{ id: 'm1', seq: 1, role: 'assistant', text: 'part' }]
    expect(mergeTranscript(full, [{ id: 'm1', role: 'assistant', text: 'part and more' }])[0].text).toBe('part and more')
    expect(mergeTranscript(null, [{ id: 'm1', role: 'user', text: 'x', truncated: true }])[0]).toMatchObject({ truncated: true, full: false })
  })
})

describe('realtime payloads', () => {
  it('parses known invalidations and ignores the rest', () => {
    expect(parseInvalidation({ entity: 'device', device: deviceID.toUpperCase() })).toEqual({ entity: 'device', device: deviceID })
    expect(parseInvalidation({ entity: 'command', device: deviceID, id: 'A1B2C3D4-0000-4000-8000-0000000000AA', status: 'submitted' }))
      .toMatchObject({ id: 'a1b2c3d4-0000-4000-8000-0000000000aa', status: 'submitted' })
    expect(parseInvalidation({ entity: 'web', device: deviceID, chat: 'web:x' })).toMatchObject({ entity: 'web', chat: 'web:x' })
    expect(parseInvalidation({ entity: 'web', device: deviceID })).toBeNull()
    expect(parseInvalidation({ entity: 'command', device: deviceID, id: 'x' })).toBeNull()
    expect(parseInvalidation({ entity: 'exec', device: deviceID })).toBeNull()
    expect(parseInvalidation({ entity: 'device', device: 'mac' })).toBeNull()
    expect(parseInvalidation(null)).toBeNull()
  })

  it('reads Mac presence', () => {
    const macs = presentMacs({ 'mac:X': [{ role: 'mac', device: 'ABC' }], 'phone:y': [{ role: 'phone', device: 'y' }] })
    expect([...macs.keys()]).toEqual(['abc'])
  })
})

describe('receipts', () => {
  const base = { owner: 'o', device: deviceID, project: 'A1B2C3D4-0000-4000-8000-0000000000AA' }

  it('blocks only the command chat, or the project for new chats', () => {
    const send = commands.send(base, 'web:a', 'hi')
    const create = commands.create(base, 'hi', { model: 'm' })
    const receipts = new Receipts().record(send).record(create).record(send)
    expect(receipts.commands).toHaveLength(2)
    expect(receipts.blocking(chatKey(deviceID, 'web:a'))?.id).toBe(send.id)
    expect(receipts.blocking(chatKey(deviceID, 'web:b'))).toBeUndefined()
    expect(receiptKey(create)).toBe(creationKey(deviceID, base.project))
    expect(receipts.blocking(creationKey(deviceID, base.project))?.id).toBe(create.id)
  })

  it('resolves known commands and survives a storage round trip', () => {
    const send = commands.send(base, 'web:a', 'hi')
    const receipts = Receipts.parse(new Receipts([send]).serialize())
    expect(receipts.contains(send.id.toUpperCase())).toBe(true)
    const { receipts: next, removed } = receipts.resolve([send.id])
    expect(removed).toEqual([send.id])
    expect(next.serialize()).toBeNull()
    expect(Receipts.parse('not json').commands).toEqual([])
  })
})
