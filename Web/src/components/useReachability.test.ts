import { describe, expect, it } from 'vitest'
import type { RemoteDevice } from '../protocol/types'
import type { Connection } from '../sync/engine'
import type { HostStopReason } from '../protocol/live'
import type { LinkFailure } from '../protocol/transport'
import { reachability, unreachableReason } from './useReachability'

const device = { id: 'AAAAAAAA-0000-4000-8000-000000000001' } as RemoteDevice
const state = (connection: Connection, macs: string[], synced = true, checkingConnection = false) => ({ checkingConnection, connection, macs: new Map(macs.map((id) => [id, null])), synced })

describe('reachability', () => {
  it('is fine while the Mac is present', () => {
    expect(reachability(state('connected', [device.id.toLowerCase()]), device)).toBe('ok')
  })
  it('reports the Mac when the server is connected and the Mac is absent', () => {
    expect(reachability(state('connected', []), device)).toBe('mac')
  })
  it('reports the server, not the Mac, when the server is unreachable', () => {
    for (const connection of ['retrying', 'offline', 'failed'] as const) expect(reachability(state(connection, []), device)).toBe('server')
  })
  it('shows a check instead of an alarm until it ends, but not when the network is known to be down', () => {
    for (const connection of ['connecting', 'syncing', 'connected', 'retrying'] as const) expect(reachability(state(connection, [], true, true), device)).toBe('checking')
    for (const connection of ['offline', 'failed'] as const) expect(reachability(state(connection, [], true, true), device)).toBe('server')
    expect(reachability(state('connected', [device.id.toLowerCase()], true, true), device)).toBe('ok')
    expect(reachability(state('connecting', [], false, true), device)).toBe('ok')
    expect(reachability(state('signedOut', [], true, true), device)).toBe('ok')
  })
  it('says nothing before the first sync, while connecting, signed out or without a Mac', () => {
    expect(reachability(state('connected', [], false), device)).toBe('ok')
    for (const connection of ['connecting', 'syncing', 'signedOut', 'stopped'] as const) expect(reachability(state(connection, []), device)).toBe('ok')
    expect(reachability(state('connected', []), undefined)).toBe('ok')
  })
})

describe('unreachableReason', () => {
  const id = device.id.toLowerCase()
  const reason = (connection: Connection, direct: boolean, { said, link = null, present = false }: { said?: HostStopReason; link?: LinkFailure | null; present?: boolean } = {}) =>
    unreachableReason({ connection, macs: new Map(present ? [[id, null]] : []), macOfflineReason: new Map(said ? [[id, said]] : []), linkFailure: link }, device, direct)

  it('names the browser and the session first', () => {
    expect(reason('offline', true, { said: 'sleep' })).toBe('browserOffline')
    expect(reason('signedOut', false)).toBe('sessionExpired')
  })
  it('repeats what the Mac said, but not while the cloud is away or the Mac is there', () => {
    for (const said of ['sleep', 'shutdown', 'disabled', 'restarting'] as const) expect(reason('connected', false, { said })).toBe(said)
    expect(reason('retrying', true, { said: 'sleep', link: { httpStatus: 0 } })).toBe('sleep')
    expect(reason('retrying', false, { said: 'sleep' })).toBe('supabase')
    expect(reason('connected', false, { said: 'sleep', present: true })).toBeNull()
    expect(reason('connected', false)).toBeNull()
  })
  it('tells a silent Tailscale path from an app that does not answer', () => {
    expect(reason('retrying', true, { link: { httpStatus: 0 } })).toBe('directNoAnswer')
    expect(reason('retrying', true, { link: { httpStatus: 502 } })).toBe('directNoApp')
    expect(reason('retrying', true, { link: { httpStatus: 500 } })).toBeNull()
    expect(reason('retrying', true, { link: { closeCode: 1001, httpStatus: 502 } })).toBe('disabled')
    expect(reason('retrying', true)).toBeNull()
  })
})
