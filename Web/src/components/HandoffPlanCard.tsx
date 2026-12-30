import { memo } from 'react'
import type { RemoteChat, RemoteCommand, RemoteDevice, RemoteHandoffPlan } from '../protocol/types'
import type { EngineLike } from './engineLike'
import { HandoffCard } from './HandoffCard'

interface Props {
  engine: EngineLike
  device: RemoteDevice
  chat: RemoteChat
  plan: RemoteHandoffPlan
  compact?: boolean
  onOpen?: (chatID: string) => void
  // These only re-render the memoized card when what it reads from the engine or the interface language changes.
  locked?: boolean
  sentCommands?: readonly RemoteCommand[]
  lang?: string
}

/** The handoff card of a plan, which re-renders only when something it shows changes: a chat that streams does not touch it. */
export const HandoffPlanCard = memo(function HandoffPlanCard({ engine, device, chat, plan, compact, onOpen }: Props) {
  return <HandoffCard engine={engine} device={device} chat={chat} plan={plan} compact={compact} onOpen={onOpen} />
})
