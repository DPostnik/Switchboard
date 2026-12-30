import type { StringKey } from '../i18n/strings'
import { commands } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import { sameAddOnSet } from '../protocol/snapshot'
import type { RemoteChat, RemoteChatOptions, RemoteChatSettings, RemoteCommand } from '../protocol/types'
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

/** A `configure` command omits effort and add-ons it does not change, so they come from the snapshot. */
function commandTarget(options: RemoteChatOptions, current: RemoteChatOptions | undefined): RemoteChatOptions {
  return {
    ...options,
    effort: options.effort ?? (current?.model === options.model ? current.effort : null),
    addOns: options.addOns ?? current?.addOns,
  }
}

/** Per-chat controller that survives chat switches, serializes and coalesces `configure` requests against fresh
 *  snapshots, gates outgoing messages until Mac confirmation, and keeps a failed selection for the next send. */
export class ChatSettingsEntry {
  private active: ActiveConfigure | null = null
  private queued: RemoteChatOptions | null = null
  /** The selection of a failed configure; the next send tries it again. */
  private desiredTarget: RemoteChatOptions | null = null
  private failedTarget: RemoteChatOptions | null = null
  /** Commands no longer waited for. Only a new edit or send waits again for one that is still pending. */
  private releasedCommandIDs = new Set<string>()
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

  /** A configure the Mac has not finished that this entry does not track, e.g. sent before a page reload. */
  private untrackedPending(state: EngineState, includeReleased = false): RemoteCommand | undefined {
    if (this.active) return undefined
    return state.commands.find((command) => command.kind === 'configure' && command.chat === this.chatID
      && command.device.toLowerCase() === this.deviceID.toLowerCase()
      && (command.status === 'pending' || command.status === 'claimed') && command.settings
      && (includeReleased || !this.releasedCommandIDs.has(command.id)))
  }

  private adoptPending(state: EngineState, fresh: RemoteChatSettings | null | undefined, includeReleased = false): void {
    const command = this.untrackedPending(state, includeReleased)
    if (!command?.settings) return
    const target = commandTarget(command.settings.options, fresh?.options)
    const ownRetry = this.releasedCommandIDs.has(command.id)
      || (this.failedTarget !== null && optionsMatch(target, this.failedTarget))
    // After this entry's own command the chips still show the selection made since; another client's change replaces it.
    const selected = ownRetry ? this.desiredTarget ?? fresh?.options : undefined
    this.queued = selected && !optionsMatch(target, selected) ? selected : null
    this.desiredTarget = null
    if (this.localError === 'settingsUncertain' || this.localError === 'settingsSendFailed') this.localError = null
    this.active = { id: command.id, target, baseOptions: command.settings.expected ?? fresh?.options ?? target, confirmed: false }
    this.startPendingTimer()
    this.ensureEngineSubscription()
    this.notify()
  }

  /** Drops the kept selection once the Mac shows it. */
  private settleDesired(state: EngineState, fresh: RemoteChatSettings | null | undefined): void {
    if (!this.desiredTarget || !optionsMatch(fresh?.options, this.desiredTarget)) return
    this.desiredTarget = null
    if (this.localError === 'settingsUncertain') this.localError = null
    const failed = this.latestFailedCommand(state)
    if (failed?.status === 'uncertain') this.dismissedCommandIDs.add(failed.id)
    this.notify()
  }

  /** Ends the active configure without success, keeping the selection for the next send. */
  private fail(error: StringKey, propSettings?: RemoteChatSettings | null): void {
    const current = this.active
    if (!current) return
    this.clearTimers()
    this.desiredTarget = this.queued ?? current.target
    this.failedTarget = current.target
    if (current.id) this.releasedCommandIDs.add(current.id)
    this.active = null
    this.queued = null
    this.localError = this.waiters.length > 0 ? 'settingsFailedNotSent' : error
    const state = this.engine.getState()
    this.settleDesired(state, this.currentSettings(state, propSettings))
    this.dropEngineSubscriptionIfIdle()
    this.resolveWaiters(false)
    this.notify()
  }

  private startPendingTimer(): void {
    this.clearTimers()
    this.pendingTimer = setTimeout(() => {
      if (this.active && !this.active.confirmed) this.fail('settingsUncertain')
    }, configurePendingTimeoutMs)
  }

  getView(state: EngineState, chat: RemoteChat): ChatSettingsSyncView {
    const adopted = this.untrackedPending(state)?.settings?.options
    const failed = this.latestFailedCommand(state)
    const error: StringKey | null = this.localError
      ?? (failed ? (failed.status === 'rejected' ? 'settingsRejected' : 'settingsUncertain') : null)
    const busy = adopted !== undefined || (this.active !== null && (!this.active.confirmed || this.queued !== null))
    return {
      effectiveOptions: this.queued ?? this.active?.target ?? (adopted && commandTarget(adopted, chat.settings?.options))
        ?? this.desiredTarget ?? chat.settings?.options,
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

  /** Shows an error of this chat, also after switching to another chat and back. */
  reportError(key: StringKey): void {
    this.localError = key
    this.notify()
  }

  applyPatch(patch: Partial<RemoteChatOptions>, currentSettings: RemoteChatSettings | null | undefined, projectID: string): void {
    if (!currentSettings) return
    this.projectID = projectID
    this.localError = null
    const state = this.engine.getState()
    const failed = this.latestFailedCommand(state)
    if (failed) this.dismissedCommandIDs.add(failed.id)
    this.adoptPending(state, currentSettings, true)

    const baseOptions = this.queued ?? this.active?.target ?? this.desiredTarget ?? currentSettings.options
    const nextTarget: RemoteChatOptions = { ...baseOptions, ...patch }
    if (this.active) {
      this.queued = nextTarget
      this.ensureEngineSubscription()
      if (this.active.confirmed) {
        this.reconcile(state, currentSettings)
      } else {
        this.notify()
      }
      return
    }
    if (optionsMatch(currentSettings.options, nextTarget)) {
      this.desiredTarget = null
      this.notify()
      return
    }
    this.dispatchConfigure(nextTarget, currentSettings)
  }

  waitForPending(propSettings?: RemoteChatSettings | null): Promise<boolean> {
    const state = this.engine.getState()
    const fresh = this.currentSettings(state, propSettings)
    if (this.localError) {
      this.localError = null
      this.notify()
    }
    this.settleDesired(state, fresh)
    this.adoptPending(state, fresh, true)
    this.reconcile(state, propSettings)
    if (!this.active && this.desiredTarget) {
      if (!fresh?.canEdit) {
        this.reportError('settingsFailedNotSent')
        return Promise.resolve(false)
      }
      const failed = this.latestFailedCommand(state)
      if (failed) this.dismissedCommandIDs.add(failed.id)
      this.dispatchConfigure(this.desiredTarget, fresh)
    }
    if (!this.active && !this.queued) return Promise.resolve(true)
    if (this.active?.confirmed && !this.queued) return Promise.resolve(true)
    return new Promise<boolean>((resolve) => {
      this.waiters.push(resolve)
      this.notify()
    })
  }

  private dispatchConfigure(target: RemoteChatOptions, currentSettings: RemoteChatSettings): void {
    const started: ActiveConfigure = { id: null, target, baseOptions: currentSettings.options, confirmed: false }
    this.active = started
    this.desiredTarget = null
    this.localError = null
    this.ensureEngineSubscription()
    this.startPendingTimer()
    this.notify()

    const base = { owner: this.engine.owner, device: this.deviceID, project: this.projectID }
    void this.engine.perform(() => commands.configure(base, this.chatID, target, currentSettings)).then((command) => {
      if (this.active !== started) return
      if (!command) {
        this.fail('settingsSendFailed')
        return
      }
      this.active = { ...started, id: command.id }
      this.reconcile(this.engine.getState())
      this.notify()
    })
  }

  reconcile(state: EngineState, propSettings?: RemoteChatSettings | null): void {
    const freshSettings = this.currentSettings(state, propSettings)
    this.settleDesired(state, freshSettings)
    this.adoptPending(state, freshSettings)
    const current = this.active
    if (!current || !current.id) return
    const command = state.commands.find((item) => item.id === current.id)
    if (!command || command.status === 'pending' || command.status === 'claimed') return

    if (command.status === 'rejected' || command.status === 'uncertain') {
      this.fail(command.status === 'rejected' ? 'settingsRejected' : 'settingsUncertain', propSettings)
      return
    }

    if (command.status === 'submitted') {
      if (this.pendingTimer) { clearTimeout(this.pendingTimer); this.pendingTimer = null }
      if (!this.queued || optionsMatch(current.target, this.queued)) {
        // The Mac already persisted the change before reporting `submitted`, so waiting sends can proceed.
        this.resolveWaiters(true)
      }
      const snapshotMatchesTarget = Boolean(freshSettings && optionsMatch(freshSettings.options, current.target))
      const snapshotMovedPastBase = Boolean(freshSettings && !optionsMatch(freshSettings.options, current.baseOptions))

      if (snapshotMatchesTarget || snapshotMovedPastBase) {
        if (this.snapshotTimer) { clearTimeout(this.snapshotTimer); this.snapshotTimer = null }
        this.releasedCommandIDs.add(current.id)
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
          if (this.active?.confirmed) this.fail('settingsUncertain')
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
