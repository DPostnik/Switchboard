import type { SupabaseClient } from '@supabase/supabase-js'
import { useCallback, useEffect, useRef, useState } from 'react'
import type { Language } from '../i18n'
import type { StringKey } from '../i18n/strings'
import { store, stored } from '../components/storage'
import { isDirectMode } from '../direct'
import { isStandaloneDisplay } from '../pwa'

const subscriptionIdKey = 'switchboard.webPush.id'

/** `unsupported_direct`: the Mac serves the page itself, and Web Push needs the cloud. */
export type WebPushStatus = 'unsupported' | 'unsupported_direct' | 'installRequired' | 'denied' | 'off' | 'busy' | 'on'

export interface WebPushController {
  status: WebPushStatus
  notice: StringKey | null
  toggle: () => void
  clearNotice: () => void
  unsubscribeOnSignOut: () => Promise<void>
}

export function base64URLToUint8Array(value: string): Uint8Array<ArrayBuffer> {
  const base64 = value.replace(/-/g, '+').replace(/_/g, '/')
  const padded = base64 + '='.repeat((4 - (base64.length % 4)) % 4)
  const binary = atob(padded)
  const buffer = new ArrayBuffer(binary.length)
  const bytes = new Uint8Array(buffer)
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i)
  return bytes
}

export function uint8ArrayToBase64URL(bytes: Uint8Array): string {
  let binary = ''
  for (let i = 0; i < bytes.length; i += 1) binary += String.fromCharCode(bytes[i])
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

export function isIOSNonStandalone(
  ua: string = typeof navigator !== 'undefined' ? navigator.userAgent : '',
  standalone: boolean = isStandaloneDisplay(),
): boolean {
  const ios = /iPad|iPhone|iPod/.test(ua) || (/Macintosh/.test(ua) && typeof navigator !== 'undefined' && navigator.maxTouchPoints > 1)
  return ios && !standalone
}

export function detectInitialPushStatus(): WebPushStatus {
  if (typeof window === 'undefined' || typeof navigator === 'undefined') return 'unsupported'
  if (isDirectMode()) return 'unsupported_direct'
  if (isIOSNonStandalone()) return 'installRequired'
  if (!('serviceWorker' in navigator) || !('PushManager' in window) || !('Notification' in window)) return 'unsupported'
  if (Notification.permission === 'denied') return 'denied'
  return 'off'
}

export function getOrCreateSubscriptionId(): string {
  const existing = stored(subscriptionIdKey)
  if (existing && /^[0-9a-f-]{36}$/i.test(existing)) return existing.toLowerCase()
  const created = typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
    ? crypto.randomUUID().toLowerCase()
    : 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
      const r = (Math.random() * 16) | 0
      return (c === 'x' ? r : (r & 0x3) | 0x8).toString(16)
    })
  store(subscriptionIdKey, created)
  return created
}

function subscriptionKeys(sub: PushSubscription): { p256dh: string; auth: string } | null {
  const p256dhRaw = sub.getKey('p256dh')
  const authRaw = sub.getKey('auth')
  if (!p256dhRaw || !authRaw) return null
  return {
    p256dh: uint8ArrayToBase64URL(new Uint8Array(p256dhRaw)),
    auth: uint8ArrayToBase64URL(new Uint8Array(authRaw)),
  }
}

export function subscriptionFingerprint(
  sub: Pick<PushSubscription, 'endpoint' | 'getKey'> | null | undefined,
  lang: Language,
): string | null {
  if (!sub) return null
  const p256dhRaw = sub.getKey('p256dh')
  const authRaw = sub.getKey('auth')
  if (!p256dhRaw || !authRaw) return null
  return [
    sub.endpoint,
    uint8ArrayToBase64URL(new Uint8Array(p256dhRaw)),
    uint8ArrayToBase64URL(new Uint8Array(authRaw)),
    lang,
  ].join('|')
}

async function syncSubscriptionToCloud(client: SupabaseClient, sub: PushSubscription, lang: Language): Promise<boolean> {
  const keys = subscriptionKeys(sub)
  if (!keys) return false
  const id = getOrCreateSubscriptionId()
  const { error } = await client.rpc('register_remote_web_push', {
    subscription_id: id,
    sub_endpoint: sub.endpoint,
    sub_p256dh: keys.p256dh,
    sub_auth: keys.auth,
    language: lang,
  })
  return !error
}

async function fetchVapidPublicKey(client: SupabaseClient): Promise<{ key: string | null; schemaMissing: boolean }> {
  const version = await client.rpc('remote_web_push_version')
  if (version.error || version.data !== 1) return { key: null, schemaMissing: true }
  const { data, error } = await client.from('remote_web_push_config').select('vapid_public_key').maybeSingle()
  if (error || !data || typeof data.vapid_public_key !== 'string') return { key: null, schemaMissing: false }
  return { key: data.vapid_public_key, schemaMissing: false }
}

export function useWebPush(client: SupabaseClient, lang: Language): WebPushController {
  const [status, setStatus] = useState<WebPushStatus>(detectInitialPushStatus)
  const [notice, setNotice] = useState<StringKey | null>(null)
  const langRef = useRef(lang)
  langRef.current = lang
  const statusRef = useRef(status)
  statusRef.current = status
  const lastSyncedRef = useRef<string | null>(null)

  const syncIfChanged = useCallback(async (sub: PushSubscription, force = false): Promise<boolean> => {
    const fingerprint = subscriptionFingerprint(sub, langRef.current)
    if (!fingerprint) return false
    if (!force && lastSyncedRef.current === fingerprint) return true
    const ok = await syncSubscriptionToCloud(client, sub, langRef.current)
    if (ok) lastSyncedRef.current = fingerprint
    return ok
  }, [client])

  const reconcileSubscription = useCallback(async (force: boolean, resubscribeIfMissing: boolean) => {
    if (typeof navigator === 'undefined' || !('serviceWorker' in navigator)) return
    const registration = await navigator.serviceWorker.ready
    let sub = await registration.pushManager.getSubscription()
    if (!sub && resubscribeIfMissing && Notification.permission === 'granted') {
      const { key } = await fetchVapidPublicKey(client)
      if (key) {
        sub = await registration.pushManager.subscribe({
          userVisibleOnly: true,
          applicationServerKey: base64URLToUint8Array(key),
        }).catch(() => null)
      }
    }
    if (!sub) {
      lastSyncedRef.current = null
      if (statusRef.current === 'on') setStatus(Notification.permission === 'denied' ? 'denied' : 'off')
      return
    }
    setStatus('on')
    await syncIfChanged(sub, force)
  }, [client, syncIfChanged])

  // Check if this browser already has an active PushSubscription and react to SW key rotation.
  useEffect(() => {
    const initial = detectInitialPushStatus()
    setStatus(initial)
    if (initial !== 'off') return
    let alive = true
    void reconcileSubscription(true, false).catch(() => {})

    const sw = typeof navigator !== 'undefined' ? navigator.serviceWorker : undefined
    const onMessage = (event: MessageEvent) => {
      if (!alive) return
      const data = event.data as { type?: unknown } | null
      if (!data || data.type !== 'switchboard:push-subscription-changed') return
      void reconcileSubscription(true, statusRef.current === 'on').catch(() => {})
    }
    const onVisibility = () => {
      if (!alive || document.visibilityState !== 'visible' || statusRef.current !== 'on') return
      void reconcileSubscription(false, false).catch(() => {})
    }
    sw?.addEventListener('message', onMessage)
    document.addEventListener('visibilitychange', onVisibility)
    return () => {
      alive = false
      sw?.removeEventListener('message', onMessage)
      document.removeEventListener('visibilitychange', onVisibility)
    }
  }, [reconcileSubscription])

  // Re-sync locale when the user switches RU/EN while notifications are enabled.
  useEffect(() => {
    if (status !== 'on') return
    void reconcileSubscription(false, false).catch(() => {})
  }, [lang, reconcileSubscription, status])

  const enable = useCallback(async () => {
    const initial = detectInitialPushStatus()
    if (initial === 'installRequired') {
      setStatus('installRequired')
      setNotice('pushInstallRequired')
      return
    }
    if (initial === 'unsupported' || initial === 'unsupported_direct') {
      setStatus(initial)
      setNotice('pushUnsupported')
      return
    }
    setStatus('busy')
    setNotice(null)
    try {
      const permission = Notification.permission === 'granted'
        ? 'granted'
        : await Notification.requestPermission()
      if (permission !== 'granted') {
        setStatus(permission === 'denied' ? 'denied' : 'off')
        setNotice('pushDenied')
        return
      }
      const { key, schemaMissing } = await fetchVapidPublicKey(client)
      if (!key) {
        setStatus('off')
        setNotice(schemaMissing ? 'pushSchemaMissing' : 'pushMacNotReady')
        return
      }
      const registration = await navigator.serviceWorker.ready
      const applicationServerKey = base64URLToUint8Array(key)
      let subscription = await registration.pushManager.getSubscription()
      if (subscription) {
        const existingKey = subscription.options.applicationServerKey
        const existingB64 = existingKey ? uint8ArrayToBase64URL(new Uint8Array(existingKey)) : ''
        if (existingB64 && existingB64 !== key) {
          await subscription.unsubscribe().catch(() => {})
          subscription = null
        }
      }
      if (!subscription) {
        subscription = await registration.pushManager.subscribe({
          userVisibleOnly: true,
          applicationServerKey,
        })
      }
      const ok = await syncIfChanged(subscription, true)
      if (!ok) {
        setStatus('off')
        setNotice('pushFailed')
        return
      }
      setStatus('on')
      setNotice('pushEnabledNotice')
    } catch {
      setStatus('off')
      setNotice('pushFailed')
    }
  }, [client, syncIfChanged])

  const disable = useCallback(async () => {
    setStatus('busy')
    setNotice(null)
    try {
      const registration = await navigator.serviceWorker.ready
      const subscription = await registration.pushManager.getSubscription()
      if (subscription) await subscription.unsubscribe().catch(() => {})
      const id = stored(subscriptionIdKey)
      if (id) await client.from('remote_web_push_subscriptions').delete().eq('id', id.toLowerCase())
      lastSyncedRef.current = null
      setStatus('off')
      setNotice('pushDisabledNotice')
    } catch {
      setStatus('off')
      setNotice('pushFailed')
    }
  }, [client])

  const toggle = useCallback(() => {
    if (status === 'busy') return
    if (status === 'on') void disable()
    else void enable()
  }, [disable, enable, status])

  const unsubscribeOnSignOut = useCallback(async () => {
    try {
      lastSyncedRef.current = null
      const id = stored(subscriptionIdKey)
      if (id) await client.from('remote_web_push_subscriptions').delete().eq('id', id.toLowerCase())
      if (typeof navigator !== 'undefined' && 'serviceWorker' in navigator) {
        const reg = await navigator.serviceWorker.getRegistration('/')
        const sub = await reg?.pushManager.getSubscription()
        await sub?.unsubscribe().catch(() => {})
      }
    } catch {
      // Best-effort cleanup on sign out.
    }
  }, [client])

  return {
    status,
    notice,
    toggle,
    clearNotice: useCallback(() => setNotice(null), []),
    unsubscribeOnSignOut,
  }
}
