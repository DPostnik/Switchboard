// Connection, synchronization and command delivery of one signed-in tab, mirroring MobileModel.swift.
// Order on every (re)connect: subscribe first, then read, so no change between the two is lost.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { Bilingual } from '../i18n'
import { prepareUpload, type AttachmentUpload } from '../protocol/attachment'
import { RemoteError } from '../protocol/api'
import { commands, createsChat, newCommandID, queueRemovePrefix, validateCommand } from '../protocol/commands'
import {
  MAX_VOICE_BASE64_LENGTH,
  MAX_VOICE_SEQUENCE,
  bytesToBase64,
  parseVoicePacket,
} from '../protocol/dictation'
import { applyLiveText, clearLiveTexts, emptyLive, hasLiveGap, parseLivePacket, settleLive, type HostStopReason, type LiveChat, type LiveHostLoad } from '../protocol/live'
import { Receipts, chatKey, receiptKey } from '../protocol/receipts'
import { mergeTranscript, normalizeWebMessages, type TranscriptMessage } from '../protocol/messages'
import {
  advanceOutgoing,
  canRetry,
  deliveryPhase,
  isMessageCommand,
  outgoingKey,
  outgoingStorageKey,
  parseOutgoing,
  retryCommand,
  serializeOutgoing,
  trackOutgoing,
  type Outgoing,
} from '../protocol/outgoing'
import { parseInvalidation, type MacRestart } from '../protocol/realtime'
import { changedChats, mergeFetched, pruneReadCompletions, replaceDevice } from '../protocol/snapshot'
import { SupabaseTransport } from '../protocol/supabaseTransport'
import type { LinkFailure, RemoteTransport } from '../protocol/transport'
import type { LoadedInteraction, RemoteApprovalDetail, RemoteArchiveChatDetail, RemoteArchiveList, RemoteBacklogCardsFilter, RemoteBacklogCardsPage, RemoteBacklogDetail, RemoteChat, RemoteChatHistoryPage, RemoteCommand, RemoteDevice, RemoteInteraction, RemoteInteractionDetail, RemoteOverviewCardBody, RemoteProjectChatsPage, RemoteQueuedMessageDetail, RemoteQueueList, RemoteRoutineDetail, RemoteSkillsList, RemoteTurnDetail, RemoteTurnDetailSection, RemoteWorkDetail, RemoteWorkDetailTarget, WebMessage } from '../protocol/types'
import { isDirectMode } from '../direct'
import { dismissChatTurnNotifications } from '../pwa'
import { DictationCapture, DictationCaptureError } from './dictationCapture'
import { describeError } from './errors'
import {
  CACHE_BROADCAST_CHANNEL,
  allocateFetchSeq,
  areTranscriptCacheWritesHalted,
  bootTranscriptCache,
  haltTranscriptCacheWrites,
  isTranscriptCacheEnabled,
  pruneRemovedTranscripts,
  purgeDeviceTranscripts,
  purgeTranscriptCache,
  readCachedTranscript,
  writeCachedTranscript,
  type CachePurgeBroadcast,
} from './transcriptCache'

export type Connection = 'connecting' | 'syncing' | 'connected' | 'retrying' | 'offline' | 'signedOut' | 'failed' | 'stopped'

export interface WebTranscript {
  messages: WebMessage[] | null
  loading: boolean
  stale: boolean
  error: Bilingual | null
}

/** How the user's own check of a Mac ended. */
export interface ConnectionCheck {
  /** Lowercased device ID. */
  device: string
  outcome: 'unreachable' | 'restored'
}

export interface VoiceState {
  /** Chat key (`device:chat`) of the active dictation session, or null when idle. */
  key: string | null
  phase: 'starting' | 'recording' | 'finishing' | null
  partial: string
}

export const idleVoice: VoiceState = { key: null, phase: null, partial: '' }

export interface EngineState {
  connection: Connection
  error: Bilingual | null
  /** The channel is being checked; until it ends, an absent Mac is not reported as unreachable. */
  checkingConnection: boolean
  /** Result of the check the user started, shown for a short time. */
  checkResult: ConnectionCheck | null
  /** The first full read finished. */
  synced: boolean
  devices: RemoteDevice[]
  /** Recent commands of every Mac, newest first. */
  commands: RemoteCommand[]
  /** IDs of commands sent from this tab. */
  own: ReadonlySet<string>
  /** Macs on the channel, by lowercased device ID, with the app restart each one announces. */
  macs: ReadonlyMap<string, MacRestart | null>
  /** Why a Mac left, as it announced itself, by lowercased device ID; forgotten once it is back. */
  macOfflineReason: ReadonlyMap<string, HostStopReason>
  /** The latest load of each Mac, by lowercased device ID; forgotten when no newer one arrives. */
  hostLoad: ReadonlyMap<string, LiveHostLoad>
  /** Direct only: what is known about the lost connection; null while connected. */
  linkFailure: LinkFailure | null
  receipts: Receipts
  /** Messages sent from this browser that the published transcript does not settle yet, oldest first. */
  outgoing: readonly Outgoing[]
  /** Creation commands that no longer wait for their chat: the Mac listed it, or a later read did not find it. */
  settledCreations: ReadonlySet<string>
  /** Receipts the cloud lookup did not find after their send had ended. */
  undelivered: ReadonlySet<string>
  /** Chat or creation keys with a submission in flight. */
  inFlight: ReadonlySet<string>
  chatErrors: Readonly<Record<string, Bilingual>>
  /** Full transcripts of web chats by chat key. */
  web: Readonly<Record<string, WebTranscript>>
  /** Last activity of web chats: device -> chat -> ISO date. */
  lastActive: Readonly<Record<string, Readonly<Record<string, string>>>>
  /** False when the cloud has no web tables yet. */
  webTables: boolean | null
  /** Optimistic read acknowledgements keyed by `chatKey(device, chat)` -> acknowledged `unreadCompletionID`. */
  readCompletions: Readonly<Record<string, string>>
  /** Active remote dictation session for this tab. */
  voice: VoiceState
  /** Text and action the Mac streams for the chat on screen, by chat key. */
  live: Readonly<Record<string, LiveChat>>
}

/** Runs one operation at a time; requests made meanwhile merge into one more run. */
class SerialWork {
  private running = false
  private dirty = false
  private timer: ReturnType<typeof setTimeout> | null = null
  private ticket = 0
  request(delay: number, operation: () => Promise<void>, failure: (error: unknown) => void): void {
    this.dirty = true
    if (this.running || this.timer) return
    const ticket = this.ticket
    this.timer = setTimeout(async () => {
      this.timer = null
      if (ticket !== this.ticket) return
      this.running = true
      try {
        while (this.dirty && ticket === this.ticket) {
          this.dirty = false
          await operation()
        }
      } catch (error) {
        if (ticket === this.ticket) failure(error)
      } finally {
        if (ticket === this.ticket) this.running = false
      }
    }, delay)
  }
  cancel(): void {
    this.ticket += 1
    if (this.timer) clearTimeout(this.timer)
    this.timer = null
    this.running = false
    this.dirty = false
  }
}

class Cancelled extends Error {}

const replicationWait = 5000
const presenceIdle = 120_000
/** Packets of a Mac that said it leaves may still arrive for this time. */
const leavingMs = 10_000
/** The Mac sends its load every 5 seconds; an older one says nothing about now. */
const hostLoadExpiryMs = 30_000
/** A check ends after this time at the latest; longer than the 10 s a channel join may take. */
const checkWindowMs = 15_000
/** On a connected channel a present Mac shows up within this time. */
const checkSettleMs = 3000
const restoredResultMs = 4000
/** The Mac publishes its chat list right after it reports a command as done; a list read later than this without the chat means it is archived or closed. */
export const creationListingMs = 30_000
/** "Checked just now" is not shown longer than this. */
const unreachableResultMs = 60_000
const webDebounce = 300
const lastActiveDebounce = 2000
const maxVoiceQueueFrames = 24
const deltaOverlapMs = 5_000
const activeChatWindowMs = 120_000
const probeBackoffMs = [30_000, 60_000, 120_000] as const
const maxSelectiveFetchIDs = 200
const maxPrefetchQueue = 8

interface DetailWaiter<Detail> {
  resolve: (detail: Detail) => void
  reject: (error: Error) => void
  timer: ReturnType<typeof setTimeout>
}
/** How long the `/` list uses the skills of an earlier answer. */
const skillsCacheMs = 60_000
/** Time for a reordered packet to arrive before the text is requested again. */
const liveGapMs = 400
/** The Mac answers a request at once; after `liveAttempts` without an answer the text comes from the database again. */
const liveAnswerMs = 3000
const liveAttempts = 3
/** Pauses before the live text of a running chat is requested again after a failure; each attempt takes two Presence updates. */
const liveRetryMs = [15_000, 30_000, 60_000] as const

interface WebSyncMeta {
  cursor: string | null
  reconciledLatch: string | null
  needsReconcile: boolean
  fetchSeq: number | null
  authoritative: boolean
}

interface WebFetchResult {
  messages: WebMessage[]
  authoritative: boolean
  fetchSeq: number | null
  baseFetchSeq: number | null
  expectedEpoch: number
}

function normalizeTimestamp(value: string): string {
  return value.replace(/\+00:00$/, 'Z')
}

function timestampsEqual(a: string | null | undefined, b: string | null | undefined): boolean {
  if (!a && !b) return true
  if (!a || !b) return false
  if (normalizeTimestamp(a) === normalizeTimestamp(b)) return true
  const hasSubMs = (s: string) => /\.\d{4,}/.test(s)
  if (hasSubMs(a) || hasSubMs(b)) return false
  const ta = Date.parse(a)
  const tb = Date.parse(b)
  return Number.isFinite(ta) && Number.isFinite(tb) && ta === tb
}

function maxUpdatedCursor(messages: readonly WebMessage[]): string | null {
  let best: string | null = null
  let bestMs = Number.NEGATIVE_INFINITY
  for (const msg of messages) {
    if (!msg.updated) continue
    const ms = Date.parse(msg.updated)
    if (!Number.isFinite(ms)) continue
    if (ms > bestMs || (ms === bestMs && (!best || normalizeTimestamp(msg.updated) > normalizeTimestamp(best)))) {
      bestMs = ms
      best = msg.updated
    }
  }
  return best
}

function makeReconciledLatch(webMessages: number | null | undefined, cursor: string | null): string | null {
  if (typeof webMessages !== 'number') return null
  return `${webMessages}|${cursor ? normalizeTimestamp(cursor) : ''}`
}

interface ActiveVoiceSession {
  id: string
  key: string
  device: string
  chat: string
  seq: number
  startSent: boolean
  capture: DictationCapture
  onFinal: (words: string) => void
  timer: ReturnType<typeof setTimeout> | null
  queue: Array<Uint8Array | 'finish'>
  sending: boolean
  finishing: boolean
}

function describeVoiceError(error: unknown): Bilingual {
  if (error instanceof DictationCaptureError) {
    switch (error.code) {
      case 'unsupported':
        return {
          ru: 'Микрофон недоступен в этом браузере или без HTTPS.',
          en: 'Microphone capture is unavailable in this browser or without HTTPS.',
        }
      case 'permissionDenied':
        return {
          ru: 'Разреши доступ к микрофону в настройках браузера.',
          en: 'Allow microphone access in browser settings.',
        }
      case 'noMicrophone':
        return { ru: 'Микрофон не найден.', en: 'No microphone found.' }
      case 'micUnavailable':
        return { ru: 'Не удалось открыть микрофон.', en: 'Could not open the microphone.' }
      default:
        return { ru: 'Ошибка записи с микрофона.', en: 'Microphone recording error.' }
    }
  }
  return describeError(error)
}

/** The state's sent messages, brought up to date with its commands, desktop queues and transcripts. */
export function settledOutgoing(state: EngineState): readonly Outgoing[] {
  return advanceOutgoing(state.outgoing, state.commands, (item) => {
    const { device, chat: id } = item.command
    const chat = state.devices.find((value) => value.id.toLowerCase() === device.toLowerCase())?.snapshot.chats.find((value) => value.id === id)
    return chat ? { chat, messages: mergeTranscript(state.web[outgoingKey(item)]?.messages, chat.messages) } : null
  })
}

export class Engine {
  readonly api: RemoteTransport
  readonly owner: string
  private readonly tab = newCommandID()
  private readonly receiptStorage: string
  private state: EngineState
  private listeners = new Set<() => void>()
  private voiceSubscribed = false
  private voiceSession: ActiveVoiceSession | null = null
  /** The realtime channel itself: a successful read over HTTP says nothing about it. */
  private channelState: 'idle' | 'subscribing' | 'subscribed' | 'disconnected' = 'idle'
  /** The Mac the user asked to check. */
  private checkDevice: string | null = null
  private checkTimer: ReturnType<typeof setTimeout> | null = null
  private settleTimer: ReturnType<typeof setTimeout> | null = null
  /** Creations that wait for their chat -> when the Mac was first known to have run them. */
  private creationWaits = new Map<string, number | null>()
  private creationTimer: ReturnType<typeof setTimeout> | null = null
  private creationStep = 0
  private resultTimer: ReturnType<typeof setTimeout> | null = null
  private generation = 0
  private work = new SerialWork()
  private dirtyDevices = new Set<string>()
  private dirtyCommands = new Set<string>()
  private needsFullSync = false
  private retryAttempt = 0
  private retryTimer: ReturnType<typeof setTimeout> | null = null
  private replicationReady = false
  private resolveReplicationReady: (() => void) | null = null
  private replicationPromise: Promise<void> = Promise.resolve()
  private webTimers = new Map<string, ReturnType<typeof setTimeout>>()
  private webLoading = new Set<string>()
  private webAgain = new Set<string>()
  private webMeta = new Map<string, WebSyncMeta>()
  private cacheEnabled = false
  private cacheEpoch = 0
  private cacheBootPromise: Promise<void> | null = null
  private cacheChannel: BroadcastChannel | null = null
  private prefetchQueue: Array<{ device: string; chat: string; key: string }> = []
  private prefetchActiveKey: string | null = null
  private probeTimer: ReturnType<typeof setTimeout> | null = null
  private probeStep = 0
  private probeInFlight = false
  private activeTimers = new Map<string, ReturnType<typeof setTimeout>>()
  private sentReads = new Map<string, string>()
  /** When each entry of `macOfflineReason` arrived. */
  private readonly offlineReasonTimes = new Map<string, number>()
  private readonly hostLoadTimers = new Map<string, ReturnType<typeof setTimeout>>()
  private watched: { device: string; chat: string } | null = null
  private tracked = false
  /** This tab's Presence says that it takes live packets. */
  private trackedLive = false
  private liveUnanswered = 0
  private liveFailed = false
  private liveRetries = 0
  private liveRetryTimer: ReturnType<typeof setTimeout> | null = null
  private liveTimer: ReturnType<typeof setTimeout> | null = null
  private liveGapTimer: ReturnType<typeof setTimeout> | null = null
  private workDetailWaiters = new Map<string, DetailWaiter<RemoteWorkDetail>>()
  private queueDetailWaiters = new Map<string, DetailWaiter<RemoteQueuedMessageDetail>>()
  private approvalDetailWaiters = new Map<string, DetailWaiter<RemoteApprovalDetail>>()
  private interactionDetailWaiters = new Map<string, DetailWaiter<RemoteInteractionDetail>>()
  private queueListWaiters = new Map<string, DetailWaiter<RemoteQueueList>>()
  private skillsWaiters = new Map<string, DetailWaiter<RemoteSkillsList>>()
  private archiveListWaiters = new Map<string, DetailWaiter<RemoteArchiveList>>()
  private archiveChatWaiters = new Map<string, DetailWaiter<RemoteArchiveChatDetail>>()
  private projectChatsWaiters = new Map<string, DetailWaiter<RemoteProjectChatsPage>>()
  private backlogCardsWaiters = new Map<string, DetailWaiter<RemoteBacklogCardsPage>>()
  private backlogDetailWaiters = new Map<string, DetailWaiter<RemoteBacklogDetail>>()
  private cardBodyWaiters = new Map<string, DetailWaiter<RemoteOverviewCardBody>>()
  private routineDetailWaiters = new Map<string, DetailWaiter<RemoteRoutineDetail>>()
  private chatHistoryWaiters = new Map<string, DetailWaiter<RemoteChatHistoryPage>>()
  private turnDetailWaiters = new Map<string, DetailWaiter<RemoteTurnDetail>>()
  private skillsCache = new Map<string, { until: number; list: Promise<RemoteSkillsList> }>()
  private hiddenTimer: ReturnType<typeof setTimeout> | null = null
  private stopped = true
  private cleanup: (() => void)[] = []

  constructor(source: SupabaseClient | RemoteTransport, owner: string) {
    this.owner = owner
    this.api = 'checkSchema' in source ? source : new SupabaseTransport(source, owner)
    this.receiptStorage = 'switchboard.receipts.' + owner.toLowerCase()
    let stored: string | null = null
    let sent: string | null = null
    try {
      stored = localStorage.getItem(this.receiptStorage)
      sent = localStorage.getItem(outgoingStorageKey(owner))
    } catch {
      stored = null
    }
    const outgoing = parseOutgoing(sent)
    this.state = {
      connection: 'stopped', error: null, checkingConnection: false, checkResult: null, synced: false, devices: [], commands: [], own: new Set(outgoing.map((item) => item.command.id)), macs: new Map(), macOfflineReason: new Map(), hostLoad: new Map(), linkFailure: null,
      receipts: Receipts.parse(stored), outgoing, settledCreations: new Set(), undelivered: new Set(), inFlight: new Set(), chatErrors: {}, web: {}, lastActive: {}, webTables: null,
      readCompletions: {}, voice: idleVoice, live: {},
    }
  }

  // MARK: Store

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }
  getState = (): EngineState => this.state

  private set(patch: Partial<EngineState>): void {
    const next = { ...this.state, ...patch }
    if (patch.outgoing || patch.commands || patch.devices || patch.web) next.outgoing = settledOutgoing(next)
    if (patch.commands || patch.devices || patch.receipts || patch.outgoing || patch.settledCreations) this.followCreations(next)
    const save = next.outgoing !== this.state.outgoing || (next.receipts !== this.state.receipts && next.outgoing.length > 0)
    this.state = next
    if (save) this.saveOutgoing()
    for (const listener of this.listeners) listener()
  }

  // MARK: New chats

  /** Settles creations whose chat is listed and keeps the others under observation. The Mac stops listing an archived
   *  chat, so an unlisted chat is not always one that is still starting. Changes `next` before it is published. */
  private followCreations(next: EngineState): void {
    const creations = new Map<string, Pick<RemoteCommand, 'id' | 'device' | 'chat' | 'kind' | 'status'>>()
    for (const command of next.receipts.commands) creations.set(command.id, command)
    for (const { command, status } of next.outgoing) creations.set(command.id, { ...command, status })
    for (const command of next.commands) if (next.own.has(command.id)) creations.set(command.id, command)
    const settled = new Set(next.settledCreations)
    const gone = new Set<string>()
    const waits = new Map<string, number | null>()
    let progressed = false
    for (const command of creations.values()) {
      const { id, status } = command
      if (!createsChat(command)) continue
      const device = next.devices.find((value) => value.id.toLowerCase() === command.device.toLowerCase())
      if (device?.snapshot.chats.some((chat) => chat.id === command.chat)) settled.add(id)
      else if (settled.has(id)) gone.add(id)
      else if (['pending', 'claimed', 'submitted'].includes(status)) {
        const known = this.creationWaits.get(id)
        const ran = status === 'submitted' ? known ?? Date.now() : null
        if (known === undefined || known !== ran) progressed = true
        waits.set(id, ran)
      }
    }
    if (settled.size !== next.settledCreations.size) next.settledCreations = settled
    // Without its stored copy, a reloaded page does not wait for the chat again.
    if (next.outgoing.some((item) => gone.has(item.command.id))) next.outgoing = next.outgoing.filter((item) => !gone.has(item.command.id))
    this.creationWaits = waits
    if (progressed || !waits.size) {
      this.clearCreationTimer()
      this.creationStep = 0
    }
    if (waits.size && !this.creationTimer) this.scheduleCreationCheck()
  }

  private clearCreationTimer(): void {
    if (this.creationTimer) clearTimeout(this.creationTimer)
    this.creationTimer = null
  }

  /** Broadcasts can be lost on a channel that looks connected, so a waiting creation is read again with growing pauses. */
  private scheduleCreationCheck(): void {
    if (this.stopped) return
    const delay = probeBackoffMs[Math.min(this.creationStep, probeBackoffMs.length - 1)]!
    this.creationTimer = setTimeout(() => {
      this.creationTimer = null
      this.creationStep += 1
      this.scheduleCreationCheck()
      // A hidden or offline page reads everything when it is back.
      if (document.visibilityState === 'hidden' || navigator.onLine === false || ['signedOut', 'failed'].includes(this.state.connection)) return
      for (const device of this.state.devices) {
        const waiting = [...this.state.receipts.commands, ...this.state.outgoing.map((item) => item.command), ...this.state.commands]
          .filter((command) => this.creationWaits.has(command.id) && command.device.toLowerCase() === device.id.toLowerCase())
        if (!waiting.length) continue
        this.dirtyDevices.add(device.id)
        waiting.forEach((command) => this.dirtyCommands.add(command.id))
      }
      this.requestUpdates()
    }, delay)
  }

  /** After a read of `devices` that began at `started`: a chat the Mac created well before and does not list is archived or closed. */
  private settleUnlistedCreations(started: number, devices: ReadonlySet<string>): void {
    const ended = this.state.commands.filter((command) => {
      const ran = this.creationWaits.get(command.id)
      return ran != null && started - ran >= creationListingMs && devices.has(command.device.toLowerCase())
    })
    if (ended.length) this.set({ settledCreations: new Set([...this.state.settledCreations, ...ended.map((command) => command.id)]) })
  }

  // MARK: Connection

  start(): void {
    if (!this.stopped) return
    this.stopped = false
    this.cacheEnabled = isTranscriptCacheEnabled()
    if (typeof BroadcastChannel !== 'undefined') {
      try {
        const channel = new BroadcastChannel(CACHE_BROADCAST_CHANNEL)
        channel.onmessage = (event: MessageEvent<CachePurgeBroadcast>) => this.handleCacheBroadcast(event.data)
        this.cacheChannel = channel
      } catch {
        this.cacheChannel = null
      }
    }
    this.cacheBootPromise = bootTranscriptCache(this.owner).then(
      (res) => {
        if (!this.stopped) {
          this.cacheEnabled = res.enabled
          this.cacheEpoch = res.epoch
        }
      },
      () => {
        if (!this.stopped) this.cacheEnabled = false
      },
    )
    const online = () => {
      if (this.state.connection === 'offline') this.set({ connection: 'retrying' })
      this.requestFullSync()
      void this.checkConnection()
    }
    const offline = () => this.set({ connection: 'offline' })
    const visibility = () => this.visibilityChanged()
    const pageshow = (event: PageTransitionEvent) => {
      if (event.persisted) void this.checkConnection()
    }
    const focus = () => {
      if (this.needsReconnect()) void this.checkConnection()
    }
    window.addEventListener('online', online)
    window.addEventListener('offline', offline)
    window.addEventListener('pageshow', pageshow)
    window.addEventListener('focus', focus)
    document.addEventListener('visibilitychange', visibility)
    this.cleanup = [
      () => window.removeEventListener('online', online),
      () => window.removeEventListener('offline', offline),
      () => window.removeEventListener('pageshow', pageshow),
      () => window.removeEventListener('focus', focus),
      () => document.removeEventListener('visibilitychange', visibility),
    ]
    this.beginCheck()
    void this.connect()
  }

  stop(): void {
    this.stopped = true
    this.generation += 1
    this.work.cancel()
    this.cleanup.forEach((dispose) => dispose())
    this.cleanup = []
    for (const timer of [...this.webTimers.values(), ...this.activeTimers.values()]) clearTimeout(timer)
    this.webTimers.clear()
    this.activeTimers.clear()
    this.clearCreationTimer()
    this.creationWaits.clear()
    this.creationStep = 0
    this.sentReads.clear()
    this.prefetchQueue.length = 0
    this.prefetchActiveKey = null
    if (this.cacheChannel) {
      try {
        this.cacheChannel.close()
      } catch {
        // Ignore close errors.
      }
      this.cacheChannel = null
    }
    if (this.retryTimer) clearTimeout(this.retryTimer)
    if (this.hiddenTimer) clearTimeout(this.hiddenTimer)
    this.clearLiveTimers()
    this.clearLiveRetry()
    this.rejectDetailWaiters('stopped')
    this.clearProbeTimer()
    this.resolveReplicationReady?.()
    this.resolveReplicationReady = null
    this.clearCheckTimers()
    if (this.resultTimer) clearTimeout(this.resultTimer)
    this.resultTimer = null
    this.removeChannels()
    this.channelState = 'idle'
    this.set({ connection: 'stopped', macs: new Map(), checkingConnection: false, checkResult: null })
    this.forgetHostLoad()
  }

  private removeChannels(): void {
    this.cancelVoice(undefined, undefined, false)
    this.voiceSubscribed = false
    this.api.unsubscribe()
  }

  // MARK: Connection check

  private macPresent(): boolean {
    const device = this.checkDevice ?? this.watched?.device
    return device ? this.state.macs.has(device) : this.state.macs.size > 0
  }

  /** A channel that is still subscribing is left alone. */
  private needsReconnect(): boolean {
    return this.channelState === 'disconnected' || (this.channelState === 'subscribed' && !this.macPresent())
  }

  /** Checks the path to the Mac: reads again, and replaces the channel when it is down or does not show the Mac.
   *  `deviceID` marks a check the user started, which reports its result. Commands are never sent again here. */
  async checkConnection(deviceID?: string): Promise<void> {
    if (this.stopped) return
    if (deviceID) {
      this.checkDevice = deviceID.toLowerCase()
      this.setCheckResult(null)
    }
    if (this.state.checkingConnection || navigator.onLine === false) return
    const reconnect = this.needsReconnect()
    this.beginCheck()
    if (reconnect) await this.replaceConnection()
    else this.requestFullSync()
  }

  private beginCheck(): void {
    this.clearCheckTimers()
    this.set({ checkingConnection: true })
    this.checkTimer = setTimeout(() => this.finishCheck(), checkWindowMs)
  }

  private clearCheckTimers(): void {
    if (this.checkTimer) clearTimeout(this.checkTimer)
    if (this.settleTimer) clearTimeout(this.settleTimer)
    this.checkTimer = null
    this.settleTimer = null
  }

  /** Ends a check once the Mac is there, or shortly after the channel works without it. */
  private advanceCheck(): void {
    if (!this.state.checkingConnection || this.state.connection !== 'connected') return
    if (this.macPresent()) this.finishCheck()
    else if (!this.settleTimer) this.settleTimer = setTimeout(() => this.finishCheck(), checkSettleMs)
  }

  private finishCheck(): void {
    this.clearCheckTimers()
    const device = this.checkDevice
    const connected = this.state.connection === 'connected'
    const present = this.macPresent()
    this.checkDevice = null
    this.set({ checkingConnection: false })
    // Without the server nothing is known about the Mac; the server banner reports that.
    if (device && connected) this.setCheckResult({ device, outcome: present ? 'restored' : 'unreachable' })
  }

  private setCheckResult(checkResult: ConnectionCheck | null): void {
    if (this.resultTimer) clearTimeout(this.resultTimer)
    this.resultTimer = checkResult
      ? setTimeout(() => this.setCheckResult(null), checkResult.outcome === 'restored' ? restoredResultMs : unreachableResultMs)
      : null
    if (this.state.checkResult !== checkResult) this.set({ checkResult })
  }

  /** Replaces the socket too: after a suspended page it can look open while nothing arrives on it. */
  private async replaceConnection(): Promise<void> {
    const ticket = ++this.generation
    if (this.retryTimer) clearTimeout(this.retryTimer)
    this.retryTimer = null
    this.work.cancel()
    this.tracked = false
    this.trackedLive = false
    this.channelState = 'subscribing'
    this.removeChannels()
    this.set({ connection: 'connecting', macs: new Map() })
    this.forgetHostLoad()
    try {
      await this.api.disconnect()
    } catch {
      // The next subscription opens a socket if none is left.
    }
    if (ticket !== this.generation || this.stopped) return
    void this.connect()
    // The data can be read before the channel is back.
    this.requestFullSync()
  }

  private async connect(): Promise<void> {
    const ticket = ++this.generation
    this.channelState = 'subscribing'
    this.replicationReady = false
    this.replicationPromise = new Promise<void>((resolve) => {
      this.resolveReplicationReady = resolve
    })
    this.set({ connection: navigator.onLine === false ? 'offline' : 'connecting' })
    await this.api.subscribe(this.tab, {
      changed: (payload) => this.invalidated(payload),
      live: (payload) => this.receiveLive(payload),
      voice: (payload) => this.receiveVoice(payload),
      linkLost: (failure) => this.set({ linkFailure: { ...this.state.linkFailure, ...failure } }),
      presence: (macs) => this.presenceChanged(macs),
      ready: () => {
        this.replicationReady = true
        this.resolveReplicationReady?.()
        this.resolveReplicationReady = null
      },
      status: (status, error) => {
        if (ticket !== this.generation || this.stopped) return
        if (status === 'subscribed') {
          this.channelState = 'subscribed'
          if (this.state.linkFailure) this.set({ linkFailure: null })
          void this.subscribed(ticket)
        } else if (status === 'failed') {
          this.channelState = 'disconnected'
          this.work.cancel()
          this.tracked = false
          const unauthorized = /unauthori[sz]ed|permission|denied|jwt/i.test(error?.message ?? '')
          this.set({ connection: navigator.onLine === false ? 'offline' : unauthorized ? 'failed' : 'retrying', macs: new Map() })
          this.forgetHostLoad()
        } else {
          this.channelState = 'disconnected'
          this.tracked = false
          this.set({ connection: 'retrying', macs: new Map() })
          this.forgetHostLoad()
          this.scheduleReconnect()
        }
      },
      liveStatus: (status) => {
        if (ticket !== this.generation || this.stopped) return
        this.voiceSubscribed = status === 'subscribed'
        this.restartLive()
        if (status === 'lost' && this.voiceSession) {
          this.cancelVoice(undefined, { ru: 'Канал диктовки отключён.', en: 'Dictation channel disconnected.' }, false)
        }
      },
    })
  }

  private presenceChanged(macs: Map<string, MacRestart | null>): void {
    const previous = this.state.macs
    if (macs.size !== previous.size || [...macs].some(([id, restart]) => previous.get(id) !== restart)) this.set({ macs })
    for (const id of macs.keys()) if (!previous.has(id)) this.forgetOfflineReason(id)
    this.forgetHostLoad((device) => !macs.has(device))
    this.advanceCheck()
    const result = this.state.checkResult
    if (result?.outcome === 'unreachable' && macs.has(result.device)) this.setCheckResult(null)
    // A Mac that just started knows neither this tab's chat nor an earlier failure.
    if (this.watched && macs.has(this.watched.device) && !previous.has(this.watched.device)) this.restartLive()
    if (this.voiceSession && !macs.has(this.voiceSession.device)) {
      this.cancelVoice(this.voiceSession.key, { ru: 'Mac вышел из сети.', en: 'The Mac went offline.' }, false)
    }
  }

  private setHostLoad(device: string, load: LiveHostLoad): void {
    clearTimeout(this.hostLoadTimers.get(device))
    this.hostLoadTimers.set(device, setTimeout(() => this.forgetHostLoad((id) => id === device), hostLoadExpiryMs))
    this.set({ hostLoad: new Map(this.state.hostLoad).set(device, load) })
  }

  private forgetHostLoad(isGone: (device: string) => boolean = () => true): void {
    const gone = [...this.state.hostLoad.keys()].filter(isGone)
    if (gone.length === 0) return
    const hostLoad = new Map(this.state.hostLoad)
    for (const device of gone) {
      clearTimeout(this.hostLoadTimers.get(device))
      this.hostLoadTimers.delete(device)
      hostLoad.delete(device)
    }
    this.set({ hostLoad })
  }

  private setOfflineReason(device: string, reason: HostStopReason): void {
    this.offlineReasonTimes.set(device, Date.now())
    this.set({ macOfflineReason: new Map(this.state.macOfflineReason).set(device, reason) })
  }

  private forgetOfflineReason(device: string): void {
    if (!this.state.macOfflineReason.has(device)) return
    const macOfflineReason = new Map(this.state.macOfflineReason)
    macOfflineReason.delete(device)
    this.set({ macOfflineReason })
  }

  /** A connection may outlive a short sleep, so news from the Mac also shows that it is back. What was still on the way
   *  when it left does not. */
  private heardFrom(device: string): void {
    if (Date.now() - (this.offlineReasonTimes.get(device) ?? 0) > leavingMs) this.forgetOfflineReason(device)
  }

  private scheduleReconnect(): void {
    if (this.stopped || this.retryTimer) return
    const delay = Math.min(30, 2 ** Math.min(this.retryAttempt, 5)) * 1000 * (0.8 + Math.random() * 0.4)
    this.retryAttempt = Math.min(this.retryAttempt + 1, 6)
    this.retryTimer = setTimeout(() => {
      this.retryTimer = null
      if (this.stopped) return
      // Callbacks of the old channel (its CLOSED included) belong to an older generation.
      this.generation += 1
      this.removeChannels()
      void this.connect()
    }, delay)
  }

  private async subscribed(ticket: number): Promise<void> {
    this.work.cancel()
    this.dirtyDevices.clear()
    this.dirtyCommands.clear()
    if (document.visibilityState !== 'hidden') await this.track(true)
    if (!this.replicationReady) {
      let timer: ReturnType<typeof setTimeout> | null = null
      await Promise.race([
        this.replicationPromise,
        new Promise<void>((resolve) => {
          timer = setTimeout(resolve, replicationWait)
        }),
      ])
      if (timer) clearTimeout(timer)
      if (ticket !== this.generation || this.stopped) return
    }
    this.set({ connection: 'syncing' })
    this.needsFullSync = true
    this.requestUpdates(0)
  }

  private async track(on: boolean): Promise<void> {
    const live = on && this.voiceSubscribed && !this.liveFailed
    if (!this.api.isSubscribed || (on === this.tracked && live === this.trackedLive)) return
    this.tracked = on
    this.trackedLive = live
    try {
      await this.api.setPresence(on, live)
    } catch {
      this.tracked = !on
    }
  }

  /** A hidden tab stops counting as a watching phone after a while, so the Mac can slow down. */
  private visibilityChanged(): void {
    if (this.hiddenTimer) clearTimeout(this.hiddenTimer)
    this.hiddenTimer = null
    if (document.visibilityState === 'hidden') {
      this.clearProbeTimer()
      this.clearLiveRetry()
      this.hiddenTimer = setTimeout(() => void this.track(false), presenceIdle)
    } else {
      this.liveFailed = false
      this.liveRetries = 0
      void this.track(true)
      this.requestLive()
      this.requestFullSync()
      void this.checkConnection()
    }
  }

  /** The connection after a successful read. Mac Presence is only known while the channel is subscribed. */
  private connectionAfterRead(): Connection {
    if (this.channelState === 'subscribing') return 'connecting'
    if (this.channelState === 'disconnected') return this.state.connection === 'failed' ? 'failed' : 'retrying'
    return 'connected'
  }

  private invalidated(payload: unknown): void {
    const event = parseInvalidation(payload)
    if (!event) return // Unknown events are ignored; events never carry instructions.
    if (event.entity === 'device') {
      this.heardFrom(event.device)
      this.dirtyDevices.add(event.device)
    } else if (event.entity === 'command' && event.id) this.dirtyCommands.add(event.id)
    else if (event.entity === 'web' && event.chat) {
      this.webChanged(event.device, event.chat)
      return
    }
    this.requestUpdates()
  }

  requestFullSync(): void {
    if (this.stopped) return
    this.needsFullSync = true
    this.requestUpdates(0)
  }

  private requestUpdates(delay = 40): void {
    if (this.stopped) return
    if (!this.needsFullSync && this.dirtyDevices.size === 0 && this.dirtyCommands.size === 0) return
    this.work.request(delay, () => this.applyChanges(), (error) => this.syncFailed(error))
  }

  private syncFailed(error: unknown): void {
    if (error instanceof Cancelled || this.stopped) return
    if (error instanceof RemoteError && error.kind === 'signedOut') {
      if (error.status === 401) void this.handleUnauthorized()
      this.clearProbeTimer()
      this.set({ connection: 'signedOut', error: describeError(error) })
      return
    }
    if (error instanceof RemoteError && error.kind === 'setup') {
      this.set({ connection: 'failed', error: describeError(error) })
      return
    }
    this.set({ connection: navigator.onLine === false ? 'offline' : 'retrying', error: describeError(error) })
    // Reads are safe to repeat; commands are never resent here.
    this.needsFullSync = true
    const delay = Math.min(30, 2 ** Math.min(this.retryAttempt, 5)) * 1000
    this.retryAttempt = Math.min(this.retryAttempt + 1, 6)
    setTimeout(() => this.requestUpdates(0), delay)
  }

  private async handleUnauthorized(): Promise<void> {
    haltTranscriptCacheWrites()
    try {
      await this.api.owner()
    } catch (error) {
      // Writes stay halted; nothing is purged when the session state is unknown.
      if (error instanceof RemoteError && error.kind === 'signedOut') await purgeTranscriptCache('401-no-session')
    }
  }

  private handleCacheBroadcast(message: CachePurgeBroadcast | undefined): void {
    if (!message || this.stopped) return
    if (message.type === 'purge') {
      if (typeof message.epoch === 'number' && message.epoch > this.cacheEpoch) {
        this.cacheEpoch = message.epoch
      }
      this.cacheEnabled = false
      haltTranscriptCacheWrites()
      this.prefetchQueue.length = 0
    } else if (message.type === 'purge-device') {
      if (typeof message.epoch === 'number' && message.epoch > this.cacheEpoch) {
        this.cacheEpoch = message.epoch
      }
      if (message.deviceID) {
        const prefix = message.deviceID.toLowerCase() + '|'
        for (const key of [...this.webMeta.keys()]) {
          if (key.toLowerCase().startsWith(prefix)) this.webMeta.delete(key)
        }
        this.prefetchQueue = this.prefetchQueue.filter((item) => !item.key.toLowerCase().startsWith(prefix))
      }
    }
  }

  private handleDeviceUnpaired(deviceID: string): void {
    const prefix = deviceID.toLowerCase() + '|'
    for (const key of [...this.webMeta.keys()]) {
      if (key.toLowerCase().startsWith(prefix)) this.webMeta.delete(key)
    }
    this.prefetchQueue = this.prefetchQueue.filter((item) => !item.key.toLowerCase().startsWith(prefix))
    this.set({ outgoing: this.state.outgoing.filter((item) => !outgoingKey(item).startsWith(prefix)) })
    void purgeDeviceTranscripts(deviceID).then((res) => {
      if (!this.stopped && res.purged && res.epoch > this.cacheEpoch) {
        this.cacheEpoch = res.epoch
      }
    })
  }

  private async pruneCacheAfterFullSync(validKeys: ReadonlySet<string>): Promise<void> {
    if (this.cacheBootPromise) await this.cacheBootPromise
    if (this.stopped || !this.cacheEnabled || areTranscriptCacheWritesHalted()) return
    await pruneRemovedTranscripts(this.owner, this.cacheEpoch, validKeys)
  }

  private async synchronize(): Promise<void> {
    const ticket = this.generation
    if (this.state.connection !== 'connected') await this.api.checkSchema()
    const fetched = await this.api.devices()
    const [commandLists, webChatResults] = await Promise.all([
      Promise.all(fetched.map((device) => this.api.commands(device.id))),
      Promise.all(fetched.map(async (device) => {
        try {
          return { id: device.id, value: await this.api.webChats(device.id) }
        } catch {
          // Older cloud schema: no expiry dates.
          return { id: device.id, value: undefined }
        }
      })),
    ])
    const updated: RemoteCommand[] = commandLists.flat()
    // An unconfirmed command may be older than the bounded recent list.
    const seenCommandIDs = new Set(updated.map((command) => command.id))
    const missingReceipts = this.state.receipts.commands.filter((receipt) => !seenCommandIDs.has(receipt.id))
    const absent = new Set<string>()
    const missing = new Map(missingReceipts.map((receipt) => [receipt.id, this.state.inFlight.has(receiptKey(receipt))]))
    for (const item of this.state.outgoing) {
      const { id } = item.command
      if (['pending', 'claimed'].includes(item.status) && !seenCommandIDs.has(id) && !missing.has(id)) missing.set(id, true)
    }
    await Promise.all([...missing].map(async ([id, sending]) => {
      const found = await this.api.command(id)
      if (found) updated.push(found)
      // Its send had ended before this lookup, so the queue never stored it.
      else if (!sending) absent.add(id)
    }))
    const lastActive: Record<string, Record<string, string>> = {}
    let webTables = this.state.webTables
    for (const entry of webChatResults) {
      if (entry.value === null) webTables = false
      else if (entry.value !== undefined) {
        lastActive[entry.id] = entry.value
        webTables = true
      }
    }
    if (ticket !== this.generation || this.stopped) throw new Cancelled()
    const previousDevices = this.state.devices
    const devices = mergeFetched(previousDevices, fetched)
    const nextDeviceIDs = new Set(devices.map((device) => device.id.toLowerCase()))
    for (const previousDevice of previousDevices) {
      if (!nextDeviceIDs.has(previousDevice.id.toLowerCase())) {
        this.handleDeviceUnpaired(previousDevice.id)
      }
    }
    const readCompletions = pruneReadCompletions(this.state.readCompletions, devices)
    this.sentReads.clear()
    const known = new Set(updated.map((command) => command.id))
    const kept = this.state.commands.filter((command) => this.state.own.has(command.id) && !known.has(command.id) && devices.some((device) => device.id === command.device))
    // A reconnect may have missed web broadcasts: reconcile every existing transcript when opened.
    const web: Record<string, WebTranscript> = {}
    for (const [key, value] of Object.entries(this.state.web)) {
      web[key] = { ...value, stale: true }
      const meta = this.getWebMeta(key)
      meta.needsReconcile = true
    }
    const watchedBefore = this.watchedChat()
    this.set({ devices, commands: [...updated, ...kept], lastActive, webTables, web, readCompletions, synced: true, error: null, connection: this.connectionAfterRead() })
    this.advanceCheck()
    this.watchedChatUpdated(watchedBefore)
    this.retryAttempt = 0
    this.resolveDelivery()
    const undelivered = [...absent].filter((id) => this.state.receipts.contains(id))
    if (undelivered.length) this.set({ undelivered: new Set([...this.state.undelivered, ...undelivered]) })
    if (this.cacheEnabled && !areTranscriptCacheWritesHalted()) {
      const validKeys = new Set<string>()
      for (const device of devices) {
        for (const chat of device.snapshot.chats) {
          validKeys.add(chatKey(device.id, chat.id))
        }
      }
      void this.pruneCacheAfterFullSync(validKeys)
    }
    if (this.watched) this.loadWeb(this.watched.device, this.watched.chat)
  }

  private async applyChanges(): Promise<void> {
    const ticket = this.generation
    const started = Date.now()
    const readDevices = new Set<string>()
    if (this.needsFullSync) {
      this.needsFullSync = false
      await this.synchronize()
      for (const device of this.state.devices) readDevices.add(device.id.toLowerCase())
    }
    const deviceIDs = [...this.dirtyDevices]
    for (const id of deviceIDs) readDevices.add(id.toLowerCase())
    this.dirtyDevices.clear()
    const commandIDs = [...this.dirtyCommands]
    this.dirtyCommands.clear()
    for (const id of deviceIDs) {
      const previous = this.state.devices.find((device) => device.id === id)
      const delta = await this.api.changes(id, previous?.revision ?? -1)
      if (ticket !== this.generation || this.stopped) throw new Cancelled()
      if (!delta && previous) this.handleDeviceUnpaired(id)
      const devices = replaceDevice(this.state.devices, id, delta)
      const next = devices.find((device) => device.id === id)
      const readCompletions = pruneReadCompletions(this.state.readCompletions, devices)
      const watchedBefore = this.watchedChat()
      this.set({
        devices,
        readCompletions,
        commands: delta ? this.state.commands : this.state.commands.filter((command) => command.device !== id),
      })
      this.watchedChatUpdated(watchedBefore)
      for (const chat of changedChats(previous, next)) this.snapshotChatChanged(id, chat)
      if (next) {
        const previousByID = new Map((previous?.snapshot.chats ?? []).map((chat) => [chat.id, chat]))
        for (const chat of next.snapshot.chats) {
          const prevChat = previousByID.get(chat.id)
          if (
            prevChat?.running === true &&
            chat.running === false &&
            !this.isWatched(id, chat.id) &&
            (chat.web === true || (chat.webMessages != null && chat.webMessages > 0))
          ) {
            this.enqueuePrefetch(id, chat.id)
          }
        }
      }
      this.scheduleProbeIfEligible()
    }
    for (const id of commandIDs) {
      const value = await this.api.command(id)
      if (ticket !== this.generation || this.stopped) throw new Cancelled()
      const commands = this.state.commands.filter((command) => command.id !== id)
      if (value) {
        const index = this.state.commands.findIndex((command) => command.id === id)
        if (index >= 0) commands.splice(index, 0, value)
        else commands.unshift(value)
      }
      this.set({ commands })
    }
    this.resolveDelivery()
    this.settleUnlistedCreations(started, readDevices)
    if (this.state.commands.length > 600) this.set({ commands: this.state.commands.slice(0, 600) })
    const connection = this.connectionAfterRead()
    if (this.state.connection !== connection) {
      this.set({ connection, error: null })
      this.advanceCheck()
    }
  }

  // MARK: Web transcripts

  private getWebMeta(key: string): WebSyncMeta {
    let meta = this.webMeta.get(key)
    if (!meta) {
      meta = { cursor: null, reconciledLatch: null, needsReconcile: false, fetchSeq: null, authoritative: false }
      this.webMeta.set(key, meta)
    }
    return meta
  }

  /** Marks a chat for `select('id,updated')` reconciliation on next load (used on IDB hydration in 4A-2). */
  markWebNeedsReconcile(device: string, chat: string): void {
    const key = chatKey(device, chat)
    this.getWebMeta(key).needsReconcile = true
  }

  /** The chat open on screen; its full transcript is kept current. */
  watch(device: string | null, chat: string | null): void {
    const next = device && chat ? { device: device.toLowerCase(), chat } : null
    const changed = this.watched?.device !== next?.device || this.watched?.chat !== next?.chat
    this.watched = next
    if (changed) {
      this.set({ live: {} })
      this.requestLive()
      this.updateLiveRetry()
      this.clearProbeTimer()
      this.probeStep = 0
    }
    if (this.watched) {
      const key = chatKey(this.watched.device, this.watched.chat)
      const queuedIdx = this.prefetchQueue.findIndex((item) => item.key === key)
      if (queuedIdx >= 0) this.prefetchQueue.splice(queuedIdx, 1)

      const entry = this.state.web[key]
      if (!entry) {
        if (this.cacheEnabled && !areTranscriptCacheWritesHalted()) {
          void this.hydrateAndLoadWeb(this.watched.device, this.watched.chat)
        } else {
          this.loadWeb(this.watched.device, this.watched.chat)
        }
      } else if (entry.stale) {
        this.loadWeb(this.watched.device, this.watched.chat)
      } else {
        this.scheduleProbeIfEligible()
      }
    }
  }

  private async hydrateAndLoadWeb(device: string, chat: string): Promise<void> {
    const key = chatKey(device, chat)
    const ticket = this.generation
    if (this.cacheBootPromise) {
      await this.cacheBootPromise
    }
    if (ticket !== this.generation || this.stopped) return
    if (!this.cacheEnabled || areTranscriptCacheWritesHalted()) {
      if (this.isWatched(device, chat) && !this.webLoading.has(key)) this.loadWeb(device, chat)
      return
    }
    const cached = await readCachedTranscript(this.owner, this.cacheEpoch, key)
    if (ticket !== this.generation || this.stopped) return

    const existing = this.state.web[key]
    // Never overwrite an already-arrived network response.
    if (existing && existing.messages !== null) return

    if (cached) {
      const meta = this.getWebMeta(key)
      meta.cursor = cached.cursor ?? maxUpdatedCursor(cached.messages)
      meta.needsReconcile = true
      meta.fetchSeq = cached.fetchSeq
      meta.authoritative = false
      this.set({
        web: {
          ...this.state.web,
          [key]: {
            messages: cached.messages,
            loading: true,
            stale: true,
            error: null,
          },
        },
      })
    }
    if (this.isWatched(device, chat) && !this.webLoading.has(key)) {
      this.loadWeb(device, chat)
    }
  }

  // MARK: Live text

  /** Not on every chat change: a client may send only 5 Presence updates per 30 seconds. */
  private restartLive(): void {
    this.clearLiveRetry()
    this.liveRetries = 0
    this.askLiveAgain()
  }

  private askLiveAgain(): void {
    this.liveFailed = false
    if (this.tracked) void this.track(true)
    this.requestLive()
  }

  /** Tells the Mac which chat is on screen. It sends the text of the message being written from the start, then what follows. */
  private requestLive(): void {
    this.liveUnanswered = 0
    this.sendWatch()
  }

  private sendWatch(): void {
    this.clearLiveTimers()
    if (!this.voiceSubscribed || document.visibilityState === 'hidden') return
    const { device, chat } = this.watched ?? { device: '', chat: '' }
    void this.api.sendLive({ kind: 'watch', phone: this.tab, device, chat }).catch(() => {})
    if (this.liveFailed || !this.watched || !this.state.macs.has(device)) return
    this.liveTimer = setTimeout(() => {
      this.liveUnanswered += 1
      if (this.liveUnanswered < liveAttempts) return this.sendWatch()
      // The Mac then writes the growing text to the database, as for an older client.
      this.liveFailed = true
      const live = this.state.live[chatKey(device, chat)]
      if (live) this.set({ live: { [chatKey(device, chat)]: { ...live, activity: null } } })
      if (this.tracked) void this.track(true)
      this.updateLiveRetry()
    }, liveAnswerMs)
  }

  private clearLiveRetry(): void {
    if (this.liveRetryTimer) clearTimeout(this.liveRetryTimer)
    this.liveRetryTimer = null
  }

  /** After a failure asks for live text again, only while the open chat runs on screen. */
  private updateLiveRetry(): void {
    if (this.stopped || !this.liveFailed || document.visibilityState !== 'visible' || !this.watchedChat()?.running) return this.clearLiveRetry()
    const delay = liveRetryMs[this.liveRetries]
    if (this.liveRetryTimer || delay === undefined) return
    this.liveRetryTimer = setTimeout(() => {
      this.liveRetryTimer = null
      this.liveRetries += 1
      this.askLiveAgain()
    }, delay)
  }

  private watchedChat(): RemoteChat | undefined {
    return this.watched ? this.findRemoteChat(this.watched.device, this.watched.chat) : undefined
  }

  private watchedChatUpdated(before: RemoteChat | undefined): void {
    const chat = this.watchedChat()
    if (this.watched && before && chat?.turn && chat.turn !== before.turn) {
      // An ended turn keeps its texts until the next read of the database (`loadWeb`); a new turn does not continue them.
      const key = chatKey(this.watched.device, this.watched.chat)
      const live = this.state.live[key]
      if (live?.texts.length) this.set({ live: { [key]: clearLiveTexts(live) } })
    }
    this.updateLiveRetry()
  }

  private clearLiveTimers(): void {
    if (this.liveTimer) clearTimeout(this.liveTimer)
    if (this.liveGapTimer) clearTimeout(this.liveGapTimer)
    this.liveTimer = null
    this.liveGapTimer = null
  }

  private rejectDetailWaiters(reason: string): void {
    this.skillsCache.clear()
    for (const waiters of [this.workDetailWaiters, this.queueDetailWaiters, this.approvalDetailWaiters, this.interactionDetailWaiters, this.queueListWaiters, this.skillsWaiters, this.archiveListWaiters, this.archiveChatWaiters, this.projectChatsWaiters, this.backlogCardsWaiters, this.backlogDetailWaiters, this.cardBodyWaiters, this.routineDetailWaiters, this.chatHistoryWaiters, this.turnDetailWaiters]) {
      for (const waiter of waiters.values()) {
        clearTimeout(waiter.timer)
        waiter.reject(new Error(reason))
      }
      waiters.clear()
    }
  }

  /** Requests on-demand transcript or output for one sub-agent, background task or coding worker over the live channel. */
  fetchWorkDetail(device: string, chat: string, target: RemoteWorkDetailTarget, id: string): Promise<RemoteWorkDetail> {
    return this.requestDetail(this.workDetailWaiters, device, { kind: 'work_detail', chat, target, id })
  }

  /** Requests the full text of one queued message over the live channel; the snapshot carries only its start. */
  fetchQueueMessageText(device: string, chat: string, id: string): Promise<RemoteQueuedMessageDetail> {
    return this.requestDetail(this.queueDetailWaiters, device, { kind: 'queue_detail', chat, id })
  }

  /** Loads the whole text of an approval that the snapshot cut. The result has a `digest`, or `notFound` when the approval no longer waits. */
  async fetchApprovalDetail(device: string, chat: string, approval: string): Promise<RemoteApprovalDetail> {
    const pages = await this.requestTextPages(this.approvalDetailWaiters, device, { kind: 'approval_detail', chat, approval }, (page) => page.approval === approval)
    return pages.at(-1)!.notFound ? pages.at(-1)! : { ...pages.at(-1)!, offset: 0, text: pages.map((page) => page.text).join('') }
  }

  /** Loads a whole form that is too large for the snapshot; the Mac never sends one with a secret field. */
  async fetchInteractionDetail(device: string, chat: string, interaction: string): Promise<LoadedInteraction> {
    const pages = await this.requestTextPages(this.interactionDetailWaiters, device, { kind: 'interaction_detail', chat, interaction }, (page) => page.interaction === interaction)
    const { notFound, digest } = pages.at(-1)!
    if (notFound) return { notFound }
    const form = JSON.parse(pages.map((page) => page.chunk).join('')) as RemoteInteraction | null
    if (form?.id !== interaction || !Array.isArray(form.questions)) throw new Error('invalid_detail')
    return { interaction: form, digest: digest! }
  }

  /** Loads the messages of a chat's queue from `offset` to its end; the snapshot carries only the first ones. */
  async fetchQueueList(device: string, chat: string, offset = 0): Promise<RemoteQueueList> {
    const items: RemoteQueueList['items'] = []
    for (let next = offset; ;) {
      const page = await this.requestDetail(this.queueListWaiters, device, { kind: 'queue_list', chat, offset: String(next) })
      items.push(...page.items)
      if (page.nextOffset === undefined) return { chat, offset, items, total: page.total }
      next = page.nextOffset
    }
  }

  /** All pages of one text, in order. Fails unless they continue each other up to a last page with the digest of the whole text. */
  private async requestTextPages<Page extends { offset: number; nextOffset?: number; totalChars: number; digest?: string; notFound?: boolean }>(
    waiters: Map<string, DetailWaiter<Page>>, device: string, request: Record<string, string>, matches: (page: Page) => boolean,
  ): Promise<Page[]> {
    const pages: Page[] = []
    for (let offset = 0; ;) {
      const page = await this.requestDetail(waiters, device, { ...request, offset: String(offset) })
      if (!matches(page) || page.offset !== offset) throw new Error('invalid_detail')
      pages.push(page)
      if (page.notFound) return pages
      if (page.totalChars !== pages[0]!.totalChars) throw new Error('invalid_detail')
      if (page.nextOffset === undefined) {
        if (!page.digest) throw new Error('invalid_detail')
        return pages
      }
      offset = page.nextOffset
    }
  }

  /** Requests the skills of a project and agent; the Mac reads them from disk, so an answer serves for `skillsCacheMs`. */
  fetchSkills(device: string, project: string, agent?: string | null): Promise<RemoteSkillsList> {
    const key = [device.toLowerCase(), project.toLowerCase(), agent ?? ''].join('|')
    const cached = this.skillsCache.get(key)
    if (cached && Date.now() < cached.until) return cached.list
    const list = this.requestDetail(this.skillsWaiters, device, { kind: 'skills_list', project, ...(agent ? { agent } : {}) })
    const entry = { until: Date.now() + skillsCacheMs, list }
    this.skillsCache.set(key, entry)
    list.catch(() => { if (this.skillsCache.get(key) === entry) this.skillsCache.delete(key) })
    return list
  }

  /** Requests one page of archived chats. The Mac answers only the latest of several searches, so an older one ends with a timeout. */
  fetchArchiveList(device: string, { project, query, offset }: { project?: string; query?: string; offset?: number } = {}): Promise<RemoteArchiveList> {
    return this.requestDetail(this.archiveListWaiters, device, {
      kind: 'archive_list', ...(project ? { project } : {}), ...(query ? { query } : {}), ...(offset ? { offset: String(offset) } : {}),
    })
  }

  /** Requests messages of one archived chat, which stays archived; `before` is the cursor of the page after the wanted one. */
  fetchArchiveChat(device: string, chat: string, before?: string | null): Promise<RemoteArchiveChatDetail> {
    return this.requestDetail(this.archiveChatWaiters, device, { kind: 'archive_chat', chat, ...(before ? { before } : {}) })
  }

  /** Requests one page of a project's active chats; the snapshot carries only some of them. */
  fetchProjectChats(device: string, project: string, offset = 0): Promise<RemoteProjectChatsPage> {
    return this.requestDetail(this.projectChatsWaiters, device, { kind: 'project_chats', project, ...(offset ? { offset: String(offset) } : {}) })
  }

  /** Requests one page of open backlog items; only a Mac with `backlog_cards_v1` answers. */
  fetchBacklogCards(device: string, { offset, ...filter }: RemoteBacklogCardsFilter & { offset?: number } = {}): Promise<RemoteBacklogCardsPage> {
    const fields = Object.entries(filter).filter((entry): entry is [string, string] => Boolean(entry[1]))
    return this.requestDetail(this.backlogCardsWaiters, device, { kind: 'backlog_cards', ...Object.fromEntries(fields), ...(offset ? { offset: String(offset) } : {}) })
  }

  /** Requests the source text and files of one backlog decision; `item` is the card's ID. */
  fetchBacklogDetail(device: string, project: string, item: string): Promise<RemoteBacklogDetail> {
    return this.requestDetail(this.backlogDetailWaiters, device, { kind: 'backlog_detail', project, item })
  }

  /** Requests the body of one version of a project card that the snapshot left on the Mac. */
  fetchOverviewCardBody(device: string, project: string, card: string, digest: string): Promise<RemoteOverviewCardBody> {
    return this.requestDetail(this.cardBodyWaiters, device, { kind: 'overview_card_body', project, card, digest })
  }

  /** Requests the instructions, settings and run history of one routine. */
  loadRoutineDetail(device: string, project: string, job: string): Promise<RemoteRoutineDetail> {
    return this.requestDetail(this.routineDetailWaiters, device, { kind: 'routine_detail', project, job })
  }

  /** Requests messages of a listed chat; `before` is the cursor of the page after the wanted one, and without it come the latest. */
  fetchChatHistory(device: string, chat: string, before?: string | null): Promise<RemoteChatHistoryPage> {
    return this.requestDetail(this.chatHistoryWaiters, device, { kind: 'chat_history', chat, ...(before ? { before } : {}) })
  }

  /** Requests one page of a turn's thinking, actions, plan or single action (`step`). `offset` is the `nextOffset` of the page before it, unchanged. */
  fetchTurnDetail(device: string, chat: string, turn: string, section: RemoteTurnDetailSection, opts?: { step?: string; offset?: number }): Promise<RemoteTurnDetail> {
    return this.requestDetail(this.turnDetailWaiters, device, {
      kind: 'turn_detail', chat, turn, section, ...(opts?.step ? { step: opts.step } : {}), ...(opts?.offset ? { offset: String(opts.offset) } : {}),
    })
  }

  private requestDetail<Detail>(waiters: Map<string, DetailWaiter<Detail>>, device: string, request: Record<string, string>): Promise<Detail> {
    const deviceID = device.toLowerCase()
    if (!this.voiceSubscribed || !this.state.macs.has(deviceID)) {
      return Promise.reject(new Error('mac_offline'))
    }
    const req = newCommandID()
    return new Promise<Detail>((resolve, reject) => {
      const timer = setTimeout(() => {
        waiters.delete(req)
        reject(new Error('timeout'))
      }, 6000)
      waiters.set(req, { resolve, reject, timer })
      void this.api.sendLive({ ...request, phone: this.tab, device: deviceID, req }).catch((error) => {
        const waiter = waiters.get(req)
        if (!waiter) return
        clearTimeout(waiter.timer)
        waiters.delete(req)
        reject(error instanceof Error ? error : new Error('send_failed'))
      })
    })
  }

  private settleDetail<Detail>(waiters: Map<string, DetailWaiter<Detail>>, packet: { phone: string; req: string; detail: Detail }): void {
    if (packet.phone !== this.tab.toLowerCase()) return
    const waiter = waiters.get(packet.req)
    if (!waiter) return
    clearTimeout(waiter.timer)
    waiters.delete(packet.req)
    waiter.resolve(packet.detail)
  }

  private receiveLive(payload: unknown): void {
    const packet = parseLivePacket(payload)
    if (!packet) return
    if (packet.kind === 'host_status') {
      this.forgetHostLoad((device) => device === packet.device)
      return this.setOfflineReason(packet.device, packet.reason)
    }
    this.heardFrom(packet.device)
    if (packet.kind === 'host_load') return this.setHostLoad(packet.device, packet.load)
    if (packet.kind === 'work_detail') return this.settleDetail(this.workDetailWaiters, packet)
    if (packet.kind === 'skills_list') return this.settleDetail(this.skillsWaiters, packet)
    if (packet.kind === 'archive_list') return this.settleDetail(this.archiveListWaiters, packet)
    if (packet.kind === 'archive_chat') return this.settleDetail(this.archiveChatWaiters, packet)
    if (packet.kind === 'project_chats') return this.settleDetail(this.projectChatsWaiters, packet)
    if (packet.kind === 'backlog_cards') return this.settleDetail(this.backlogCardsWaiters, packet)
    if (packet.kind === 'backlog_detail') return this.settleDetail(this.backlogDetailWaiters, packet)
    if (packet.kind === 'overview_card_body') return this.settleDetail(this.cardBodyWaiters, packet)
    if (packet.kind === 'routine_detail') return this.settleDetail(this.routineDetailWaiters, packet)
    if (packet.kind === 'queue_detail') return this.settleDetail(this.queueDetailWaiters, packet)
    if (packet.kind === 'approval_detail') return this.settleDetail(this.approvalDetailWaiters, packet)
    if (packet.kind === 'interaction_detail') return this.settleDetail(this.interactionDetailWaiters, packet)
    if (packet.kind === 'queue_list') return this.settleDetail(this.queueListWaiters, packet)
    if (packet.kind === 'chat_history') return this.settleDetail(this.chatHistoryWaiters, packet)
    if (packet.kind === 'turn_detail') return this.settleDetail(this.turnDetailWaiters, packet)
    if (!this.isWatched(packet.device, packet.chat)) return
    if (this.liveTimer) clearTimeout(this.liveTimer)
    this.liveTimer = null
    this.liveUnanswered = 0
    this.liveRetries = 0
    if (this.liveFailed) {
      this.liveFailed = false
      this.clearLiveRetry()
      if (this.tracked) void this.track(true)
    }
    const key = chatKey(packet.device, packet.chat)
    const live = this.state.live[key] ?? emptyLive
    const next = packet.kind === 'text'
      ? applyLiveText(live, packet)
      : packet.kind === 'work'
        ? { ...live, work: { subagents: packet.subagents, backgroundTasks: packet.backgroundTasks, codingWorkers: packet.codingWorkers } }
        : { ...live, activity: {
            turn: packet.turn, text: packet.text, tool: packet.tool, at: packet.at, stalledSince: packet.stalledSince, canRetryStuckTurn: packet.canRetryStuckTurn,
          } }
    this.set({ live: { [key]: next } })
    if (hasLiveGap(next) && !this.liveGapTimer) {
      this.liveGapTimer = setTimeout(() => {
        this.liveGapTimer = null
        if (hasLiveGap(this.state.live[key])) this.sendWatch()
      }, liveGapMs)
    }
  }

  private isWatched(device: string, chat: string): boolean {
    return this.watched?.device === device.toLowerCase() && this.watched.chat === chat
  }

  private markStale(key: string): void {
    const entry = this.state.web[key]
    if (entry && !entry.stale) this.set({ web: { ...this.state.web, [key]: { ...entry, stale: true } } })
  }

  private webChanged(device: string, chat: string): void {
    const key = chatKey(device, chat)
    this.markStale(key)
    if (this.isWatched(device, chat)) this.scheduleWeb(device, chat)
    // Last activity moves with every write of the chat.
    const existing = this.activeTimers.get(device)
    if (existing) clearTimeout(existing)
    this.activeTimers.set(device, setTimeout(() => {
      this.activeTimers.delete(device)
      void this.refreshLastActive(device)
    }, lastActiveDebounce))
  }

  private snapshotChatChanged(device: string, chat: string): void {
    const key = chatKey(device, chat)
    if (!this.state.web[key] && !this.isWatched(device, chat)) return
    this.markStale(key)
    if (this.isWatched(device, chat)) this.scheduleWeb(device, chat)
  }

  private scheduleWeb(device: string, chat: string): void {
    const key = chatKey(device, chat)
    const existing = this.webTimers.get(key)
    if (existing) clearTimeout(existing)
    this.webTimers.set(key, setTimeout(() => {
      this.webTimers.delete(key)
      this.loadWeb(device, chat)
    }, webDebounce))
  }

  private async refreshLastActive(device: string): Promise<void> {
    try {
      const value = await this.api.webChats(device)
      if (value && !this.stopped) this.set({ lastActive: { ...this.state.lastActive, [device]: value } })
    } catch {
      // Shown again after the next full read.
    }
  }

  private clearProbeTimer(): void {
    if (this.probeTimer) {
      clearTimeout(this.probeTimer)
      this.probeTimer = null
    }
  }

  private findRemoteChat(device: string, chat: string): RemoteChat | undefined {
    return this.state.devices
      .find((value) => value.id.toLowerCase() === device.toLowerCase())
      ?.snapshot.chats.find((value) => value.id === chat)
  }

  private isChatActiveForProbe(device: string, chat: string, chatValue: RemoteChat | undefined): boolean {
    if (!chatValue) return false
    if (chatValue.running) return true
    const lastUpdated = chatValue.updated ?? this.state.lastActive[device]?.[chat]
    if (!lastUpdated) return false
    const ms = Date.parse(lastUpdated)
    if (!Number.isFinite(ms)) return false
    return Date.now() - ms < activeChatWindowMs
  }

  private scheduleProbeIfEligible(): void {
    if (this.stopped || !this.watched || this.state.connection !== 'connected' || this.state.webTables === false) {
      this.clearProbeTimer()
      return
    }
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') {
      this.clearProbeTimer()
      return
    }
    const { device, chat } = this.watched
    const key = chatKey(device, chat)
    const entry = this.state.web[key]
    if (!entry?.messages || entry.loading) return
    const chatValue = this.findRemoteChat(device, chat)
    if (!this.isChatActiveForProbe(device, chat, chatValue)) {
      this.clearProbeTimer()
      return
    }
    if (this.probeTimer || this.probeInFlight) return
    const delay = probeBackoffMs[Math.min(this.probeStep, probeBackoffMs.length - 1)]
    const ticket = this.generation
    this.probeTimer = setTimeout(() => {
      this.probeTimer = null
      void this.runSafetyProbe(device, chat, ticket)
    }, delay)
  }

  private async runSafetyProbe(device: string, chat: string, ticket: number): Promise<void> {
    if (ticket !== this.generation || this.stopped || !this.isWatched(device, chat)) return
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return
    const key = chatKey(device, chat)
    if (this.webLoading.has(key) || this.probeInFlight) return
    const entry = this.state.web[key]
    if (!entry?.messages) return
    const chatValue = this.findRemoteChat(device, chat)
    if (!this.isChatActiveForProbe(device, chat, chatValue)) return

    this.probeInFlight = true
    try {
      const probe = await this.api.webMessagesProbe(device, chat)
      if (ticket !== this.generation || this.stopped || !this.isWatched(device, chat)) return
      const current = this.state.web[key]
      if (!current?.messages) return
      const meta = this.getWebMeta(key)
      const countMatches = probe.count === current.messages.length
      const updatedMatches = timestampsEqual(probe.maxUpdated, meta.cursor)
      if (countMatches && updatedMatches) {
        this.probeStep = Math.min(this.probeStep + 1, probeBackoffMs.length - 1)
      } else {
        this.probeStep = 0
        meta.needsReconcile = true
        this.loadWeb(device, chat)
        return
      }
    } catch (error) {
      if (error instanceof RemoteError && error.status === 401) {
        void this.handleUnauthorized()
        return
      }
      this.probeStep = Math.min(this.probeStep + 1, probeBackoffMs.length - 1)
    } finally {
      this.probeInFlight = false
    }
    this.scheduleProbeIfEligible()
  }

  private async reconcileWebMessages(device: string, chat: string, localMessages: WebMessage[]): Promise<WebMessage[]> {
    const stubs = await this.api.webMessageIndex(device, chat)
    const remoteMap = new Map<string, string | null>()
    for (const stub of stubs) {
      if (stub && typeof stub.id === 'string') {
        remoteMap.set(stub.id, stub.updated ?? null)
      }
    }
    const localMap = new Map<string, WebMessage>()
    for (const msg of localMessages) localMap.set(msg.id, msg)

    const toFetch: string[] = []
    for (const [id, remoteUpdated] of remoteMap) {
      const local = localMap.get(id)
      if (!local || (remoteUpdated !== null && !timestampsEqual(local.updated, remoteUpdated))) {
        toFetch.push(id)
      }
    }

    if (toFetch.length > maxSelectiveFetchIDs) {
      return this.api.webMessages(device, chat)
    }
    const fetchSet = new Set(toFetch)
    const kept = localMessages.filter((msg) => remoteMap.has(msg.id) && !fetchSet.has(msg.id))
    if (toFetch.length === 0) return kept
    const fetched = await this.api.webMessagesByIDs(device, chat, toFetch)
    return normalizeWebMessages([...kept, ...fetched])
  }

  private async allocateCacheFetchSeq(): Promise<{ fetchSeq: number | null; expectedEpoch: number }> {
    if (this.cacheBootPromise) await this.cacheBootPromise
    if (!this.cacheEnabled || areTranscriptCacheWritesHalted()) {
      return { fetchSeq: null, expectedEpoch: this.cacheEpoch }
    }
    const expectedEpoch = this.cacheEpoch
    const allocated = await allocateFetchSeq(this.owner, expectedEpoch)
    if (allocated.epochMismatch) {
      this.cacheEnabled = false
      return { fetchSeq: null, expectedEpoch }
    }
    return { fetchSeq: allocated.fetchSeq, expectedEpoch }
  }

  private async persistWebTranscript(
    device: string,
    chat: string,
    key: string,
    result: WebFetchResult,
    ticket: number,
  ): Promise<void> {
    if (ticket !== this.generation || this.stopped) return
    if (!this.cacheEnabled || areTranscriptCacheWritesHalted() || result.fetchSeq === null) return
    const meta = this.getWebMeta(key)
    const writeRes = await writeCachedTranscript({
      owner: this.owner,
      expectedEpoch: result.expectedEpoch,
      key,
      messages: result.messages,
      cursor: meta.cursor,
      authoritative: result.authoritative,
      fetchSeq: result.fetchSeq,
      baseFetchSeq: result.baseFetchSeq,
    })
    if (ticket !== this.generation || this.stopped) return
    if (writeRes.epochMismatch) {
      this.cacheEnabled = false
      return
    }
    if (writeRes.needsReconcile) {
      meta.needsReconcile = true
      if (this.isWatched(device, chat)) {
        this.loadWeb(device, chat)
      }
    }
  }

  private async fetchWebTranscript(
    device: string,
    chat: string,
    key: string,
    previousMessages: WebMessage[] | null,
    chatValue: RemoteChat | undefined,
  ): Promise<WebFetchResult> {
    const meta = this.getWebMeta(key)
    const baseFetchSeq = meta.fetchSeq
    const { fetchSeq, expectedEpoch } = await this.allocateCacheFetchSeq()

    // Full initial load when we have no local messages or no `updated` cursor yet.
    if (!previousMessages || !meta.cursor) {
      const messages = await this.api.webMessages(device, chat)
      meta.cursor = maxUpdatedCursor(messages)
      meta.needsReconcile = false
      meta.reconciledLatch = makeReconciledLatch(chatValue?.webMessages, meta.cursor)
      meta.fetchSeq = fetchSeq
      meta.authoritative = true
      return { messages, authoritative: true, fetchSeq, baseFetchSeq, expectedEpoch }
    }

    // Trigger (a) reconnect / synchronize, (b) IDB hydration, or (d) safety probe escalation.
    if (meta.needsReconcile) {
      const messages = await this.reconcileWebMessages(device, chat, previousMessages)
      meta.cursor = maxUpdatedCursor(messages)
      meta.needsReconcile = false
      meta.reconciledLatch = makeReconciledLatch(chatValue?.webMessages, meta.cursor)
      meta.fetchSeq = fetchSeq
      meta.authoritative = true
      return { messages, authoritative: true, fetchSeq, baseFetchSeq, expectedEpoch }
    }

    // Incremental fetch with 5s overlap window to cover Postgres tx-start `now()` skew and same-timestamp writes.
    const cursorMs = Date.parse(meta.cursor)
    if (!Number.isFinite(cursorMs)) {
      const messages = await this.api.webMessages(device, chat)
      meta.cursor = maxUpdatedCursor(messages)
      meta.reconciledLatch = makeReconciledLatch(chatValue?.webMessages, meta.cursor)
      meta.fetchSeq = fetchSeq
      meta.authoritative = true
      return { messages, authoritative: true, fetchSeq, baseFetchSeq, expectedEpoch }
    }
    const sinceISO = new Date(cursorMs - deltaOverlapMs).toISOString()
    const delta = await this.api.webMessages(device, chat, sinceISO)
    let messages = delta.length > 0 ? normalizeWebMessages([...previousMessages, ...delta]) : previousMessages
    let authoritative = false
    meta.cursor = maxUpdatedCursor(messages)

    // Trigger (c): snapshot message count mismatch (including 500-window eviction after delta merge),
    // gated by `reconciledLatch = (webMessages, cursor)` to prevent reconciliation loops.
    const remoteCount = chatValue?.webMessages
    const latch = makeReconciledLatch(remoteCount, meta.cursor)
    if (typeof remoteCount === 'number' && remoteCount !== messages.length && meta.reconciledLatch !== latch) {
      messages = await this.reconcileWebMessages(device, chat, messages)
      meta.cursor = maxUpdatedCursor(messages)
      meta.reconciledLatch = makeReconciledLatch(remoteCount, meta.cursor)
      authoritative = true
    }
    meta.fetchSeq = fetchSeq
    meta.authoritative = authoritative
    return { messages, authoritative, fetchSeq, baseFetchSeq, expectedEpoch }
  }

  private loadWeb(device: string, chat: string): void {
    const key = chatKey(device, chat)
    if (this.stopped || this.state.webTables === false) return
    const chatValue = this.findRemoteChat(device, chat)
    if (chatValue && chatValue.web !== true && !(chatValue.webMessages && chatValue.webMessages > 0)) return
    if (this.webLoading.has(key)) {
      this.webAgain.add(key)
      return
    }
    this.webLoading.add(key)
    const ticket = this.generation
    const startedRunning = chatValue?.running !== false
    const previous = this.state.web[key]
    this.set({ web: { ...this.state.web, [key]: { messages: previous?.messages ?? null, loading: true, stale: false, error: null } } })
    void this.fetchWebTranscript(device, chat, key, previous?.messages ?? null, chatValue).then(
      (result) => {
        if (ticket !== this.generation || this.stopped) return
        const current = this.state.web[key]
        const live = this.state.live[key]
        const running = this.findRemoteChat(device, chat)?.running !== false
        // A read that began during the turn may miss its last rows; the turn's end starts another one.
        const ended = !startedRunning && !running
        this.set({
          web: { ...this.state.web, [key]: { messages: result.messages, loading: false, stale: current?.stale ?? false, error: null } },
          ...(live ? { live: { [key]: ended ? clearLiveTexts(live) : settleLive(live, result.messages, running) } } : {}),
        })
        void this.persistWebTranscript(device, chat, key, result, ticket)
        if (this.isWatched(device, chat)) {
          this.clearProbeTimer()
          this.probeStep = 0
          this.scheduleProbeIfEligible()
        }
      },
      (error: unknown) => {
        if (ticket !== this.generation || this.stopped) return
        if (error instanceof RemoteError && error.status === 401) {
          void this.handleUnauthorized()
        }
        const current = this.state.web[key]
        const missing = error instanceof RemoteError && error.status === 404
        this.set({
          webTables: missing ? false : this.state.webTables,
          web: { ...this.state.web, [key]: { messages: current?.messages ?? null, loading: false, stale: true, error: missing ? null : describeError(error) } },
        })
      },
    ).finally(() => {
      this.webLoading.delete(key)
      if (this.webAgain.delete(key)) this.loadWeb(device, chat)
      else if (this.webLoading.size === 0) this.drainPrefetchQueue()
    })
  }

  private isPrefetchAllowed(): boolean {
    if (this.stopped || this.state.webTables === false) return false
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return false
    if (typeof navigator !== 'undefined' && navigator.onLine === false) return false
    return true
  }

  private enqueuePrefetch(device: string, chat: string): void {
    if (!this.isPrefetchAllowed()) return
    const normalizedDevice = device.toLowerCase()
    const key = chatKey(normalizedDevice, chat)
    if (this.isWatched(normalizedDevice, chat)) return
    if (this.webLoading.has(key) || this.prefetchActiveKey === key) return
    if (this.prefetchQueue.some((item) => item.key === key)) return
    if (this.prefetchQueue.length >= maxPrefetchQueue) {
      this.prefetchQueue.shift()
    }
    this.prefetchQueue.push({ device: normalizedDevice, chat, key })
    this.drainPrefetchQueue()
  }

  private drainPrefetchQueue(): void {
    if (this.prefetchActiveKey !== null) return
    if (this.webLoading.size > 0) return
    if (!this.isPrefetchAllowed()) return

    while (this.prefetchQueue.length > 0) {
      const next = this.prefetchQueue.shift()!
      if (this.isWatched(next.device, next.chat) || this.webLoading.has(next.key)) continue
      const chatValue = this.findRemoteChat(next.device, next.chat)
      if (chatValue && chatValue.web !== true && !(chatValue.webMessages && chatValue.webMessages > 0)) continue

      this.prefetchActiveKey = next.key
      const ticket = this.generation
      const previous = this.state.web[next.key]
      void this.fetchWebTranscript(next.device, next.chat, next.key, previous?.messages ?? null, chatValue).then(
        (result) => {
          if (ticket !== this.generation || this.stopped) return
          if (!this.webLoading.has(next.key)) {
            this.set({
              web: {
                ...this.state.web,
                [next.key]: { messages: result.messages, loading: false, stale: false, error: null },
              },
            })
          }
          void this.persistWebTranscript(next.device, next.chat, next.key, result, ticket)
        },
        (error: unknown) => {
          if (ticket !== this.generation || this.stopped) return
          if (error instanceof RemoteError && error.status === 401) {
            void this.handleUnauthorized()
          }
        },
      ).finally(() => {
        if (this.prefetchActiveKey === next.key) {
          this.prefetchActiveKey = null
        }
        this.drainPrefetchQueue()
      })
      return
    }
  }

  // MARK: Delivery receipts

  private saveReceipts(receipts: Receipts): void {
    const value = receipts.serialize()
    if (value) localStorage.setItem(this.receiptStorage, value)
    else localStorage.removeItem(this.receiptStorage)
    this.set({ receipts })
  }

  private outgoing(id: string): Outgoing | undefined {
    return this.state.outgoing.find((item) => item.command.id === id)
  }

  private saveOutgoing(): void {
    const key = outgoingStorageKey(this.owner)
    const value = serializeOutgoing(this.state.outgoing, this.state.receipts)
    try {
      if (value) localStorage.setItem(key, value)
      else localStorage.removeItem(key)
    } catch {
      // The message is still shown until the page closes; its receipt is what protects delivery.
    }
  }

  private transcript(device: string, chat: string): TranscriptMessage[] {
    return mergeTranscript(this.state.web[chatKey(device, chat)]?.messages, this.findRemoteChat(device, chat)?.messages ?? [])
  }

  private patchOutgoing(id: string, patch: Partial<Outgoing>): void {
    this.set({ outgoing: this.state.outgoing.map((item) => (item.command.id === id ? { ...item, ...patch } : item)) })
  }

  /** Sends a message again when it certainly was not delivered; the user starts it, never the app. */
  async retry(id: string): Promise<void> {
    const item = this.outgoing(id)
    const receipt = this.state.receipts.commands.find((command) => command.id === id)
    if (!item || !canRetry(item, deliveryPhase(item, this.state))) return
    if (receipt) return this.resend(receipt)
    const key = receiptKey(item.command)
    if (this.isBlocked(key)) return
    const command = retryCommand(item, this.findRemoteChat(item.command.device, item.command.chat))
    this.setInFlight(key, true)
    this.patchOutgoing(id, { command, status: 'sending', error: null })
    try {
      await this.submit(command)
    } catch (error) {
      if (!this.state.receipts.contains(command.id)) this.patchOutgoing(command.id, { status: 'failed', error: describeError(error) })
    } finally {
      this.setInFlight(key, false)
    }
  }

  /** Stops showing a message that was not delivered, or whose outcome the user has checked. */
  forget(id: string): void {
    const item = this.outgoing(id)
    if (!item || !['failed', 'rejected', 'uncertain'].includes(deliveryPhase(item, this.state))) return
    const receipt = this.state.receipts.commands.find((command) => command.id === id)
    if (receipt) this.discard(receipt)
    if (!this.state.receipts.contains(id)) this.set({ outgoing: this.state.outgoing.filter((value) => value.command.id !== id) })
  }

  /** A tracked message reports its failure itself; one that never left goes back to the composer. */
  private sendFailed(id: string, key: string, error: unknown): void {
    const item = this.outgoing(id)
    const stored = this.state.receipts.contains(id)
    if (item && !stored && error instanceof RemoteError && error.kind === 'notStored') {
      this.patchOutgoing(id, { status: 'failed', error: describeError(error) })
      return
    }
    if (item && stored) return
    if (item) this.set({ outgoing: this.state.outgoing.filter((value) => value.command.id !== id) })
    this.setChatError(key, describeError(error))
  }

  /** A receipt is resolved once the queue reports its command, whatever its status, or the Mac lists the chat it created. */
  private resolveDelivery(): void {
    const { receipts, removed } = this.state.receipts.resolve([...this.state.commands.map((command) => command.id), ...this.state.settledCreations])
    if (!removed.length) return
    try {
      this.saveReceipts(receipts)
    } catch {
      this.set({ receipts })
    }
    const undelivered = new Set(this.state.undelivered)
    removed.forEach((id) => undelivered.delete(id))
    this.set({ undelivered })
  }

  isBlocked(key: string): boolean {
    return this.state.inFlight.has(key) || this.state.receipts.blocking(key) !== undefined
  }

  private setInFlight(key: string, on: boolean): void {
    const inFlight = new Set(this.state.inFlight)
    if (on) inFlight.add(key)
    else inFlight.delete(key)
    this.set({ inFlight })
  }

  private setChatError(key: string, error: Bilingual | null): void {
    const chatErrors = { ...this.state.chatErrors }
    if (error) chatErrors[key] = error
    else delete chatErrors[key]
    this.set({ chatErrors })
  }

  clearError(key: string): void {
    this.setChatError(key, null)
  }

  /** Acknowledges reading an unread completion on the Mac without blocking the chat composer or showing command banners. */
  async markRead(device: string, project: string, chat: string, completionID: string): Promise<boolean> {
    const key = chatKey(device, chat)
    if (!completionID || this.sentReads.get(key) === completionID) return false
    const command = commands.markRead({ owner: this.owner, device, project }, chat, completionID)
    try {
      validateCommand(command)
    } catch {
      return false
    }
    this.sentReads.set(key, completionID)
    void dismissChatTurnNotifications(chat)
    if (this.state.readCompletions[key] !== completionID) {
      this.set({ readCompletions: { ...this.state.readCompletions, [key]: completionID } })
    }
    try {
      await this.api.submit(command)
      return true
    } catch (error) {
      if (error instanceof RemoteError && error.kind === 'notStored' && this.state.readCompletions[key] === completionID) {
        const readCompletions = { ...this.state.readCompletions }
        delete readCompletions[key]
        this.set({ readCompletions })
      }
      return false
    }
  }

  latestUpload(device: string, chat: string): Promise<string | null> {
    return this.api.latestUpload(device, chat)
  }

  async downloadOriginal(device: string, project: string, chat: string, id: string): Promise<Blob> {
    const make = (owner: string) => commands.original({ owner, device, project }, chat, id)
    const command = this.api.servesOriginals ? make(this.owner) : await this.perform(make)
    if (!command) throw Error()
    return this.api.fetchOriginal(command, id)
  }

  /** Best-effort telemetry delivery: validates and submits without blocking receipts or UI state churn. */
  async sendTelemetry(make: (owner: string) => RemoteCommand): Promise<boolean> {
    if (!this.owner) return false
    try {
      const command = make(this.owner)
      validateCommand(command)
      await this.api.submit(command)
      return true
    } catch {
      return false
    }
  }

  /** Builds, validates and submits one command; `key` is its chat or creation key (see `receiptKey`). */
  async perform(make: (owner: string) => RemoteCommand, upload?: AttachmentUpload): Promise<RemoteCommand | null> {
    let key: string | null = null
    let id = ''
    try {
      const command = make(this.owner)
      if (this.isBlocked(receiptKey(command))) return null
      key = receiptKey(command)
      this.setInFlight(key, true)
      const prepared = upload ? await prepareUpload(command, upload) : undefined
      id = command.id
      if (isMessageCommand(command)) this.set({ outgoing: trackOutgoing(this.state.outgoing, command, this.transcript(command.device, command.chat)) })
      const uploaded = upload ? await this.api.uploadAttachment(command, upload, undefined, prepared) : undefined
      validateCommand(command)
      await this.submit(command, uploaded)
      const removed = command.kind === 'queue' && command.text.startsWith(queueRemovePrefix) ? command.text.slice(queueRemovePrefix.length) : null
      if (removed) this.set({ outgoing: this.state.outgoing.filter((item) => 'local-user:phone:' + item.command.id !== removed) })
      this.setChatError(key, null)
      return command
    } catch (error) {
      if (key) this.sendFailed(id, key, error)
      return null
    } finally {
      if (key) this.setInFlight(key, false)
    }
  }

  private async submit(command: RemoteCommand, uploaded?: () => void): Promise<void> {
    // Save the stable ID before networking. Never resubmit after a transport failure.
    this.saveReceipts(this.state.receipts.record(command))
    uploaded?.()
    const undelivered = new Set(this.state.undelivered)
    undelivered.delete(command.id)
    this.set({ undelivered, own: new Set([...this.state.own, command.id]) })
    try {
      await this.api.submit(command)
    } catch (error) {
      // The server proved it stored nothing, so the receipt must not block later sends.
      if (error instanceof RemoteError && error.kind === 'notStored') this.saveReceipts(this.state.receipts.remove(command.id))
      throw error
    }
    this.saveReceipts(this.state.receipts.remove(command.id))
    if (command.kind === 'create') this.set({ outgoing: trackOutgoing(this.state.outgoing, command, [], command.status) })
    if (!this.state.commands.some((value) => value.id === command.id)) this.set({ commands: [command, ...this.state.commands] })
    this.dirtyCommands.add(command.id)
    this.requestUpdates()
  }

  /** Looks one unresolved command up by ID. Absence after its send ended means the queue never stored it. */
  async checkDelivery(receipt: RemoteCommand): Promise<void> {
    const key = receiptKey(receipt)
    if (this.state.inFlight.has(key)) return
    this.setInFlight(key, true)
    try {
      const found = await this.api.command(receipt.id)
      if (found) {
        if (!this.state.commands.some((command) => command.id === found.id)) this.set({ commands: [found, ...this.state.commands] })
        this.resolveDelivery()
      } else this.set({ undelivered: new Set([...this.state.undelivered, receipt.id]) })
      this.setChatError(key, null)
    } catch (error) {
      this.setChatError(key, describeError(error))
    } finally {
      this.setInFlight(key, false)
    }
  }

  /** Sends the same command again. Its ID is the primary key, so the Mac can never receive it twice. */
  async resend(receipt: RemoteCommand): Promise<void> {
    const key = receiptKey(receipt)
    if (!this.state.undelivered.has(receipt.id) || this.state.inFlight.has(key)) return
    this.setInFlight(key, true)
    try {
      await this.submit(receipt)
      this.setChatError(key, null)
    } catch (error) {
      if (this.outgoing(receipt.id)) this.sendFailed(receipt.id, key, error)
      else this.setChatError(key, describeError(error))
    } finally {
      this.setInFlight(key, false)
    }
  }

  /** Only a receipt the cloud proved absent can be discarded; an unknown one keeps its chat blocked. */
  discard(receipt: RemoteCommand): void {
    const key = receiptKey(receipt)
    if (!this.state.undelivered.has(receipt.id) || this.state.inFlight.has(key)) return
    try {
      this.saveReceipts(this.state.receipts.remove(receipt.id))
      const undelivered = new Set(this.state.undelivered)
      undelivered.delete(receipt.id)
      this.set({ undelivered })
      this.setChatError(key, null)
    } catch (error) {
      this.setChatError(key, describeError(error))
    }
  }

  // MARK: Remote dictation

  private setVoiceDeadline(session: ActiveVoiceSession, seconds: number): void {
    if (session.timer) clearTimeout(session.timer)
    session.timer = setTimeout(() => {
      if (this.voiceSession !== session) return
      this.cancelVoice(session.key, { ru: 'Диктовка завершена по тайм-ауту.', en: 'Dictation timed out.' })
    }, seconds * 1000)
  }

  private async sendVoicePacket(packet: Record<string, string>): Promise<void> {
    if (!this.voiceSubscribed) {
      throw new Error('Dictation channel is not connected.')
    }
    await this.api.sendVoice(packet)
  }

  cancelVoice(onlyKey?: string, error?: Bilingual, notify = true): void {
    const session = this.voiceSession
    if (!session) return
    if (onlyKey && session.key !== onlyKey) return
    this.voiceSession = null
    if (session.timer) clearTimeout(session.timer)
    session.timer = null
    session.queue.length = 0
    session.capture.stop()
    if (notify && session.startSent && this.voiceSubscribed) {
      void this.api.sendVoice({ device: session.device, chat: session.chat, id: session.id, kind: 'cancel' }).catch(() => {})
    }
    if (error) this.setChatError(session.key, error)
    this.set({ voice: idleVoice })
  }

  async toggleVoice(deviceID: string, chatID: string, onFinal: (words: string) => void): Promise<void> {
    const device = deviceID.toLowerCase()
    const key = chatKey(device, chatID)
    const active = this.voiceSession
    if (active && active.key === key) {
      if (this.state.voice.phase === 'recording' && !active.finishing) {
        active.finishing = true
        this.set({ voice: { ...this.state.voice, phase: 'finishing' } })
        active.capture.stop((tail) => {
          if (this.voiceSession === active && active.queue.length < maxVoiceQueueFrames) active.queue.push(tail)
        })
        active.queue.push('finish')
        this.setVoiceDeadline(active, 12)
        void this.drainVoiceQueue(active)
      } else {
        this.cancelVoice(key)
      }
      return
    }
    if (active || !this.state.macs.has(device)) return
    if (!this.voiceSubscribed) {
      this.setChatError(key, isDirectMode() ? {
        ru: 'Диктовка недоступна. Проверь соединение с Mac.',
        en: 'Dictation is unavailable. Check the connection to the Mac.',
      } : {
        ru: 'Диктовка недоступна. Проверь соединение и миграцию Supabase.',
        en: 'Dictation is unavailable. Check the connection and Supabase migration.',
      })
      return
    }
    const id = newCommandID()
    const capture = new DictationCapture()
    const session: ActiveVoiceSession = {
      id,
      key,
      device,
      chat: chatID,
      seq: 0,
      startSent: false,
      capture,
      onFinal,
      timer: null,
      queue: [],
      sending: false,
      finishing: false,
    }
    this.voiceSession = session
    this.setChatError(key, null)
    this.set({ voice: { key, phase: 'starting', partial: '' } })

    try {
      await capture.prepare(() => {
        if (this.voiceSession === session) {
          this.cancelVoice(key, { ru: 'Микрофон отключён.', en: 'The microphone was disconnected.' })
        }
      })
    } catch (error) {
      if (this.voiceSession === session) this.cancelVoice(key, describeVoiceError(error), false)
      return
    }
    if (this.voiceSession !== session) {
      capture.stop()
      return
    }

    this.setVoiceDeadline(session, 15)
    try {
      session.startSent = true
      await this.sendVoicePacket({ device, chat: chatID, id, kind: 'start' })
    } catch (error) {
      if (this.voiceSession === session) this.cancelVoice(key, describeVoiceError(error), false)
    }
  }

  private receiveVoice(payload: unknown): void {
    const packet = parseVoicePacket(payload)
    const session = this.voiceSession
    if (!packet || !session) return
    if (packet.id !== session.id || packet.device !== session.device || packet.chat !== session.chat) return

    switch (packet.kind) {
      case 'ready': {
        if (this.state.voice.phase !== 'starting') return
        this.set({ voice: { key: session.key, phase: 'recording', partial: '' } })
        this.setVoiceDeadline(session, 600)
        void session.capture.start((frame) => {
          if (this.voiceSession !== session || session.finishing) return
          if (session.queue.length >= maxVoiceQueueFrames) {
            this.cancelVoice(session.key, {
              ru: 'Сеть не успевает передавать звук.',
              en: 'The connection is too slow for audio.',
            })
            return
          }
          session.queue.push(frame)
          void this.drainVoiceQueue(session)
        }).catch((error) => {
          if (this.voiceSession === session) this.cancelVoice(session.key, describeVoiceError(error))
        })
        break
      }
      case 'partial':
        this.set({ voice: { ...this.state.voice, partial: packet.words ?? '' } })
        break
      case 'final':
        this.set({ voice: { ...this.state.voice, partial: '' } })
        if (packet.words) session.onFinal(packet.words)
        break
      case 'ended':
        this.cancelVoice(session.key, packet.error ? { ru: packet.error, en: packet.error } : undefined, false)
        break
    }
  }

  private async drainVoiceQueue(session: ActiveVoiceSession): Promise<void> {
    if (session.sending) return
    session.sending = true
    try {
      while (this.voiceSession === session && session.queue.length > 0) {
        const next = session.queue.shift()!
        if (next === 'finish') {
          await this.sendVoicePacket({
            device: session.device,
            chat: session.chat,
            id: session.id,
            kind: 'finish',
            seq: String(session.seq),
          })
          return
        }
        if (session.seq >= MAX_VOICE_SEQUENCE) {
          this.cancelVoice(session.key, { ru: 'Достигнут лимит длины диктовки.', en: 'Dictation length limit reached.' })
          return
        }
        const encoded = bytesToBase64(next)
        if (encoded.length > MAX_VOICE_BASE64_LENGTH) {
          this.cancelVoice(session.key, { ru: 'Слишком большой фрагмент звука.', en: 'Audio frame is too large.' })
          return
        }
        const seq = session.seq
        session.seq += 1
        await this.sendVoicePacket({
          device: session.device,
          chat: session.chat,
          id: session.id,
          kind: 'audio',
          seq: String(seq),
          audio: encoded,
        })
      }
    } catch (error) {
      if (this.voiceSession === session) this.cancelVoice(session.key, describeVoiceError(error))
    } finally {
      session.sending = false
    }
  }
}
