// Connection, synchronization and command delivery of one signed-in tab, mirroring MobileModel.swift.
// Order on every (re)connect: subscribe first, then read, so no change between the two is lost.
import type { RealtimeChannel, SupabaseClient } from '@supabase/supabase-js'
import type { Bilingual } from '../i18n'
import { fetchOriginal, uploadAttachment, type AttachmentUpload } from '../protocol/attachment'
import { RemoteAPI, RemoteError } from '../protocol/api'
import { commands, newCommandID, validateCommand } from '../protocol/commands'
import {
  MAX_VOICE_BASE64_LENGTH,
  MAX_VOICE_SEQUENCE,
  bytesToBase64,
  dictationChannelName,
  parseVoicePacket,
} from '../protocol/dictation'
import { Receipts, chatKey, receiptKey } from '../protocol/receipts'
import { channelName, parseInvalidation, presenceRole, presentMacs } from '../protocol/realtime'
import { changedChats, mergeFetched, pruneReadCompletions, replaceDevice } from '../protocol/snapshot'
import type { RemoteCommand, RemoteDevice, WebMessage } from '../protocol/types'
import { dismissChatTurnNotifications } from '../pwa'
import { DictationCapture, DictationCaptureError } from './dictationCapture'
import { describeError } from './errors'

export type Connection = 'connecting' | 'syncing' | 'connected' | 'retrying' | 'offline' | 'signedOut' | 'failed' | 'stopped'

export interface WebTranscript {
  messages: WebMessage[] | null
  loading: boolean
  stale: boolean
  error: Bilingual | null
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
  /** The first full read finished. */
  synced: boolean
  devices: RemoteDevice[]
  /** Recent commands of every Mac, newest first. */
  commands: RemoteCommand[]
  /** IDs of commands sent from this tab. */
  own: ReadonlySet<string>
  macs: ReadonlySet<string>
  receipts: Receipts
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
const webDebounce = 300
const lastActiveDebounce = 2000
const maxVoiceQueueFrames = 24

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

export class Engine {
  readonly api: RemoteAPI
  readonly owner: string
  private readonly client: SupabaseClient
  private readonly tab = newCommandID()
  private readonly receiptStorage: string
  private state: EngineState
  private listeners = new Set<() => void>()
  private channel: RealtimeChannel | null = null
  private voiceChannel: RealtimeChannel | null = null
  private voiceSubscribed = false
  private voiceSession: ActiveVoiceSession | null = null
  private generation = 0
  private work = new SerialWork()
  private dirtyDevices = new Set<string>()
  private dirtyCommands = new Set<string>()
  private needsFullSync = false
  private retryAttempt = 0
  private retryTimer: ReturnType<typeof setTimeout> | null = null
  private replicationReady = false
  private webTimers = new Map<string, ReturnType<typeof setTimeout>>()
  private webLoading = new Set<string>()
  private webAgain = new Set<string>()
  private activeTimers = new Map<string, ReturnType<typeof setTimeout>>()
  private sentReads = new Map<string, string>()
  private watched: { device: string; chat: string } | null = null
  private tracked = false
  private hiddenTimer: ReturnType<typeof setTimeout> | null = null
  private stopped = true
  private cleanup: (() => void)[] = []

  constructor(client: SupabaseClient, owner: string) {
    this.client = client
    this.owner = owner
    this.api = new RemoteAPI(client)
    this.receiptStorage = 'switchboard.receipts.' + owner.toLowerCase()
    let stored: string | null = null
    try {
      stored = localStorage.getItem(this.receiptStorage)
    } catch {
      stored = null
    }
    this.state = {
      connection: 'stopped', error: null, synced: false, devices: [], commands: [], own: new Set(), macs: new Set(),
      receipts: Receipts.parse(stored), undelivered: new Set(), inFlight: new Set(), chatErrors: {}, web: {}, lastActive: {}, webTables: null,
      readCompletions: {}, voice: idleVoice,
    }
  }

  // MARK: Store

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }
  getState = (): EngineState => this.state

  private set(patch: Partial<EngineState>): void {
    this.state = { ...this.state, ...patch }
    for (const listener of this.listeners) listener()
  }

  // MARK: Connection

  start(): void {
    if (!this.stopped) return
    this.stopped = false
    const online = () => {
      if (this.state.connection === 'offline') this.set({ connection: 'retrying' })
      this.requestFullSync()
    }
    const offline = () => this.set({ connection: 'offline' })
    const visibility = () => this.visibilityChanged()
    window.addEventListener('online', online)
    window.addEventListener('offline', offline)
    document.addEventListener('visibilitychange', visibility)
    this.cleanup = [
      () => window.removeEventListener('online', online),
      () => window.removeEventListener('offline', offline),
      () => document.removeEventListener('visibilitychange', visibility),
    ]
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
    this.sentReads.clear()
    if (this.retryTimer) clearTimeout(this.retryTimer)
    if (this.hiddenTimer) clearTimeout(this.hiddenTimer)
    const channel = this.channel
    this.channel = null
    if (channel) void this.client.removeChannel(channel)
    this.cancelVoice(undefined, undefined, false)
    const voiceChannel = this.voiceChannel
    this.voiceChannel = null
    this.voiceSubscribed = false
    if (voiceChannel) void this.client.removeChannel(voiceChannel)
    this.set({ connection: 'stopped', macs: new Set() })
  }

  private async connect(): Promise<void> {
    const ticket = ++this.generation
    this.replicationReady = false
    this.set({ connection: navigator.onLine === false ? 'offline' : 'connecting' })
    try {
      // Private channels authorize with the session token.
      await this.client.realtime.setAuth()
    } catch {
      // supabase-js sets the token again on the next auth event.
    }
    if (ticket !== this.generation || this.stopped) return
    const channel = this.client.channel(channelName(this.owner), {
      config: {
        private: true,
        // replication_ready: the server reports when database broadcasts flow, before the first read.
        broadcast: { ack: false, self: false, replication_ready: true } as { ack: boolean; self: boolean },
        presence: { key: presenceRole + ':' + this.tab, enabled: true },
      },
    })
    this.channel = channel
    channel.on('broadcast', { event: 'changed' }, (message: { payload?: unknown }) => this.invalidated(message.payload))
    channel.on('presence', { event: 'sync' }, () => {
      const macs = presentMacs(channel.presenceState() as Record<string, unknown[]>)
      const previous = this.state.macs
      if (macs.size !== previous.size || [...macs].some((id) => !previous.has(id))) this.set({ macs })
      if (this.voiceSession && !macs.has(this.voiceSession.device)) {
        this.cancelVoice(this.voiceSession.key, { ru: 'Mac вышел из сети.', en: 'The Mac went offline.' }, false)
      }
    })
    channel.on('system', {}, (payload: Record<string, unknown>) => {
      if (payload?.extension === 'system' && payload?.status === 'ok') this.replicationReady = true
    })
    channel.subscribe((status, error) => {
      if (ticket !== this.generation || this.stopped) return
      if (status === 'SUBSCRIBED') void this.subscribed(ticket)
      else if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT') {
        this.work.cancel()
        this.tracked = false
        const message = (error as Error | undefined)?.message ?? ''
        const unauthorized = /unauthori[sz]ed|permission|denied|jwt/i.test(message)
        this.set({ connection: navigator.onLine === false ? 'offline' : unauthorized ? 'failed' : 'retrying', macs: new Set() })
      } else if (status === 'CLOSED') {
        this.tracked = false
        this.set({ connection: 'retrying', macs: new Set() })
        this.scheduleReconnect()
      }
    })

    const voiceChannel = this.client.channel(dictationChannelName(this.owner), {
      config: {
        private: true,
        broadcast: { ack: false, self: false },
      },
    })
    this.voiceChannel = voiceChannel
    this.voiceSubscribed = false
    voiceChannel.on('broadcast', { event: 'voice' }, (message: { payload?: unknown }) => this.receiveVoice(message.payload))
    voiceChannel.subscribe((status) => {
      if (ticket !== this.generation || this.stopped) return
      this.voiceSubscribed = status === 'SUBSCRIBED'
      if ((status === 'CHANNEL_ERROR' || status === 'TIMED_OUT' || status === 'CLOSED') && this.voiceSession) {
        this.cancelVoice(undefined, { ru: 'Канал диктовки отключён.', en: 'Dictation channel disconnected.' }, false)
      }
    })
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
      const channel = this.channel
      this.channel = null
      if (channel) void this.client.removeChannel(channel)
      this.cancelVoice(undefined, undefined, false)
      const voiceChannel = this.voiceChannel
      this.voiceChannel = null
      this.voiceSubscribed = false
      if (voiceChannel) void this.client.removeChannel(voiceChannel)
      void this.connect()
    }, delay)
  }

  private async subscribed(ticket: number): Promise<void> {
    this.work.cancel()
    this.dirtyDevices.clear()
    this.dirtyCommands.clear()
    if (document.visibilityState !== 'hidden') await this.track(true)
    const began = Date.now()
    while (!this.replicationReady && Date.now() - began < replicationWait) {
      await new Promise((resolve) => setTimeout(resolve, 100))
      if (ticket !== this.generation) return
    }
    this.set({ connection: 'syncing' })
    this.needsFullSync = true
    this.requestUpdates(0)
  }

  private async track(on: boolean): Promise<void> {
    const channel = this.channel
    if (!channel || on === this.tracked) return
    this.tracked = on
    try {
      if (on) await channel.track({ role: presenceRole, device: this.tab })
      else await channel.untrack()
    } catch {
      this.tracked = !on
    }
  }

  /** A hidden tab stops counting as a watching phone after a while, so the Mac can slow down. */
  private visibilityChanged(): void {
    if (this.hiddenTimer) clearTimeout(this.hiddenTimer)
    this.hiddenTimer = null
    if (document.visibilityState === 'hidden') {
      this.hiddenTimer = setTimeout(() => void this.track(false), presenceIdle)
    } else {
      void this.track(true)
      this.requestFullSync()
    }
  }

  private invalidated(payload: unknown): void {
    const event = parseInvalidation(payload)
    if (!event) return // Unknown events are ignored; events never carry instructions.
    if (event.entity === 'device') this.dirtyDevices.add(event.device)
    else if (event.entity === 'command' && event.id) this.dirtyCommands.add(event.id)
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

  private async synchronize(): Promise<void> {
    const ticket = this.generation
    if (this.state.connection !== 'connected') await this.api.checkRealtimeSchema()
    const fetched = await this.api.devices()
    const updated: RemoteCommand[] = []
    for (const device of fetched) updated.push(...(await this.api.commands(device.id)))
    // An unconfirmed command may be older than the bounded recent list.
    for (const receipt of this.state.receipts.commands) {
      if (updated.some((command) => command.id === receipt.id)) continue
      const found = await this.api.command(receipt.id)
      if (found) updated.push(found)
    }
    const lastActive: Record<string, Record<string, string>> = {}
    let webTables = this.state.webTables
    for (const device of fetched) {
      try {
        const value = await this.api.webChats(device.id)
        if (value === null) webTables = false
        else {
          lastActive[device.id] = value
          webTables = true
        }
      } catch {
        // Older cloud schema: no expiry dates.
      }
    }
    if (ticket !== this.generation || this.stopped) throw new Cancelled()
    const devices = mergeFetched(this.state.devices, fetched)
    const readCompletions = pruneReadCompletions(this.state.readCompletions, devices)
    this.sentReads.clear()
    const known = new Set(updated.map((command) => command.id))
    const kept = this.state.commands.filter((command) => this.state.own.has(command.id) && !known.has(command.id) && devices.some((device) => device.id === command.device))
    // A reconnect may have missed web broadcasts: every transcript is read again when opened.
    const web: Record<string, WebTranscript> = {}
    for (const [key, value] of Object.entries(this.state.web)) web[key] = { ...value, stale: true }
    this.set({ devices, commands: [...updated, ...kept], lastActive, webTables, web, readCompletions, synced: true, error: null, connection: 'connected' })
    this.retryAttempt = 0
    this.resolveDelivery()
    if (this.watched) this.loadWeb(this.watched.device, this.watched.chat)
  }

  private async applyChanges(): Promise<void> {
    const ticket = this.generation
    if (this.needsFullSync) {
      this.needsFullSync = false
      await this.synchronize()
    }
    const deviceIDs = [...this.dirtyDevices]
    this.dirtyDevices.clear()
    const commandIDs = [...this.dirtyCommands]
    this.dirtyCommands.clear()
    for (const id of deviceIDs) {
      const previous = this.state.devices.find((device) => device.id === id)
      const delta = await this.api.changes(id, previous?.revision ?? -1)
      if (ticket !== this.generation || this.stopped) throw new Cancelled()
      const devices = replaceDevice(this.state.devices, id, delta)
      const next = devices.find((device) => device.id === id)
      const readCompletions = pruneReadCompletions(this.state.readCompletions, devices)
      this.set({
        devices,
        readCompletions,
        commands: delta ? this.state.commands : this.state.commands.filter((command) => command.device !== id),
      })
      for (const chat of changedChats(previous, next)) this.snapshotChatChanged(id, chat)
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
    if (this.state.commands.length > 600) this.set({ commands: this.state.commands.slice(0, 600) })
    if (this.state.connection !== 'connected') this.set({ connection: 'connected', error: null })
  }

  // MARK: Web transcripts

  /** The chat open on screen; its full transcript is kept current. */
  watch(device: string | null, chat: string | null): void {
    this.watched = device && chat ? { device: device.toLowerCase(), chat } : null
    if (this.watched) {
      const entry = this.state.web[chatKey(this.watched.device, this.watched.chat)]
      if (!entry || entry.stale) this.loadWeb(this.watched.device, this.watched.chat)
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

  private loadWeb(device: string, chat: string): void {
    const key = chatKey(device, chat)
    if (this.stopped || this.state.webTables === false) return
    const chatValue = this.state.devices.find((value) => value.id === device)?.snapshot.chats.find((value) => value.id === chat)
    if (chatValue && chatValue.web !== true && !(chatValue.webMessages && chatValue.webMessages > 0)) return
    if (this.webLoading.has(key)) {
      this.webAgain.add(key)
      return
    }
    this.webLoading.add(key)
    const ticket = this.generation
    const previous = this.state.web[key]
    this.set({ web: { ...this.state.web, [key]: { messages: previous?.messages ?? null, loading: true, stale: false, error: null } } })
    void this.api.webMessages(device, chat).then(
      (messages) => {
        if (ticket !== this.generation || this.stopped) return
        const current = this.state.web[key]
        this.set({ web: { ...this.state.web, [key]: { messages, loading: false, stale: current?.stale ?? false, error: null } } })
      },
      (error: unknown) => {
        if (ticket !== this.generation || this.stopped) return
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
    })
  }

  // MARK: Delivery receipts

  private saveReceipts(receipts: Receipts): void {
    const value = receipts.serialize()
    if (value) localStorage.setItem(this.receiptStorage, value)
    else localStorage.removeItem(this.receiptStorage)
    this.set({ receipts })
  }

  /** A receipt is resolved once the queue reports its command, whatever its status. */
  private resolveDelivery(): void {
    const { receipts, removed } = this.state.receipts.resolve(this.state.commands.map((command) => command.id))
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

  /** Builds, validates and submits one command; `key` is its chat or creation key (see `receiptKey`). */
  async latestUpload(device: string, chat: string): Promise<string | null> {
    const row = await this.api.client.from('remote_attachments').select('command_id,state,expires_at')
      .eq('device', device).eq('chat', chat).eq('direction', 'upload').order('expires_at', { ascending: false }).limit(1).maybeSingle()
    if (row.error) throw row.error
    if (!row.data) return null
    if (row.data.state !== 'received' && Date.parse(row.data.expires_at) <= Date.now()) return 'expired'
    if (row.data.state === 'ready') {
      const queued = await this.api.command(row.data.command_id)
      if (!queued) return 'uploading'
      if (['rejected', 'uncertain'].includes(queued.status)) return 'failed'
    }
    return row.data.state
  }

  async downloadOriginal(device: string, project: string, chat: string, id: string): Promise<Blob> {
    const command = await this.perform(owner => commands.original({ owner, device, project }, chat, id))
    if (!command) throw Error()
    return fetchOriginal(this.api.client, command, id)
  }

  async perform(make: (owner: string) => RemoteCommand, upload?: AttachmentUpload): Promise<RemoteCommand | null> {
    let key: string | null = null
    try {
      const command = make(this.owner)
      if (this.isBlocked(receiptKey(command))) return null
      key = receiptKey(command)
      this.setInFlight(key, true)
      const uploaded = upload ? await uploadAttachment(this.api.client, command, upload) : undefined
      validateCommand(command)
      await this.submit(command, uploaded)
      this.setChatError(key, null)
      return command
    } catch (error) {
      if (key) this.setChatError(key, describeError(error))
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
      this.setChatError(key, describeError(error))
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
    if (!this.voiceChannel || !this.voiceSubscribed) {
      throw new Error('Dictation channel is not connected.')
    }
    const status = await this.voiceChannel.send({ type: 'broadcast', event: 'voice', payload: packet })
    if (status !== 'ok') throw new Error('Dictation broadcast failed.')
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
    if (notify && session.startSent && this.voiceChannel && this.voiceSubscribed) {
      void this.voiceChannel.send({
        type: 'broadcast',
        event: 'voice',
        payload: { device: session.device, chat: session.chat, id: session.id, kind: 'cancel' },
      }).catch(() => {})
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
    if (!this.voiceChannel || !this.voiceSubscribed) {
      this.setChatError(key, {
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
