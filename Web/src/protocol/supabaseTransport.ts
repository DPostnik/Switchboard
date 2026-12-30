import type { RealtimeChannel, SupabaseClient } from '@supabase/supabase-js'
import { RemoteAPI } from './api'
import { fetchOriginal, uploadAttachment, type AttachmentUpload, type PreparedUpload } from './attachment'
import { dictationChannelName } from './dictation'
import { channelName, presenceRole, presentMacs } from './realtime'
import type { RealtimeHandlers, RemoteTransport } from './transport'
import type { RemoteCommand } from './types'

/** The cloud path: REST through `RemoteAPI`, Storage for files, two private Realtime channels. */
export class SupabaseTransport extends RemoteAPI implements RemoteTransport {
  readonly servesOriginals = false
  private readonly channelOwner: string
  private tab = ''
  private main: RealtimeChannel | null = null
  private dictation: RealtimeChannel | null = null
  /** Tells a `subscribe` that still waits that it is outdated. */
  private subscription = 0

  constructor(client: SupabaseClient, owner: string) {
    super(client)
    this.channelOwner = owner
  }

  checkSchema(): Promise<void> {
    return this.checkRealtimeSchema()
  }

  // MARK: Attachments

  uploadAttachment(command: RemoteCommand, upload: AttachmentUpload, sleep?: (ms: number) => Promise<void>, prepared?: PreparedUpload): Promise<() => void> {
    return uploadAttachment(this.client, command, upload, sleep, prepared)
  }

  async latestUpload(device: string, chat: string): Promise<string | null> {
    const row = await this.client.from('remote_attachments').select('command_id,state,expires_at')
      .eq('device', device).eq('chat', chat).eq('direction', 'upload').order('expires_at', { ascending: false }).limit(1).maybeSingle()
    if (row.error) throw row.error
    if (!row.data) return null
    if (row.data.state !== 'received' && Date.parse(row.data.expires_at) <= Date.now()) return 'expired'
    if (row.data.state === 'ready') {
      const queued = await this.command(row.data.command_id)
      if (!queued) return 'uploading'
      if (['rejected', 'uncertain'].includes(queued.status)) return 'failed'
    }
    return row.data.state
  }

  fetchOriginal(command: RemoteCommand, image: string): Promise<Blob> {
    return fetchOriginal(this.client, command, image)
  }

  // MARK: Realtime

  get isSubscribed(): boolean {
    return this.main !== null
  }

  async subscribe(tab: string, handlers: RealtimeHandlers): Promise<void> {
    const subscription = ++this.subscription
    this.tab = tab
    try {
      // Private channels authorize with the session token.
      await this.client.realtime.setAuth()
    } catch {
      // supabase-js sets the token again on the next auth event.
    }
    if (subscription !== this.subscription) return
    const main = this.client.channel(channelName(this.channelOwner), {
      config: {
        private: true,
        // replication_ready: the server reports when database broadcasts flow, before the first read.
        broadcast: { ack: false, self: false, replication_ready: true } as { ack: boolean; self: boolean },
        presence: { key: presenceRole + ':' + tab, enabled: true },
      },
    })
    this.main = main
    main.on('broadcast', { event: 'changed' }, (message: { payload?: unknown }) => handlers.changed(message.payload))
    main.on('presence', { event: 'sync' }, () => handlers.presence(presentMacs(main.presenceState() as Record<string, unknown[]>)))
    main.on('system', {}, (payload: Record<string, unknown>) => {
      if (payload?.extension === 'system' && payload?.status === 'ok') handlers.ready()
    })
    main.subscribe((status, error) => {
      if (status === 'SUBSCRIBED') handlers.status('subscribed')
      else if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT') handlers.status('failed', error as Error | undefined)
      else if (status === 'CLOSED') handlers.status('closed')
    })

    const dictation = this.client.channel(dictationChannelName(this.channelOwner), {
      config: {
        private: true,
        broadcast: { ack: false, self: false },
      },
    })
    this.dictation = dictation
    dictation.on('broadcast', { event: 'voice' }, (message: { payload?: unknown }) => handlers.voice(message.payload))
    dictation.on('broadcast', { event: 'live' }, (message: { payload?: unknown }) => handlers.live(message.payload))
    dictation.subscribe((status) => {
      handlers.liveStatus(status === 'SUBSCRIBED' ? 'subscribed' : 'lost')
    })
  }

  unsubscribe(): void {
    this.subscription += 1
    const channels = [this.main, this.dictation]
    this.main = null
    this.dictation = null
    for (const channel of channels) if (channel) void this.client.removeChannel(channel)
  }

  async disconnect(): Promise<void> {
    await this.client.realtime.disconnect()
  }

  async setPresence(on: boolean, live: boolean): Promise<void> {
    if (on) await this.main?.track({ role: presenceRole, device: this.tab, ...(live ? { live: '1' } : {}) })
    else await this.main?.untrack()
  }

  async sendLive(payload: Record<string, string>): Promise<void> {
    await this.dictation?.send({ type: 'broadcast', event: 'live', payload })
  }

  async sendVoice(payload: Record<string, string>): Promise<void> {
    const status = await this.dictation?.send({ type: 'broadcast', event: 'voice', payload })
    if (status !== 'ok') throw new Error('Dictation broadcast failed.')
  }

  async signOut(): Promise<void> {
    // The default global scope would also sign out the Mac and the iPhone, which share the owner account.
    await this.client.auth.signOut({ scope: 'local' })
  }
}
