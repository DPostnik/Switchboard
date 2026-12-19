import { useSyncExternalStore } from 'react'
import { listedChats } from './protocol/snapshot'
import type { RemoteDevice } from './protocol/types'

export type ServiceWorkerLike = {
  state?: ServiceWorkerState
  postMessage?: (message: unknown) => void
  addEventListener?: (type: string, listener: () => void) => void
}

export type ServiceWorkerRegistrationLike = {
  waiting?: ServiceWorkerLike | null
  installing?: ServiceWorkerLike | null
  update?: () => Promise<unknown>
  addEventListener?: (type: string, listener: () => void) => void
}

export type ServiceWorkerContainerLike = {
  controller?: unknown
  register: (scriptURL: string, options?: RegistrationOptions) => Promise<unknown>
  addEventListener?: (type: string, listener: () => void, options?: AddEventListenerOptions) => void
}

export type NotificationLike = {
  close?: () => void
}

export type NotificationServiceWorkerRegistrationLike = ServiceWorkerRegistrationLike & {
  getNotifications?: (filter?: { tag?: string }) => Promise<NotificationLike[]>
}

export type NotificationServiceWorkerContainerLike = {
  getRegistration?: () => Promise<NotificationServiceWorkerRegistrationLike | undefined>
}

export type BadgeNavigatorLike = {
  setAppBadge?: (contents?: number) => Promise<void>
  clearAppBadge?: () => Promise<void>
}

export type StandaloneWindowLike = {
  matchMedia?: (query: string) => { matches: boolean }
}

export type StandaloneNavigatorLike = {
  standalone?: boolean
}

export function isStandaloneDisplay(
  win: StandaloneWindowLike | undefined = typeof window !== 'undefined' ? window : undefined,
  nav: StandaloneNavigatorLike | undefined = typeof navigator !== 'undefined' ? (navigator as StandaloneNavigatorLike) : undefined,
): boolean {
  return nav?.standalone === true || win?.matchMedia?.('(display-mode: standalone)').matches === true
}

export function attentionBadgeCount(devices: readonly RemoteDevice[]): number {
  let count = 0
  for (const device of devices) {
    for (const chat of listedChats(device)) {
      if (chat.approvals.length > 0 || (chat.interactions ?? []).length > 0) count += 1
    }
  }
  return count
}

export function syncAppBadge(
  count: number,
  nav: BadgeNavigatorLike | undefined = typeof navigator !== 'undefined' ? (navigator as BadgeNavigatorLike) : undefined,
): void {
  if (!nav) return
  const normalized = Number.isFinite(count) ? Math.max(0, Math.floor(count)) : 0
  if (normalized > 0) {
    void nav.setAppBadge?.(normalized)?.catch(() => {})
  } else {
    void nav.clearAppBadge?.()?.catch(() => {})
  }
}

/** Closes delivered Web Push turn notifications (`tag = "turn:<chatID>"`) once the user reads that chat in Web. */
export async function dismissChatTurnNotifications(
  chatID: string,
  sw: NotificationServiceWorkerContainerLike | undefined = typeof navigator !== 'undefined'
    ? (navigator.serviceWorker as unknown as NotificationServiceWorkerContainerLike | undefined)
    : undefined,
): Promise<void> {
  if (!chatID || !sw?.getRegistration) return
  try {
    const registration = await sw.getRegistration()
    if (!registration?.getNotifications) return
    const notifications = await registration.getNotifications({ tag: 'turn:' + chatID })
    for (const notification of notifications) notification.close?.()
  } catch {
    // Ignore environments without notification permissions or service worker support.
  }
}

export interface PwaUpdateController {
  attach: (registration: ServiceWorkerRegistrationLike | null | undefined, sw: ServiceWorkerContainerLike | undefined) => void
  checkForUpdate: (force?: boolean) => void
  applyUpdate: () => void
  dismiss: () => void
  getAvailable: () => boolean
  subscribe: (listener: () => void) => () => void
}

const updateThrottleMs = 60_000
const reloadFallbackMs = 1500

export function createPwaUpdateController(options?: {
  reload?: () => void
  now?: () => number
  setTimer?: (fn: () => void, ms: number) => unknown
}): PwaUpdateController {
  const reload = options?.reload ?? (() => {
    if (typeof window !== 'undefined') window.location.reload()
  })
  const now = options?.now ?? (() => Date.now())
  const setTimer = options?.setTimer ?? ((fn: () => void, ms: number) => globalThis.setTimeout(fn, ms))

  let registration: ServiceWorkerRegistrationLike | null = null
  let container: ServiceWorkerContainerLike | null = null
  let available = false
  let dismissed = false
  let lastCheck = 0
  let reloading = false
  const listeners = new Set<() => void>()

  const notify = () => {
    for (const listener of listeners) listener()
  }

  const markAvailable = () => {
    if (available && !dismissed) return
    available = true
    dismissed = false
    notify()
  }

  const watchInstalling = (worker: ServiceWorkerLike | null | undefined, sw: ServiceWorkerContainerLike) => {
    if (!worker) return
    const inspect = () => {
      if (worker.state === 'installed' && sw.controller) markAvailable()
    }
    inspect()
    worker.addEventListener?.('statechange', inspect)
  }

  return {
    attach(reg, sw) {
      if (!reg || !sw) return
      registration = reg
      container = sw
      if (reg.waiting && sw.controller) markAvailable()
      if (reg.installing) watchInstalling(reg.installing, sw)
      reg.addEventListener?.('updatefound', () => {
        watchInstalling(reg.installing, sw)
      })
    },
    checkForUpdate(force = false) {
      if (!registration?.update) return
      const timestamp = now()
      if (!force && timestamp - lastCheck < updateThrottleMs) return
      lastCheck = timestamp
      void registration.update().catch(() => {})
    },
    applyUpdate() {
      if (reloading) return
      reloading = true
      let done = false
      const finish = () => {
        if (done) return
        done = true
        reload()
      }
      const waiting = registration?.waiting
      if (waiting?.postMessage) {
        container?.addEventListener?.('controllerchange', finish, { once: true })
        waiting.postMessage({ type: 'switchboard:skip-waiting' })
        setTimer(finish, reloadFallbackMs)
        return
      }
      finish()
    },
    dismiss() {
      if (dismissed) return
      dismissed = true
      notify()
    },
    getAvailable() {
      return available && !dismissed
    },
    subscribe(listener) {
      listeners.add(listener)
      return () => {
        listeners.delete(listener)
      }
    },
  }
}

const pwaUpdate = createPwaUpdateController()
let updateListenersInstalled = false

function installUpdateCheckListeners(): void {
  if (updateListenersInstalled || typeof window === 'undefined' || typeof document === 'undefined') return
  updateListenersInstalled = true
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible') pwaUpdate.checkForUpdate()
  })
  window.addEventListener('online', () => {
    pwaUpdate.checkForUpdate(true)
  })
}

export function registerServiceWorker(
  sw: ServiceWorkerContainerLike | undefined = typeof navigator !== 'undefined' ? navigator.serviceWorker : undefined,
  win: Pick<Window, 'addEventListener'> | undefined = typeof window !== 'undefined' ? window : undefined,
  readyState: DocumentReadyState | undefined = typeof document !== 'undefined' ? document.readyState : undefined,
): void {
  if (!sw) return
  const run = () => {
    void sw.register('/sw.js', { scope: '/' })
      .then((reg) => {
        if (reg && typeof reg === 'object') {
          pwaUpdate.attach(reg as ServiceWorkerRegistrationLike, sw)
          installUpdateCheckListeners()
        }
      })
      .catch(() => {})
  }
  if (!win || readyState === 'complete') {
    run()
    return
  }
  win.addEventListener('load', run, { once: true })
}

export interface PwaUpdateState {
  updateAvailable: boolean
  applyUpdate: () => void
  dismissUpdate: () => void
}

export function usePwaUpdate(): PwaUpdateState {
  const updateAvailable = useSyncExternalStore(pwaUpdate.subscribe, pwaUpdate.getAvailable, () => false)
  return {
    updateAvailable,
    applyUpdate: pwaUpdate.applyUpdate,
    dismissUpdate: pwaUpdate.dismiss,
  }
}
