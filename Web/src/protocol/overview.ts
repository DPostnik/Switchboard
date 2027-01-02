// The Overview page's data. The Mac decides where a chat stands (`RemoteChat.state`) and publishes everything else that
// waits for the user; this file only groups it, so both pages show the same list.
import { findProject, openAttentionItems } from './snapshot'
import type { RemoteAssistantBriefing, RemoteAssistantBriefingNeedsYouItem, RemoteAssistantStatus, RemoteAttentionItem, RemoteAutonomyEvent, RemoteAutoReadyItem, RemoteBacklogCard, RemoteBacklogItem, RemoteChat, RemoteChatState, RemoteDevice, RemoteHandoffPlan, RemoteOverview, RemoteOverviewAction, RemoteOverviewCard, RemoteProject, RemoteRecentDoneItem, RemoteWaitingItem } from './types'

/** Older than this, a project's data is out of date (`ProjectOverview.staleAfter`). */
export const staleAfter = 24 * 3_600_000

export type WaitingEntry =
  | { kind: 'card'; project: RemoteProject; card: RemoteOverviewCard }
  | { kind: 'item'; project: RemoteProject; item: RemoteWaitingItem }
  | { kind: 'chat'; project: RemoteProject | undefined; chat: RemoteChat; state: RemoteChatState }
  | { kind: 'important'; project: RemoteProject; item: RemoteAttentionItem }

/** Most urgent first, as `ChatState.Waiting`. */
const reasonOrder = ['approval', 'question', 'browser', 'failed', 'reply', 'important', 'pullRequest']

export function chatState(chat: RemoteChat): RemoteChatState {
  if (chat.state) return chat.state
  // shortcut: Macs before 2026-12-23 publish no state; delete when no Mac runs such a build.
  if (chat.approvals.length > 0 || (chat.handoffs ?? []).length > 0) return { section: 'waiting', reason: 'approval' }
  if ((chat.interactions ?? []).length > 0) return { section: 'waiting', reason: 'question' }
  return chat.running ? { section: 'progress', reason: 'running' } : { section: 'done' }
}

const time = (value: string | null | undefined): number => {
  const parsed = value ? Date.parse(value) : Number.NaN
  return Number.isFinite(parsed) ? parsed : 0
}

/** Chats of one section, without those of hidden projects or wakeup audit logs. */
function chatsIn(device: RemoteDevice, section: string): Array<{ chat: RemoteChat; state: RemoteChatState; project: RemoteProject | undefined }> {
  return device.snapshot.chats
    .filter((chat) => chat.wakeupAudit !== true)
    .map((chat) => ({ chat, state: chatState(chat), project: findProject(device, chat.project) }))
    .filter((entry) => entry.state.section === section && entry.project?.hidden !== true)
    .sort((a, b) => time(b.chat.updated) - time(a.chat.updated))
}

/** The cards that have not expired; the snapshot may be older than their expiry. */
export function activeCards(overview: RemoteOverview | null | undefined, now: number): RemoteOverviewCard[] {
  return (overview?.cards ?? []).filter((card) => !card.expiresAt || !(Date.parse(card.expiresAt) <= now))
}

/** Why a card's button cannot start now: the Mac's own reason, or a text the user cannot read here.
 *  `direct`: an action meant for the Mac can start after a confirmation; a `browser_assist` card still opens its page only there. */
export function actionBlocker(card: RemoteOverviewCard, action: RemoteOverviewAction, bodyVisible: boolean, direct = false): 'mac' | 'noScript' | 'unknown' | 'bodyOnMac' | 'bodyHidden' | null {
  if (action.blocker && !(action.blocker === 'mac' && direct && card.kind !== 'browser_assist')) return action.blocker === 'mac' || action.blocker === 'noScript' ? action.blocker : 'unknown'
  if (action.input && action.input.type !== 'text' && action.input.type !== 'choice') return 'unknown'
  if (action.usesBody === true && card.bodyOnMac === true) return 'bodyOnMac'
  // An action whose form starts from the body shows all of it there.
  if (action.usesBody === true && !(action.input?.prefillsBody === true) && !bodyVisible) return 'bodyHidden'
  return null
}

export function isStale(overview: RemoteOverview, now: number): boolean {
  return overview.generatedAt != null && now - Date.parse(overview.generatedAt) > staleAfter
}

/** Kinds that only inform. A cached snapshot or one of an older Mac marks them as waiting too. */
const operationalEventKinds = new Set(['digest', 'deliverables', 'queueBlocked', 'queueWaiting', 'dailyLimit', 'routineFailed', 'breakerOpened'])

/** The event waits for the user. A kind that this page does not know comes from a newer Mac, which marks only what waits. */
export const isOpenEvent = (event: RemoteAutonomyEvent): boolean => event.needsAttention && event.resolved !== true && !operationalEventKinds.has(event.kind)

/** A report about finished work. A trouble is none, also after it was resolved. */
export const isDoneEvent = (event: RemoteAutonomyEvent): boolean => !isOpenEvent(event) && (event.kind === 'digest' || event.kind === 'deliverables')

/** The project's waiting items without the autonomy events that are known not to wait. */
function waitingItems(project: RemoteProject): RemoteWaitingItem[] {
  const settled = new Set((project.autonomyEvents ?? []).filter((event) => !isOpenEvent(event)).map((event) => event.id))
  return (project.waiting ?? []).filter((item) => item.kind !== 'autonomyEvent' || !settled.has(item.id))
}

/** Everything that waits for the user outside hidden projects, in the order of the Mac's page. */
export function waitingEntries(device: RemoteDevice | undefined, now: number): WaitingEntry[] {
  if (!device) return []
  const projects = device.snapshot.projects.filter((project) => project.hidden !== true)
  const chats = chatsIn(device, 'waiting').filter((entry) => entry.state.ownCard !== true)
    .sort((a, b) => reasonOrder.indexOf(a.state.reason ?? '') - reasonOrder.indexOf(b.state.reason ?? ''))
  return [
    ...projects.flatMap((project) => activeCards(project.overview, now).map((card): WaitingEntry => ({ kind: 'card', project, card }))),
    ...projects.flatMap((project) => waitingItems(project).map((item): WaitingEntry => ({ kind: 'item', project, item }))),
    ...chats.map((entry): WaitingEntry => ({ kind: 'chat', ...entry })),
    ...openAttentionItems(device).map((entry): WaitingEntry => ({ kind: 'important', ...entry })),
  ]
}

export const autonomyEventLimit = 30

/** The latest autonomy events outside hidden projects, each once; `projectID` keeps those of one project. */
export function autonomyEvents(device: RemoteDevice, projectID?: string): Array<{ event: RemoteAutonomyEvent; project: RemoteProject }> {
  const seen = new Set<string>()
  return device.snapshot.projects
    .filter((project) => project.hidden !== true && (projectID === undefined || project.id === projectID))
    .flatMap((project) => (project.autonomyEvents ?? []).map((event) => ({ event, project })))
    .filter(({ event }) => !seen.has(event.id) && seen.add(event.id))
    .sort((a, b) => time(b.event.at) - time(a.event.at))
    .slice(0, autonomyEventLimit)
}

/** Rollout-safe auto-ready light items outside hidden projects; `projectID` filters to one project. */
export function autoReadyItems(device: RemoteDevice, projectID?: string): Array<{ item: RemoteAutoReadyItem; project: RemoteProject }> {
  const seen = new Set<string>()
  return device.snapshot.projects
    .filter((project) => project.hidden !== true && (projectID === undefined || project.id === projectID))
    .flatMap((project) => (project.autoReadyItems ?? []).map((item) => ({ item, project })))
    .filter(({ item }) => !seen.has(item.id) && seen.add(item.id))
    .sort((a, b) => time(b.item.at) - time(a.item.at))
}

/** The tiles of the page, in the Mac's order (`OverviewCategory`). The first five need the user; the last two only inform. */
export const overviewCategories = ['questions', 'decisions', 'attention', 'merge', 'notices', 'working', 'done'] as const
export type OverviewCategory = (typeof overviewCategories)[number]
export const needsUser = (category: OverviewCategory): boolean => category !== 'working' && category !== 'done'

export function entryCategory(entry: WaitingEntry): OverviewCategory {
  if (entry.kind === 'card') return 'questions'
  if (entry.kind === 'chat') return entry.state.reason === 'failed' ? 'attention' : 'questions'
  if (entry.kind === 'item') return entry.item.kind === 'browser' ? 'questions' : entry.item.kind === 'notice' ? 'notices' : 'attention'
  return 'attention'
}

/** Project-wide autonomy blocker or delivery-fallback notice (`AutonomyBacklogRunsView.Item.blocked` / `.notice`). */
export function isRunBannerCard(card: Pick<RemoteBacklogCard, 'id'>): boolean {
  return card.id.startsWith('run-blocked:') || card.id.startsWith('run-notice:')
}

/** A finished branch, a local merge or a stopped run: `hand_off_autonomous_tasks` gives these to an agent. */
export function isHandoffCard(card: Pick<RemoteBacklogCard, 'id'>): boolean {
  return ['run-ready:', 'run-unpushed:', 'run-stopped:'].some((prefix) => card.id.startsWith(prefix))
}

/** Backlog cards outside hidden projects; `projectID` keeps those of one project. */
export function backlogCards(device: RemoteDevice, projectID?: string): Array<{ card: RemoteBacklogCard; category: OverviewCategory; project: RemoteProject }> {
  return device.snapshot.projects
    .filter((project) => project.hidden !== true && (projectID === undefined || project.id === projectID))
    .flatMap((project) => (project.backlogCards ?? []).map((card) => ({
      card, project, category: overviewCategories.find((value) => value === card.category) ?? 'attention',
    })))
}

/** Whether the Mac supports a feature such as `backlog_cards_v1`. A partial update of the cloud renews only the first project's list. */
export function hasRemoteCapability(device: RemoteDevice, capability: string): boolean {
  const { remoteCapabilities, projects } = device.snapshot
  return [remoteCapabilities, projects[0]?.remoteCapabilities].some((list) => list?.includes(capability) === true)
}

/** @deprecated Superseded by `assistantBriefing` (`assistant_briefing_v1`); kept for one release cycle for cached Web clients. */
export function backlogItems(device: RemoteDevice, projectID?: string): Array<{ item: RemoteBacklogItem; project: RemoteProject }> {
  return device.snapshot.projects
    .filter((project) => project.hidden !== true && (projectID === undefined || project.id === projectID))
    .flatMap((project) => (project.backlogItems ?? []).map((item) => ({ item, project })))
}

/** The kinds of `AssistantNeedsYouKind`, in their order inside one priority. */
const needsYouKindOrder = new Map([
  ['installed_unpublished', 0], ['watchdog', 1], ['rollback', 2],
  ['quarantine', 0], ['batch_failure', 1], ['orphan_train', 2],
  ['needs_network', 0], ['yellow_branch_ready', 1],
  ['plan_gate', 0], ['needs_decision', 1],
  ['chat_approval', 0], ['settings_proposal', 1], ['browser_assist', 2], ['chat_question', 3],
  ['inbox_unstructured', 0], ['pr_alert', 1], ['project_card', 2],
])

/** The order of the Mac (`AssistantBriefingBuilder`). A kind that this page does not know comes last in its priority. */
function compareNeedsYou(a: RemoteAssistantBriefingNeedsYouItem, b: RemoteAssistantBriefingNeedsYouItem): number {
  const order = ({ kind }: RemoteAssistantBriefingNeedsYouItem) => needsYouKindOrder.get(kind) ?? needsYouKindOrder.size
  return a.priority - b.priority || order(a) - order(b) || time(b.updatedAt) - time(a.updatedAt) || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0)
}

const isSameID = (a: string | null | undefined, b: string): boolean => a?.toLowerCase() === b.toLowerCase()

/** The assistant's briefing, or that of one project; null when the Mac has none. `needsYouByProject` always names every project. */
export function assistantBriefing(device: RemoteDevice, projectID?: string): RemoteAssistantBriefing | null {
  const briefing = hasRemoteCapability(device, 'assistant_briefing_v1') ? device.snapshot.projects.find((project) => project.assistantBriefing)?.assistantBriefing : null
  if (!briefing) return null
  const trulyNeedsYou = [...briefing.trulyNeedsYou].sort(compareNeedsYou)
  if (projectID === undefined) return { ...briefing, trulyNeedsYou }
  const own = <Item extends { projectID?: string | null }>(items: Item[]) => items.filter((item) => isSameID(item.projectID, projectID))
  const needed = own(trulyNeedsYou)
  return {
    ...briefing, shipped: own(briefing.shipped), decisionsMade: own(briefing.decisionsMade), fixedInBackground: own(briefing.fixedInBackground),
    trulyNeedsYou: needed, shadowReviewItems: own(briefing.shadowReviewItems), needsYouCount: needed.length,
  }
}

export function assistantStatus(device: RemoteDevice): RemoteAssistantStatus | null {
  if (!hasRemoteCapability(device, 'assistant_briefing_v1')) return null
  return device.snapshot.projects.find((project) => project.assistantStatus)?.assistantStatus ?? null
}

/** The projects of everything that the page's tiles ask of the user, one entry for each matter. */
function neededOwners(device: RemoteDevice, now: number): Array<RemoteProject | undefined> {
  return [...waitingEntries(device, now).map((entry) => entry.project), ...backlogCards(device).filter(({ category }) => needsUser(category)).map(({ project }) => project)]
}

/** What waits for the user by the project's ID in the snapshot. `total` also has the matters of no project. */
export function needsYouByProject(device: RemoteDevice, now = Date.now()): { counts: Map<string, number>; total: number } {
  const counts = new Map<string, number>()
  const add = (id: string, count: number) => counts.set(id, (counts.get(id) ?? 0) + count)
  const briefing = assistantBriefing(device)
  if (briefing) {
    for (const [id, count] of Object.entries(briefing.needsYouByProject)) add(findProject(device, id)?.id ?? id, count)
    return { counts, total: briefing.needsYouCount }
  }
  const owners = neededOwners(device, now)
  for (const owner of owners) if (owner) add(owner.id, 1)
  return { counts, total: owners.length }
}

/** What the page asks of the user, in every project or in one. The app icon's badge keeps `waitingCount`, which the Mac counts the same way. */
export function needsYouCount(device: RemoteDevice | undefined, now = Date.now(), projectID?: string): number {
  if (!device) return 0
  const briefing = assistantBriefing(device, projectID)
  if (briefing) return briefing.needsYouCount
  const owners = neededOwners(device, now)
  return projectID === undefined ? owners.length : owners.filter((owner) => isSameID(owner?.id, projectID)).length
}

export function waitingCount(device: RemoteDevice | undefined, now = Date.now()): number {
  return waitingEntries(device, now).length
}

export function progressChats(device: RemoteDevice): Array<{ chat: RemoteChat; state: RemoteChatState; project: RemoteProject | undefined }> {
  return chatsIn(device, 'progress')
}

/** Finished routine chats stay in their project's routines block. */
export function doneChats(device: RemoteDevice): Array<{ chat: RemoteChat; state: RemoteChatState; project: RemoteProject | undefined }> {
  return chatsIn(device, 'done').filter((entry) => entry.state.routine !== true)
}

/** What the user settled lately outside hidden projects, each entry once, the newest first. */
export function recentDoneItems(device: RemoteDevice, projectID?: string): Array<{ item: RemoteRecentDoneItem; project: RemoteProject }> {
  const seen = new Set<string>()
  return device.snapshot.projects
    .filter((project) => project.hidden !== true && (projectID === undefined || project.id === projectID))
    .flatMap((project) => (project.recentDone ?? []).map((item) => ({ item, project })))
    .filter(({ item }) => !seen.has(item.id) && seen.add(item.id))
    .sort((a, b) => time(b.item.at) - time(a.item.at))
}

export const isActivePlan = (plan: RemoteHandoffPlan): boolean => !plan.finished && !plan.cancelled && !plan.closed

/** The plan has a place in the plan queue. A plan that already left it can still pause with a `queued…` reason. */
export const isQueuedPlan = (plan: RemoteHandoffPlan): boolean => Boolean(plan.queueState || plan.queuedAfterPlanTitle)

/** The plan waits for something the user may want to see or do now. */
export const planNeedsAttention = (plan: RemoteHandoffPlan): boolean =>
  Boolean(plan.countdown || plan.pausedReason) || isQueuedPlan(plan)
  || plan.steps.some((step) => step.status === 'staged' || step.status === 'uncertain' || (step.isDismissed === true && step.status === 'pending'))

export interface ActivePlanEntry {
  plan: RemoteHandoffPlan
  project: RemoteProject
  /** The chat whose commands reach the plan: a listed one where possible. */
  chat: RemoteChat
}

/** Unfinished plans outside hidden projects, each once. A project's copy has no prompts and countdown, so the copy of a listed chat completes it. */
export function activePlans(device: RemoteDevice, projectID?: string): ActivePlanEntry[] {
  const { chats, projects } = device.snapshot
  const holders = new Map<string, RemoteChat>()
  for (const chat of chats) {
    const plan = chat.handoffPlan
    if (!plan) continue
    const key = plan.id.toLowerCase(), staged = (chat.handoffs ?? []).some((proposal) => proposal.planID?.toLowerCase() === key)
    // The chat with the staged card shows it too; otherwise the plan belongs to its source chat.
    if (!holders.has(key) || staged || (chat.id === plan.sourceChatID && !(holders.get(key)!.handoffs ?? []).length)) holders.set(key, chat)
  }
  const entries = new Map<string, ActivePlanEntry>()
  const add = (published: RemoteHandoffPlan, project: RemoteProject | undefined) => {
    const key = published.id.toLowerCase(), holder = holders.get(key)
    const plan = holder?.handoffPlan ? { ...published, ...holder.handoffPlan } : published
    if (!project || entries.has(key) || !isActivePlan(plan)) return
    const chat = holder ?? chats.find((value) => value.id === plan.sourceChatID)
      ?? { id: plan.sourceChatID, project: project.id, title: '', running: false, messages: [], approvals: [] }
    entries.set(key, { plan, project, chat })
  }
  for (const project of projects) for (const plan of project.activePlans ?? []) add(plan, project)
  for (const chat of holders.values()) {
    const plan = chat.handoffPlan!
    const step = plan.steps.find((value) => !['completed', 'skipped', 'cancelled'].includes(value.status))
    add(plan, findProject(device, plan.projectID) ?? findProject(device, step?.targetProjectID) ?? findProject(device, chat.project))
  }
  return [...entries.values()].filter(({ project }) => project.hidden !== true && (projectID === undefined || project.id === projectID))
}

/** Only `https` links open from the page. */
export function safeLink(value: string | null | undefined): URL | null {
  if (!value) return null
  try {
    const url = new URL(value)
    return url.protocol === 'https:' && url.hostname ? url : null
  } catch {
    return null
  }
}
