import { useEffect, useState } from 'react'
import { directGoingAwayClose, isDirectMode, isGatewayError } from '../direct'
import type { StringKey } from '../i18n/strings'
import type { MacRestart } from '../protocol/realtime'
import type { RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'

/** A problem must last this long before a banner reports it: Presence and the socket flap briefly on every reconnect. */
export const reachabilityGrace = 5000

/** A check that finds the Mac faster than this shows nothing. */
export const checkingDelay = 500

export type Reachability = 'ok' | 'checking' | 'server' | 'mac'

type ReachabilityState = Pick<EngineState, 'connection' | 'macs' | 'synced' | 'checkingConnection'>

/** What blocks the path to the Mac right now, without the grace period. Mac Presence is only known while the server is connected. */
export function reachability(state: ReachabilityState, device: RemoteDevice | undefined): Reachability {
  if (!state.synced) return 'ok'
  if (state.connection === 'offline' || state.connection === 'failed') return 'server'
  const present = device !== undefined && state.macs.has(device.id.toLowerCase())
  if (state.checkingConnection && device && !present && ['connecting', 'syncing', 'connected', 'retrying'].includes(state.connection)) return 'checking'
  if (state.connection === 'retrying') return 'server'
  if (state.connection !== 'connected' || !device) return 'ok'
  return present ? 'ok' : 'mac'
}

export type UnreachableReason =
  | 'browserOffline' | 'sessionExpired' | 'sleep' | 'shutdown' | 'disabled' | 'restarting' | 'directNoApp' | 'directNoAnswer' | 'supabase'

type ReasonState = Pick<EngineState, 'connection' | 'macs' | 'macOfflineReason' | 'linkFailure'>

/** Why the Mac cannot be reached, as far as it is known; null when nothing is wrong or nobody told the reason. */
export function unreachableReason(state: ReasonState, device: RemoteDevice | undefined, direct = isDirectMode()): UnreachableReason | null {
  const { connection, linkFailure } = state
  if (connection === 'offline') return 'browserOffline'
  if (connection === 'signedOut') return 'sessionExpired'
  const id = device?.id.toLowerCase() ?? ''
  if (state.macs.has(id)) return null
  // Without the cloud, what the Mac said last does not explain why the cloud is away.
  const announced = direct || connection === 'connected' ? state.macOfflineReason.get(id) : undefined
  if (announced) return announced
  if (direct && linkFailure && connection === 'retrying') {
    if (linkFailure.closeCode === directGoingAwayClose) return 'disabled'
    if (linkFailure.httpStatus === 0) return 'directNoAnswer'
    if (linkFailure.httpStatus !== undefined && isGatewayError(linkFailure.httpStatus)) return 'directNoApp'
  }
  return !direct && (connection === 'retrying' || connection === 'failed') ? 'supabase' : null
}

export const reasonTitle: Record<UnreachableReason, StringKey> = {
  browserOffline: 'reasonBrowserOffline', sessionExpired: 'reasonSessionExpired', sleep: 'reasonSleep', shutdown: 'reasonShutdown', disabled: 'reasonDisabled',
  restarting: 'reasonRestarting', directNoApp: 'reasonDirectNoApp', directNoAnswer: 'reasonDirectNoAnswer', supabase: 'reasonSupabase',
}
/** `supabase` has none: the engine's own error tells more. */
export const reasonText: Partial<Record<UnreachableReason, StringKey>> = {
  browserOffline: 'reasonBrowserOfflineText', sessionExpired: 'reasonSessionExpiredText', sleep: 'macAwayText', shutdown: 'macAwayText', disabled: 'macAwayText',
  restarting: 'macAwayText', directNoApp: 'reasonDirectNoAppText', directNoAnswer: 'reasonDirectNoAnswerText',
}

/** The reachability problem once it has lasted `reachabilityGrace`, a check after `checkingDelay`; recovery shows at once. */
export function useReachability(state: ReachabilityState, device: RemoteDevice | undefined, grace = reachabilityGrace): Reachability {
  const current = reachability(state, device)
  const [shown, setShown] = useState<Reachability>('ok')
  useEffect(() => {
    if (current === 'ok' || shown !== 'ok') {
      setShown(current)
      return
    }
    const timer = setTimeout(() => setShown(current), current === 'checking' ? checkingDelay : grace)
    return () => clearTimeout(timer)
  }, [current, shown, grace])
  // Once a problem is on screen, a change of its kind shows at once.
  if (current === 'ok' || shown === 'ok') return 'ok'
  return current
}

/** A restart takes seconds; a Mac away for longer is reported as unreachable. */
export const restartLimit = 60_000

/** The app restart of this Mac: as announced while it is present, and `restarting` while it is away for that restart. */
export function useRestart(state: Pick<EngineState, 'connection' | 'macs'>, device: RemoteDevice | undefined, limit = restartLimit): MacRestart | null {
  const id = device?.id.toLowerCase() ?? ''
  const connected = state.connection === 'connected'
  const online = state.macs.has(id)
  const announced = state.macs.get(id) ?? null
  /** The Mac whose last word was `restarting`. */
  const [leaving, setLeaving] = useState<string | null>(null)
  useEffect(() => {
    // Without the server the Mac's Presence is unknown, so an earlier announcement says nothing any more.
    if (online || !connected) setLeaving(connected && announced === 'restarting' ? id : null)
  }, [id, connected, online, announced])
  useEffect(() => {
    if (online || leaving === null) return
    const timer = setTimeout(() => setLeaving(null), limit)
    return () => clearTimeout(timer)
  }, [online, leaving, limit])
  if (!connected) return null
  if (online) return announced
  return leaving === id ? 'restarting' : null
}
