// `vite.config.ts` loads this file too, and Vite's native config loader needs the extension.
import { store, stored } from './components/storage.ts'

/** Direct Tailscale mode: the Mac serves this page itself. Names and messages match
 *  `Sources/SwitchboardShared/DirectRemoteProtocol.swift`. */
export const DIRECT_PROTOCOL_VERSION = 1
export const DIRECT_META_NAME = 'switchboard-direct'
export const DIRECT_ORIGIN_TOKEN_HEADER = 'X-Switchboard-Origin-Token'
export const DIRECT_ORIGIN_TOKEN_KEY = 'switchboard.direct.originToken'
export const DIRECT_SESSION_ID_KEY = 'switchboard.direct.sessionId'

const unauthorizedClose = 4001
const serviceRestartClose = 1012
/** The user turned Direct Tailscale off on the Mac. */
export const directGoingAwayClose = 1001
/** Tailscale answers with these itself when the app behind it does not. */
export const isGatewayError = (status: number) => status >= 502 && status <= 504
const reconnectBaseMs = 1000
const reconnectMaxMs = 30_000
const unpairTimeoutMs = 5000
export const directRequestTimeoutMs = 20_000

type Fetch = typeof fetch

// MARK: detection

/** The environment id from the tag the Mac adds to `index.html`, or `null` on the cloud site. */
export function detectDirectEnvironment(doc: Document | undefined = typeof document !== 'undefined' ? document : undefined): string | null {
  return doc?.querySelector?.(`meta[name="${DIRECT_META_NAME}"]`)?.getAttribute('content')?.trim() || null
}

export function isDirectMode(doc?: Document): boolean {
  return detectDirectEnvironment(doc) !== null
}

export interface DirectEnvironment {
  environmentId: string
  protocolVersion: number
}

/** Vite dev server only: its `index.html` has no tag, so a proxied Mac is asked instead. The dev server answers
 *  unknown paths with its own HTML, hence the content type check. */
export async function probeDevDirectEnvironment(fetchFn: Fetch = fetch): Promise<DirectEnvironment | null> {
  if (!import.meta.env.DEV) return null
  try {
    const response = await fetchFn('/.well-known/switchboard/environment', { credentials: 'same-origin' })
    if (!response.ok || !response.headers.get('content-type')?.includes('application/json')) return null
    const body = await readObject(response)
    if (!isText(body?.environmentId) || typeof body.protocolVersion !== 'number') return null
    return { environmentId: body.environmentId, protocolVersion: body.protocolVersion }
  } catch {
    return null
  }
}

// MARK: credentials

export interface DirectCredentials {
  sessionId: string
  originToken: string
}

export function readDirectCredentials(): DirectCredentials | null {
  const sessionId = stored(DIRECT_SESSION_ID_KEY), originToken = stored(DIRECT_ORIGIN_TOKEN_KEY)
  return sessionId && originToken ? { sessionId, originToken } : null
}

export function storeDirectCredentials(sessionId: string, originToken: string): void {
  store(DIRECT_SESSION_ID_KEY, sessionId)
  store(DIRECT_ORIGIN_TOKEN_KEY, originToken)
}

/** With `originToken`, clears only that pairing: another tab may have paired again in the meantime. */
export function clearDirectCredentials(originToken?: string): void {
  if (originToken !== undefined && stored(DIRECT_ORIGIN_TOKEN_KEY) !== originToken) return
  try {
    localStorage.removeItem(DIRECT_SESSION_ID_KEY)
    localStorage.removeItem(DIRECT_ORIGIN_TOKEN_KEY)
  } catch {
    // Nothing was stored in private mode.
  }
}

// MARK: pairing code

const codeLength = 8

/** Crockford Base32: upper case, no separators, and the letters people read as digits. */
export function normalizePairingCode(raw: string): string {
  return raw.toUpperCase().replace(/[\s-]/g, '').replace(/[IL]/g, '1').replace(/O/g, '0')
}

export function formatPairingCode(raw: string): string {
  const code = normalizePairingCode(raw).slice(0, codeLength)
  return code.length > 4 ? `${code.slice(0, 4)}-${code.slice(4)}` : code
}

export function isValidPairingCode(raw: string): boolean {
  return /^[0-9A-HJKMNP-TV-Z]{8}$/.test(normalizePairingCode(raw))
}

// MARK: requests

/** The Mac wants both the session cookie and the origin token: the browser sends the cookie to every port of the host. */
export function directFetch(path: string, init: RequestInit = {}, fetchFn: Fetch = fetch): Promise<Response> {
  const headers = new Headers(init.headers)
  const credentials = readDirectCredentials()
  if (credentials) headers.set(DIRECT_ORIGIN_TOKEN_HEADER, credentials.originToken)
  return fetchFn(path, { ...init, headers, credentials: 'same-origin' })
}

export type DirectPairResult =
  | { status: 'ok' }
  | { status: 'invalid_code' }
  | { status: 'protocol_mismatch'; serverVersion: number }
  | { status: 'error' }

export async function pairDirectBrowser(code: string, deviceName: string, fetchFn: Fetch = fetch): Promise<DirectPairResult> {
  try {
    const response = await fetchFn('/api/v1/pair', {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ code: normalizePairingCode(code), kind: 'web', deviceName }),
    })
    if (response.status === 401) return { status: 'invalid_code' }
    const body = response.ok ? await readObject(response) : null
    if (typeof body?.protocolVersion !== 'number') return { status: 'error' }
    if (body.protocolVersion !== DIRECT_PROTOCOL_VERSION) return { status: 'protocol_mismatch', serverVersion: body.protocolVersion }
    if (!isText(body.sessionId) || !isText(body.originToken)) return { status: 'error' }
    storeDirectCredentials(body.sessionId, body.originToken)
    return { status: 'ok' }
  } catch {
    return { status: 'error' }
  }
}

export interface DirectBootstrap {
  environmentId: string
  webBuildId: string | null
  /** A `DirectBridgeState` code; a newer Mac may send one this client does not know. */
  bridgeState: string
  /** A `DirectVersionStatus` code. */
  versionStatus?: string
  /** The connected bridges, so that an unlinked browser can choose one. */
  bridges?: DirectBridgeSummary[]
}

export type DirectBootstrapResult =
  | { status: 'ok'; bootstrap: DirectBootstrap }
  | { status: 'unauthenticated' }
  | { status: 'protocol_mismatch'; serverVersion: number }
  /** Without `httpStatus` nothing answered; `reason` is the error code of the Mac. */
  | { status: 'error'; httpStatus?: number; reason?: string }

export async function fetchDirectBootstrap(fetchFn: Fetch = fetch): Promise<DirectBootstrapResult> {
  const credentials = readDirectCredentials()
  if (!credentials) return { status: 'unauthenticated' }
  try {
    const response = await directFetch('/api/v1/bootstrap', { signal: AbortSignal.timeout(directRequestTimeoutMs) }, fetchFn)
    if (response.status === 401) {
      clearDirectCredentials(credentials.originToken)
      return { status: 'unauthenticated' }
    }
    if (!response.ok) {
      const code = (await readObject(response).catch(() => null))?.errorCode
      return { status: 'error', httpStatus: response.status, ...(isText(code) ? { reason: code } : {}) }
    }
    const body = await readObject(response)
    if (typeof body?.protocolVersion !== 'number') return { status: 'error' }
    if (body.protocolVersion !== DIRECT_PROTOCOL_VERSION) return { status: 'protocol_mismatch', serverVersion: body.protocolVersion }
    if (!isText(body.environmentId) || !isText(body.bridgeState)) return { status: 'error' }
    return {
      status: 'ok',
      bootstrap: {
        environmentId: body.environmentId,
        webBuildId: isText(body.webBuildId) ? body.webBuildId : null,
        bridgeState: body.bridgeState,
        ...(isText(body.versionStatus) ? { versionStatus: body.versionStatus } : {}),
        ...(Array.isArray(body.bridges) ? { bridges: body.bridges.flatMap((value) => parseBridge(value) ?? []) } : {}),
      },
    }
  } catch {
    return { status: 'error' }
  }
}

/** Always forgets the pairing here; without a connection the Mac still lists the session until it is revoked there. */
export async function unpairDirectSession(sessionId: string, fetchFn: Fetch = fetch): Promise<void> {
  const originToken = readDirectCredentials()?.originToken
  try {
    await directFetch(`/api/v1/sessions/${encodeURIComponent(sessionId)}`, { method: 'DELETE', signal: AbortSignal.timeout(unpairTimeoutMs) }, fetchFn)
  } catch {
    // Signing out works offline too.
  }
  clearDirectCredentials(originToken)
}

// MARK: events

export type DirectEventsStatus = 'connecting' | 'connected' | 'reconnecting'

export type DirectSocket = Pick<WebSocket, 'send' | 'close' | 'onopen' | 'onmessage' | 'onclose'>

export interface DirectEventsOptions {
  originToken: string
  /** Called with `reconnecting` after every lost or failed connection. */
  onStatus: (status: DirectEventsStatus) => void
  onRevoked: () => void
  /** The Mac app restarts; `onStatus` follows. */
  onServiceRestart?: () => void
  /** The WebSocket close code of every lost or failed connection; `onStatus` follows. */
  onClosed?: (code: number) => void
  /** Every message after the sign-in, unchecked. */
  onPacket?: (type: unknown, payload: unknown) => void
  wsFactory?: (url: string) => DirectSocket
}

export interface DirectEventsConnection {
  /** False when the connection is not signed in, and nothing was sent. */
  send: (type: 'live' | 'voice', payload: Record<string, string>) => boolean
  close: () => void
}

export function connectDirectEvents({ originToken, onStatus, onRevoked, onServiceRestart, onClosed, onPacket, wsFactory = (url) => new WebSocket(url) }: DirectEventsOptions): DirectEventsConnection {
  const url = new URL('/api/v1/events', window.location.href)
  url.protocol = url.protocol === 'http:' ? 'ws:' : 'wss:'
  let socket: DirectSocket
  let timer: ReturnType<typeof setTimeout> | undefined
  let failures = 0
  let stopped = false
  let signedIn = false

  const open = () => {
    socket = wsFactory(url.href)
    socket.onopen = () => socket.send(JSON.stringify({ type: 'hello', originToken }))
    socket.onmessage = (event) => {
      if (stopped) return
      const message = parseMessage(event.data)
      if (signedIn) {
        onPacket?.(message?.type, message?.payload)
        return
      }
      if (message?.type !== 'hello_ack') return
      signedIn = true
      failures = 0
      onStatus('connected')
    }
    socket.onclose = (event) => {
      if (stopped) return
      signedIn = false
      if (event.code === unauthorizedClose) {
        stopped = true
        clearDirectCredentials(originToken)
        onRevoked()
        return
      }
      timer = setTimeout(open, Math.min(reconnectBaseMs * 2 ** failures, reconnectMaxMs))
      failures += 1
      onClosed?.(event.code)
      if (event.code === serviceRestartClose) onServiceRestart?.()
      onStatus('reconnecting')
    }
  }
  onStatus('connecting')
  open()

  return {
    send(type, payload) {
      if (!signedIn) return false
      socket.send(JSON.stringify({ type, payload }))
      return true
    },
    close() {
      stopped = true
      signedIn = false
      clearTimeout(timer)
      socket.close()
    },
  }
}

// MARK: dev servers and bridges

export interface DirectBridgeSummary {
  id: string
  deviceName: string
  /** Whether it serves this browser. */
  isLinked: boolean
}

export interface DirectDevServerPort {
  port: number
  addressKind: string
  autoForward: boolean
}

export interface DirectDevServer {
  chatId: string
  pid: number
  name: string
  ports: DirectDevServerPort[]
  confidence: string
}

export interface DirectBridgePortMapping {
  remotePort: number
  localPort: number
  /** A `DirectBridgeMappingStatus` code. */
  status: string
  conflictOwner?: string
  conflictPid?: number
  conflictName?: string
}

export interface DirectBridgeTunnels {
  bridgeDeviceId: string
  deviceName: string
  mappings: DirectBridgePortMapping[]
}

/** Null for anything malformed: the last good list stays. */
export function parseServersUpdated(payload: unknown): DirectDevServer[] | null {
  const servers = packetData(payload)?.servers
  if (!Array.isArray(servers)) return null
  return servers.flatMap((value) => {
    const server = asObject(value)
    if (!server || !isText(server.chatId) || typeof server.pid !== 'number' || !isText(server.name) || !Array.isArray(server.ports)) return []
    const ports = server.ports.flatMap((item) => {
      const port = asObject(item)
      return port && isPort(port.port) ? [{ port: port.port, addressKind: String(port.addressKind), autoForward: port.autoForward === true }] : []
    })
    return [{ chatId: server.chatId, pid: server.pid, name: server.name, ports, confidence: String(server.confidence) }]
  })
}

export function parseBridgeTunnels(payload: unknown): DirectBridgeTunnels | null {
  const data = packetData(payload)
  if (!data || !isText(data.bridgeDeviceId) || typeof data.deviceName !== 'string' || !Array.isArray(data.mappings)) return null
  const mappings = data.mappings.flatMap((value) => {
    const mapping = asObject(value)
    if (!mapping || !isPort(mapping.remotePort) || typeof mapping.localPort !== 'number' || !isText(mapping.status)) return []
    return [{
      remotePort: mapping.remotePort, localPort: mapping.localPort, status: mapping.status,
      ...(isText(mapping.conflictOwner) ? { conflictOwner: mapping.conflictOwner } : {}),
      ...(typeof mapping.conflictPid === 'number' ? { conflictPid: mapping.conflictPid } : {}),
      ...(isText(mapping.conflictName) ? { conflictName: mapping.conflictName } : {}),
    }]
  })
  return { bridgeDeviceId: data.bridgeDeviceId, deviceName: data.deviceName, mappings }
}

function parseBridge(value: unknown): DirectBridgeSummary | null {
  const bridge = asObject(value)
  return bridge && isText(bridge.id) && typeof bridge.deviceName === 'string'
    ? { id: bridge.id, deviceName: bridge.deviceName, isLinked: bridge.isLinked === true } : null
}

/** The payload of these packets is one JSON text in `data`. */
function packetData(payload: unknown): Record<string, unknown> | null {
  const data = asObject(payload)?.data
  return typeof data === 'string' ? parseMessage(data) : null
}

function isPort(value: unknown): value is number {
  return Number.isInteger(value) && Number(value) > 0 && Number(value) <= 65_535
}

// MARK: files

export interface DirectFileEntry {
  name: string
  /** Relative to the folder of the chat, like every path here. */
  path: string
  kind: 'file' | 'directory'
  size?: number
  modifiedAt: string
}

export interface DirectFileListResponse {
  path: string
  entries: DirectFileEntry[]
  truncated: boolean
}

export interface DirectFileContentResponse {
  path: string
  size: number
  mediaType: string
  isBinary: boolean
  truncated: boolean
  /** Absent for a binary file. */
  content?: string
}

export interface DirectDiffFileSummary {
  path: string
  /** A `DirectDiffFileStatus` code. */
  status: string
  added?: number
  removed?: number
  isBinary: boolean
  /** The error code of a file whose changes the Mac keeps out of the patch, such as `secret_file`. */
  omitted?: string
}

export interface DirectDiffResponse {
  files: DirectDiffFileSummary[]
  patch: string
  truncated: boolean
}

export interface DirectMediaTokenResponse {
  /** A signed path on this origin, valid for a minute. */
  url: string
  expiresAt: string
}

/** `code` is the `errorCode` of the Mac, or `request` when no usable answer came. */
export class DirectFileError extends Error {
  readonly code: string
  constructor(code: string) {
    super(code)
    this.name = 'DirectFileError'
    this.code = code
  }
}

const mediaTimeoutMs = 60_000

export async function fetchDirectFiles(chat: string, path: string, fetchFn: Fetch = fetch): Promise<DirectFileListResponse> {
  const body = await readChat(chat, 'files', path, fetchFn)
  if (typeof body.path !== 'string' || !Array.isArray(body.entries)) throw new DirectFileError('request')
  const entries = body.entries.flatMap((value): DirectFileEntry[] => {
    const entry = asObject(value)
    if (!entry || !isText(entry.name) || !isText(entry.path) || (entry.kind !== 'file' && entry.kind !== 'directory')) return []
    return [{ name: entry.name, path: entry.path, kind: entry.kind, ...(typeof entry.size === 'number' ? { size: entry.size } : {}), modifiedAt: String(entry.modifiedAt) }]
  })
  return { path: body.path, entries, truncated: body.truncated === true }
}

export async function fetchDirectFile(chat: string, path: string, fetchFn: Fetch = fetch): Promise<DirectFileContentResponse> {
  const body = await readChat(chat, 'file', path, fetchFn)
  if (typeof body.path !== 'string' || typeof body.size !== 'number') throw new DirectFileError('request')
  return {
    path: body.path, size: body.size, mediaType: String(body.mediaType), isBinary: body.isBinary === true, truncated: body.truncated === true,
    ...(typeof body.content === 'string' ? { content: body.content } : {}),
  }
}

export async function fetchDirectDiff(chat: string, fetchFn: Fetch = fetch): Promise<DirectDiffResponse> {
  const body = await readChat(chat, 'diff', null, fetchFn)
  if (!Array.isArray(body.files) || typeof body.patch !== 'string') throw new DirectFileError('request')
  const files = body.files.flatMap((value): DirectDiffFileSummary[] => {
    const file = asObject(value)
    if (!file || !isText(file.path) || !isText(file.status)) return []
    return [{
      path: file.path, status: file.status, isBinary: file.isBinary === true,
      ...(typeof file.added === 'number' ? { added: file.added } : {}),
      ...(typeof file.removed === 'number' ? { removed: file.removed } : {}),
      ...(isText(file.omitted) ? { omitted: file.omitted } : {}),
    }]
  })
  return { files, patch: body.patch, truncated: body.truncated === true }
}

/** A link for an `<img>` or `<video>`, which cannot send the origin token. */
export async function fetchDirectMediaToken(chat: string, path: string, fetchFn: Fetch = fetch): Promise<DirectMediaTokenResponse> {
  const body = await readChat(chat, 'media-token', path, fetchFn)
  if (!isText(body.url) || !body.url.startsWith('/api/v1/media-signed?')) throw new DirectFileError('request')
  return { url: body.url, expiresAt: String(body.expiresAt) }
}

/** A link that shows a page of the project in a sandbox of its own, valid for a few minutes. */
export async function fetchDirectHTMLToken(chat: string, path: string, fetchFn: Fetch = fetch): Promise<DirectMediaTokenResponse> {
  const body = await readChat(chat, 'html-token', path, fetchFn)
  if (!isText(body.url) || !body.url.startsWith('/api/v1/html-signed/')) throw new DirectFileError('request')
  return { url: body.url, expiresAt: String(body.expiresAt) }
}

/** A link that plays a video guide of the assistant, valid for a few minutes. */
export async function fetchAssistantVideoToken(id: string, fetchFn: Fetch = fetch): Promise<DirectMediaTokenResponse> {
  const body = await readDirect(`/api/v1/assistant/video-guides/${encodeURIComponent(id)}/token`, fetchFn)
  if (!isText(body.url) || !body.url.startsWith('/api/v1/assistant/video-signed?')) throw new DirectFileError('request')
  return { url: body.url, expiresAt: String(body.expiresAt) }
}

export async function downloadDirectFile(chat: string, path: string): Promise<void> {
  const { url } = await fetchDirectMediaToken(chat, path)
  const link = Object.assign(document.createElement('a'), { href: url, download: path.slice(path.lastIndexOf('/') + 1) })
  document.body.append(link)
  link.click()
  link.remove()
}

/** The bytes of an image, which stay usable after the link has expired. */
export async function fetchDirectMedia(chat: string, path: string, fetchFn: Fetch = fetch): Promise<Blob> {
  const { url } = await fetchDirectMediaToken(chat, path, fetchFn)
  return answered(fetchFn(url, { credentials: 'same-origin', signal: AbortSignal.timeout(mediaTimeoutMs) }), (response) => response.blob())
}

function readChat(chat: string, route: string, path: string | null, fetchFn: Fetch): Promise<Record<string, unknown>> {
  const query = path ? `?path=${encodeURIComponent(path)}` : ''
  return readDirect(`/api/v1/chats/${encodeURIComponent(chat)}/${route}${query}`, fetchFn)
}

async function readDirect(path: string, fetchFn: Fetch): Promise<Record<string, unknown>> {
  const request = directFetch(path, { signal: AbortSignal.timeout(directRequestTimeoutMs) }, fetchFn)
  const body = await answered(request, readObject)
  if (!body) throw new DirectFileError('request')
  return body
}

async function answered<T>(request: Promise<Response>, read: (response: Response) => Promise<T>): Promise<T> {
  try {
    const response = await request
    if (response.ok) return await read(response)
    const code = (await readObject(response).catch(() => null))?.errorCode
    throw new DirectFileError(isText(code) ? code : 'request')
  } catch (error) {
    throw error instanceof DirectFileError ? error : new DirectFileError('request')
  }
}

// MARK: parsing

function isText(value: unknown): value is string {
  return typeof value === 'string' && value !== ''
}

function asObject(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' ? (value as Record<string, unknown>) : null
}

async function readObject(response: Response): Promise<Record<string, unknown> | null> {
  return asObject(await response.json())
}

function parseMessage(data: unknown): Record<string, unknown> | null {
  try {
    return asObject(JSON.parse(String(data)))
  } catch {
    return null
  }
}
