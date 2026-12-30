// Shared by the Direct tests.
import { DIRECT_META_NAME, type DirectSocket } from './direct'

/** Adds the tag that turns a page into a Direct one. */
export function stubDirectPage(environmentId: string): void {
  const meta = document.createElement('meta')
  meta.name = DIRECT_META_NAME
  meta.content = environmentId
  document.head.append(meta)
}

export const helloAck = (environmentId: string): string => JSON.stringify({ type: 'hello_ack', environmentId, protocolVersion: 1 })

export class FakeSocket implements DirectSocket {
  static all: FakeSocket[] = []
  onopen: DirectSocket['onopen'] = null
  onmessage: DirectSocket['onmessage'] = null
  onclose: DirectSocket['onclose'] = null
  sent: string[] = []
  closed = false
  close = () => { this.closed = true }
  constructor(readonly url: string) { FakeSocket.all.push(this) }
  send(data: unknown): void { this.sent.push(String(data)) }
  open(): void { this.onopen?.call(this as unknown as WebSocket, new Event('open')) }
  receive(data: string): void { this.onmessage?.call(this as unknown as WebSocket, new MessageEvent('message', { data })) }
  end(code: number): void { this.onclose?.call(this as unknown as WebSocket, { code } as CloseEvent) }
  static get last(): FakeSocket { return FakeSocket.all.at(-1)! }
}
