// Live packets of the chat on screen, mirroring RemoteLiveReply.swift: text the Mac streams past the database, and the
// agent's current action. Packets are not stored and may be lost, repeated or reordered, so each one carries its place in
// the text (`at`, in UTF-16 units) and its `run`; a newer run repeats a message from the start or begins the next one.
import { isUUID } from './commands'
import type { TranscriptMessage } from './messages'
import type { RemoteApprovalDetail, RemoteArchiveChat, RemoteArchiveChatDetail, RemoteArchiveList, RemoteBackgroundTask, RemoteBacklogCardEntry, RemoteBacklogCardsPage, RemoteBacklogDetail, RemoteChat, RemoteChatHistoryPage, RemoteCodingWorker, RemoteCompactionMarker, RemoteInteractionDetail, RemoteMessage, RemoteOverviewCardBody, RemoteProjectChatsPage, RemoteQueuedMessage, RemoteQueuedMessageDetail, RemoteQueueList, RemoteRoutineDetail, RemoteRoutineRun, RemoteSidebarChat, RemoteSkillItem, RemoteSkillsList, RemoteSubagent, RemoteTurnActionStep, RemoteTurnDetail, RemoteTurnDetailSection, RemoteTurnSummary, RemoteWorkDetail, RemoteWorkDetailTarget, WebMessage } from './types'

interface LivePart {
  at: number
  text: string
  /** The message ends with this part; its text is the Mac's final text. */
  done: boolean
}

export interface LiveTextPacket extends LivePart {
  kind: 'text'
  device: string
  chat: string
  message: string
  run: number
}

export interface LiveActivity {
  /** Empty when the chat does not run. */
  turn: string
  text: string
  tool: string
  /** ISO 8601 timestamp of the running turn's last observed event; absent on older hosts. */
  at?: string | null
  /** ISO 8601 timestamp when the turn became stalled; absent or empty when not stalled. */
  stalledSince?: string | null
  /** The Mac accepts `commands.retryStuckTurn` for this turn; absent on older hosts. */
  canRetryStuckTurn?: boolean
}

export interface LiveWork {
  subagents: RemoteSubagent[]
  backgroundTasks: RemoteBackgroundTask[]
  /** Absent when there are none. */
  codingWorkers?: RemoteCodingWorker[]
}

export interface LiveWorkPacket extends LiveWork {
  kind: 'work'
  device: string
  chat: string
}

export interface LiveWorkDetailPacket {
  kind: 'work_detail'
  device: string
  chat: string
  phone: string
  req: string
  target: RemoteWorkDetailTarget
  id: string
  detail: RemoteWorkDetail
}

export interface LiveQueueDetailPacket {
  kind: 'queue_detail'
  device: string
  chat: string
  phone: string
  req: string
  id: string
  detail: RemoteQueuedMessageDetail
}

interface LiveChatDetail<Kind extends string, Detail> {
  kind: Kind
  device: string
  chat: string
  phone: string
  req: string
  detail: Detail
}
export type LiveApprovalDetailPacket = LiveChatDetail<'approval_detail', RemoteApprovalDetail>
export type LiveInteractionDetailPacket = LiveChatDetail<'interaction_detail', RemoteInteractionDetail>
export type LiveQueueListPacket = LiveChatDetail<'queue_list', RemoteQueueList>

export interface LiveSkillsPacket {
  kind: 'skills_list'
  device: string
  project: string
  phone: string
  req: string
  detail: RemoteSkillsList
}

export interface LiveArchiveListPacket {
  kind: 'archive_list'
  device: string
  /** The requested project; empty for all projects. */
  project: string
  phone: string
  req: string
  detail: RemoteArchiveList
}

export interface LiveArchiveChatPacket {
  kind: 'archive_chat'
  device: string
  chat: string
  phone: string
  req: string
  detail: RemoteArchiveChatDetail
}

export interface LiveProjectChatsPacket {
  kind: 'project_chats'
  device: string
  project: string
  phone: string
  req: string
  detail: RemoteProjectChatsPage
}

export interface LiveBacklogCardsPacket {
  kind: 'backlog_cards'
  device: string
  /** The requested project; empty for all projects. */
  project: string
  phone: string
  req: string
  detail: RemoteBacklogCardsPage
}

export interface LiveBacklogDetailPacket {
  kind: 'backlog_detail'
  device: string
  project: string
  phone: string
  req: string
  detail: RemoteBacklogDetail
}

export interface LiveOverviewCardBodyPacket {
  kind: 'overview_card_body'
  device: string
  project: string
  phone: string
  req: string
  detail: RemoteOverviewCardBody
}

export interface LiveRoutineDetailPacket {
  kind: 'routine_detail'
  device: string
  project: string
  phone: string
  req: string
  detail: RemoteRoutineDetail
}

export interface LiveChatHistoryPacket {
  kind: 'chat_history'
  device: string
  chat: string
  phone: string
  req: string
  detail: RemoteChatHistoryPage
}

export interface LiveTurnDetailPacket {
  kind: 'turn_detail'
  device: string
  chat: string
  phone: string
  req: string
  turn: string
  section: RemoteTurnDetailSection
  step?: string
  detail: RemoteTurnDetail
}

export type HostStopReason = 'sleep' | 'shutdown' | 'disabled' | 'restarting'

/** The last packet of a Mac that is about to become unreachable. */
export interface LiveHostStatusPacket {
  kind: 'host_status'
  device: string
  reason: HostStopReason
  at: string
}

/** How busy a Mac is right now. */
export interface LiveHostLoad {
  /** Absent in the first sample after a tab joins. */
  cpuPercent?: number | null
  memoryUsedBytes: number
  memoryTotalBytes: number
  /** Builds, test runs and probes across the Mac. */
  heavyJobs: number
  buildRunning: boolean
  /** What waits in the verification queues of all projects. */
  queueCount: number
  at: string
}

export interface LiveHostLoadPacket {
  kind: 'host_load'
  device: string
  load: LiveHostLoad
}

export type LivePacket =
  | LiveTextPacket
  | (LiveActivity & { kind: 'activity'; device: string; chat: string })
  | LiveWorkPacket
  | LiveWorkDetailPacket
  | LiveQueueDetailPacket
  | LiveApprovalDetailPacket
  | LiveInteractionDetailPacket
  | LiveQueueListPacket
  | LiveSkillsPacket
  | LiveArchiveListPacket
  | LiveArchiveChatPacket
  | LiveProjectChatsPacket
  | LiveBacklogCardsPacket
  | LiveBacklogDetailPacket
  | LiveOverviewCardBodyPacket
  | LiveRoutineDetailPacket
  | LiveChatHistoryPacket
  | LiveTurnDetailPacket
  | LiveHostStatusPacket
  | LiveHostLoadPacket

export interface LiveText {
  message: string
  run: number
  text: string
  done: boolean
  /** ISO 8601 timestamp recorded when the first packet of this run arrived. */
  startedAt?: string
  /** Parts that arrived before the text in front of them. */
  early: readonly LivePart[]
}

export interface LiveChat {
  /** Messages the database may not hold yet, oldest run first. */
  texts: readonly LiveText[]
  activity: LiveActivity | null
  work?: LiveWork | null
}

export const emptyLive: LiveChat = { texts: [], activity: null }

const maxTexts = 8
const maxEarly = 64
const maxLiveJSONBytes = 48_000

function parseSkills(payload: Record<string, unknown>): LiveSkillsPacket | null {
  const { device, project, phone, req, data } = payload
  if (typeof device !== 'string' || !isUUID(device) || typeof project !== 'string' || !isUUID(project)) return null
  if (typeof phone !== 'string' || !isUUID(phone) || typeof req !== 'string' || !req || req.length > 64) return null
  if (typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
  try {
    const list = JSON.parse(data) as { skills?: unknown; truncated?: unknown } | null
    if (!Array.isArray(list?.skills)) return null
    const skills = (list.skills as (Partial<RemoteSkillItem> | null)[]).flatMap((item) =>
      typeof item?.name === 'string' && item.name && typeof item.invocation === 'string' && item.invocation
        ? [{
            name: item.name,
            invocation: item.invocation,
            description: typeof item.description === 'string' ? item.description : '',
            origin: typeof item.origin === 'string' ? item.origin : '',
          }]
        : [])
    return {
      kind: 'skills_list', device: device.toLowerCase(), project, phone: phone.toLowerCase(), req,
      detail: { skills, ...(list.truncated === true ? { truncated: true } : {}) },
    }
  } catch {
    return null
  }
}

function parseArchiveRow(value: unknown): RemoteArchiveChat | null {
  const row = value as Partial<RemoteArchiveChat> | null
  if (typeof row?.id !== 'string' || !row.id || typeof row.project !== 'string') return null
  return {
    id: row.id, project: row.project,
    title: typeof row.title === 'string' ? row.title : '',
    updated: typeof row.updated === 'string' ? row.updated : '',
    ...(typeof row.agent === 'string' ? { agent: row.agent } : {}),
    ...(typeof row.snippet === 'string' && row.snippet ? { snippet: row.snippet } : {}),
    canSend: row.canSend === true, canDelete: row.canDelete === true,
  }
}

const isCount = (value: unknown): value is number => Number.isSafeInteger(value) && (value as number) >= 0

function parseArchive(kind: 'archive_list' | 'archive_chat', payload: Record<string, unknown>): LiveArchiveListPacket | LiveArchiveChatPacket | null {
  const { device, project, chat, phone, req, data } = payload
  if (typeof device !== 'string' || !isUUID(device) || typeof phone !== 'string' || !isUUID(phone)) return null
  if (typeof req !== 'string' || !req || req.length > 64) return null
  if (typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
  const target = { device: device.toLowerCase(), phone: phone.toLowerCase(), req }
  try {
    const value = JSON.parse(data) as Record<string, unknown> | null
    if (!value || typeof value !== 'object') return null
    if (kind === 'archive_list') {
      const { chats, offset, total, nextOffset } = value
      if (!Array.isArray(chats) || !isCount(offset) || !isCount(total)) return null
      return {
        kind, ...target, project: typeof project === 'string' ? project : '',
        // A next page at or before this one would load the same chats for ever.
        detail: { chats: chats.flatMap((row) => parseArchiveRow(row) ?? []), offset, total, ...(isCount(nextOffset) && nextOffset > offset ? { nextOffset } : {}) },
      }
    }
    if (typeof chat !== 'string' || !chat || !Array.isArray(value.messages)) return null
    const header = parseArchiveRow(value.chat)
    const messages = (value.messages as (RemoteMessage | null)[]).filter((message): message is RemoteMessage =>
      typeof message?.id === 'string' && typeof message.role === 'string' && typeof message.text === 'string')
    return {
      kind, ...target, chat,
      detail: {
        ...(header ? { chat: header } : {}), messages,
        ...(typeof value.before === 'string' && value.before ? { before: value.before } : {}),
        ...(value.notFound === true ? { notFound: true } : {}),
        ...(value.unavailable === true ? { unavailable: true } : {}),
      },
    }
  } catch {
    return null
  }
}

function parseBacklogCard(value: unknown): RemoteBacklogCardEntry | null {
  const row = value as Partial<RemoteBacklogCardEntry> | null
  // An action names the ID, the project and the digest.
  if (![row?.id, row?.project, row?.title, row?.source, row?.digest].every((field) => typeof field === 'string' && field !== '')) return null
  const { id, project, title, source, digest, actions, pendingInbox, needsAnswer, groomingFailed } = row as RemoteBacklogCardEntry
  const texts = (['summary', 'section', 'file', 'status', 'effort', 'zone', 'added', 'phase', 'provenance'] as const)
    .flatMap((key) => (typeof row![key] === 'string' && row![key] ? [[key, row![key]]] : []))
  return {
    id, project, title, source, digest, ...Object.fromEntries(texts),
    ...(pendingInbox === true ? { pendingInbox } : {}), ...(needsAnswer === true ? { needsAnswer } : {}), ...(groomingFailed === true ? { groomingFailed } : {}),
    actions: Array.isArray(actions) ? actions.filter((action) => typeof action === 'string') : [],
  }
}

function parseBacklogCards(payload: Record<string, unknown>): LiveBacklogCardsPacket | null {
  const { device, project, phone, req, data } = payload
  if (typeof device !== 'string' || !isUUID(device) || typeof phone !== 'string' || !isUUID(phone)) return null
  if (typeof req !== 'string' || !req || req.length > 64) return null
  if (typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
  try {
    const { cards, offset, total, nextOffset } = (JSON.parse(data) as Record<string, unknown> | null) ?? {}
    if (!Array.isArray(cards) || !isCount(offset) || !isCount(total)) return null
    return {
      kind: 'backlog_cards', device: device.toLowerCase(), project: typeof project === 'string' ? project : '', phone: phone.toLowerCase(), req,
      // A next page at or before this one would show the same cards for ever.
      detail: { cards: cards.flatMap((row) => parseBacklogCard(row) ?? []), offset, total, ...(isCount(nextOffset) && nextOffset > offset ? { nextOffset } : {}) },
    }
  } catch {
    return null
  }
}

function parseProjectChats(payload: Record<string, unknown>): LiveProjectChatsPacket | null {
  const { device, project, phone, req, data } = payload
  if (typeof device !== 'string' || !isUUID(device) || typeof project !== 'string' || !isUUID(project)) return null
  if (typeof phone !== 'string' || !isUUID(phone) || typeof req !== 'string' || !req || req.length > 64) return null
  if (typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
  try {
    const { chats, offset, total, nextOffset } = (JSON.parse(data) as Record<string, unknown> | null) ?? {}
    if (!Array.isArray(chats) || !isCount(offset) || !isCount(total)) return null
    const rows = (chats as (Partial<RemoteSidebarChat> | null)[]).filter((row): row is RemoteSidebarChat =>
      typeof row?.id === 'string' && row.id !== '' && typeof row.project === 'string' && typeof row.title === 'string'
      && typeof row.updated === 'string' && typeof row.running === 'boolean' && (row.state == null || typeof row.state.section === 'string'))
    return {
      kind: 'project_chats', device: device.toLowerCase(), project, phone: phone.toLowerCase(), req,
      // A next page at or before this one would load the same chats for ever.
      detail: { chats: rows, offset, total, ...(isCount(nextOffset) && nextOffset > offset ? { nextOffset } : {}) },
    }
  } catch {
    return null
  }
}

function parseOverviewDetail(kind: 'backlog_detail' | 'overview_card_body', payload: Record<string, unknown>): LiveBacklogDetailPacket | LiveOverviewCardBodyPacket | null {
  const { device, project, phone, req, data } = payload
  if (typeof device !== 'string' || !isUUID(device) || typeof project !== 'string' || !isUUID(project)) return null
  if (typeof phone !== 'string' || !isUUID(phone) || typeof req !== 'string' || !req || req.length > 64) return null
  if (typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
  const target = { device: device.toLowerCase(), project, phone: phone.toLowerCase(), req }
  try {
    const value = JSON.parse(data) as Record<string, unknown> | null
    if (!value || typeof value !== 'object' || typeof value.project !== 'string') return null
    const text = (key: string) => (typeof value[key] === 'string' && value[key] ? { [key]: value[key] } : {})
    const files = (key: string) => {
      const list = Array.isArray(value[key]) ? value[key].filter((file): file is string => typeof file === 'string' && file !== '') : []
      return list.length ? { [key]: list } : {}
    }
    const truncated = value.truncated === true ? { truncated: true } : {}
    if (kind === 'backlog_detail') {
      if (typeof value.item !== 'string') return null
      return {
        kind, ...target,
        detail: { project: value.project, item: value.item, ...text('summary'), ...text('sourceText'), ...text('section'), ...text('file'), ...files('predictedFiles'), ...files('protectedFiles'), ...truncated },
      }
    }
    if (typeof value.card !== 'string' || typeof value.digest !== 'string') return null
    return { kind, ...target, detail: { project: value.project, card: value.card, digest: value.digest, ...text('body'), ...truncated } }
  } catch {
    return null
  }
}

type Fields = Record<string, unknown>
const isText = (value: unknown): value is string => typeof value === 'string' && value !== ''
const isInteger = (value: unknown): value is number => Number.isSafeInteger(value)
const isTrue = (value: unknown): value is true => value === true
const texts = (value: unknown): value is string[] => Array.isArray(value) && value.length > 0 && value.every(isText)
const rows = (value: unknown): Fields[] => (Array.isArray(value) ? value.filter((row): row is Fields => row !== null && typeof row === 'object') : [])

/** The fields of `source` that pass their check; the others are left out. */
function pick<Checks extends Record<string, (value: unknown) => boolean>>(source: Fields, checks: Checks) {
  return Object.fromEntries(Object.entries(checks).flatMap(([key, check]) => (check(source[key]) ? [[key, source[key]]] : []))) as {
    [Key in keyof Checks]?: Checks[Key] extends (value: unknown) => value is infer Value ? Value : never
  }
}

function parseRoutineDetail({ device, project, phone, req, data }: Fields): LiveRoutineDetailPacket | null {
  if (typeof device !== 'string' || !isUUID(device) || typeof project !== 'string' || !isUUID(project)) return null
  if (typeof phone !== 'string' || !isUUID(phone) || !isText(req) || req.length > 64) return null
  if (typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
  try {
    const value = JSON.parse(data) as Fields | null
    if (!value || typeof value !== 'object' || typeof value.project !== 'string' || typeof value.job !== 'string' || !Array.isArray(value.runs)) return null
    const runs = rows(value.runs).flatMap((row): RemoteRoutineRun[] => (isText(row.id) && isText(row.status) && isText(row.started)
      ? [{
          id: row.id, status: row.status, started: row.started,
          ...pick(row, {
            finished: isText, skippedCount: isCount, skippedSince: isText, chat: isText, canRestoreChat: isTrue, output: isText, outputTruncated: isTrue, coalescedOccurrences: isCount,
          }),
        }] : []))
    return {
      kind: 'routine_detail', device: device.toLowerCase(), project, phone: phone.toLowerCase(), req,
      detail: {
        project: value.project, job: value.job, runs, totalRuns: isCount(value.totalRuns) ? value.totalRuns : runs.length,
        ...pick(value, {
          notFound: isTrue, engine: isText, engineTitle: isText, model: isText, effort: isText, roleID: isText, roleTitle: isText, roleAudit: isTrue,
          prompt: isText, promptTruncated: isTrue, hasPrecondition: isTrue, preconditionCommand: isText, browserSessionImport: isText,
          keepsChatsFromAutoArchive: isTrue, allowsRemoteConnectors: isTrue, hasMoreRuns: isTrue,
        }),
      },
    }
  } catch {
    return null
  }
}

const outcomeChecks = { status: isText, exitCode: isInteger, failed: isTrue, seconds: isCount, locations: texts }

function parseHistory(kind: 'chat_history' | 'turn_detail', payload: Fields): LiveChatHistoryPacket | LiveTurnDetailPacket | null {
  const { device, chat, phone, req, turn, section, step, data } = payload
  if (typeof device !== 'string' || !isUUID(device) || typeof phone !== 'string' || !isUUID(phone)) return null
  if (!isText(chat) || chat.length > 200 || !isText(req) || req.length > 64) return null
  if (typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
  const target = { device: device.toLowerCase(), chat, phone: phone.toLowerCase(), req }
  try {
    const value = JSON.parse(data) as Fields | null
    if (!value || typeof value !== 'object' || Array.isArray(value)) return null
    const failure = pick(value, { notFound: isTrue, unavailable: isTrue })
    if (kind === 'chat_history') {
      if (!Array.isArray(value.messages) || !isCount(value.total)) return null
      const messages = rows(value.messages).flatMap((row): RemoteMessage[] => (isText(row.id) && isText(row.role) && typeof row.text === 'string'
        ? [{ id: row.id, role: row.role, text: row.text, ...pick(row, { truncated: isTrue, at: isText, duration: isCount }), ...(isText(row.origin) ? { origin: row.origin as RemoteMessage['origin'] } : {}) }] : []))
      const turnSummaries = rows(value.turnSummaries).flatMap((row): RemoteTurnSummary[] => (isText(row.id)
        ? [{ id: row.id, ...pick(row, { after: isTrue, actions: isCount, thinking: isTrue, thinkingSeconds: isCount, planDone: isCount, planTotal: isCount }) }] : []))
      const compactions = rows(value.compactions).flatMap((row): RemoteCompactionMarker[] => (isText(row.id)
        ? [{ id: row.id, ...pick(row, { afterMessageID: isText, before: isCount, after: isCount, trigger: isText, inProgress: isTrue }) }] : []))
      return {
        kind, ...target,
        detail: {
          messages, total: value.total, ...pick(value, { before: isText }), ...failure,
          ...(turnSummaries.length ? { turnSummaries } : {}), ...(compactions.length ? { compactions } : {}),
        },
      }
    }
    if (!isText(turn) || turn.length > 500 || (section !== 'thinking' && section !== 'actions' && section !== 'step' && section !== 'plan')) return null
    if (section === 'step' && !isText(step)) return null
    const offset = isCount(value.offset) ? value.offset : 0
    const steps = rows(value.steps).flatMap((row): RemoteTurnActionStep[] => (isText(row.id) && typeof row.title === 'string'
      ? [{ id: row.id, title: row.title, ...pick(row, { command: isText, badge: isText, ...outcomeChecks, hasDetail: isTrue }) }] : []))
    const plan = value.plan as Fields | null | undefined
    const planSteps = rows(plan?.steps).flatMap((row) => (typeof row.title === 'string' && typeof row.status === 'string' ? [{ title: row.title, status: row.status }] : []))
    return {
      kind, ...target, turn, section, ...(isText(step) ? { step } : {}),
      detail: {
        ...pick(value, {
          text: (text): text is string => typeof text === 'string', offset: isCount, totalChars: isCount, thinkingSeconds: isCount, totalSteps: isCount,
          title: isText, command: isText, inputSummary: isText, ...outcomeChecks, capped: isTrue, archived: isTrue,
          // A next page at or before this one would load the same part for ever.
          nextOffset: (next): next is number => isCount(next) && next > offset,
        }),
        ...failure,
        ...(Array.isArray(value.steps) ? { steps } : {}),
        ...(planSteps.length ? { plan: { ...pick(plan!, { turnID: isText, explanation: isText }), steps: planSteps } } : {}),
      },
    }
  } catch {
    return null
  }
}

function parseChatDetail(kind: 'approval_detail' | 'interaction_detail' | 'queue_list', payload: Fields): LiveApprovalDetailPacket | LiveInteractionDetailPacket | LiveQueueListPacket | null {
  const { device, chat, phone, req, data } = payload
  if (typeof device !== 'string' || !isUUID(device) || typeof phone !== 'string' || !isUUID(phone)) return null
  if (!isText(chat) || !isText(req) || req.length > 64) return null
  if (typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
  const target = { device: device.toLowerCase(), chat, phone: phone.toLowerCase(), req }
  try {
    const value = JSON.parse(data) as Fields | null
    if (!value || typeof value !== 'object' || value.chat !== chat || !isCount(value.offset)) return null
    const { offset } = value
    // A next page at or before this one would load the same part for ever.
    const next = pick(value, { nextOffset: (next): next is number => isCount(next) && next > offset })
    // Without the bad offset the page would pass for the last one.
    if (value.nextOffset != null && next.nextOffset === undefined) return null
    if (kind === 'queue_list') {
      if (!Array.isArray(value.items) || !isCount(value.total)) return null
      const items = rows(value.items).flatMap((row): RemoteQueuedMessage[] => (isText(row.id) && typeof row.text === 'string'
        ? [{ id: row.id, text: row.text, ...pick(row, { truncated: isTrue, command: isText, claimed: isTrue }), ...(isText(row.origin) ? { origin: row.origin as RemoteQueuedMessage['origin'] } : {}) }] : []))
      return { kind, ...target, detail: { chat, offset, items, total: value.total, ...next } }
    }
    if (!isCount(value.totalChars)) return null
    const page = { chat, offset, totalChars: value.totalChars, ...next, ...pick(value, { digest: isText, notFound: isTrue }) }
    if (kind === 'approval_detail') {
      if (!isText(value.approval) || typeof value.text !== 'string') return null
      return { kind, ...target, detail: { ...page, approval: value.approval, text: value.text } }
    }
    if (!isText(value.interaction) || typeof value.chunk !== 'string') return null
    return { kind, ...target, detail: { ...page, interaction: value.interaction, chunk: value.chunk } }
  } catch {
    return null
  }
}

const hostStopReasons = new Set<unknown>(['sleep', 'shutdown', 'disabled', 'restarting'] satisfies HostStopReason[])

function parseHostStatus({ device, reason, at }: Fields): LiveHostStatusPacket | null {
  if (typeof device !== 'string' || !isUUID(device) || !hostStopReasons.has(reason)) return null
  return { kind: 'host_status', device: device.toLowerCase(), reason: reason as HostStopReason, at: typeof at === 'string' ? at : '' }
}

const isAmount = (value: unknown): value is number => typeof value === 'number' && Number.isFinite(value) && value >= 0

function parseHostLoad({ device, data }: Fields): LiveHostLoadPacket | null {
  if (typeof device !== 'string' || !isUUID(device) || typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
  try {
    const value = JSON.parse(data) as Fields | null
    if (!value || typeof value !== 'object') return null
    const { cpuPercent, memoryUsedBytes, memoryTotalBytes, heavyJobs, buildRunning, queueCount, at } = value
    if (!isAmount(memoryUsedBytes) || !isAmount(memoryTotalBytes) || memoryTotalBytes === 0 || !isAmount(heavyJobs) || !isAmount(queueCount)) return null
    if (typeof buildRunning !== 'boolean' || typeof at !== 'string') return null
    if (cpuPercent != null && !(isAmount(cpuPercent) && cpuPercent <= 100)) return null
    return {
      kind: 'host_load', device: device.toLowerCase(),
      load: { ...(cpuPercent != null ? { cpuPercent } : {}), memoryUsedBytes, memoryTotalBytes, heavyJobs, buildRunning, queueCount, at },
    }
  } catch {
    return null
  }
}

/** Parses a `live` broadcast of the Mac; malformed or unknown payloads return null. */
export function parseLivePacket(payload: unknown): LivePacket | null {
  if (!payload || typeof payload !== 'object') return null
  const fields = payload as Record<string, unknown>
  // These do not belong to a chat on the list.
  if (fields.kind === 'host_status') return parseHostStatus(fields)
  if (fields.kind === 'host_load') return parseHostLoad(fields)
  if (fields.kind === 'skills_list') return parseSkills(fields)
  if (fields.kind === 'project_chats') return parseProjectChats(fields)
  if (fields.kind === 'archive_list' || fields.kind === 'archive_chat') return parseArchive(fields.kind, fields)
  if (fields.kind === 'backlog_cards') return parseBacklogCards(fields)
  if (fields.kind === 'backlog_detail' || fields.kind === 'overview_card_body') return parseOverviewDetail(fields.kind, fields)
  if (fields.kind === 'routine_detail') return parseRoutineDetail(fields)
  if (fields.kind === 'chat_history' || fields.kind === 'turn_detail') return parseHistory(fields.kind, fields)
  if (fields.kind === 'approval_detail' || fields.kind === 'interaction_detail' || fields.kind === 'queue_list') return parseChatDetail(fields.kind, fields)
  const { device, chat, kind, text, message, run, at, done, turn, tool, data, phone, req, target, id } = payload as Record<string, unknown>
  if (typeof device !== 'string' || !isUUID(device) || typeof chat !== 'string' || !chat) return null
  const targetChat = { device: device.toLowerCase(), chat }
  if (kind === 'work') {
    if (typeof data !== 'string' || data.length > maxLiveJSONBytes) return null
    if (data === '') return { kind, ...targetChat, subagents: [], backgroundTasks: [] }
    try {
      const parsed = JSON.parse(data) as { subagents?: unknown; backgroundTasks?: unknown; codingWorkers?: unknown }
      if (!parsed || typeof parsed !== 'object') return null
      const subagents = Array.isArray(parsed.subagents) ? parsed.subagents as RemoteSubagent[] : []
      const backgroundTasks = Array.isArray(parsed.backgroundTasks) ? parsed.backgroundTasks as RemoteBackgroundTask[] : []
      const codingWorkers = Array.isArray(parsed.codingWorkers) ? parsed.codingWorkers as RemoteCodingWorker[] : []
      return { kind, ...targetChat, subagents, backgroundTasks, ...(codingWorkers.length ? { codingWorkers } : {}) }
    } catch {
      return null
    }
  }
  if (kind === 'work_detail' || kind === 'queue_detail') {
    if (typeof phone !== 'string' || !isUUID(phone) || typeof req !== 'string' || !req || req.length > 64) return null
    if (typeof id !== 'string' || !id || id.length > 200) return null
    if (typeof data !== 'string' || !data || data.length > maxLiveJSONBytes) return null
    try {
      const detail = JSON.parse(data) as RemoteWorkDetail & RemoteQueuedMessageDetail
      if (!detail || typeof detail !== 'object') return null
      const reply = { ...targetChat, phone: phone.toLowerCase(), req, id, detail }
      if (kind === 'queue_detail') return { kind, ...reply }
      return target === 'subagent' || target === 'task' || target === 'coding_worker' ? { kind, ...reply, target } : null
    } catch {
      return null
    }
  }
  if (typeof text !== 'string') return null
  if (kind === 'activity') {
    const { stalledSince, canRetryStuckTurn } = payload as Record<string, unknown>
    return {
      kind, ...targetChat, text,
      turn: typeof turn === 'string' ? turn : '',
      tool: typeof tool === 'string' ? tool : '',
      ...(typeof at === 'string' && at ? { at } : {}),
      ...(typeof stalledSince === 'string' ? { stalledSince: stalledSince || null } : {}),
      ...(typeof canRetryStuckTurn === 'string' ? { canRetryStuckTurn: canRetryStuckTurn === '1' } : {}),
    }
  }
  const place = Number(at)
  const number = Number(run)
  if (kind !== 'text' || typeof message !== 'string' || !message || at === '' || !Number.isSafeInteger(place) || place < 0 || !Number.isSafeInteger(number)) return null
  return { kind, ...targetChat, message, run: number, at: place, text, done: done === '1' }
}

/** Adds one packet. A text with `early` parts afterwards misses something before them. */
export function applyLiveText(live: LiveChat, packet: LiveTextPacket): LiveChat {
  const known = live.texts.find((value) => value.message === packet.message)
  if (known && packet.run < known.run) return live
  const current = known?.run === packet.run
    ? known
    : { message: packet.message, run: packet.run, text: '', done: false, startedAt: new Date().toISOString(), early: [] }
  let { text, done } = current
  let early = [...current.early, { at: packet.at, text: packet.text, done: packet.done }]
  for (let next = early.find((part) => part.at <= text.length); next; next = early.find((part) => part.at <= text.length)) {
    const part = next
    early = early.filter((value) => value !== part)
    const end = part.at + part.text.length
    if (end > text.length) text = text.slice(0, part.at) + part.text
    if (part.done && end === text.length) done = true
  }
  const texts = [...live.texts.filter((value) => value !== known), { ...current, text, done, early: early.slice(-maxEarly) }]
  return { ...live, texts: texts.sort((a, b) => a.run - b.run).slice(-maxTexts) }
}

/** True when a text waits for a lost part. */
export function hasLiveGap(live: LiveChat | undefined): boolean {
  return live?.texts.some((value) => value.early.length > 0) ?? false
}

/** The transcript with the live texts: a message the database lacks goes last; a finished live text is the final one. */
export function mergeLive(messages: TranscriptMessage[], live: LiveChat | undefined, running: boolean): TranscriptMessage[] {
  if (!live?.texts.length) return messages
  const result = [...messages]
  live.texts.forEach((value, order) => {
    const index = result.findIndex((message) => message.id === value.message)
    const row = result[index]
    if (!row) {
      if (value.text) {
        result.push({
          id: value.message,
          role: 'assistant',
          text: value.text,
          truncated: false,
          full: false,
          ...(value.startedAt ? { at: value.startedAt } : {}),
        })
      }
      return
    }
    // Without its last packet a text is only trusted while it can still grow and continues what the database has.
    const grows = running && order === live.texts.length - 1 && value.text.length > row.text.length && (!row.full || value.text.startsWith(row.text))
    if (value.done || grows) result[index] = { ...row, text: value.text, truncated: false, ...(row.at || !value.startedAt ? {} : { at: value.startedAt }) }
  })
  return result
}

/** Forgets live texts once `rows`, read from the database, replace them. */
export function settleLive(live: LiveChat, rows: readonly WebMessage[], running: boolean): LiveChat {
  const stored = new Map(rows.map((row) => [row.id, row]))
  const texts = running
    ? live.texts.filter((value, order) => {
      const row = stored.get(value.message)
      if (!row) return true
      return value.done ? row.text !== value.text && row.truncated !== true : order === live.texts.length - 1
    })
    : live.texts.filter((value) => !stored.has(value.message))
  return texts.length === live.texts.length ? live : { ...live, texts }
}

/** Forgets every live text: its turn is over, so the database has all that was kept. */
export function clearLiveTexts(live: LiveChat): LiveChat {
  return live.texts.length ? { ...live, texts: [] } : live
}

/** The chat with the agent's current action, which the database gets only together with other changes. */
export function withLiveActivity(chat: RemoteChat, activity: LiveActivity | null | undefined): RemoteChat {
  if (!activity || !chat.running || activity.turn !== chat.turn) return chat
  return {
    ...chat,
    activity: activity.text || null,
    ...(activity.at ? { lastActivityAt: activity.at } : {}),
    ...(activity.stalledSince !== undefined ? { stalledSince: activity.stalledSince } : {}),
    ...(activity.canRetryStuckTurn !== undefined ? { canRetryStuckTurn: activity.canRetryStuckTurn } : {}),
    ...(chat.progress ? { progress: { ...chat.progress, activeTool: activity.tool || null } } : {}),
  }
}

/** Applies frequent live progress of sub-agents, background tasks and coding workers over the database snapshot copy. */
export function withLiveWork(chat: RemoteChat, work: LiveWork | null | undefined): RemoteChat {
  if (!work) return chat
  return {
    ...chat,
    subagents: work.subagents.length > 0 ? work.subagents : null,
    backgroundTasks: work.backgroundTasks.length > 0 ? work.backgroundTasks : null,
    codingWorkers: work.codingWorkers?.length ? work.codingWorkers : null,
  }
}
