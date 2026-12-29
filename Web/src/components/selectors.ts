import { s, type StringKey } from '../i18n/strings'
import { createsChat, handoffCommandProposalID, isChatReadControlText, isQueueControlText } from '../protocol/commands'
import { chatKey } from '../protocol/receipts'
import { deliveryPhase, outgoingKey, type DeliveryPhase, type Outgoing } from '../protocol/outgoing'
import type { RemoteCommand, RemoteDevice } from '../protocol/types'
import type { EngineState } from '../sync/engine'

/** New chats and searches sent from this tab (or still unconfirmed) that the Mac has not published yet. */
export function pendingCreations(state: EngineState, device: RemoteDevice): RemoteCommand[] {
  const listed = new Set(device.snapshot.chats.map((chat) => chat.id))
  const candidates = [
    ...state.receipts.commands,
    ...state.commands.filter((command) => state.own.has(command.id)),
  ]
  const seen = new Set<string>()
  return candidates.filter((command) => {
    if (seen.has(command.id) || !createsChat(command) || command.device.toLowerCase() !== device.id.toLowerCase()) return false
    seen.add(command.id)
    return !listed.has(command.chat) && !state.settledCreations.has(command.id) && command.status !== 'rejected' && command.status !== 'uncertain'
  })
}

/** Messages this browser sent to a chat that its transcript does not settle yet. */
export function chatOutgoing(state: EngineState, key: string): Outgoing[] {
  return state.outgoing.filter((item) => outgoingKey(item) === key)
}

const phaseTexts: Record<DeliveryPhase, StringKey> = {
  sending: 'sending', unknown: 'deliveryUnknown', failed: 'messageNotSent', pending: 'statusPending', claimed: 'statusClaimed',
  submitted: 'statusSubmitted', rejected: 'statusRejected', uncertain: 'statusUncertain',
}

export function deliveryText(state: EngineState, item: Outgoing): string {
  const phase = deliveryPhase(item, state)
  return s(phase === 'pending' && !state.macs.has(item.command.device.toLowerCase()) ? 'waitingOfflineMac' : phaseTexts[phase])
}

/** The latest command this tab sent in a chat, for its delivery line. */
export function latestOwnCommand(state: EngineState, device: string, chat: string, kinds?: string[]): RemoteCommand | undefined {
  return state.commands.find((command) => state.own.has(command.id) && command.device.toLowerCase() === device.toLowerCase()
    && command.chat === chat && (!kinds || kinds.includes(command.kind)) && !isChatReadControlText(command.text))
}

/** The reply to an approval or a question (answer or decline): both carry the request handle. */
export function approvalCommand(state: EngineState, device: string, chat: string, approval: string): RemoteCommand | undefined {
  return state.commands.find((command) => command.device.toLowerCase() === device.toLowerCase() && command.chat === chat
    && (command.approval ?? '').toLowerCase() === approval.toLowerCase())
}

/** The latest launch or dismiss command sent for a staged handoff proposal in this chat. */
export function handoffCommand(state: EngineState, device: string, chat: string, proposalID: string): RemoteCommand | undefined {
  return state.commands.find((command) => command.device.toLowerCase() === device.toLowerCase() && command.chat === chat
    && handoffCommandProposalID(command) === proposalID)
}

/** Messages queued from a browser or phone that the chat's published queue does not show yet. */
export function unlistedQueueCommands(state: EngineState, device: string, chat: { id: string; queue?: { command?: string | null }[] | null }): RemoteCommand[] {
  const listed = new Set((chat.queue ?? []).flatMap((item) => (item.command ? [item.command.toLowerCase()] : [])))
  return state.commands.filter((command) => command.device.toLowerCase() === device.toLowerCase() && command.chat === chat.id
    && ['queue', 'interrupt'].includes(command.kind) && !isQueueControlText(command.text)
    && !state.outgoing.some((item) => item.command.id === command.id)
    && ['pending', 'claimed'].includes(command.status) && !listed.has(command.id.toLowerCase())).reverse()
}

export function keyOf(device: RemoteDevice, chat: string): string {
  return chatKey(device.id, chat)
}
