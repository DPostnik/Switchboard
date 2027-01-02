// @vitest-environment happy-dom
import { createHash } from 'node:crypto'
import type { SupabaseClient } from '@supabase/supabase-js'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { DIRECT_META_NAME, DIRECT_ORIGIN_TOKEN_HEADER, readDirectCredentials, storeDirectCredentials } from '../direct'
import { FakeSocket, helloAck, stubDirectPage } from '../directFixtures'
import { Engine } from '../sync/engine'
import { describeError } from '../sync/errors'
import { RemoteError } from './api'
import { commands } from './commands'
import { confirmManualLiveTarget, DirectTailscaleTransport, directRestartLimitMs, settingsProposalActionTarget } from './directTransport'
import { SupabaseTransport } from './supabaseTransport'
import type { RealtimeHandlers } from './transport'
import type { RemoteChat, RemoteDevice } from './types'

const MAC = '22222222-2222-4222-8222-222222222222'
const PROJECT = '33333333-3333-4333-8333-333333333333'
const OWNER = 'direct:' + MAC
const MiB = 1024 * 1024
const bootstrap = { environmentId: MAC, protocolVersion: 1, webBuildId: 'build-1', directOwner: OWNER, bridgeState: 'bridge_offline' }

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } })
const failure = (status: number, errorCode: string) => json({ errorCode }, status)
const chat = (id: string, title = id): RemoteChat => ({ id, project: PROJECT, title, running: false, messages: [], approvals: [] } as unknown as RemoteChat)
const device = (revision: number, chats = [chat('a'), chat('b')]): RemoteDevice => ({
  id: MAC, owner: OWNER, name: 'Mac Studio', seen: '2026-12-30T10:00:00Z', revision, projects: [PROJECT],
  snapshot: { version: 1, projects: [{ id: PROJECT, name: 'switchboard' }], chats },
})
const envelope = (value: RemoteDevice) => json({ device: value, sshHost: 'mac.ts.net', sshUser: 'me', projects: { [PROJECT]: { projectRoot: '/p' } }, chats: { a: { cwd: '/p/a' } } })

type Answer = (init: RequestInit, url: URL) => Response | Promise<Response>
let answers: Record<string, Answer>
let calls: Array<{ method: string; path: string; init: RequestInit }>
const paths = () => calls.map((call) => `${call.method} ${call.path}`)

const callbacks = () => ({ onRevoked: vi.fn(), onProtocolMismatch: vi.fn(), onWebBuildChanged: vi.fn() })
const make = (options = callbacks()) => ({ ...options, transport: new DirectTailscaleTransport({ bootstrap, ...options }) })
const handlers = () => ({
  status: vi.fn(), ready: vi.fn(), presence: vi.fn(), changed: vi.fn(), liveStatus: vi.fn(), live: vi.fn(), voice: vi.fn(),
} satisfies RealtimeHandlers)
const signIn = () => { FakeSocket.last.open(); FakeSocket.last.receive(helloAck(MAC)) }
const packet = (type: string, payload: Record<string, string>) => FakeSocket.last.receive(JSON.stringify({ type, payload }))
const flush = async () => { for (let turn = 0; turn < 20; turn += 1) await Promise.resolve() }

beforeEach(() => {
  localStorage.clear()
  storeDirectCredentials('S-1', 'token-1')
  stubDirectPage(MAC)
  FakeSocket.all = []
  calls = []
  answers = { 'GET /api/v1/bootstrap': () => json(bootstrap) }
  vi.stubGlobal('WebSocket', FakeSocket)
  vi.stubGlobal('fetch', vi.fn(async (path: string, init: RequestInit = {}) => {
    const url = new URL(path, 'https://mac.ts.net'), method = init.method ?? 'GET'
    calls.push({ method, path, init })
    const answer = answers[`${method} ${url.pathname}`]
    if (!answer) throw new TypeError(`no answer for ${method} ${path}`)
    return answer(init, url)
  }))
})
afterEach(() => {
  document.head.querySelector(`meta[name="${DIRECT_META_NAME}"]`)?.remove()
  vi.unstubAllGlobals()
  vi.useRealTimers()
})

it('writes the target of installed changes as the Mac does', () => {
  expect(confirmManualLiveTarget('d2')).toBe('{"confirmDigest":"d2","kind":"installed_unpublished"}')
})

it('names a settings request like the Mac does, with sorted keys', () => {
  expect(settingsProposalActionTarget({ handle: 'H', digest: 'd1', chat: 'c' })).toBe('{"chat":"c","digest":"d1","handle":"H"}')
})

describe('Direct requests', () => {
  it('reads every endpoint with the cookie and the origin token', async () => {
    const { transport } = make()
    const rows = [{ id: 'm1', seq: 1, role: 'user', text: 'hi', updated: '2026-12-30T10:00:00.000Z' }]
    const id = '44444444-4444-4444-8444-444444444444'
    answers['GET /api/v1/snapshot'] = () => envelope(device(5))
    answers['GET /api/v1/commands'] = () => json([{ id }])
    answers[`GET /api/v1/commands/${id}`] = () => json({ id })
    answers['GET /api/v1/chats/activity'] = () => json({ a: '2026-12-30T10:00:00Z' })
    answers['GET /api/v1/chats/web%3Aa%2F1/messages'] = (_, url) => url.searchParams.get('mode') === 'probe' ? json({ count: 1 }) : json(rows)

    expect(await transport.owner()).toBe(OWNER)
    await transport.checkSchema()
    expect((await transport.devices())[0]?.revision).toBe(5)
    expect(transport.metadata).toMatchObject({ sshHost: 'mac.ts.net', sshUser: 'me', sshHostPublicKey: null, chats: { a: { cwd: '/p/a' } } })
    expect(await transport.commands(MAC)).toEqual([{ id }])
    expect(await transport.command(id.toUpperCase())).toEqual({ id })
    expect(await transport.webChats(MAC)).toEqual({ a: '2026-12-30T10:00:00Z' })
    expect((await transport.webMessages(MAC, 'web:a/1')).map((row) => row.id)).toEqual(['m1'])
    await transport.webMessages(MAC, 'web:a/1', '2026-12-30T10:00:00.000Z')
    await transport.webMessageIndex(MAC, 'web:a/1')
    await transport.webMessagesByIDs(MAC, 'web:a/1', Array.from({ length: 101 }, (_, index) => `m${index}`))
    expect(await transport.webMessagesProbe(MAC, 'web:a/1')).toEqual({ count: 1, maxUpdated: null })

    expect(calls.slice(6).map((call) => new URL(call.path, 'https://x').search.slice(0, 40))).toEqual([
      '?since=2026-12-30T10%3A00%3A00.000Z', '?mode=index', expect.stringMatching(/^\?ids=m0%2Cm1/), '?ids=m100', '?mode=probe',
    ])
    for (const { init } of calls) {
      expect(new Headers(init.headers).get(DIRECT_ORIGIN_TOKEN_HEADER)).toBe('token-1')
      expect(init.credentials).toBe('same-origin')
    }
  })

  it('takes 404 as absence and keeps other failures apart', async () => {
    const { transport, onRevoked } = make()
    answers['GET /api/v1/commands/44444444-4444-4444-8444-444444444444'] = () => failure(404, 'not_found')
    answers['GET /api/v1/chats/x/messages'] = () => failure(404, 'not_found')
    answers['GET /api/v1/snapshot'] = () => failure(503, 'unavailable')
    expect(await transport.command('44444444-4444-4444-8444-444444444444')).toBeNull()
    expect(await transport.webMessages(MAC, 'x')).toEqual([])
    expect(await transport.webMessagesProbe(MAC, 'x')).toEqual({ count: 0, maxUpdated: null })
    const error = await transport.devices().catch((value: unknown) => value)
    expect(error).toMatchObject({ kind: 'request', status: 503 })
    expect(JSON.stringify(describeError(error))).not.toContain('Supabase')
    await expect(transport.commands(MAC)).rejects.toMatchObject({ kind: 'request', status: 0 })
    await expect(transport.command('nope')).rejects.toMatchObject({ kind: 'invalid' })
    expect(onRevoked).not.toHaveBeenCalled()
  })

  it('forgets the pairing on 401 and reports it once', async () => {
    const { transport, onRevoked } = make()
    answers['GET /api/v1/commands'] = () => failure(401, 'unauthorized')
    await expect(transport.commands(MAC)).rejects.toMatchObject({ kind: 'signedOut', status: 401 })
    expect(readDirectCredentials()).toBeNull()
    await expect(transport.commands(MAC)).rejects.toMatchObject({ kind: 'signedOut' })
    await expect(transport.owner()).rejects.toMatchObject({ kind: 'signedOut' })
    expect(onRevoked).toHaveBeenCalledOnce()
    expect(calls).toHaveLength(1)
  })

  it('reports another protocol version and a new web build', async () => {
    const { transport, onProtocolMismatch, onWebBuildChanged } = make()
    await transport.checkSchema()
    expect(onWebBuildChanged).not.toHaveBeenCalled()
    answers['GET /api/v1/bootstrap'] = () => json({ ...bootstrap, webBuildId: 'build-2' })
    await transport.checkSchema()
    await transport.checkSchema()
    expect(onWebBuildChanged).toHaveBeenCalledOnce()
    answers['GET /api/v1/bootstrap'] = () => json({ ...bootstrap, protocolVersion: 2 })
    await expect(transport.checkSchema()).rejects.toMatchObject({ kind: 'setup' })
    expect(onProtocolMismatch).toHaveBeenCalledWith(2)
  })

  it('settles a command by the status of its insert', async () => {
    const { transport } = make()
    const command = commands.send({ owner: OWNER, device: MAC, project: PROJECT }, 'a', 'hello')
    const submit = async (answer: Answer) => {
      answers['POST /api/v1/commands'] = answer
      return transport.submit(command).then(() => 'stored', (error: RemoteError) => error.kind)
    }
    expect(await submit(() => json(command, 201))).toBe('stored')
    expect(JSON.parse(String(calls[0]!.init.body))).toMatchObject({ id: command.id, device: MAC, kind: 'send', text: 'hello' })
    expect(await submit(() => failure(409, 'duplicate'))).toBe('stored')
    expect(await submit(() => failure(400, 'invalid_command'))).toBe('notStored')
    expect(await submit(() => failure(500, 'internal_error'))).toBe('uncertain')
    expect(await submit(() => { throw new TypeError('offline') })).toBe('uncertain')
    expect(calls).toHaveLength(5)
    expect(await submit(() => failure(401, 'unauthorized'))).toBe('notStored')
  })
})

describe('Direct changes', () => {
  const start = async (revision: number) => {
    const { transport } = make()
    const events = handlers()
    await transport.subscribe('tab', events)
    signIn()
    answers['GET /api/v1/snapshot'] = () => envelope(device(revision))
    await transport.devices()
    calls = []
    return transport
  }

  it('never takes null for a device that is gone', async () => {
    const transport = await start(5)
    answers['GET /api/v1/changes'] = () => json(null)
    expect(await transport.changes(MAC, 5)).toMatchObject({ device: { id: MAC, revision: 5 }, chats: [], order: ['a', 'b'] })
    expect(paths()).toEqual(['GET /api/v1/changes?since=5'])

    // The server does not know revision 3: everything is read again.
    expect(await transport.changes(MAC, 3)).toMatchObject({ device: { revision: 5 }, chats: [{ id: 'a' }, { id: 'b' }], order: ['a', 'b'] })
    expect(paths().slice(1)).toEqual(['GET /api/v1/changes?since=3', 'GET /api/v1/snapshot'])
  })

  it('applies a delta and compares the next null with it', async () => {
    const transport = await start(5)
    const next = device(6)
    answers['GET /api/v1/changes'] = () => json({ device: { ...next, snapshot: { ...next.snapshot, chats: [] } }, chats: [chat('b', 'new')], order: ['b'] })
    expect(await transport.changes(MAC, 5)).toMatchObject({ device: { revision: 6 }, chats: [{ title: 'new' }], order: ['b'] })
    answers['GET /api/v1/changes'] = () => json(null)
    expect(await transport.changes(MAC, 6)).toMatchObject({ device: { revision: 6 }, chats: [], order: ['b'] })
    expect(paths()).not.toContain('GET /api/v1/snapshot')
  })

  it('takes the state of a server that started over from a lower revision', async () => {
    const transport = await start(100)
    answers['GET /api/v1/changes'] = () => json(null)
    answers['GET /api/v1/snapshot'] = () => envelope(device(51, [chat('c')]))
    packet('changed', { entity: 'device', device: MAC, revision: '51' })
    const delta = await transport.changes(MAC, 100)
    expect(delta).toMatchObject({ chats: [{ id: 'c' }], order: ['c'] })
    const revision = delta!.device.revision!
    // The engine never replaces a newer revision with an older one.
    expect(revision).toBeGreaterThan(100)
    calls = []
    await transport.changes(MAC, revision)
    expect(paths()).toEqual(['GET /api/v1/changes?since=51'])
  })
})

describe('Direct attachments', () => {
  const size = 9 * MiB
  const file = () => new File([new Uint8Array(size).fill(7)], 'notes.bin')
  const digest = createHash('sha256').update(new Uint8Array(size).fill(7)).digest('hex')
  const newCommand = () => commands.send({ owner: OWNER, device: MAC, project: PROJECT }, 'a', 'file')
  const noSleep = async () => {}
  let chunks: Map<string, number>
  let commit: Answer

  beforeEach(() => {
    chunks = new Map()
    commit = () => json({})
    vi.mocked(fetch).mockImplementation(async (input, init = {}) => {
      const path = String(input)
      calls.push({ method: init.method ?? 'GET', path, init })
      const [, , , , , action, index] = path.split('/')
      if (action === 'commit') return commit(init, new URL(path, 'https://x'))
      chunks.set(index!, (init.body as Blob).size)
      return new Response(null, { status: 204 })
    })
  })

  it('sends the name, 4 MiB chunks and a commit, and retries transient failures', async () => {
    const { transport } = make()
    const command = newCommand(), progress = vi.fn(), sleep = vi.fn(noSleep)
    let refusals = 2
    commit = () => refusals-- > 0 ? failure(503, 'unavailable') : json({})
    const forget = await transport.uploadAttachment(command, { file: file(), anyFile: true, progress }, sleep)
    expect([...chunks]).toEqual([['name', 9], ['0', 4 * MiB], ['1', 4 * MiB], ['2', MiB]])
    expect(calls.filter((call) => call.path.endsWith('/commit'))).toHaveLength(3)
    expect(sleep).toHaveBeenCalledTimes(2)
    expect(JSON.parse(String(calls.at(-1)!.init.body))).toEqual({ mediaType: 'application/octet-stream', byteCount: size, sha256: digest })
    expect(calls.every((call) => call.path.startsWith(`/api/v1/attachments/${command.attachment_ids![0]}/`))).toBe(true)
    expect(calls.every((call) => new Headers(call.init.headers).get(DIRECT_ORIGIN_TOKEN_HEADER) === 'token-1')).toBe(true)
    expect(progress).toHaveBeenLastCalledWith(1)
    const records = () => Object.keys(localStorage).filter((key) => key.startsWith('switchboard.upload.'))
    expect(records()).toHaveLength(1)
    forget()
    expect(records()).toHaveLength(0)
  })

  it('resumes an interrupted upload, and starts it again when the Mac lost the chunks', async () => {
    const { transport } = make()
    const first = newCommand(), upload = { file: file(), anyFile: true, progress: () => {} }
    commit = () => failure(403, 'later')
    await expect(transport.uploadAttachment(first, upload, noSleep)).rejects.toMatchObject({ status: 403 })
    chunks.clear()
    commit = () => json({})
    const second = newCommand()
    await transport.uploadAttachment(second, upload, noSleep)
    expect(second.id).toBe(first.id)
    expect(second.attachment_ids).toEqual(first.attachment_ids)
    expect(chunks.size).toBe(0)

    let lost = true
    commit = () => { if (!lost) return json({}); lost = false; return failure(400, 'missing_chunk') }
    await transport.uploadAttachment(newCommand(), upload, noSleep)
    expect([...chunks.keys()]).toEqual(['name', '0', '1', '2'])
  })

  it('forgets an upload the Mac refused for good', async () => {
    const { transport } = make()
    commit = () => failure(400, 'type_mismatch')
    await expect(transport.uploadAttachment(newCommand(), { file: file(), anyFile: true, progress: () => {} }, noSleep)).rejects.toMatchObject({ status: 400 })
    expect(calls.filter((call) => call.path.endsWith('/commit'))).toHaveLength(1)
    expect(Object.keys(localStorage).some((key) => key.startsWith('switchboard.upload.'))).toBe(false)
  })
})

describe('Direct originals', () => {
  const bytes = new TextEncoder().encode('original')
  const image = createHash('sha256').update(bytes).digest('hex') + '.png'

  it('downloads through the signed link without the origin token or a command', async () => {
    const { transport } = make()
    const engine = new Engine(transport, OWNER)
    answers[`GET /api/v1/attachments/${image}/token`] = (_, url) => json({ url: `/api/v1/attachments-signed?id=${url.searchParams.get('image')}&chat=${url.searchParams.get('chat')}` })
    answers['GET /api/v1/attachments-signed'] = () => new Response(bytes, { headers: { 'Content-Type': 'image/png' } })
    const blob = await engine.downloadOriginal(MAC, PROJECT, 'a', image)
    expect(await blob.text()).toBe('original')
    expect(paths()).toEqual([`GET /api/v1/attachments/${image}/token?chat=a&image=${image}`, `GET /api/v1/attachments-signed?id=${image}&chat=a`])
    expect(calls[1]!.init).toEqual({ credentials: 'same-origin' })
  })

  it('refuses other bytes, another origin and an expired link, and keeps the pairing', async () => {
    const { transport, onRevoked } = make()
    const command = commands.original({ owner: OWNER, device: MAC, project: PROJECT }, 'a', image)
    let link = '/api/v1/attachments-signed?id=1'
    answers[`GET /api/v1/attachments/${image}/token`] = () => json({ url: link })
    answers['GET /api/v1/attachments-signed'] = () => new Response('other')
    await expect(transport.fetchOriginal(command, image)).rejects.toThrow('hash_mismatch')
    answers['GET /api/v1/attachments-signed'] = () => failure(401, 'unauthorized')
    await expect(transport.fetchOriginal(command, image)).rejects.toMatchObject({ status: 401 })
    link = 'https://example.com/file'
    await expect(transport.fetchOriginal(command, image)).rejects.toMatchObject({ kind: 'invalid' })
    expect(onRevoked).not.toHaveBeenCalled()
    expect(readDirectCredentials()).not.toBeNull()
  })
})

describe('Direct events', () => {
  const open = async () => {
    const made = make(), events = handlers()
    await made.transport.subscribe('tab', events)
    signIn()
    return { ...made, events }
  }

  it('passes packets on and sends its own with the environment as device', async () => {
    const { transport, events } = await open()
    expect(JSON.parse(FakeSocket.last.sent[0]!)).toEqual({ type: 'hello', originToken: 'token-1' })
    expect(events.status.mock.calls).toEqual([['subscribed']])
    expect(events.liveStatus.mock.calls).toEqual([['subscribed']])
    expect(events.presence).toHaveBeenLastCalledWith(new Map([[MAC, null]]))
    for (const type of ['changed', 'live', 'voice'] as const) {
      packet(type, { device: MAC, kind: type })
      expect(events[type]).toHaveBeenLastCalledWith({ device: MAC, kind: type })
    }
    packet('restart', { device: MAC, status: 'pending' })
    expect(events.presence).toHaveBeenLastCalledWith(new Map([[MAC, 'pending']]))
    packet('restart', { device: MAC, status: 'none' })
    expect(events.presence).toHaveBeenLastCalledWith(new Map([[MAC, null]]))
    packet('later', {})

    await transport.sendLive({ kind: 'watch', device: '', chat: '' })
    await transport.sendVoice({ kind: 'start', device: MAC })
    expect(FakeSocket.last.sent.slice(1).map((text) => JSON.parse(text) as unknown)).toEqual([
      { type: 'live', payload: { kind: 'watch', device: MAC, chat: '' } }, { type: 'voice', payload: { kind: 'start', device: MAC } },
    ])
    transport.unsubscribe()
    expect(FakeSocket.last.closed).toBe(true)
    await expect(transport.sendLive({})).rejects.toThrow()
  })

  it('ends the pairing on 4001', async () => {
    const { onRevoked } = await open()
    FakeSocket.last.end(4001)
    expect(onRevoked).toHaveBeenCalledOnce()
    expect(readDirectCredentials()).toBeNull()
  })

  it('announces a restart on 1012, holds reads until the Mac is back and never sends a command meanwhile', async () => {
    vi.useFakeTimers()
    const { transport, events } = await open()
    answers['GET /api/v1/commands'] = () => json([])
    FakeSocket.last.end(1012)
    expect(events.presence).toHaveBeenLastCalledWith(new Map([[MAC, 'restarting']]))
    expect(events.liveStatus).toHaveBeenLastCalledWith('lost')
    expect(events.status).toHaveBeenCalledTimes(1)
    const read = transport.commands(MAC)
    await flush()
    expect(paths()).not.toContain('GET /api/v1/commands')
    await expect(transport.submit(commands.send({ owner: OWNER, device: MAC, project: PROJECT }, 'a', 'x'))).rejects.toMatchObject({ kind: 'notStored' })

    await vi.advanceTimersByTimeAsync(1000)
    signIn()
    expect(await read).toEqual([])
    expect(events.presence).toHaveBeenLastCalledWith(new Map([[MAC, null]]))
    expect(events.status.mock.calls).toEqual([['subscribed'], ['subscribed']])
    await vi.advanceTimersByTimeAsync(directRestartLimitMs)
    expect(events.status).toHaveBeenCalledTimes(2)
  })

  it('reports a Mac that does not return from its restart', async () => {
    vi.useFakeTimers()
    const { transport, events } = await open()
    FakeSocket.last.end(1012)
    const read = expect(transport.commands(MAC)).rejects.toMatchObject({ kind: 'request' })
    await vi.advanceTimersByTimeAsync(directRestartLimitMs)
    expect(events.status).toHaveBeenLastCalledWith('failed')
    await read
  })

  it('reports another lost connection at once and asks whether the pairing still holds', async () => {
    const { events, onRevoked } = await open()
    answers['GET /api/v1/bootstrap'] = () => failure(401, 'unauthorized')
    FakeSocket.last.end(1006)
    expect(events.status).toHaveBeenLastCalledWith('failed')
    await vi.waitFor(() => expect(onRevoked).toHaveBeenCalledOnce())
  })
})

describe('Engine', () => {
  it('synchronizes over the Direct transport and talks only to the Mac', async () => {
    const { transport } = make()
    const engine = new Engine(transport, OWNER)
    expect(engine.api).toBe(transport)
    answers['GET /api/v1/snapshot'] = () => envelope(device(5))
    answers['GET /api/v1/commands'] = () => json([])
    answers['GET /api/v1/chats/activity'] = () => json({})
    engine.start()
    await vi.waitFor(() => expect(FakeSocket.all).toHaveLength(1))
    signIn()
    await vi.waitFor(() => expect(engine.getState()).toMatchObject({ connection: 'connected', synced: true }))
    expect([...engine.getState().macs]).toEqual([[MAC, null]])

    // A `null` answer to a change keeps the device.
    answers['GET /api/v1/changes'] = () => json(null)
    packet('changed', { entity: 'device', device: MAC, revision: '5' })
    await vi.waitFor(() => expect(paths()).toContain('GET /api/v1/changes?since=5'))
    await flush()
    expect(engine.getState().devices.map((value) => value.snapshot.chats.map((item) => item.id))).toEqual([['a', 'b']])

    FakeSocket.last.end(1012)
    expect(engine.getState()).toMatchObject({ connection: 'connected' })
    expect(engine.getState().macs.get(MAC)).toBe('restarting')
    engine.stop()
    expect(calls.every((call) => call.path.startsWith('/api/v1/'))).toBe(true)
  })
})

describe('SupabaseTransport', () => {
  const setUp = () => {
    const log: unknown[] = []
    const channel = (name: string) => {
      const listeners: Record<string, (value: unknown) => void> = {}
      const stub = {
        name, listeners, status: (_value: string, _error?: Error) => {},
        on(type: string, filter: { event?: string }, callback: (value: unknown) => void) { listeners[filter.event ?? type] = callback; return stub },
        subscribe(callback: (value: string, error?: Error) => void) { stub.status = callback; return stub },
        presenceState: () => ({ mac: [{ role: 'mac', device: MAC.toUpperCase(), restart: 'pending' }] }),
        track: async (meta: unknown) => { log.push(['track', meta]) },
        untrack: async () => { log.push(['untrack']) },
        send: async (message: unknown) => { log.push([name, message]); return 'ok' },
      }
      return stub
    }
    const channels: ReturnType<typeof channel>[] = []
    const client = {
      auth: { signOut: async (options: unknown) => { log.push(['signOut', options]) } },
      realtime: { setAuth: async () => { log.push(['setAuth']) }, disconnect: async () => { log.push(['disconnect']) } },
      channel: (name: string, options: unknown) => { log.push(['channel', name, options]); channels.push(channel(name)); return channels.at(-1) },
      removeChannel: async (value: { name: string }) => { log.push(['remove', value.name]) },
    }
    return { log, channels, transport: new SupabaseTransport(client as unknown as SupabaseClient, 'OWNER') }
  }

  it('opens the same private channels and reports their events and statuses', async () => {
    const { log, channels, transport } = setUp()
    const events = handlers()
    await transport.subscribe('tab', events)
    expect(log).toEqual([
      ['setAuth'],
      ['channel', 'remote:owner', { config: { private: true, broadcast: { ack: false, self: false, replication_ready: true }, presence: { key: 'phone:tab', enabled: true } } }],
      ['channel', 'dictation:owner', { config: { private: true, broadcast: { ack: false, self: false } } }],
    ])
    const [main, dictation] = channels as [typeof channels[0], typeof channels[0]]
    main.listeners.changed!({ payload: 1 })
    dictation.listeners.live!({ payload: 2 })
    dictation.listeners.voice!({ payload: 3 })
    expect([events.changed, events.live, events.voice].map((handler) => handler.mock.calls)).toEqual([[[1]], [[2]], [[3]]])
    main.listeners.sync!(undefined)
    expect(events.presence).toHaveBeenCalledWith(new Map([[MAC, 'pending']]))
    main.listeners.system!({ extension: 'postgres', status: 'ok' })
    expect(events.ready).not.toHaveBeenCalled()
    main.listeners.system!({ extension: 'system', status: 'ok' })
    expect(events.ready).toHaveBeenCalledOnce()
    const error = new Error('denied')
    for (const status of ['SUBSCRIBED', 'TIMED_OUT', 'CLOSED']) main.status(status)
    main.status('CHANNEL_ERROR', error)
    expect(events.status.mock.calls).toEqual([['subscribed'], ['failed', undefined], ['closed'], ['failed', error]])
    for (const status of ['SUBSCRIBED', 'CHANNEL_ERROR']) dictation.status(status)
    expect(events.liveStatus.mock.calls).toEqual([['subscribed'], ['lost']])
  })

  it('sends presence, live and voice broadcasts, and signs out only here', async () => {
    const { log, transport } = setUp()
    await transport.subscribe('tab', handlers())
    log.length = 0
    await transport.setPresence(true, true)
    await transport.setPresence(true, false)
    await transport.setPresence(false, false)
    await transport.sendLive({ kind: 'watch' })
    await transport.sendVoice({ kind: 'start' })
    transport.unsubscribe()
    await transport.disconnect()
    await transport.signOut()
    expect(log).toEqual([
      ['track', { role: 'phone', device: 'tab', live: '1' }], ['track', { role: 'phone', device: 'tab' }], ['untrack'],
      ['dictation:owner', { type: 'broadcast', event: 'live', payload: { kind: 'watch' } }],
      ['dictation:owner', { type: 'broadcast', event: 'voice', payload: { kind: 'start' } }],
      ['remove', 'remote:owner'], ['remove', 'dictation:owner'], ['disconnect'], ['signOut', { scope: 'local' }],
    ])
  })

  it('opens nothing when it is stopped while it still authorizes', async () => {
    const { channels, transport } = setUp()
    const pending = transport.subscribe('tab', handlers())
    transport.unsubscribe()
    await pending
    expect(channels).toEqual([])
    expect(transport.isSubscribed).toBe(false)
  })
})

describe('Direct bridge', () => {
  const bridge = { id: 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA', deviceName: 'MacBook', isLinked: true }
  const server = { chatId: 'a', pid: 7, name: 'next', ports: [{ port: 3000, addressKind: 'ipv4_loopback', autoForward: true }], confidence: 'env' }
  const mapping = { remotePort: 3000, localPort: 43_000, status: 'fallback', conflictOwner: 'same_user', conflictPid: 9, conflictName: 'node' }
  const data = (value: unknown) => ({ data: JSON.stringify(value) })

  it('keeps the servers and tunnels of the packets and reports only changes', async () => {
    const { transport } = make()
    expect(transport.getBridge()).toMatchObject({ bridgeState: 'bridge_offline', servers: [], tunnels: {} })
    await transport.subscribe('tab', handlers())
    signIn()
    const changed = vi.fn(), stop = transport.subscribeBridge(changed)
    packet('servers.updated', data({ servers: [server, { chatId: 'a' }] }))
    packet('servers.updated', data({ servers: [server] }))
    expect(transport.getBridge().servers).toEqual([server])
    expect(changed).toHaveBeenCalledOnce()
    packet('servers.updated', { data: 'broken' })
    packet('bridge.tunnels', data({ mappings: [] }))
    expect(changed).toHaveBeenCalledOnce()

    packet('bridge.tunnels', data({ bridgeDeviceId: bridge.id, deviceName: 'MacBook', mappings: [mapping, { remotePort: 0 }] }))
    expect(transport.getBridge()).toMatchObject({ bridgeState: 'bridge_online', bridges: [bridge], tunnels: { [bridge.id.toLowerCase()]: { mappings: [mapping] } } })
    answers['GET /api/v1/bootstrap'] = () => json({ ...bootstrap, bridges: [] })
    await transport.refreshBridge()
    expect(transport.getBridge()).toMatchObject({ bridgeState: 'bridge_offline', bridges: [] })
    stop()
    packet('servers.updated', data({ servers: [] }))
    expect(changed).toHaveBeenCalledTimes(3)
  })

  it('asks the bridge to open and tells an answer, a refusal and silence apart', async () => {
    const { transport, onRevoked } = make()
    const request = { bridgeDeviceId: bridge.id, kind: 'terminal' as const, chatId: 'a' }
    answers['POST /api/v1/bridge/open'] = (init) => {
      expect(JSON.parse(String(init.body))).toEqual(request)
      return json({ requestId: 'r', status: 'ssh_failed', sshStatus: 'ssh_auth_failed' })
    }
    expect(await transport.openOnBridge(request)).toEqual({ status: 'ssh_failed', sshStatus: 'ssh_auth_failed' })
    answers['POST /api/v1/bridge/open'] = () => failure(429, 'rate_limited')
    expect(await transport.openOnBridge(request)).toEqual({ status: 'rate_limited' })
    answers['POST /api/v1/bridge/open'] = () => { throw new TypeError('offline') }
    expect(await transport.openOnBridge(request)).toEqual({ status: 'timeout' })
    expect(onRevoked).not.toHaveBeenCalled()
    answers['POST /api/v1/bridge/open'] = () => failure(401, 'unauthorized')
    expect(await transport.openOnBridge(request)).toEqual({ status: 'failed' })
    expect(onRevoked).toHaveBeenCalledOnce()
  })

  it('links, downloads and reads the folder of a new chat', async () => {
    const { transport } = make()
    answers['POST /api/v1/bridge/link'] = () => json({ bridgeDeviceId: bridge.id, deviceName: 'MacBook', bridgeState: 'bridge_online' })
    answers['GET /api/v1/bootstrap'] = () => json({ ...bootstrap, bridgeState: 'bridge_online', bridges: [bridge] })
    expect(await transport.linkBridge(bridge.id)).toBe(true)
    expect(transport.getBridge().bridgeState).toBe('bridge_online')
    answers['POST /api/v1/bridge/link'] = () => failure(409, 'bridge_offline')
    expect(await transport.linkBridge(bridge.id)).toBe(false)

    answers['GET /api/v1/bridge/download'] = () => new Response('zip')
    expect(await (await transport.bridgeArchive())!.text()).toBe('zip')
    answers['GET /api/v1/bridge/download'] = () => failure(404, 'not_found')
    expect(await transport.bridgeArchive()).toBeNull()

    answers['GET /api/v1/snapshot'] = () => envelope(device(5))
    expect(await transport.chatFolder('a')).toBe('/p/a')
    expect(transport.getBridge().ssh).toEqual({ host: 'mac.ts.net', user: 'me' })
    expect(await transport.chatFolder('missing')).toBeNull()
    for (const { init } of calls) expect(new Headers(init.headers).get(DIRECT_ORIGIN_TOKEN_HEADER)).toBe('token-1')
  })
})
