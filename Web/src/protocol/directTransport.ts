// The Direct Tailscale path: every request goes to the Mac that serves this page. Endpoints match
// `DirectRemoteServer.swift`, messages `DirectRemoteProtocol.swift` and `DirectRemoteSnapshot.swift`.
import {
  clearDirectCredentials, connectDirectEvents, directFetch, directRequestTimeoutMs, fetchDirectBootstrap, readDirectCredentials, unpairDirectSession,
  parseBridgeTunnels, parseServersUpdated,
  type DirectBootstrap, type DirectBridgeSummary, type DirectBridgeTunnels, type DirectDevServer, type DirectEventsConnection,
} from '../direct'
import { classifyInsert, RemoteError } from './api'
import { chunkSize, defaultSleep, prepareUpload, retryStep, sha256Hex, type AttachmentUpload, type PreparedUpload } from './attachment'
import { commandRow, isUUID, validateCommand } from './commands'
import { normalizeWebMessages } from './messages'
import type { MacRestart } from './realtime'
import type { RealtimeHandlers, RemoteTransport } from './transport'
import type { AssistantMode, RemoteCommand, RemoteDevice, RemoteSnapshotDelta, WebMessage, WebMessageStub, WebMessagesProbe } from './types'

const chunkTimeoutMs = 120_000
/** The Mac waits 3 s for the bridge; the rest is for the way there and back. */
const openTimeoutMs = 8000
/** A dangerous action may archive many chats or create a worktree before the Mac answers. */
const actionTimeoutMs = 120_000
/** The browser reports this for every broken or refused connection. */
const abnormalClose = 1006
/** A restart takes seconds; after this the Mac counts as unreachable. Equal to `restartLimit` of the restart banner. */
export const directRestartLimitMs = 60_000
/** Keeps the request line well below the server's 16 KB of headers. */
const idsPerRequest = 100
/** The server answers a commit with these when chunks this browser remembers are not there any more. */
const lostChunkCodes = new Set(['missing_chunk', 'size_mismatch', 'hash_mismatch', 'type_mismatch'])

/** `DirectProjectMeta`. */
export interface DirectProjectMeta {
  projectRoot: string
  /** Folders outside the project that its agents may use. */
  extraRoots?: { path: string; writable: boolean }[]
}

export interface DirectHostMetadata {
  sshHost: string | null
  sshUser: string | null
  sshHostPublicKey: string | null
  /** By project ID. */
  projects: Record<string, DirectProjectMeta>
  /** By chat ID. */
  chats: Record<string, { cwd: string }>
}

type DirectEnvelope = Partial<DirectHostMetadata> & { device: RemoteDevice }
/** `projects` is missing when the page already has them. */
type DirectDelta = RemoteSnapshotDelta & { projects?: DirectHostMetadata['projects'] | null }

/** What the Mac and the MacBook bridge last reported. Replaced as a whole on every change. */
export interface DirectBridgeStatus {
  /** A `DirectBridgeState` code. */
  bridgeState: string
  versionStatus: string | null
  bridges: DirectBridgeSummary[]
  servers: DirectDevServer[]
  /** By bridge ID in lower case. */
  tunnels: Record<string, DirectBridgeTunnels>
  ssh: { host: string; user: string } | null
}

/** `DirectBridgeOpenRequest`. */
export interface DirectBridgeOpenRequest {
  bridgeDeviceId: string
  kind: 'preview' | 'terminal' | 'editor'
  chatId?: string
  port?: number
  path?: string
  line?: number
  col?: number
  editor?: string
  /** Terminal only: text for the prompt. The bridge does not run it. */
  command?: string
}

/** `status` is a `DirectBridgeOpenStatus` code or the server's error code. */
export interface DirectBridgeOpenResult {
  status: string
  sshStatus?: string
  /** Missing from a bridge that is too old to know commands. */
  hasCommand?: boolean
}

/** `DirectDangerousAction`; the Mac refuses an action it does not know. */
export type DirectDangerousAction = 'add_project' | 'delete_project' | 'launch_plan_step_full_access'
  | 'widen_project_role' | 'enable_project_add_on' | 'add_project_folder' | 'grant_project_folder_write' | 'enable_project_access_preset' | 'relocate_project'
  | 'run_overview_card_action'
  | 'enable_autonomy' | 'clear_autonomy_pause' | 'install_watchdog' | 'raise_project_autonomy_mode'
  | 'confirm_manual_live' | 'apply_settings_proposal' | 'cancel_orphan_train'
  | 'run_needs_network_standard' | 'set_assistant_mode' | 'set_offline_backlog_worker' | 'assistant_redo_decision'
  | 'set_project_delivery_boundary' | 'set_assistant_project_enabled'
  | (string & {})

/** The target of `enable_autonomy` and `clear_autonomy_pause`. */
export const autonomyTarget = 'autonomy'
/** The target of `install_watchdog`. */
export const watchdogTarget = 'watchdog'

/** `DirectProjectActionTarget` as the Mac writes it: sorted keys, absent values left out. */
export function projectActionTarget({ project, value, path, writable }: { project: string; value?: string; path?: string; writable?: boolean }): string {
  return JSON.stringify({ path, project, value, writable })
}

/** `DirectConfirmManualLiveTarget` as the Mac writes it: sorted keys. */
export function confirmManualLiveTarget(confirmDigest: string): string {
  return JSON.stringify({ confirmDigest, kind: 'installed_unpublished' })
}

/** `DirectAssistantModeTarget` as the Mac writes it: sorted keys. `earlyLive` starts `live` before the recommended number of judged decisions. */
export function assistantModeTarget(mode: AssistantMode, earlyLive?: boolean): string {
  return JSON.stringify({ earlyLive: earlyLive || undefined, mode })
}

/** `DirectAssistantRedoTarget` as the Mac writes it: sorted keys. */
export function assistantRedoTarget({ decisionID, expectedDigest, feedback }: { decisionID: string; expectedDigest: string; feedback: string }): string {
  return JSON.stringify({ decisionID, expectedDigest, feedback })
}

/** One action of one Overview card, as the user saw it (`DirectOverviewCardActionTarget`). */
export interface OverviewCardActionTarget {
  projectID: string
  cardID: string
  actionID: string
  /** The digest of the card the user saw. */
  digest: string
  /** The approved text, for an action with a text field. */
  inputText?: string
  /** The chosen option, for an action with a choice. */
  choiceID?: string
  /** The page showed the card's whole body. */
  bodyVisible: boolean
}

/** The target as the Mac writes it: sorted keys, absent values left out. */
export function overviewCardActionTarget({ projectID, cardID, actionID, digest, inputText, choiceID, bodyVisible }: OverviewCardActionTarget): string {
  return JSON.stringify({ actionID, bodyVisible, cardID, choiceID, digest, inputText, projectID })
}

/** One settings request of an agent, as the user saw it (`DirectSettingsProposalTarget`). */
export interface SettingsProposalActionTarget {
  /** The chat that asked. */
  chat: string
  /** `RemoteSettingsProposalPayload.handle` and `digest`. */
  handle: string
  digest: string
}

/** The target as the Mac writes it: sorted keys. */
export function settingsProposalActionTarget({ chat, handle, digest }: SettingsProposalActionTarget): string {
  return JSON.stringify({ chat, digest, handle })
}

/** What a folder is picked for. Only `project` leaves out the folders of existing projects. */
export type DirectFolderMode = 'project' | 'folder' | 'relocate'

/** What the user confirms, as the Mac sees it. */
export interface DirectConfirmResponse {
  /** Works once, for this action and target, until `expiresAt`. */
  token: string
  expiresAt: string
  action: string
  /** The canonical form; the execution sends it back. */
  target: string
  title: string
  effect: string
  details?: string[]
}

export interface DirectExecuteActionResponse {
  ok: boolean
  projectId?: string
  chatId?: string
  message?: string
}

export interface DirectFolderEntry {
  name: string
  path: string
  canSelect: boolean
  isAlreadyProject?: boolean
}

export interface DirectFolderListResponse {
  path: string
  /** Missing when the folder above cannot be listed. */
  parentPath?: string | null
  homePath: string
  canSelectCurrent: boolean
  currentRefusalReason?: string | null
  entries: DirectFolderEntry[]
}

/** The Mac answered and refused a folder list or a dangerous action. */
export class DirectActionFailure extends Error {
  readonly status: number
  readonly errorCode?: string
  /** Text for the user, in the language of the Mac. */
  readonly serverMessage?: string

  constructor(status: number, errorCode?: string, serverMessage?: string) {
    super(serverMessage ?? errorCode ?? `HTTP ${status}`)
    this.name = 'DirectActionFailure'
    this.status = status
    this.errorCode = errorCode
    this.serverMessage = serverMessage
  }
}

export interface DirectTransportOptions {
  bootstrap: Pick<DirectBootstrap, 'environmentId' | 'webBuildId'> & Partial<DirectBootstrap>
  /** This browser is not paired any more; its credentials are gone. Called once. */
  onRevoked: () => void
  onProtocolMismatch: (serverVersion: number) => void
  /** The Mac now serves another build of this page. */
  onWebBuildChanged: () => void
}

/** The answer's stable error code, for the log and for `lostChunkCodes`. */
async function errorCode(response: Response): Promise<string | undefined> {
  try {
    const code = ((await response.json()) as { errorCode?: unknown } | null)?.errorCode
    return typeof code === 'string' ? code : undefined
  } catch {
    return undefined
  }
}

async function actionAnswer<T>(response: Response): Promise<T> {
  if (response.ok) return (await response.json()) as T
  const body = (await response.json().catch(() => null)) as { errorCode?: unknown; message?: unknown } | null
  const text = (value: unknown) => (typeof value === 'string' && value ? value : undefined)
  throw new DirectActionFailure(response.status, text(body?.errorCode), text(body?.message))
}

const requestFailed = async (response: Response) => new RemoteError('request', response.status, await errorCode(response))

export class DirectTailscaleTransport implements RemoteTransport {
  readonly servesOriginals = true
  /** Paths and SSH data of the last snapshot. They never go to the cloud. */
  metadata: DirectHostMetadata | null = null

  private readonly device: string
  private readonly options: DirectTransportOptions
  private webBuildId: string | null
  private revoked = false

  private connection: DirectEventsConnection | null = null
  private handlers: RealtimeHandlers | null = null
  /** Set while the Mac app restarts: reads wait for `ended`. */
  private restarting: { ended: Promise<void>; end: () => void } | null = null

  /** The device without its chats, and their order, as last read; revisions as the server counts them. */
  private last: { device: RemoteDevice; order: string[]; revision: number } | null = null
  /** The revision of the latest `changed` event since the last full read. */
  private announced: number | null = null
  private bridgeStatus: DirectBridgeStatus
  private readonly bridgeListeners = new Set<() => void>()
  private readonly metadataListeners = new Set<() => void>()
  /** Added to the server's revisions, so that they still grow for the engine when the server starts over from a lower one. */
  private revisionOffset = 0

  constructor(options: DirectTransportOptions) {
    this.options = options
    this.device = options.bootstrap.environmentId.toLowerCase()
    this.webBuildId = options.bootstrap.webBuildId
    const { bridgeState = 'bridge_offline', versionStatus = null, bridges = [] } = options.bootstrap
    this.bridgeStatus = { bridgeState, versionStatus, bridges, servers: [], tunnels: {}, ssh: null }
  }

  // MARK: Session

  async owner(): Promise<string> {
    if (!readDirectCredentials()) throw new RemoteError('signedOut')
    return 'direct:' + this.options.bootstrap.environmentId
  }

  async checkSchema(): Promise<void> {
    await this.restarting?.ended
    await this.bootstrap()
  }

  private async bootstrap(): Promise<void> {
    const result = await fetchDirectBootstrap()
    switch (result.status) {
      case 'unauthenticated':
        this.revoke()
        throw new RemoteError('signedOut', 401)
      case 'protocol_mismatch':
        this.options.onProtocolMismatch(result.serverVersion)
        throw new RemoteError('setup')
      case 'error':
        this.handlers?.linkLost?.({ httpStatus: result.httpStatus ?? 0 })
        throw new RemoteError('request', result.httpStatus, result.reason)
      case 'ok': {
        const { webBuildId, bridgeState, versionStatus = null, bridges = [] } = result.bootstrap
        this.updateBridge({ bridgeState, versionStatus, bridges })
        if (webBuildId && this.webBuildId && webBuildId !== this.webBuildId) this.options.onWebBuildChanged()
        this.webBuildId = webBuildId ?? this.webBuildId
      }
    }
  }

  private revoke(): void {
    if (this.revoked) return
    this.revoked = true
    this.options.onRevoked()
  }

  async signOut(): Promise<void> {
    // Requests that still run fail with 401 from now on; the caller already leaves the workspace.
    this.revoked = true
    const credentials = readDirectCredentials()
    if (credentials) await unpairDirectSession(credentials.sessionId)
  }

  // MARK: Requests

  /** Answers with any status except 401, which ends the pairing. */
  private async request(path: string, init: RequestInit = {}, timeout = directRequestTimeoutMs): Promise<Response> {
    const credentials = readDirectCredentials()
    if (!credentials) {
      this.revoke()
      throw new RemoteError('signedOut', 401)
    }
    let response: Response
    try {
      response = await directFetch(path, { ...init, signal: AbortSignal.timeout(timeout) })
    } catch (error) {
      throw new RemoteError('request', 0, (error as Error).message)
    }
    if (response.status === 401) {
      clearDirectCredentials(credentials.originToken)
      this.revoke()
      throw new RemoteError('signedOut', 401)
    }
    return response
  }

  /** Null for 404. */
  private async read<T>(path: string): Promise<T | null> {
    await this.restarting?.ended
    const response = await this.request(path)
    if (response.status === 404) return null
    if (!response.ok) throw await requestFailed(response)
    try {
      return (await response.json()) as T | null
    } catch (error) {
      throw new RemoteError('request', 0, (error as Error).message)
    }
  }

  // MARK: Snapshot

  private async envelope(): Promise<DirectEnvelope | null> {
    const envelope = await this.read<DirectEnvelope>('/api/v1/snapshot')
    if (envelope?.device?.snapshot?.version !== 1) return null
    this.metadata = {
      sshHost: envelope.sshHost ?? null, sshUser: envelope.sshUser ?? null, sshHostPublicKey: envelope.sshHostPublicKey ?? null,
      projects: envelope.projects ?? {}, chats: envelope.chats ?? {},
    }
    this.metadataChanged()
    const { sshHost, sshUser } = this.metadata
    this.updateBridge({ ssh: sshHost && sshUser ? { host: sshHost, user: sshUser } : null })
    return envelope
  }

  readonly subscribeMetadata = (listener: () => void): (() => void) => {
    this.metadataListeners.add(listener)
    return () => { this.metadataListeners.delete(listener) }
  }

  /** The same object until the Mac sends the projects again. */
  readonly getProjectMeta = (projectId: string): DirectProjectMeta | null => {
    const id = projectId.toLowerCase()
    return Object.entries(this.metadata?.projects ?? {}).find(([key]) => key.toLowerCase() === id)?.[1] ?? null
  }

  private metadataChanged(): void {
    for (const listener of this.metadataListeners) listener()
  }

  private async snapshot(): Promise<RemoteDevice | null> {
    const known = this.last?.revision ?? null
    const envelope = await this.envelope()
    if (!envelope) return null
    const { device } = envelope
    const revision = device.revision ?? 0
    if (known !== null && revision < known) {
      // Lower than what was known before the request: the server started over.
      this.revisionOffset += known - revision + 1
      this.last = null
    }
    this.announced = null
    return this.remember(device, device.snapshot.chats.map((chat) => chat.id))
  }

  /** Keeps the newest state for `unchanged` and gives the device the revision the engine sees. */
  private remember<Device extends RemoteDevice | RemoteSnapshotDelta['device']>(device: Device, order: string[]): Device {
    const revision = device.revision ?? 0
    const result = { ...device, revision: revision + this.revisionOffset }
    if (!this.last || revision >= this.last.revision) {
      const projects = device.snapshot.projects ?? this.last?.device.snapshot.projects ?? []
      this.last = { device: { ...result, snapshot: { ...device.snapshot, projects, chats: [] } }, order, revision }
    }
    return result
  }

  async devices(): Promise<RemoteDevice[]> {
    const device = await this.snapshot()
    return device ? [device] : []
  }

  /** The server answers `null` both when nothing changed and when it does not know the revision. Neither means that the device is gone. */
  async changes(device: string, since: number): Promise<RemoteSnapshotDelta | null> {
    if (!isUUID(device)) throw new RemoteError('invalid')
    const revision = since < 0 ? since : since - this.revisionOffset
    const answer = await this.read<DirectDelta>(`/api/v1/changes?since=${revision}`)
    if (answer) {
      const { projects, ...delta } = answer
      if (projects && this.metadata) {
        this.metadata = { ...this.metadata, projects }
        this.metadataChanged()
      }
      return { ...delta, device: this.remember(delta.device, delta.order) }
    }
    if (this.last?.revision === revision && (this.announced ?? revision) === revision) {
      return { device: this.last.device, chats: [], order: this.last.order }
    }
    const full = await this.snapshot()
    if (!full) return null
    const { chats } = full.snapshot
    return { device: { ...full, snapshot: { ...full.snapshot, chats: [] } }, chats, order: chats.map((chat) => chat.id) }
  }

  // MARK: Commands

  async commands(device: string): Promise<RemoteCommand[]> {
    if (!isUUID(device)) throw new RemoteError('invalid')
    return (await this.read<RemoteCommand[]>('/api/v1/commands')) ?? []
  }

  async command(id: string): Promise<RemoteCommand | null> {
    if (!isUUID(id)) throw new RemoteError('invalid')
    return this.read<RemoteCommand>(`/api/v1/commands/${id.toLowerCase()}`)
  }

  async submit(command: RemoteCommand): Promise<void> {
    validateCommand(command)
    // Nothing was sent yet, so the outcome is known.
    if (this.restarting) throw new RemoteError('notStored')
    let status: number
    let message: string | undefined
    try {
      const response = await this.request('/api/v1/commands', {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(commandRow(command)),
      })
      status = response.status
      if (!response.ok) message = await errorCode(response)
    } catch (error) {
      const failure = error as RemoteError
      status = failure.status
      message = failure.message
    }
    const outcome = classifyInsert(status)
    if (outcome !== 'stored') throw new RemoteError(outcome, status, message)
  }

  // MARK: Messages

  private messages<T>(device: string, chat: string, query: Record<string, string> = {}): Promise<T | null> {
    if (!isUUID(device)) return Promise.reject(new RemoteError('invalid'))
    const search = new URLSearchParams(query).toString()
    return this.read<T>(`/api/v1/chats/${encodeURIComponent(chat)}/messages${search && '?' + search}`)
  }

  async webMessages(device: string, chat: string, since?: string): Promise<WebMessage[]> {
    return normalizeWebMessages((await this.messages<WebMessage[]>(device, chat, since ? { since } : {})) ?? [])
  }

  async webMessageIndex(device: string, chat: string): Promise<WebMessageStub[]> {
    return (await this.messages<WebMessageStub[]>(device, chat, { mode: 'index' })) ?? []
  }

  async webMessagesByIDs(device: string, chat: string, ids: string[]): Promise<WebMessage[]> {
    const rows: WebMessage[] = []
    for (let index = 0; index < ids.length; index += idsPerRequest) {
      rows.push(...(await this.messages<WebMessage[]>(device, chat, { ids: ids.slice(index, index + idsPerRequest).join(',') })) ?? [])
    }
    return normalizeWebMessages(rows)
  }

  async webMessagesProbe(device: string, chat: string): Promise<WebMessagesProbe> {
    const probe = await this.messages<WebMessagesProbe>(device, chat, { mode: 'probe' })
    return { count: probe?.count ?? 0, maxUpdated: probe?.maxUpdated ?? null }
  }

  async webChats(device: string): Promise<Record<string, string> | null> {
    if (!isUUID(device)) throw new RemoteError('invalid')
    return this.read<Record<string, string>>('/api/v1/chats/activity')
  }

  // MARK: Bridge

  readonly getBridge = (): DirectBridgeStatus => this.bridgeStatus

  readonly subscribeBridge = (listener: () => void): (() => void) => {
    this.bridgeListeners.add(listener)
    return () => { this.bridgeListeners.delete(listener) }
  }

  private updateBridge(patch: Partial<DirectBridgeStatus>): void {
    const next = { ...this.bridgeStatus, ...patch }
    if (JSON.stringify(next) === JSON.stringify(this.bridgeStatus)) return
    this.bridgeStatus = next
    for (const listener of this.bridgeListeners) listener()
  }

  /** The Mac does not announce that a bridge came or went, so the page asks. */
  async refreshBridge(): Promise<void> {
    if (this.revoked || this.restarting) return
    await this.bootstrap().catch(() => {})
  }

  /** Never throws. Without an answer the outcome is unknown, as when the bridge itself did not answer. */
  async openOnBridge(request: DirectBridgeOpenRequest): Promise<DirectBridgeOpenResult> {
    try {
      const response = await this.post('/api/v1/bridge/open', request, openTimeoutMs)
      if (!response.ok) return { status: await errorCode(response) ?? 'failed' }
      const ack = (await response.json()) as { status?: unknown; sshStatus?: unknown; hasCommand?: unknown } | null
      if (typeof ack?.status !== 'string') return { status: 'failed' }
      return { status: ack.status, ...(typeof ack.sshStatus === 'string' ? { sshStatus: ack.sshStatus } : {}), ...(ack.hasCommand === true ? { hasCommand: true } : {}) }
    } catch (error) {
      return { status: error instanceof RemoteError && error.status === 0 ? 'timeout' : 'failed' }
    }
  }

  async linkBridge(bridgeDeviceId: string): Promise<boolean> {
    const linked = await this.post('/api/v1/bridge/link', { bridgeDeviceId }).then((response) => response.ok, () => false)
    await this.refreshBridge()
    return linked
  }

  private post(path: string, body: unknown, timeout?: number): Promise<Response> {
    return this.request(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) }, timeout)
  }

  /** The signed bridge app as a zip; null when the Mac app was built without it. A plain link could not send the origin token. */
  async bridgeArchive(): Promise<Blob | null> {
    const response = await this.request('/api/v1/bridge/download', {}, chunkTimeoutMs)
    if (response.status === 404) return null
    if (!response.ok) throw await requestFailed(response)
    return response.blob()
  }

  /** The folder of a chat on the Mac. A chat that is newer than the last full read needs another one. */
  async chatFolder(chat: string): Promise<string | null> {
    if (!this.metadata?.chats[chat]) await this.envelope().catch(() => null)
    return this.metadata?.chats[chat]?.cwd ?? null
  }

  // MARK: Dangerous actions

  /** The folders inside `path`, or inside the home folder of the Mac. */
  async listFolders(path?: string, mode: DirectFolderMode = 'project'): Promise<DirectFolderListResponse> {
    await this.restarting?.ended
    const query = new URLSearchParams({ ...(path ? { path } : {}), ...(mode === 'project' ? {} : { mode }) }).toString()
    return actionAnswer(await this.request('/api/v1/fs/folders' + (query && '?' + query)))
  }

  async confirmDangerousAction(action: DirectDangerousAction, target: string): Promise<DirectConfirmResponse> {
    await this.restarting?.ended
    return actionAnswer(await this.post('/api/v1/confirm', { action, target }))
  }

  /** Any failure except `DirectActionFailure` and `notStored` leaves the outcome unknown; never repeat the call after one. */
  async executeDangerousAction(action: DirectDangerousAction, target: string, confirmationToken: string): Promise<DirectExecuteActionResponse> {
    if (this.restarting) throw new RemoteError('notStored')
    return actionAnswer(await this.post('/api/v1/actions/execute', { action, target, confirmationToken }, actionTimeoutMs))
  }

  // MARK: Attachments

  /** Resumes after the last chunk this browser knows the Mac stored. */
  async uploadAttachment(command: RemoteCommand, upload: AttachmentUpload, sleep = defaultSleep, prepared?: PreparedUpload): Promise<() => void> {
    const { file, progress } = upload
    const { id, key, type, digest } = prepared ?? await prepareUpload(command, upload)
    const base = `/api/v1/attachments/${id}`
    const total = Math.ceil(file.size / chunkSize)
    const saved = JSON.parse(localStorage.getItem(key) ?? 'null') as { id?: string; sent?: number } | null
    let sent = saved?.id === id ? saved.sent ?? 0 : 0
    const save = () => localStorage.setItem(key, JSON.stringify({ id, command: command.id, until: Date.now() + 86400000, sent }))
    const post = (path: string, body: BodyInit, contentType: string) => retryStep(async () => {
      const response = await this.request(base + path, { method: 'POST', headers: { 'Content-Type': contentType }, body }, chunkTimeoutMs)
      if (!response.ok) throw await requestFailed(response)
    }, sleep)
    const send = async () => {
      if (sent === 0) await post('/chunks/name', new Blob([file.name]), 'application/octet-stream')
      while (sent < total) {
        const start = sent * chunkSize
        await post('/chunks/' + sent, file.slice(start, start + chunkSize), 'application/octet-stream')
        sent += 1
        save()
        progress(Math.min(file.size, start + chunkSize) / file.size)
      }
      await post('/commit', JSON.stringify({ mediaType: type, byteCount: file.size, sha256: digest }), 'application/json')
    }
    save()
    const resumed = sent > 0
    try {
      try {
        await send()
      } catch (error) {
        if (!resumed || !(error instanceof RemoteError) || !lostChunkCodes.has(error.message)) throw error
        sent = 0
        await send()
      }
    } catch (error) {
      // The Mac refused this upload for good; the next attempt starts a new one.
      if (error instanceof RemoteError && (error.status === 400 || error.status === 409)) localStorage.removeItem(key)
      throw error
    }
    return () => localStorage.removeItem(key)
  }

  /** An upload ends before its command is sent, so there is no later state to report. */
  async latestUpload(): Promise<null> {
    return null
  }

  async fetchOriginal(command: RemoteCommand, image: string): Promise<Blob> {
    const query = new URLSearchParams({ chat: command.chat, image })
    const token = await this.read<{ url?: unknown }>(`/api/v1/attachments/${encodeURIComponent(image)}/token?${query}`)
    if (typeof token?.url !== 'string') throw new RemoteError('request', 404)
    const url = new URL(token.url, window.location.href)
    if (url.origin !== window.location.origin) throw new RemoteError('invalid')
    // The link itself is the proof, so the origin token stays out of it. A refusal says nothing about the pairing.
    const response = await fetch(url.pathname + url.search, { credentials: 'same-origin' })
    if (!response.ok) throw await requestFailed(response)
    const blob = await response.blob()
    if (await sha256Hex(await blob.arrayBuffer()) !== image.split('.')[0]) throw new Error('hash_mismatch')
    return blob
  }

  // MARK: Events

  get isSubscribed(): boolean {
    return this.connection !== null
  }

  async subscribe(_tab: string, handlers: RealtimeHandlers): Promise<void> {
    this.unsubscribe()
    const credentials = readDirectCredentials()
    if (!credentials) return this.revoke()
    this.handlers = handlers
    this.connection = connectDirectEvents({
      originToken: credentials.originToken,
      onRevoked: () => this.revoke(),
      onServiceRestart: () => this.beginRestart(),
      onClosed: (code) => {
        if (code !== abnormalClose) handlers.linkLost?.({ closeCode: code })
      },
      onPacket: (type, payload) => this.receive(type, payload),
      onStatus: (status) => {
        if (status === 'connected') {
          this.endRestart()
          this.present(null)
          handlers.ready()
          handlers.status('subscribed')
          handlers.liveStatus('subscribed')
        } else if (status === 'reconnecting') {
          // During a restart the Mac is expected to be away.
          if (!this.restarting) this.lost()
          // A refused upgrade looks like a lost connection, and the Mac may return with another version: bootstrap tells.
          void this.bootstrap().catch(() => {})
        }
      },
    })
  }

  unsubscribe(): void {
    this.connection?.close()
    this.connection = null
    this.handlers = null
    this.endRestart()
  }

  async disconnect(): Promise<void> {
    this.unsubscribe()
  }

  /** The Mac counts the open connection itself. */
  async setPresence(): Promise<void> {}

  async sendLive(payload: Record<string, string>): Promise<void> {
    this.send('live', payload)
  }

  async sendVoice(payload: Record<string, string>): Promise<void> {
    this.send('voice', payload)
  }

  private send(type: 'live' | 'voice', payload: Record<string, string>): void {
    if (!this.connection?.send(type, { ...payload, device: this.device })) throw new Error('The Mac is not connected.')
  }

  private receive(type: unknown, payload: unknown): void {
    switch (type) {
      case 'changed': {
        const { entity, revision } = (payload ?? {}) as { entity?: unknown; revision?: unknown }
        if (entity === 'device' && Number.isSafeInteger(Number(revision ?? NaN))) this.announced = Number(revision)
        this.handlers?.changed(payload)
        break
      }
      case 'live':
        this.handlers?.live(payload)
        break
      case 'voice':
        this.handlers?.voice(payload)
        break
      case 'restart': {
        const status = (payload as { status?: unknown } | null)?.status
        this.present(status === 'pending' || status === 'restarting' ? status : null)
        break
      }
      case 'servers.updated': {
        const servers = parseServersUpdated(payload)
        if (servers) this.updateBridge({ servers })
        break
      }
      case 'bridge.tunnels': {
        const tunnels = parseBridgeTunnels(payload)
        if (!tunnels) break
        // Only a connected bridge that serves this browser gets here, so this is news about its state too.
        const id = tunnels.bridgeDeviceId.toLowerCase()
        const others = this.bridgeStatus.bridges.filter((bridge) => bridge.id.toLowerCase() !== id)
        this.updateBridge({
          bridgeState: this.bridgeStatus.bridgeState === 'bridge_update_required' ? 'bridge_update_required' : 'bridge_online',
          bridges: [...others, { id: tunnels.bridgeDeviceId, deviceName: tunnels.deviceName, isLinked: true }],
          tunnels: { ...this.bridgeStatus.tunnels, [id]: tunnels },
        })
      }
    }
  }

  private present(restart: MacRestart | null): void {
    this.handlers?.presence(new Map([[this.device, restart]]))
  }

  private lost(): void {
    this.handlers?.liveStatus('lost')
    this.handlers?.status('failed')
  }

  /** The connection stays "connected" for the engine, so the restart shows instead of a lost server. */
  private beginRestart(): void {
    if (this.restarting) return
    let finish = () => {}
    const ended = new Promise<void>((resolve) => { finish = resolve })
    const timer = setTimeout(() => {
      this.endRestart()
      this.lost()
    }, directRestartLimitMs)
    this.restarting = { ended, end: () => { clearTimeout(timer); finish() } }
    this.present('restarting')
    this.handlers?.liveStatus('lost')
  }

  private endRestart(): void {
    this.restarting?.end()
    this.restarting = null
  }
}
