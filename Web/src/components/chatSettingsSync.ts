import type { StringKey } from '../i18n/strings'
import { commands } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import { sameAddOnSet } from '../protocol/snapshot'
import type { RemoteChat, RemoteChatOptions, RemoteChatSettings } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import type { EngineLike } from './engineLike'
import { latestOwnCommand } from './selectors'

export const configurePendingTimeoutMs = 20_000
export const configureSnapshotTimeoutMs = 8_000

interface ActiveConfigure {
  id: string | null
  target: RemoteChatOptions
  baseOptions: RemoteChatOptions
  confirmed: boolean
}

export interface ChatSettingsSyncView {
  effectiveOptions: RemoteChatOptions | undefined
  busy: boolean
  waitingToSend: boolean
  error: StringKey | null
}

export function optionsMatch(actual: RemoteChatOptions | undefined, target: RemoteChatOptions): boolean {
  if (!actual) return false
  if (actual.model !== target.model) return false
  if ((actual.role ?? null) !== (target.role ?? null)) return false
  if ((actual.access ?? null) !== (target.access ?? null)) return false
  if (target.effort != null && (actual.effort ?? null) !== target.effort) return false
  if (target.addOns != null && !sameAddOnSet(actual.addOns ?? [], target.addOns)) return false
  return true
}

/** Per-chat controller that survives chat switches, serializes and coalesces `configure` requests against fresh
 *  snapshots, gates outgoing messages until Mac confirmation, and keeps rejection/failure feedback visible. */
export class ChatSettingsEntry {
  private active: ActiveConfigure | null = null
  private queued: RemoteChatOptions | null = null
  private localError: StringKey | null = null
  private dismissedCommandIDs = new Set<string>()
  private waiters: Array<(ok: boolean) => void> = []
  private pendingTimer: ReturnType<typeof setTimeout> | null = null
  private snapshotTimer: ReturnType<typeof setTimeout> | null = null
  private unsubscribeEngine: (() => void) | null = null
  private listeners = new Set<() => void>()

  constructor(
    private readonly engine: EngineLike,
    private readonly deviceID: string,
    private projectID: string,
    private readonly chatID: string,
  ) {}

  subscribe(listener: () => void): () => void {
    this.listeners.add(listener)
    return () => { this.listeners.delete(listener) }
  }

  private notify(): void {
    for (const listener of this.listeners) listener()
  }

  private clearTimers(): void {
    if (this.pendingTimer) { clearTimeout(this.pendingTimer); this.pendingTimer = null }
    if (this.snapshotTimer) { clearTimeout(this.snapshotTimer); this.snapshotTimer = null }
  }

  private ensureEngineSubscription(): void {
    if (this.unsubscribeEngine) return
    this.unsubscribeEngine = this.engine.subscribe(() => {
      this.reconcile(this.engine.getState())
    })
  }

  private dropEngineSubscriptionIfIdle(): void {
    if (this.active || this.queued) return
    if (this.unsubscribeEngine) {
      this.unsubscribeEngine()
      this.unsubscribeEngine = null
    }
  }

  private resolveWaiters(ok: boolean): void {
    const pending = this.waiters.splice(0)
    for (const resolve of pending) resolve(ok)
  }

  private currentSettings(state: EngineState, propSettings?: RemoteChatSettings | null): RemoteChatSettings | null | undefined {
    if (propSettings !== undefined) return propSettings
    return state.devices
      .find((device) => device.id.toLowerCase() === this.deviceID.toLowerCase())
      ?.snapshot.chats.find((chat) => chat.id === this.chatID)?.settings
  }

  private latestFailedCommand(state: EngineState) {
    const command = latestOwnCommand(state, this.deviceID, this.chatID, ['configure'])
    if (!command || (command.status !== 'rejected' && command.status !== 'uncertain')) return undefined
    if (this.dismissedCommandIDs.has(command.id)) return undefined
    return command
  }

  getView(state: EngineState, chat: RemoteChat): ChatSettingsSyncView {
    const failed = this.latestFailedCommand(state)
    const error: StringKey | null = this.localError
      ?? (failed ? (failed.status === 'rejected' ? 'settingsRejected' : 'settingsUncertain') : null)
    const busy = this.active !== null && (!this.active.confirmed || this.queued !== null)
    return {
      effectiveOptions: this.queued ?? this.active?.target ?? chat.settings?.options,
      busy,
      waitingToSend: this.waiters.length > 0,
      error,
    }
  }

  clearError(state: EngineState): void {
    this.localError = null
    const failed = this.latestFailedCommand(state)
    if (failed) this.dismissedCommandIDs.add(failed.id)
    this.notify()
  }

  applyPatch(patch: Partial<RemoteChatOptions>, currentSettings: RemoteChatSettings | null | undefined, projectID: string): void {
    if (!currentSettings) return
    this.projectID = projectID
    this.localError = null
    const failed = this.latestFailedCommand(this.engine.getState())
    if (failed) this.dismissedCommandIDs.add(failed.id)

    const baseOptions = this.queued ?? this.active?.target ?? currentSettings.options
    const nextTarget: RemoteChatOptions = { ...baseOptions, ...patch }
    if (this.active) {
      this.queued = nextTarget
      this.ensureEngineSubscription()
      if (this.active.confirmed) {
        this.reconcile(this.engine.getState(), currentSettings)
      } else {
        this.notify()
      }
      return
    }
    if (optionsMatch(currentSettings.options, nextTarget)) {
      this.notify()
      return
    }
    this.dispatchConfigure(nextTarget, currentSettings)
  }

  waitForPending(): Promise<boolean> {
    if (!this.active && !this.queued) return Promise.resolve(true)
    if (this.active?.confirmed && !this.queued) return Promise.resolve(true)
    return new Promise<boolean>((resolve) => {
      this.waiters.push(resolve)
      this.notify()
    })
  }

  private dispatchConfigure(target: RemoteChatOptions, currentSettings: RemoteChatSettings): void {
    this.clearTimers()
    this.active = { id: null, target, baseOptions: currentSettings.options, confirmed: false }
    this.localError = null
    this.ensureEngineSubscription()
    this.pendingTimer = setTimeout(() => {
      if (!this.active || this.active.confirmed) return
      const hadWaiters = this.waiters.length > 0
      this.clearTimers()
      this.active = null
      this.queued = null
      this.localError = hadWaiters ? 'settingsFailedNotSent' : 'settingsUncertain'
      this.dropEngineSubscriptionIfIdle()
      this.resolveWaiters(false)
      this.notify()
    }, configurePendingTimeoutMs)
    this.notify()

    const base = { owner: this.engine.owner, device: this.deviceID, project: this.projectID }
    void this.engine.perform(() => commands.configure(base, this.chatID, target, currentSettings)).then((command) => {
      if (!this.active || this.active.id !== null) return
      if (!command) {
        const hadWaiters = this.waiters.length > 0
        this.clearTimers()
        this.active = null
        this.queued = null
        this.localError = hadWaiters ? 'settingsFailedNotSent' : 'settingsSendFailed'
        this.dropEngineSubscriptionIfIdle()
        this.resolveWaiters(false)
        this.notify()
        return
      }
      this.active = { ...this.active, id: command.id }
      this.reconcile(this.engine.getState())
      this.notify()
    })
  }

  reconcile(state: EngineState, propSettings?: RemoteChatSettings | null): void {
    const current = this.active
    if (!current || !current.id) return
    const command = state.commands.find((item) => item.id === current.id)
    if (!command || command.status === 'pending' || command.status === 'claimed') return

    if (command.status === 'rejected' || command.status === 'uncertain') {
      const hadWaiters = this.waiters.length > 0
      this.clearTimers()
      this.active = null
      this.queued = null
      this.localError = hadWaiters ? 'settingsFailedNotSent' : null
      this.dropEngineSubscriptionIfIdle()
      this.resolveWaiters(false)
      this.notify()
      return
    }

    if (command.status === 'submitted') {
      if (this.pendingTimer) { clearTimeout(this.pendingTimer); this.pendingTimer = null }
      if (!this.queued || optionsMatch(current.target, this.queued)) {
        // The Mac already persisted the change before reporting `submitted`, so waiting sends can proceed.
        this.resolveWaiters(true)
      }
      const freshSettings = this.currentSettings(state, propSettings)
      const snapshotMatchesTarget = Boolean(freshSettings && optionsMatch(freshSettings.options, current.target))
      const snapshotMovedPastBase = Boolean(freshSettings && !optionsMatch(freshSettings.options, current.baseOptions))

      if (snapshotMatchesTarget || snapshotMovedPastBase) {
        if (this.snapshotTimer) { clearTimeout(this.snapshotTimer); this.snapshotTimer = null }
        const nextQueued = this.queued
        this.queued = null
        if (nextQueued && freshSettings && !optionsMatch(freshSettings.options, nextQueued)) {
          this.dispatchConfigure(nextQueued, freshSettings)
          return
        }
        this.active = null
        this.dropEngineSubscriptionIfIdle()
        this.resolveWaiters(true)
        this.notify()
        return
      }

      if (!current.confirmed) {
        this.active = { ...current, confirmed: true }
        this.snapshotTimer = setTimeout(() => {
          if (!this.active || !this.active.confirmed) return
          const hadQueued = this.queued !== null
          const hadWaiters = this.waiters.length > 0
          this.clearTimers()
          this.active = null
          this.queued = null
          if (hadQueued) {
            this.localError = hadWaiters ? 'settingsFailedNotSent' : 'settingsUncertain'
            this.resolveWaiters(false)
          } else {
            this.resolveWaiters(true)
          }
          this.dropEngineSubscriptionIfIdle()
          this.notify()
        }, configureSnapshotTimeoutMs)
        this.notify()
      }
    }
  }
}

const syncByEngine = new WeakMap<EngineLike, Map<string, ChatSettingsEntry>>()

export function getChatSettingsEntry(engine: EngineLike, deviceID: string, projectID: string, chatID: string): ChatSettingsEntry {
  let map = syncByEngine.get(engine)
  if (!map) {
    map = new Map()
    syncByEngine.set(engine, map)
  }
  const key = chatKey(deviceID, chatID)
  let entry = map.get(key)
  if (!entry) {
    entry = new ChatSettingsEntry(engine, deviceID, projectID, chatID)
    map.set(key, entry)
  }
  return entry
}
