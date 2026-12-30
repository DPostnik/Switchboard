// The Direct server of the Mac as `DirectRemoteServer.swift` behaves towards a browser: it serves the built page with the tag,
// wants the cookie and the origin token for every request, and signs a WebSocket in with its first frame.
import { createHash } from 'node:crypto'
import { existsSync, readFileSync } from 'node:fs'
import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http'
import type { AddressInfo } from 'node:net'
import { extname, join, resolve, sep } from 'node:path'
import type { Duplex } from 'node:stream'

const dist = resolve(import.meta.dirname, '../dist')
const types: Record<string, string> = {
  '.js': 'text/javascript', '.css': 'text/css', '.html': 'text/html', '.svg': 'image/svg+xml', '.png': 'image/png', '.webmanifest': 'application/manifest+json', '.json': 'application/json',
}

export const environmentId = '22222222-2222-4222-8222-222222222222'
export const chatId = '44444444-4444-4444-8444-444444444444'
export const bridgeId = 'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA'
export const pairingCode = 'ABCDEFGH'
/** The run that `run_job` starts. */
export const runningRunId = '77777777-7777-4777-8777-777777777777'
export const projectId = '33333333-3333-4333-8333-333333333333'
const cookie = 'sb_direct_session=cookie-secret'
const originToken = 'origin-secret'

const modifiedAt = '2026-12-30T10:00:00Z'
export const longFile = 'src/components/a-folder-with-a-long-name/another-folder-with-a-long-name/LandingPageHeader.tsx'
const longFolder = longFile.slice(0, longFile.lastIndexOf('/'))
/** The answers of `DirectFilePreviewHandler.swift`. */
const folders: Record<string, Array<{ name: string; path: string; kind: 'file' | 'directory'; size?: number }>> = {
  '': [{ name: 'src', path: 'src', kind: 'directory' }, { name: 'shot.png', path: 'shot.png', kind: 'file', size: 2048 }],
  src: [{ name: 'components', path: 'src/components', kind: 'directory' }],
  [longFolder]: [{ name: 'LandingPageHeader.tsx', path: longFile, kind: 'file', size: 4096 }],
}
/** The project that the links of an answer lead to. `leak.html` is a link to a file outside the folder. */
const projectRoot = '/work/app'
const pixel = readFileSync(join(import.meta.dirname, '../public/icon-192.png'))
const projectFiles: Record<string, string | Buffer> = {
  'docs/plan.md': `# Release plan\n\n- [x] **Build** it\n\n| Step | State |\n| - | - |\n| ${'long '.repeat(12)} | done |\n\n<img src=x onerror=alert(1)> [bad](javascript:alert(1)) [up](#release-plan) [other](/work/app/docs/spec.pdf)\n\n\`\`\`ts\nconst a = '${'y'.repeat(200)}'\n\`\`\`\n`,
  'data/config.json': '{"name":"app","id":12345678901234567890,"tags":[]}',
  'docs/spec.pdf': '%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj 2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj 3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 99 99]>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF',
  'docs/letter.docx': 'PK docx',
  'site/index.html': '<!doctype html><link rel="stylesheet" href="css/site.css"><h1>Local page</h1><img id="logo" src="img/logo.png"><pre id="proof"></pre><script src="site.js"></script>',
  'site/css/site.css': 'h1 { color: rgb(1, 2, 3) }',
  'site/img/logo.png': pixel,
  'site/site.js': `(async () => {
    const attempt = async (run) => { try { return String(await run()) } catch (error) { return 'refused ' + error.name } }
    const proof = {
      origin: self.origin, cookie: await attempt(() => document.cookie), storage: await attempt(() => localStorage.length),
      api: await attempt(async () => (await fetch('/api/v1/snapshot')).status), opener: String(window.opener),
    }
    document.getElementById('proof').textContent = JSON.stringify(proof)
  })()`,
}
const refusals: Record<string, string> = { '.env': 'secret_file', 'site/leak.html': 'outside_root' }
const pageTypes: Record<string, string> = { '.html': 'text/html; charset=utf-8', '.css': 'text/css; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.png': 'image/png' }
/** An absolute path must lead into the project too. */
const relativePath = (path: string) => (path.startsWith(projectRoot + '/') ? path.slice(projectRoot.length + 1) : path)

const diff = {
  files: [
    { path: longFile, status: 'modified', added: 1, removed: 1, isBinary: false },
    { path: '.env', status: 'modified', isBinary: false, omitted: 'secret_file' },
    { path: 'shot.png', status: 'untracked', isBinary: false },
  ],
  patch: `diff --git a/${longFile} b/${longFile}\nindex 1..2 100644\n--- a/${longFile}\n+++ b/${longFile}\n@@ -700,3 +700,3 @@\n const before = 1\n-const title = 'Old'\n+const title = '${'New '.repeat(60)}'\n const after = 2\n`,
  truncated: true,
}

export interface Mapping { remotePort: number; localPort: number; status: string; conflictOwner?: string; conflictPid?: number; conflictName?: string }

export class FakeDirectServer {
  /** `METHOD path` of every request, with its body. */
  readonly requests: Array<{ call: string; body: string }> = []
  bridgeState = 'bridge_online'
  versionStatus: string | undefined
  bridges = [{ id: bridgeId, deviceName: 'MacBook Pro', isLinked: true }]
  servers: Array<{ name: string; port: number }> = []
  mappings: Mapping[] = []
  /** The bridge's answer. `timeout` comes after the 3 s that the Mac waits. */
  ack: { status: string; sshStatus?: string } = { status: 'opened' }
  answer = 'Done.'
  /** What the signature check says about a link to a page. */
  areHTMLLinksExpired = false
  signedInSockets = 0
  /** `RemoteProject.scheduler` and `.routines`; an older Mac sends neither. */
  scheduler: { ready: boolean; errorKind?: string; error?: string } | undefined
  routines: Array<Record<string, unknown> & { id: string }> | undefined
  /** The answers to `routine_detail`, by routine. */
  routineDetails: Record<string, Record<string, unknown>> = {}
  /** More fields of the project, such as `autonomy`, and chats after the first one. The confirmed actions and commands change them. */
  project: Record<string, unknown> & { autonomy?: Record<string, unknown> } = {}
  chats: Array<Record<string, unknown> & { id: string }> = []
  private readonly confirmations = new Map<string, string>()
  /** The server fails after it got a command, so the page cannot know whether the command was stored. */
  areCommandsUncertain = false
  private revision = 1
  private readonly commandRows: Array<Record<string, unknown>> = []
  private readonly sockets = new Set<Duplex>()
  private readonly signedIn = new Set<Duplex>()
  private readonly server: Server = createServer((request, response) => void this.handle(request, response))

  async start(): Promise<string> {
    if (!existsSync(join(dist, 'index.html'))) throw new Error('Web/dist is missing: run `npm run build` first.')
    this.server.on('upgrade', (request: IncomingMessage, socket: Duplex) => this.upgrade(request, socket))
    await new Promise<void>((done) => this.server.listen(0, '127.0.0.1', done))
    return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`
  }

  async stop(): Promise<void> {
    for (const socket of this.sockets) socket.destroy()
    this.server.closeAllConnections()
    await new Promise((done) => this.server.close(done))
  }

  calls(path: string): Array<Record<string, unknown>> {
    return this.requests.filter(({ call }) => call === `POST ${path}`).map(({ body }) => JSON.parse(body) as Record<string, unknown>)
  }

  /** Sends the servers and the ports of the bridge to every tab. */
  publish(): void {
    for (const socket of this.signedIn) this.publishTo(socket)
  }

  /** Tells every tab that the snapshot changed. */
  changed(): void {
    this.revision += 1
    for (const socket of this.signedIn) send(socket, { type: 'changed', payload: { entity: 'device', id: environmentId, device: environmentId, revision: this.revision } })
  }

  /** What `runRemoteControl` does with a routine. */
  private applyRoutineCommand(text: string): void {
    const { action, job, enabled } = JSON.parse(text) as { action: string; job?: string; enabled?: boolean }
    const routine = this.routines?.find(({ id }) => id === job)
    if (!routine) return
    if (action === 'run_job') Object.assign(routine, { status: 'running', runID: runningRunId, at: modifiedAt, blocker: 'running' })
    if (action === 'toggle_job') Object.assign(routine, { enabled })
    if (action === 'stop_job_run') Object.assign(routine, { status: 'interrupted', blocker: undefined, quotaNextCheckAt: undefined })
    if (action === 'check_job_quota') Object.assign(routine, { quotaChecking: true })
    if (action === 'delete_job') this.routines = this.routines?.filter((value) => value !== routine)
    this.changed()
  }

  /** What `runRemoteControl` does with autonomy, the tasks for an agent and the coordinator. */
  private applyProjectCommand(command: Record<string, unknown>): void {
    const { action, enabled, input, agent, chat, scope } = JSON.parse(String(command.text)) as Record<string, string | boolean | undefined>
    const created = 'web:' + String(command.id)
    const add = (fields: Record<string, unknown>) => this.chats.push({ id: created, project: projectId, running: false, approvals: [], messages: [{ id: 'n1', role: 'user', text: 'Start' }], ...fields })
    if (action === 'set_autonomy_enabled') this.project.autonomy = { ...this.project.autonomy, enabled }
    if (action === 'set_project_autonomy_mode') this.project.autonomyMode = input
    if (action === 'set_coordinator_agent') {
      this.project.coordinatorAgent = agent
      this.chats = this.chats.filter(({ id }) => id !== chat)
    }
    if (action === 'start_coordinator') {
      this.project.coordinatorAgent = agent
      add({ title: 'New talk', coordinator: true, agent })
    }
    if (action === 'hand_off_autonomous_tasks') {
      add({ title: 'Sort out autonomous tasks', agent: 'claude' })
      this.project.autonomy = { ...this.project.autonomy, triageChats: { [String(scope)]: created } }
    }
    this.changed()
  }

  /** What `executeDangerousAction` does; the target of a mode is the JSON of `DirectProjectActionTarget`. */
  private applyConfirmed(action: string, target: string): void {
    if (action === 'enable_autonomy') this.project.autonomy = { ...this.project.autonomy, enabled: true }
    if (action === 'clear_autonomy_pause') this.project.autonomy = { ...this.project.autonomy, breakerOpen: false, pauseReasons: undefined }
    if (action === 'install_watchdog') this.project.autonomy = { ...this.project.autonomy, watchdogStatus: 'current', watchdogCanInstall: false }
    if (action === 'raise_project_autonomy_mode') this.project.autonomyMode = (JSON.parse(target) as { value: string }).value
    this.changed()
  }

  /** The answer to a `live` request of the page. */
  private answerLive(socket: Duplex, payload: Record<string, string>): void {
    const { kind, device, project, phone, req, job } = payload
    if (kind !== 'routine_detail') return
    const detail = { project, job, runs: [], totalRuns: 0, ...(this.routineDetails[job!] ?? { notFound: true }) }
    send(socket, { type: 'live', payload: { kind, device, project, phone, req, job, data: JSON.stringify(detail) } })
  }

  private publishTo(socket: Duplex): void {
    const servers = this.servers.map(({ name, port }, index) => ({
      chatId, pid: 100 + index, name, ports: [{ port, addressKind: 'ipv4_loopback', autoForward: true }], confidence: 'env',
    }))
    send(socket, { type: 'servers.updated', payload: { device: environmentId, data: JSON.stringify({ servers }) } })
    if (this.bridgeState === 'bridge_online') {
      send(socket, { type: 'bridge.tunnels', payload: { data: JSON.stringify({ bridgeDeviceId: bridgeId, deviceName: 'MacBook Pro', mappings: this.mappings }) } })
    }
  }

  private async handle(request: IncomingMessage, response: ServerResponse): Promise<void> {
    const url = new URL(request.url ?? '/', 'http://localhost')
    let body = ''
    for await (const chunk of request) body += String(chunk)
    this.requests.push({ call: `${request.method} ${url.pathname}`, body })
    const json = (value: unknown, status = 200, headers: Record<string, string> = {}) => {
      response.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...headers }).end(JSON.stringify(value))
    }
    if (!url.pathname.startsWith('/api/')) return this.file(url.pathname, response)
    if (url.pathname === '/api/v1/pair') {
      if ((JSON.parse(body) as { code?: string }).code !== pairingCode) return json({ errorCode: 'unauthorized' }, 401)
      // `Secure` is left out: this server speaks plain HTTP.
      return json({ environmentId, protocolVersion: 1, sessionId: '55555555-5555-4555-8555-555555555555', originToken }, 200, { 'Set-Cookie': `${cookie}; HttpOnly; SameSite=Strict; Path=/` })
    }
    // An `<img>` or `<video>` cannot send the origin token, so the signature is the proof.
    if (url.pathname === '/api/v1/media-signed') {
      if (url.searchParams.get('sig') !== 'signed') return json({ errorCode: 'unauthorized' }, 401)
      const path = url.searchParams.get('path') ?? '', file = projectFiles[path]
      if (file !== undefined) {
        const isPDF = path.endsWith('.pdf'), name = path.slice(path.lastIndexOf('/') + 1)
        response.writeHead(200, {
          'Content-Type': isPDF ? 'application/pdf' : 'application/octet-stream', 'X-Content-Type-Options': 'nosniff', 'Cache-Control': 'private, no-store',
          'Content-Disposition': isPDF ? 'inline' : `attachment; filename="${name}"; filename*=UTF-8''${name}`, 'Content-Security-Policy': "default-src 'none'",
        }).end(file)
        return
      }
      response.writeHead(200, { 'Content-Type': 'image/png', 'Content-Security-Policy': "default-src 'none'" }).end(readFileSync(join(dist, 'icon-192.png')))
      return
    }
    if (url.pathname.startsWith('/api/v1/html-signed/')) return this.page(url.pathname.slice('/api/v1/html-signed/'.length), response, json)
    if (!request.headers.cookie?.includes(cookie) || request.headers['x-switchboard-origin-token'] !== originToken) return json({ errorCode: 'unauthorized' }, 401)
    const path = relativePath(url.searchParams.get('path') ?? '')
    const refusal = refusals[path]
    if (refusal && url.pathname.startsWith(`/api/v1/chats/${chatId}/`)) return json({ errorCode: refusal }, 403)
    if (request.method === 'GET' && url.pathname.startsWith('/api/v1/commands/')) return json(this.commandRows.find(({ id }) => id === url.pathname.split('/').at(-1)) ?? null)
    switch (`${request.method} ${url.pathname}`) {
      case `GET /api/v1/chats/${chatId}/diff`: return json(diff)
      case `GET /api/v1/chats/${chatId}/files`: {
        const entries = folders[path]
        return entries ? json({ path, entries: entries.map((entry) => ({ ...entry, modifiedAt })), truncated: false }) : json({ errorCode: 'not_found' }, 404)
      }
      case `GET /api/v1/chats/${chatId}/html-token`:
        if (projectFiles[path] === undefined) return json({ errorCode: 'not_found' }, 404)
        return json({ url: `/api/v1/html-signed/signed.${path.slice(0, path.lastIndexOf('/'))}/${path.slice(path.lastIndexOf('/') + 1)}`, expiresAt: modifiedAt })
      case `GET /api/v1/chats/${chatId}/file`:
        if (projectFiles[path] !== undefined) return json({ path, size: projectFiles[path].length, mediaType: 'application/octet-stream', isBinary: false, truncated: false, content: String(projectFiles[path]) })
        return path === longFile
          ? json({ path, size: 4096, mediaType: 'application/octet-stream', isBinary: false, truncated: false, content: Array.from({ length: 1200 }, (_, index) => `const line${index + 1} = '${'x'.repeat(index % 160)}'\n`).join('') })
          : json({ errorCode: 'secret_file' }, 403)
      case `GET /api/v1/chats/${chatId}/media-token`: return json({ url: `/api/v1/media-signed?path=${encodeURIComponent(path)}&sig=signed`, expiresAt: modifiedAt })
      case 'GET /api/v1/bootstrap':
        return json({ environmentId, protocolVersion: 1, webBuildId: 'build', directOwner: `direct:${environmentId}`, bridgeState: this.bridgeState, versionStatus: this.versionStatus, bridges: this.bridges })
      case 'GET /api/v1/snapshot':
        return json({ device: this.device(), sshHost: 'studio.example.ts.net', sshUser: 'me', projects: { [projectId]: { projectRoot: '/work/app' } }, chats: { [chatId]: { cwd: '/work/app' } } })
      case 'GET /api/v1/changes': return json(null)
      case 'GET /api/v1/commands': return json(this.commandRows)
      case 'GET /api/v1/chats/activity': return json({})
      case 'POST /api/v1/commands': {
        if (this.areCommandsUncertain) return json({ errorCode: 'internal' }, 500)
        const command = JSON.parse(body) as Record<string, unknown>
        json({}, 201)
        if (command.kind !== 'control' || !/^(job|autonomy-|coordinator)/.test(String(command.chat))) return
        this.commandRows.unshift({ ...command, status: 'submitted' })
        if (!String(command.chat).startsWith('job')) return this.applyProjectCommand(command)
        return this.applyRoutineCommand(String(command.text))
      }
      case 'POST /api/v1/confirm': {
        const { action, target } = JSON.parse(body) as { action: string; target: string }
        const token = `token-${this.confirmations.size + 1}`
        this.confirmations.set(token, `${action}\n${target}`)
        return json({ token, expiresAt: modifiedAt, action, target, title: `Confirm ${action}?`, effect: 'What the Mac is about to do.', details: ['Project: app'] })
      }
      case 'POST /api/v1/actions/execute': {
        const { action, target, confirmationToken } = JSON.parse(body) as { action: string; target: string; confirmationToken: string }
        // A token is good for one use of the confirmed action.
        if (this.confirmations.get(confirmationToken) !== `${action}\n${target}`) return json({ errorCode: 'confirmation_reused' }, 409)
        this.confirmations.set(confirmationToken, '')
        json({ ok: true })
        return this.applyConfirmed(action, target)
      }
      case 'POST /api/v1/bridge/link':
        this.bridgeState = 'bridge_online'
        this.bridges = this.bridges.map((bridge) => ({ ...bridge, isLinked: true }))
        json({ bridgeDeviceId: bridgeId, deviceName: 'MacBook Pro', bridgeState: 'bridge_online' })
        return this.publish()
      case 'POST /api/v1/bridge/open': {
        const answer = { requestId: '66666666-6666-4666-8666-666666666666', ...this.ack }
        if (this.ack.status === 'timeout') setTimeout(() => json(answer), 3000)
        else json(answer)
        return
      }
      case 'DELETE /api/v1/sessions/55555555-5555-4555-8555-555555555555':
        response.writeHead(204).end()
        return
      default: return json({ errorCode: 'not_found' }, 404)
    }
  }

  /** `<token>/<path>` as `signedHTML`: the folder of the page is the root, and no cookie is asked for. */
  private page(rest: string, response: ServerResponse, json: (value: unknown, status?: number) => void): void {
    const [token = '', ...parts] = rest.split('/')
    if (!token.startsWith('signed.') || this.areHTMLLinksExpired) return json({ errorCode: 'unauthorized' }, 401)
    const path = `${token.slice('signed.'.length)}/${parts.map(decodeURIComponent).join('/')}`
    const refusal = refusals[path], file = projectFiles[path]
    if (refusal) return json({ errorCode: refusal }, 403)
    if (file === undefined) return json({ errorCode: 'not_found' }, 404)
    const type = pageTypes[extname(path)] ?? 'application/octet-stream'
    response.writeHead(200, {
      'Content-Type': type, 'Content-Disposition': 'inline', 'X-Content-Type-Options': 'nosniff', 'Cache-Control': 'private, no-store', 'Referrer-Policy': 'no-referrer',
      'Content-Security-Policy': type.startsWith('text/html') ? "sandbox allow-scripts allow-forms allow-popups; connect-src 'none'" : "default-src 'none'",
    }).end(file)
  }

  private device() {
    return {
      id: environmentId, owner: `direct:${environmentId}`, name: 'Mac Studio', seen: new Date().toISOString(), revision: this.revision, projects: [projectId],
      snapshot: {
        version: 1,
        projects: [{ id: projectId, name: 'app', canCreateChat: true, canUseWeb: true, scheduler: this.scheduler, routines: this.routines, ...this.project }],
        chats: [{
          id: chatId, project: projectId, title: 'A chat with quite a long title about the new landing page', running: false, approvals: [],
          messages: [{ id: 'm1', role: 'user', text: 'Start the app' }, { id: 'm2', role: 'assistant', text: this.answer }],
        }, ...this.chats],
      },
    }
  }

  private file(path: string, response: ServerResponse): void {
    const file = resolve(dist, '.' + path)
    if (path !== '/' && file.startsWith(dist + sep) && existsSync(file)) {
      response.writeHead(200, { 'Content-Type': types[extname(file)] ?? 'application/octet-stream' }).end(readFileSync(file))
      return
    }
    const html = readFileSync(join(dist, 'index.html'), 'utf8').replace('<head>', `<head><meta name="switchboard-direct" content="${environmentId}">`)
    response.writeHead(200, { 'Content-Type': 'text/html', 'Cache-Control': 'no-store' }).end(html)
  }

  private upgrade(request: IncomingMessage, socket: Duplex): void {
    this.sockets.add(socket)
    socket.on('error', () => {})
    socket.on('close', () => { this.sockets.delete(socket); this.signedIn.delete(socket) })
    if (request.url !== '/api/v1/events' || !request.headers.cookie?.includes(cookie)) {
      socket.end('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\nContent-Length: 0\r\n\r\n')
      return
    }
    const accept = createHash('sha1').update(request.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64')
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`)
    let buffer = Buffer.alloc(0)
    socket.on('data', (chunk: Buffer) => {
      buffer = Buffer.concat([buffer, chunk])
      for (let frame = readFrame(buffer); frame; frame = readFrame(buffer)) {
        buffer = buffer.subarray(frame.length)
        if (frame.opcode === 8) {
          socket.end()
          return
        }
        if (frame.opcode !== 1) continue
        if (this.signedIn.has(socket)) {
          const { type, payload } = JSON.parse(frame.text) as { type?: string; payload?: Record<string, string> }
          if (type === 'live' && payload) this.answerLive(socket, payload)
          continue
        }
        const hello = JSON.parse(frame.text) as { type?: string; originToken?: string }
        if (hello.type !== 'hello' || hello.originToken !== originToken) {
          socket.end(Buffer.from([0x88, 2, 4001 >> 8, 4001 & 255]))
          return
        }
        this.signedIn.add(socket)
        this.signedInSockets += 1
        send(socket, { type: 'hello_ack', environmentId, protocolVersion: 1 })
        this.publishTo(socket)
      }
    })
  }
}

/** One masked frame of a browser; null until it is complete. */
function readFrame(buffer: Buffer): { opcode: number; text: string; length: number } | null {
  if (buffer.length < 2) return null
  let size = buffer[1]! & 127, offset = 2
  if (size === 126) {
    if (buffer.length < 4) return null
    size = buffer.readUInt16BE(2)
    offset = 4
  } else if (size === 127) throw new Error('The page sent a frame of more than 64 KB.')
  const length = offset + 4 + size
  if (buffer.length < length) return null
  const mask = buffer.subarray(offset, offset + 4)
  const data = Buffer.from(buffer.subarray(offset + 4, length)).map((byte, index) => byte ^ mask[index % 4]!)
  return { opcode: buffer[0]! & 15, text: Buffer.from(data).toString(), length }
}

function send(socket: Duplex, message: unknown): void {
  const data = Buffer.from(JSON.stringify(message))
  const head = data.length < 126 ? Buffer.from([0x81, data.length]) : Buffer.from([0x81, 126, data.length >> 8, data.length & 255])
  socket.write(Buffer.concat([head, data]))
}
