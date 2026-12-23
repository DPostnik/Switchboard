import type { SupabaseClient } from '@supabase/supabase-js'
import { expect, it } from 'vitest'
import { RemoteAPI } from './api'

it('reads changes from a cloud without the new function, and looks for it again after a reconnect', async () => {
  const calls: string[] = []
  let migrated = false
  const client = {
    rpc: (name: string) => ({
      abortSignal: async () => {
        calls.push(name)
        if (name === 'remote_protocol_version') return { data: 2, error: null, status: 200 }
        if (name === 'read_remote_updates' && !migrated) return { data: null, error: { message: 'not found' }, status: 404 }
        return { data: { device: {}, chats: [], order: [name] }, error: null, status: 200 }
      },
    }),
  } as unknown as SupabaseClient
  const api = new RemoteAPI(client)
  const device = '0a1b2c3d-1111-4222-8333-444455556666'

  expect((await api.changes(device, 1))?.order).toEqual(['read_remote_changes'])
  expect((await api.changes(device, 2))?.order).toEqual(['read_remote_changes'])
  expect(calls).toEqual(['read_remote_updates', 'read_remote_changes', 'read_remote_changes'])

  migrated = true
  await api.checkRealtimeSchema()
  expect((await api.changes(device, 3))?.order).toEqual(['read_remote_updates'])
})
