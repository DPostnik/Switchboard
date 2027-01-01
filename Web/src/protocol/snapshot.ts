// Snapshot synchronization, mirroring RemoteSnapshotDelta.applying(to:) and MobileModel.synchronize().
import { isDirectMode } from '../direct'
import { chatKey } from './receipts'
import type { RemoteAddOnOption, RemoteAttentionItem, RemoteChat, RemoteChatSettings, RemoteDevice, RemoteModelOption, RemoteProject, RemoteRoleOption, RemoteSidebarChat, RemoteSnapshot, RemoteSnapshotDelta } from './types'

const revision = (device: RemoteDevice | undefined | null): number => device?.revision ?? 0

/** `list` itself when `change` left every item as it was. */
function mapChanged<T>(list: T[], change: (item: T) => T): T[] {
  const next = list.map(change)
  return next.some((item, index) => item !== list[index]) ? next : list
}

/** Fills in the model and role lists that the cloud copy carries only on the first project (`RemoteSnapshot.sharingCatalogs`
 *  on the Mac). It runs on every update, because chats that did not change must follow a changed list, and keeps the
 *  identity of everything that already has the current lists. */
function withSharedCatalogs(snapshot: RemoteSnapshot): RemoteSnapshot {
  const first = snapshot.projects[0]
  if (!first) return snapshot
  const roles = first.settings?.roles
  const rolesText = JSON.stringify(roles)
  const withRoles = <T extends { settings?: RemoteChatSettings | null }>(item: T): T =>
    item.settings?.sharesRoles !== true || JSON.stringify(item.settings.roles) === rolesText ? item : { ...item, settings: { ...item.settings, roles } }
  const { models, newChatModels } = first
  const projects = mapChanged(snapshot.projects, (project) =>
    withRoles(project.sharesModels !== true || (project.models === models && project.newChatModels === newChatModels) ? project : { ...project, models, newChatModels }))
  return { ...snapshot, projects, chats: mapChanged(snapshot.chats, withRoles) }
}

/** Applies one delta to the device's previous state. An older revision never replaces a newer one.
 *  Chats come from the previous state overlaid with the delta's changed chats, in the delta's order. */
export function applyDelta(delta: RemoteSnapshotDelta, previous: RemoteDevice | undefined): RemoteDevice {
  if (previous && (delta.device.revision ?? 0) < (previous.revision ?? -1)) return previous
  const available = new Map<string, RemoteChat>()
  for (const chat of previous?.snapshot.chats ?? []) available.set(chat.id, chat)
  for (const chat of delta.chats ?? []) available.set(chat.id, chat)
  const chats = (delta.order ?? []).flatMap((id) => {
    const chat = available.get(id)
    return chat ? [chat] : []
  })
  const projects = delta.device.snapshot.projects ?? previous?.snapshot.projects ?? []
  return { ...delta.device, snapshot: withSharedCatalogs({ ...delta.device.snapshot, projects, chats }) }
}

/** Replaces devices with a full fetch, keeping a newer revision already applied from a delta.
 *  Devices missing from the fetch are removed. Only snapshot version 1 is understood. */
export function mergeFetched(current: RemoteDevice[], fetched: RemoteDevice[]): RemoteDevice[] {
  return fetched
    .filter((device) => device.snapshot?.version === 1)
    .map((device) => {
      const previous = current.find((value) => value.id === device.id)
      return previous && revision(previous) > revision(device) ? previous : { ...device, snapshot: withSharedCatalogs(device.snapshot) }
    })
}

/** Replaces or removes one device after a delta read (`null` delta means the device is gone). */
export function replaceDevice(devices: RemoteDevice[], id: string, delta: RemoteSnapshotDelta | null): RemoteDevice[] {
  if (!delta) return devices.filter((device) => device.id !== id)
  const previous = devices.find((device) => device.id === id)
  const value = applyDelta(delta, previous)
  return previous ? devices.map((device) => (device.id === id ? value : device)) : [...devices, value]
}

/** IDs of chats whose published payload differs between two snapshots of one device. */
export function changedChats(before: RemoteDevice | undefined, after: RemoteDevice | undefined): Set<string> {
  const result = new Set<string>()
  if (!after) return result
  const previous = new Map((before?.snapshot.chats ?? []).map((chat) => [chat.id, chat]))
  for (const chat of after.snapshot.chats) {
    const old = previous.get(chat.id)
    if (old === chat) continue
    if (!old || JSON.stringify(old) !== JSON.stringify(chat)) result.add(chat.id)
  }
  return result
}

/** macOS sidebar order within a project: saved `sidebarOrder` ascending, unordered chats above it, else newest `updated` first. */
export function compareSidebarChats(a: RemoteChat, b: RemoteChat): number {
  const ao = typeof a.sidebarOrder === 'number' ? a.sidebarOrder : null
  const bo = typeof b.sidebarOrder === 'number' ? b.sidebarOrder : null
  if (ao !== null && bo !== null && ao !== bo) return ao - bo
  if (ao === null && bo !== null) return -1
  if (ao !== null && bo === null) return 1
  const au = a.updated ? Date.parse(a.updated) : Number.NaN
  const bu = b.updated ? Date.parse(b.updated) : Number.NaN
  const aValid = Number.isFinite(au)
  const bValid = Number.isFinite(bu)
  if (aValid && bValid && au !== bu) return bu - au
  if (aValid !== bValid) return aValid ? -1 : 1
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0
}

/** The project's snapshot chats together with the rows loaded on demand, each chat once, in sidebar order.
 *  The snapshot is live, so its copy of a chat wins. */
export function mergeProjectChats(live: readonly RemoteChat[], paged: readonly RemoteSidebarChat[]): RemoteChat[] {
  const chats = new Map<string, RemoteChat>()
  // The menu reads a missing `pinned` and `keepActive` as an older Mac.
  for (const row of paged) chats.set(row.id, { ...row, pinned: row.pinned === true, keepActive: row.keepActive === true, messages: [], approvals: [] })
  for (const chat of live) chats.set(chat.id, chat)
  return [...chats.values()].sort(compareSidebarChats)
}

/** All listed chats of the device (macOS and web), optionally filtered by project and sorted in macOS sidebar order.
 *  Wakeup audit logs stay excluded from the sidebar while remaining openable by direct link. */
export function listedChats(device: RemoteDevice | undefined, project?: string | null): RemoteChat[] {
  const chats = (device?.snapshot.chats ?? []).filter((chat) => chat.wakeupAudit !== true && (!project || chat.project.toLowerCase() === project.toLowerCase()))
  return project ? [...chats].sort(compareSidebarChats) : chats
}

/** Favorites as on the Mac: pinned chats, except those of hidden projects. */
export function favoriteChats(device: RemoteDevice | undefined): RemoteChat[] {
  return listedChats(device).filter((chat) => chat.pinned === true && findProject(device, chat.project)?.hidden !== true)
}

/** True when `chat` has an unread completion that has not yet been acknowledged in this Web session. */
export function isChatUnread(
  chat: Pick<RemoteChat, 'unread' | 'unreadCompletionID'>,
  acknowledgedCompletionID?: string | null,
): boolean {
  if (chat.unread !== true) return false
  if (chat.unreadCompletionID && acknowledgedCompletionID === chat.unreadCompletionID) return false
  return true
}

/** Drops optimistic read acknowledgements once the Mac snapshot confirms the chat is read or publishes a newer completion. */
export function pruneReadCompletions(
  current: Readonly<Record<string, string>>,
  devices: readonly RemoteDevice[],
): Readonly<Record<string, string>> {
  const keys = Object.keys(current)
  if (keys.length === 0) return current
  const activeUnread = new Map<string, string>()
  for (const device of devices) {
    for (const chat of device.snapshot.chats) {
      if (chat.unread === true && chat.unreadCompletionID) {
        activeUnread.set(chatKey(device.id, chat.id), chat.unreadCompletionID)
      }
    }
  }
  let changed = false
  const next: Record<string, string> = {}
  for (const key of keys) {
    const completionID = current[key]
    if (activeUnread.get(key) === completionID) {
      next[key] = completionID
    } else {
      changed = true
    }
  }
  return changed ? next : current
}

/** Open important messages across all shared projects that are not hidden, newest `lastSeen` first. */
export function openAttentionItems(device: RemoteDevice | undefined): Array<{ item: RemoteAttentionItem; project: RemoteProject }> {
  if (!device) return []
  const entries: Array<{ item: RemoteAttentionItem; project: RemoteProject }> = []
  for (const project of device.snapshot.projects) {
    if (project.hidden === true) continue
    for (const item of project.attention ?? []) {
      entries.push({ item, project })
    }
  }
  entries.sort((a, b) => {
    const ta = Date.parse(a.item.lastSeen)
    const tb = Date.parse(b.item.lastSeen)
    return (Number.isFinite(tb) ? tb : 0) - (Number.isFinite(ta) ? ta : 0)
  })
  return entries
}

export function findProject(device: RemoteDevice | undefined, id: string | null | undefined): RemoteProject | undefined {
  if (!id) return undefined
  return device?.snapshot.projects.find((project) => project.id.toLowerCase() === id.toLowerCase())
}

/** The project's SSH destinations as `user@host[:port]`, for display only. */
export function projectSSHTargets(project: RemoteProject | undefined): string[] {
  return (project?.sshTargets ?? []).map((target) => target.trim()).filter(Boolean)
}

/** Projects that a new chat can start in from the browser. */
export function newChatProjects(device: RemoteDevice | undefined): RemoteProject[] {
  return device?.snapshot.projects.filter((project) => project.canUseWeb && project.canCreateChat !== false) ?? []
}

/** The listed chat that a handoff card started: by the card, or by the plan step the card was for. */
export function launchedChatID(device: RemoteDevice, proposalID: string, stepID?: string | null): string | null {
  const same = (a: string | null | undefined, b: string) => a?.toLowerCase() === b.toLowerCase()
  const { chats, projects } = device.snapshot
  const started = chats.find((chat) => same(chat.handoffProposalID, proposalID))
  if (started || !stepID) return started?.id ?? null
  const plans = [...chats.flatMap((chat) => chat.handoffPlan ?? []), ...projects.flatMap((project) => project.activePlans ?? [])]
  const ids = plans.flatMap((plan) => plan.steps).filter((step) => same(step.id, stepID)).map((step) => step.chatID)
  return chats.find((chat) => ids.includes(chat.id))?.id ?? null
}

/** Models a new chat can start with; older hosts publish only `models`. */
export function newChatModels(project: RemoteProject | undefined): RemoteModelOption[] {
  const models = project?.newChatModels ?? project?.models ?? []
  return models.filter((model) => typeof model.id === 'string' && model.id.length > 0)
}

export function agentTitle(model: Pick<RemoteModelOption, 'agent'>): string {
  if (model.agent === 'claude') return 'Claude'
  if (model.agent === 'antigravity') return 'Antigravity'
  if (model.agent === 'gemini') return 'Gemini'
  return 'Codex'
}

/** The project the Mac starts the coordinator in; undefined when it cannot start one. */
export function findCoordinatorHome(device: RemoteDevice): RemoteProject | undefined {
  return device.snapshot.projects.find((project) => project.canStartCoordinator === true)
}

const composerRoleIDs = new Set(['developer', 'operator'])

/** Roles offered in the web composer: Developer and Operator when available, otherwise the project's full list. */
export function newChatRoles(project: RemoteProject | undefined): { roles: RemoteRoleOption[]; defaultRole: string | null } {
  const allRoles = project?.settings?.roles ?? []
  const focused = allRoles.filter((role) => composerRoleIDs.has(role.id))
  const roles = focused.length > 0 ? focused : allRoles
  const preferred = project?.settings?.projectRole ?? null
  const defaultRole = preferred && roles.some((role) => role.id === preferred) ? preferred : roles[0]?.id ?? preferred
  return { roles, defaultRole: defaultRole ?? null }
}

/** Models an existing chat can switch to (same agent connection as the chat). */
export function chatModels(project: RemoteProject | undefined, chat: Pick<RemoteChat, 'agent' | 'settings'>): RemoteModelOption[] {
  const seen = new Set<string>()
  const all: RemoteModelOption[] = []
  for (const model of [...(project?.models ?? []), ...(project?.newChatModels ?? [])]) {
    if (typeof model.id !== 'string' || !model.id || seen.has(model.id)) continue
    seen.add(model.id)
    all.push(model)
  }
  const currentID = chat.settings?.options.model
  const current = currentID ? all.find((model) => model.id === currentID) : undefined
  const agent = chat.agent ?? current?.agent ?? null
  if (!agent) return all.filter((model) => !model.agent || model.agent === 'codex')
  return all.filter((model) => (model.agent ?? 'codex') === agent)
}

/** Roles offered when editing an existing chat; keeps the active role visible even if outside Developer/Operator. */
export function chatRoles(settings: RemoteChatSettings | null | undefined): { roles: RemoteRoleOption[]; activeRole: string | null } {
  const allRoles = settings?.roles ?? []
  const activeRole = settings?.options.role ?? settings?.projectRole ?? null
  const focused = allRoles.filter((role) => composerRoleIDs.has(role.id) || role.id === activeRole)
  const roles = focused.length > 0 ? focused : allRoles
  return { roles, activeRole }
}

/** Toggles one add-on ID while preserving the published add-on order. */
export function toggleAddOn(available: readonly RemoteAddOnOption[], current: readonly string[], id: string): string[] {
  const next = new Set(current)
  if (next.has(id)) next.delete(id)
  else next.add(id)
  const ordered = available.map((option) => option.id).filter((optionID) => next.has(optionID))
  const extras = current.filter((optionID) => next.has(optionID) && !ordered.includes(optionID))
  return [...ordered, ...extras]
}

/** True when two add-on lists contain the exact same set of IDs. */
export function sameAddOnSet(a: readonly string[], b: readonly string[]): boolean {
  const left = new Set(a)
  const right = new Set(b)
  if (left.size !== right.size) return false
  for (const id of left) if (!right.has(id)) return false
  return true
}

/** Elapsed seconds of the running turn, or null when idle or unknown. */
export function elapsedSeconds(chat: Pick<RemoteChat, 'running' | 'runningSince'>, now: number): number | null {
  if (!chat.running || !chat.runningSince) return null
  const start = Date.parse(chat.runningSince)
  if (!Number.isFinite(start)) return null
  const value = (now - start) / 1000
  if (!Number.isFinite(value) || value >= 1e9) return null
  return Math.max(0, Math.floor(value))
}

/** A web chat leaves the cloud this long after its last activity; the Mac itself keeps it. */
export const webRetentionDays = 15

export function expiryDate(lastActive: string | null | undefined): Date | null {
  if (!lastActive || isDirectMode()) return null
  const value = Date.parse(lastActive)
  return Number.isFinite(value) ? new Date(value + webRetentionDays * 86_400_000) : null
}
