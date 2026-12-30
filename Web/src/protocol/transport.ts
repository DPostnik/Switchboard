import type { AttachmentUpload, PreparedUpload } from './attachment'
import type { MacRestart } from './realtime'
import type { RemoteCommand, RemoteDevice, RemoteSnapshotDelta, WebMessage, WebMessageStub, WebMessagesProbe } from './types'

/** What a lost connection to the Mac itself told. */
export interface LinkFailure {
  /** Status of the last answer on the way to the Mac; 0 when nothing answered. */
  httpStatus?: number
  /** The WebSocket close code, when it says more than that the connection broke. */
  closeCode?: number
}

/** What the sync engine hears from the Mac. Payloads are unchecked data: the engine parses them. */
export interface RealtimeHandlers {
  /** `failed`: the transport joins again itself. `closed`: the engine has to subscribe again. */
  status(status: 'subscribed' | 'failed' | 'closed', error?: Error): void
  /** From now on no change is missed, so the first read can start. */
  ready(): void
  /** Macs on the channel, by lowercased device ID, with the app restart each one announces. */
  presence(macs: Map<string, MacRestart | null>): void
  changed(payload: unknown): void
  /** Live text, detail answers and dictation have a connection of their own in the cloud. */
  liveStatus(status: 'subscribed' | 'lost'): void
  live(payload: unknown): void
  voice(payload: unknown): void
  /** Direct only: what is known about a lost connection, in parts. */
  linkLost?(failure: LinkFailure): void
}

/** The path between this tab and the Mac: through Supabase, or directly over Tailscale.
 *  Requests fail with `RemoteError`; `submit` never retries. */
export interface RemoteTransport {
  /** Throws `signedOut` without a session. */
  owner(): Promise<string>
  /** Throws `setup` when the other side speaks another protocol version. */
  checkSchema(): Promise<void>
  devices(): Promise<RemoteDevice[]>
  /** Null when the device is gone. */
  changes(device: string, since: number): Promise<RemoteSnapshotDelta | null>
  commands(device: string): Promise<RemoteCommand[]>
  command(id: string): Promise<RemoteCommand | null>
  submit(command: RemoteCommand): Promise<void>
  webMessages(device: string, chat: string, since?: string): Promise<WebMessage[]>
  webMessageIndex(device: string, chat: string): Promise<WebMessageStub[]>
  webMessagesByIDs(device: string, chat: string, ids: string[]): Promise<WebMessage[]>
  webMessagesProbe(device: string, chat: string): Promise<WebMessagesProbe>
  webChats(device: string): Promise<Record<string, string> | null>

  /** Returns what to call once the command is about to be sent: it forgets the record that lets the upload resume. */
  uploadAttachment(command: RemoteCommand, upload: AttachmentUpload, sleep?: (ms: number) => Promise<void>, prepared?: PreparedUpload): Promise<() => void>
  /** State of the newest upload of a chat, or null when nothing is known about one. */
  latestUpload(device: string, chat: string): Promise<string | null>
  /** False when the Mac uploads an original only after an `original` command. */
  readonly servesOriginals: boolean
  fetchOriginal(command: RemoteCommand, image: string): Promise<Blob>

  /** Between `subscribe` and `unsubscribe`, once the connection is being opened. */
  readonly isSubscribed: boolean
  /** `tab` identifies this tab to the Mac. */
  subscribe(tab: string, handlers: RealtimeHandlers): Promise<void>
  unsubscribe(): void
  /** Closes the socket too, so the next `subscribe` opens a new one. */
  disconnect(): Promise<void>
  setPresence(on: boolean, live: boolean): Promise<void>
  sendLive(payload: Record<string, string>): Promise<void>
  sendVoice(payload: Record<string, string>): Promise<void>

  /** Ends only this browser's session. */
  signOut(): Promise<void>
}
