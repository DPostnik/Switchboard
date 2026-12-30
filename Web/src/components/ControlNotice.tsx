import { chatKey } from '../protocol/receipts'
import type { RemoteCommand } from '../protocol/types'
import type { EngineState } from '../sync/engine'
import { DeliveryNotice } from './Dock'
import type { EngineLike } from './engineLike'
import { commandStatusText, statusTone } from './format'
import { latestOwnCommand } from './selectors'
import { useEngineSelector } from './useEngineSelector'

const sameNotice = (a: EngineState, b: EngineState) => a.commands === b.commands && a.own === b.own && a.receipts === b.receipts
  && a.inFlight === b.inFlight && a.chatErrors === b.chatErrors && a.undelivered === b.undelivered && a.outgoing === b.outgoing

/** Follows the `control` commands of one synthetic chat column. With `about`, only a command whose text names it counts as `sent`.
 *  Give the component a new `key` when the column changes. */
export function useControlCommand(engine: EngineLike, device: string, column: string, about?: string) {
  const state = useEngineSelector(engine, (value) => value, sameNotice)
  const key = chatKey(device, column)
  const latest = latestOwnCommand(state, device, column)
  const sent: RemoteCommand | undefined = about === undefined || latest?.text.includes(JSON.stringify(about)) ? latest : undefined
  const waiting = latest?.status === 'pending' || latest?.status === 'claimed'
  return { state, key, sent, busy: waiting || state.inFlight.has(key) || state.receipts.blocking(key) !== undefined }
}

/** What went wrong with the last of these commands: refused, or its delivery is not known. */
export function ControlNotice({ engine, control: { state, key, sent } }: { engine: EngineLike; control: ReturnType<typeof useControlCommand> }) {
  return (
    <>
      {sent && statusTone(sent.status) === 'bad' && <div className="status-line bad" role="status">{commandStatusText(sent)}</div>}
      <DeliveryNotice engine={engine} state={state} keyValue={key} />
    </>
  )
}
