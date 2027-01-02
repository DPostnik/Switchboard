// Command construction and validation, mirroring RemoteCommand in MobileRemote.swift.
// A command ID is generated once; the row is immutable once stored.
import type { Language } from '../i18n'
import type {
  AssistantBriefingDismissScope, AssistantMode, AssistantPlanUserAction,
  LimitResumeChoice,
  ProjectAutonomyMode, ProjectDeliveryBoundary,
  RemoteBacklogActionID, RemoteBacklogCardEntryAction, RemoteBacklogDeliveryActionID,
  RemoteBackupConfig,
  RemoteChatOptions,
  RemoteChatSettings,
  RemoteCommand,
  RemoteHandoffLaunch,
  RemoteHandoffPlanAuto,
  RemoteHandoffPlanStageNext,
  RemoteHandoffPlanDeliveryPolicy,
  RemoteHandoffPlanStepAction,
  RemoteHandoffPlanStepConfig,
  RemoteInteraction,
} from './types'

export const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

export function isUUID(value: string | null | undefined): value is string {
  return typeof value === 'string' && uuidPattern.test(value)
}

export function newCommandID(): string {
  return crypto.randomUUID().toLowerCase()
}

export const limits = {
  // Matches RemoteCommand.textBytes and the remote_commands_text_check constraint.
  textBytes: 1_000_000,
  turnBytes: 500,
  unreadCompletionIDBytes: 512,
  chatLength: 500,
  modelBytes: 200,
  effortBytes: 64,
  roleBytes: 200,
  addOnLimit: 8,
  addOnBytes: 64,
  questionLimit: 8,
  answerBytes: 8000,
  answerKeyBytes: 8000,
  answersTotalBytes: 24_000,
  searchCharacters: 2000,
  handoffIDLength: 80,
  handoffTitleLength: 160,
  handoffPromptBytes: 65_536,
  handoffAgentBytes: 64,
  handoffPlanSummaryBytes: 2_048,
  controlBytes: 65_536,
  taskIDLength: 200,
  narrowingValueBytes: 4096,
  assistantFeedbackLength: 2000,
} as const

/** Kinds that bring a message to the agent; the cloud queue runs them one at a time per chat. */
export const messageKinds = new Set(['send', 'create', 'queue', 'interrupt', 'search'])
export const kinds = new Set([
  'send', 'stop', 'allow', 'deny', 'create', 'configure', 'file', 'answer', 'queue', 'interrupt', 'restore', 'search', 'control',
])

const encoder = new TextEncoder()
export function utf8Length(value: string): number {
  return encoder.encode(value).length
}

export class InvalidCommandError extends Error {
  constructor(reason: string) {
    super(reason)
    this.name = 'InvalidCommandError'
  }
}

export class InvalidAnswerError extends Error {
  constructor(reason: string) {
    super(reason)
    this.name = 'InvalidAnswerError'
  }
}

interface Base {
  owner: string
  device: string
  project: string
}

function make(base: Base, chat: string, kind: string, fields: Partial<RemoteCommand> = {}, id = newCommandID()): RemoteCommand {
  return { id, owner: base.owner, device: base.device, project: base.project, chat, kind, text: '', status: 'pending', ...fields }
}

/** The web chat ID reserved by a `create` or `search` command. */
export function webChatID(commandID: string): string {
  return 'web:' + commandID.toLowerCase()
}

/** True when the command's own ID names the chat it creates. */
export function createsChat(command: Pick<RemoteCommand, 'id' | 'chat' | 'kind'>): boolean {
  const id = command.id.toLowerCase()
  return ['send', 'create', 'search'].includes(command.kind) && (command.chat === 'mobile:' + id || command.chat === 'web:' + id)
}

/** Allows a settings request that widens no access; the Mac refuses it for one with `directRequired`. */
export const projectSettingsDecision = 'project-settings'
export const allowTurnDecision = 'allow-turn'
export const allowChatDecision = 'allow-chat'
/** The scopes of an `allow` for a request with cut details; the digest of the whole text follows (`fullApprovalDecision`). */
const fullApprovalScopes = { once: 'allow-full', turn: allowTurnDecision, chat: allowChatDecision } as const
/** Allows a request whose details the snapshot cut: `digest` proves that the whole text was loaded. */
export function fullApprovalDecision(scope: keyof typeof fullApprovalScopes, digest: string): string {
  return fullApprovalScopes[scope] + ':' + digest
}
export const queuePromotePrefix = 'queue-promote:'
export const queueEditPrefix = 'queue-edit:'
/** `queue-edit-v2:<id>\n<baseHash>\n<text>`: an edit of the full text, refused when the message changed since. */
export const queueEditFullPrefix = 'queue-edit-v2:'
export const queueRemovePrefix = 'queue-remove:'
export const queueSendNowPrefix = 'queue-send-now:'
/** Whole texts of the commands about all queued messages of a chat. */
export const queuePromoteAllPrefix = 'queue-promote-all'
export const queueSendAllNowPrefix = 'queue-send-all-now'
export const chatKeepActivePrefix = 'chat-keep-active:'
export const chatPinPrefix = 'chat-pin:'
export const chatSkipVerifyBuildPrefix = 'chat-skip-verify-build:'
export const chatReadPrefix = 'chat-read:'
export const attentionResolvePrefix = 'attention-resolve:'
export const attentionChatPrefix = 'attention:'
/** Synthetic chat column of a `control` command about a scheduled job. */
export const jobChatPrefix = 'job:'
/** Synthetic chat columns of the other routine actions, before a job ID (`toggle_job`, `delete_job`) or a run ID (`stop_job_run`,
 *  `check_job_quota`). They are separate, so an uncertain `run_job` cannot hold back a stop or a pause. */
export const jobTogglePrefix = 'job-toggle:'
export const jobStopPrefix = 'job-stop:'
export const jobQuotaPrefix = 'job-quota:'
export const jobDeletePrefix = 'job-delete:'
/** Synthetic chat column of a `control` command about a project card, followed by the card's digest. */
export const cardChatPrefix = 'card:'
/** Synthetic chat column of a `control` command cancelling an auto-ready light item, followed by its item key. */
export const autoReadyChatPrefix = 'auto-ready:'
/** Synthetic chat column of a `control` command about a backlog card, followed by the card's ID. */
export const backlogChatPrefix = 'backlog-card:'
/** Synthetic chat column of a `control` command about a `RemoteBacklogCardEntry`, followed by its ID. */
export const backlogCardPrefix = 'backlog-item:'
/** Synthetic chat column of a `control` command dismissing a deliverables event, followed by its ID or `allDeliverables`. */
export const autonomyEventChatPrefix = 'autonomy-event:'
/** Synthetic chat column of a `control` command archiving a note of the backlog inbox, followed by its file name. */
export const inboxNotePrefix = 'inbox-note:'
/** Stands for every deliverables event of the Mac's shared projects. */
export const allDeliverables = 'all-deliverables'
/** Synthetic chat column of a `control` command reporting Web focus/typing presence. */
export const presenceChatPrefix = 'presence:'
/** Synthetic chat column of a `control` command toggling per-chat idle takeover opt-out. */
export const takeoverOptOutChatPrefix = 'takeover-opt-out:'
/** Synthetic chat prefix for batched privacy-safe Web UI interaction events (`ui-actions:<sessionID>`). */
export const uiActionsChatPrefix = 'ui-actions:'
/** Synthetic chat column of the `control` command that starts a new coordinator conversation. */
export const coordinatorChatPrefix = 'coordinator:'
export const newCoordinatorChat = 'new'
export const coordinatorStartChat = coordinatorChatPrefix + newCoordinatorChat
/** Synthetic chat column of a `control` command dismissing a waiting chat prompt. */
export const chatWaitingPrefix = 'chat-waiting:'
/** Synthetic chat column of a `control` command answering a waiting chat question option. */
export const chatAnswerPrefix = 'chat-answer:'
/** Synthetic chat column of a `control` command refreshing account limits (`account-limits:<provider|all>`). */
export const accountLimitsChatPrefix = 'account-limits:'
export const allAccountLimits = 'all'
/** The whole synthetic chat columns of the `control` commands about database backups. */
export const backupNowChat = 'backup:now'
export const backupConfigChat = 'backup:config'
/** Synthetic chat column of `restore_cold_session`, before the chat ID. */
export const restoreColdSessionPrefix = 'cold-restore:'
/** The whole synthetic chat columns of the actions on all old sessions. */
const coldOffloadChats = new Map([
  ['run_cold_offload_now', 'cold-offload:run'], ['cancel_cold_offload', 'cold-offload:cancel'], ['reset_skipped_cold_sessions', 'cold-offload:reset'],
])
/** Synthetic chat columns of the `control` commands about a chat's queue, its archiving and its deletion. */
export const queueRetryChatPrefix = 'queue-retry:'
export const queueClearChatPrefix = 'queue-clear:'
export const archiveChatPrefix = 'archive-chat:'
export const deleteChatPrefix = 'delete-chat:'
export const compactChatPrefix = 'compact-chat:'
export const stopCrossReviewPrefix = 'cross-review-stop:'
export const retryStuckTurnPrefix = 'retry-stuck-turn:'
export const limitResumePrefix = 'limit-resume:'
export const stopBackgroundTaskPrefix = 'stop-task:'
export const stopCodingWorkerPrefix = 'stop-coding-worker:'
export const interactionAnswerPrefix = 'interaction-answer:'
/** Synthetic chat columns before the lowercase project ID. */
export const turnProgressAutoPrefix = 'turn-progress-auto:'
/** Synthetic chat column of `set_language`, before the lowercase project ID. */
export const appLanguagePrefix = 'app-language:'
export const hostNoticeDismissPrefix = 'host-notice-dismiss:'
export const hostHealthDismissPrefix = 'host-health-dismiss:'
export const flushPoolPrefix = 'flush-verification-pool:'
export const poolFailureDismissPrefix = 'pool-failure-dismiss:'
/** Synthetic chat columns of the assistant: before the entry or the scope of a dismissal, and before a lowercase run or decision ID. */
export const assistantDismissPrefix = 'assistant-dismiss:'
export const assistantPlanPrefix = 'assistant-plan:'
export const assistantDecisionPrefix = 'assistant-decision:'
export const assistantRedoPrefix = 'assistant-redo:'
/** Synthetic chat columns of the assistant's settings, before the lowercase project ID. */
export const setAssistantModePrefix = 'assistant-mode:'
export const setOfflineBacklogWorkerPrefix = 'offline-backlog-worker:'
export const setAssistantProjectEnabledPrefix = 'assistant-project:'
/** Synthetic chat column of `set_project_delivery_boundary`, before the lowercase project ID. */
export const setProjectDeliveryBoundaryPrefix = 'project-delivery-boundary:'
/** Synthetic chat column of `narrow_project_access`, before the lowercase project ID. */
export const projectNarrowPrefix = 'project-narrow:'
/** Synthetic chat columns of the autonomy and coordinator settings, before the lowercase project ID. */
export const autonomyEnabledPrefix = 'autonomy-enabled:'
export const autonomyModePrefix = 'autonomy-mode:'
export const coordinatorAgentPrefix = 'coordinator-agent:'
/** Synthetic chat column of `hand_off_autonomous_tasks`, before its scope: `allProjectsScope` or the lowercase project ID. */
export const autonomyHandoffPrefix = 'autonomy-handoff:'
export const allProjectsScope = 'all'
/** The least first. */
export const projectAutonomyModes: readonly ProjectAutonomyMode[] = ['off', 'groomingOnly', 'branchOnly', 'fullCycle']
export const projectDeliveryBoundaries: readonly ProjectDeliveryBoundary[] = ['own', 'client']
const narrowingOperations = ['role', 'remove_add_on', 'folder_read_only', 'remove_folder', 'remove_access_preset'] as const
export type NarrowingOperation = (typeof narrowingOperations)[number]
const limitResumeChoices = new Set<unknown>(['arm', 'cancel', 'dismiss'] satisfies LimitResumeChoice[])
const chatControlPrefixes = new Map([
  ['retry_queue', queueRetryChatPrefix], ['clear_queue', queueClearChatPrefix], ['archive_chat', archiveChatPrefix], ['delete_chat', deleteChatPrefix],
  ['compact_chat', compactChatPrefix], ['stop_cross_review', stopCrossReviewPrefix], ['retry_stuck_turn', retryStuckTurnPrefix],
  ['limit_resume', limitResumePrefix], ['stop_background_task', stopBackgroundTaskPrefix], ['stop_coding_worker', stopCodingWorkerPrefix],
  ['answer_interaction', interactionAnswerPrefix], ['restore_cold_session', restoreColdSessionPrefix],
])
/** Actions on a routine: the prefix of the chat column, and the field whose ID follows it. */
const jobControls = new Map<string, { prefix: string; id: 'job' | 'request' }>([
  ['toggle_job', { prefix: jobTogglePrefix, id: 'job' }], ['delete_job', { prefix: jobDeletePrefix, id: 'job' }],
  ['stop_job_run', { prefix: jobStopPrefix, id: 'request' }], ['check_job_quota', { prefix: jobQuotaPrefix, id: 'request' }],
])
const projectControlPrefixes = new Map([
  ['set_turn_progress_auto_summary', turnProgressAutoPrefix], ['dismiss_host_notice', hostNoticeDismissPrefix], ['dismiss_host_health_alert', hostHealthDismissPrefix],
  ['flush_verification_pool', flushPoolPrefix], ['dismiss_pool_failure', poolFailureDismissPrefix],
  ['narrow_project_access', projectNarrowPrefix], ['set_autonomy_enabled', autonomyEnabledPrefix], ['set_project_autonomy_mode', autonomyModePrefix],
  ['set_coordinator_agent', coordinatorAgentPrefix], ['set_language', appLanguagePrefix],
  ['set_assistant_mode', setAssistantModePrefix], ['set_offline_backlog_worker', setOfflineBacklogWorkerPrefix],
  ['set_project_delivery_boundary', setProjectDeliveryBoundaryPrefix], ['set_assistant_project_enabled', setAssistantProjectEnabledPrefix],
])
const assistantModes = new Set<unknown>(['off', 'shadow', 'live'] satisfies AssistantMode[])
const assistantPlanActions = new Set<unknown>(['approve', 'dismiss'] satisfies AssistantPlanUserAction[])
const assistantBlockScopes = new Set<unknown>(['shipped', 'decisionsMade', 'fixedInBackground', 'allViewed'] satisfies AssistantBriefingDismissScope[])
/** Synthetic chat column of `set_project_hidden`, before the lowercase project ID. */
export const projectHiddenPrefix = 'project-hidden:'
/** Synthetic chat column of `set_default_model`, before the lowercase project ID. */
export const defaultModelPrefix = 'default-model:'
export const progressRefreshPrefix = 'progress-refresh:'
export const crossReviewDismissPrefix = 'cross-review-dismiss:'
export const handoffDismissPrefix = 'handoff-dismiss:'
export const handoffHiddenChatPrefix = 'handoff-hidden:'
export const handoffLaunchPrefix = 'handoff-launch:'
export const handoffPlanAutoPrefix = 'handoff-plan-auto:'
export const handoffPlanPausePrefix = 'handoff-plan-pause:'
export const handoffPlanCancelPrefix = 'handoff-plan-cancel:'
export const handoffPlanStageNextPrefix = 'handoff-plan-stage-next:'
export const handoffPlanStepConfigPrefix = 'handoff-plan-step-config:'
export const handoffPlanStepActionPrefix = 'handoff-plan-step-action:'
export const handoffPlanDequeuePrefix = 'handoff-plan-dequeue:'
export const handoffPlanClosePrefix = 'handoff-plan-close:'
export const handoffPlanLaunchQueuedPrefix = 'handoff-plan-launch-queued:'
export const handoffPlanDeliveryPolicyPrefix = 'handoff-plan-delivery-policy:'

const handoffIDPattern = /^[A-Za-z0-9_-]{1,80}$/
const sha256HexPattern = /^[0-9a-f]{64}$/i
const handoffPlanStepActions = new Set(['reset_uncertain', 'restore_dismissed', 'skip', 'unskip'])
const handoffPlanDeliveryPolicies = new Set(['plan_branch', 'per_step'])
const handoffPlanAutoActions = new Set(['enable', 'disable', 'resume', 'reapprove'])
const validHandoffRoleAddOns = new Set(['mail', 'userChrome'])
const asciiControlPattern = /[\u0000-\u001f\u007f]/

function isValidRoleAddOns(value: unknown): value is string[] {
  if (!Array.isArray(value) || value.length > validHandoffRoleAddOns.size) return false
  const seen = new Set<string>()
  for (const item of value) {
    if (typeof item !== 'string' || !validHandoffRoleAddOns.has(item) || seen.has(item)) return false
    seen.add(item)
  }
  return true
}

function isValidSelectionField(value: unknown, maxBytes: number): value is string {
  return typeof value === 'string'
    && value.trim() !== ''
    && utf8Length(value) <= maxBytes
    && !asciiControlPattern.test(value)
}

export function isValidSHA256Hex(value: string | null | undefined): value is string {
  return typeof value === 'string' && sha256HexPattern.test(value)
}

export function isValidHandoffID(value: string | null | undefined): value is string {
  return typeof value === 'string' && value.length > 0 && value.length <= limits.handoffIDLength && handoffIDPattern.test(value)
}

export function isChatStateControlText(text: string | null | undefined): boolean {
  return typeof text === 'string' && (
    text.startsWith(chatKeepActivePrefix)
    || text.startsWith(chatPinPrefix)
    || text.startsWith(chatSkipVerifyBuildPrefix)
  )
}

export function isChatReadControlText(text: string | null | undefined): boolean {
  return typeof text === 'string' && text.startsWith(chatReadPrefix)
}

export function isAttentionControlText(text: string | null | undefined): boolean {
  return typeof text === 'string' && text.startsWith(attentionResolvePrefix)
}

export function isProgressRefreshControlText(text: string | null | undefined): boolean {
  return typeof text === 'string' && text.startsWith(progressRefreshPrefix)
}

export function isCrossReviewDismissControlText(text: string | null | undefined): boolean {
  return typeof text === 'string' && text.startsWith(crossReviewDismissPrefix)
}

export function isHandoffDismissText(text: string | null | undefined): boolean {
  return typeof text === 'string' && text.startsWith(handoffDismissPrefix)
}

export function isHandoffLaunchText(text: string | null | undefined): boolean {
  return typeof text === 'string' && text.startsWith(handoffLaunchPrefix)
}

export function isHandoffControlText(text: string | null | undefined): boolean {
  return isHandoffDismissText(text) || isHandoffLaunchText(text)
    || (typeof text === 'string' && (
      text.startsWith(handoffPlanAutoPrefix)
      || text.startsWith(handoffPlanPausePrefix)
      || text.startsWith(handoffPlanCancelPrefix)
      || text.startsWith(handoffPlanStageNextPrefix)
      || text.startsWith(handoffPlanStepConfigPrefix)
      || text.startsWith(handoffPlanStepActionPrefix)
      || text.startsWith(handoffPlanDequeuePrefix)
      || text.startsWith(handoffPlanClosePrefix)
      || text.startsWith(handoffPlanLaunchQueuedPrefix)
      || text.startsWith(handoffPlanDeliveryPolicyPrefix)
    ))
}

export function handoffCommandProposalID(command: Pick<RemoteCommand, 'kind' | 'text'>): string | null {
  if (command.kind !== 'queue') return null
  if (isHandoffDismissText(command.text)) {
    const id = command.text.slice(handoffDismissPrefix.length)
    return isValidHandoffID(id) ? id : null
  }
  if (isHandoffLaunchText(command.text)) {
    try {
      const parsed = JSON.parse(command.text.slice(handoffLaunchPrefix.length)) as Partial<RemoteHandoffLaunch>
      return isValidHandoffID(parsed?.id) ? parsed.id : null
    } catch {
      return null
    }
  }
  return null
}

export function isQueueControlText(text: string): boolean {
  return [queuePromotePrefix, queueEditPrefix, queueEditFullPrefix, queueRemovePrefix, queueSendNowPrefix].some((prefix) => text.startsWith(prefix))
    || text === queuePromoteAllPrefix || text === queueSendAllNowPrefix
    || isChatStateControlText(text) || isChatReadControlText(text) || isAttentionControlText(text) || isProgressRefreshControlText(text)
    || isCrossReviewDismissControlText(text) || isHandoffControlText(text)
}

/** Payload of `commands.startCoordinator`; its size is limited by `limits.controlBytes`. */
export function coordinatorStartText(text: string, expectedChatID?: string | null, agent?: string): string {
  return JSON.stringify({ action: 'start_coordinator', input: text, ...(expectedChatID ? { chat: expectedChatID } : {}), ...(agent ? { agent } : {}) })
}

/** What `assistant_briefing_dismiss` names in its chat column. */
function dismissedEntry(scope: unknown, id: unknown, episodeKey: unknown): unknown {
  return scope === 'item' ? episodeKey ?? id : scope === 'decision' ? id : assistantBlockScopes.has(scope) ? scope : undefined
}

/** Feedback that the Mac keeps whole. */
const isAssistantFeedback = (value: unknown): boolean => typeof value === 'string' && value.trim() !== '' && [...value].length <= limits.assistantFeedbackLength

export const commands = {
  /** A message to an idle chat. Carries the observed turn, as the phone does. */
  send(base: Base, chat: string, text: string, turn?: string | null): RemoteCommand {
    return make(base, chat, 'send', { text, turn: turn ?? null })
  },
  /** Stops the observed running turn. */
  stop(base: Base, chat: string, turn?: string | null): RemoteCommand {
    return make(base, chat, 'stop', { turn: turn ?? null })
  },
  allow(base: Base, chat: string, approval: string, turn?: string | null, text = ''): RemoteCommand {
    return make(base, chat, 'allow', { approval, text, turn: turn ?? null })
  },
  /** Declines an approval, or a form / link / unsupported request (`RemoteInteraction.canDecline`). */
  deny(base: Base, chat: string, approval: string, turn?: string | null): RemoteCommand {
    return make(base, chat, 'deny', { approval, turn: turn ?? null })
  },
  /** Joins the chat's desktop queue (`RemoteChat.canQueue`). */
  queue(base: Base, chat: string, text: string): RemoteCommand {
    return make(base, chat, 'queue', { text })
  },
  /** Stops the observed `turn` and sends the message next (`RemoteChat.canInterrupt`). */
  interrupt(base: Base, chat: string, turn: string, text: string): RemoteCommand {
    return make(base, chat, 'interrupt', { text, turn })
  },
  /** Promotes an existing queued message to the front, interrupts `turn`, and sends it next. */
  interruptQueued(base: Base, chat: string, turn: string, queuedID: string): RemoteCommand {
    return make(base, chat, 'interrupt', { text: queuePromotePrefix + queuedID, turn })
  },
  /** Combines all queued messages into one, interrupts `turn`, and sends it next. */
  interruptAllQueued(base: Base, chat: string, turn: string): RemoteCommand {
    return make(base, chat, 'interrupt', { text: queuePromoteAllPrefix, turn })
  },
  /** Sends an existing queued message now; the chat must be idle. */
  sendQueuedNow(base: Base, chat: string, queuedID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: queueSendNowPrefix + queuedID })
  },
  /** Combines all queued messages into one and sends it now; the chat must be idle. */
  sendAllQueuedNow(base: Base, chat: string): RemoteCommand {
    return make(base, chat, 'queue', { text: queueSendAllNowPrefix })
  },
  /** Edits an existing unclaimed queued message on the Mac. A `truncated` message needs the `baseHash` that came with its full text. */
  editQueued(base: Base, chat: string, queuedID: string, text: string, baseHash?: string | null): RemoteCommand {
    return make(base, chat, 'queue', { text: baseHash ? queueEditFullPrefix + queuedID + '\n' + baseHash + '\n' + text : queueEditPrefix + queuedID + '\n' + text })
  },
  /** Removes an existing unclaimed queued message on the Mac. */
  removeQueued(base: Base, chat: string, queuedID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: queueRemovePrefix + queuedID })
  },
  /** Connects the chat's agent if needed and releases its paused queue. */
  retryQueue(base: Base, chat: string): RemoteCommand {
    return make(base, queueRetryChatPrefix + chat, 'control', { text: JSON.stringify({ action: 'retry_queue', chat }) })
  },
  /** Removes the chat's queued messages. */
  clearQueue(base: Base, chat: string): RemoteCommand {
    return make(base, queueClearChatPrefix + chat, 'control', { text: JSON.stringify({ action: 'clear_queue', chat }) })
  },
  /** Archives an idle chat (`RemoteChat.canArchive`). */
  archiveChat(base: Base, chat: string): RemoteCommand {
    return make(base, archiveChatPrefix + chat, 'control', { text: JSON.stringify({ action: 'archive_chat', chat }) })
  },
  /** Compacts the context of an idle chat (`RemoteChatContext.canCompact`). */
  compactChat(base: Base, chat: string): RemoteCommand {
    return make(base, compactChatPrefix + chat, 'control', { text: JSON.stringify({ action: 'compact_chat', chat }) })
  },
  /** Stops the running cross-review with its current turn (`RemoteCrossReview.canStop`). */
  stopCrossReview(base: Base, chat: string): RemoteCommand {
    return make(base, stopCrossReviewPrefix + chat, 'control', { text: JSON.stringify({ action: 'stop_cross_review', chat }) })
  },
  /** Interrupts the stuck `turn` and sends its request again (`RemoteChat.canRetryStuckTurn`). */
  retryStuckTurn(base: Base, chat: string, turn: string): RemoteCommand {
    return make(base, retryStuckTurnPrefix + chat, 'control', { text: JSON.stringify({ action: 'retry_stuck_turn', chat, digest: turn }) })
  },
  /** Arms, cancels or dismisses the continuation of a chat after a usage limit (`RemoteChat.limitResume`). */
  limitResume(base: Base, chat: string, choice: LimitResumeChoice): RemoteCommand {
    return make(base, limitResumePrefix + chat, 'control', { text: JSON.stringify({ action: 'limit_resume', chat, input: choice }) })
  },
  /** Stops one background task or sub-agent of the chat, or all of them without `taskID`. */
  stopBackgroundTask(base: Base, chat: string, taskID?: string): RemoteCommand {
    return make(base, stopBackgroundTaskPrefix + chat, 'control', { text: JSON.stringify({ action: 'stop_background_task', chat, ...(taskID ? { input: taskID } : {}) }) })
  },
  /** Stops the chat's running coding worker; its edits stay. */
  stopCodingWorker(base: Base, chat: string): RemoteCommand {
    return make(base, stopCodingWorkerPrefix + chat, 'control', { text: JSON.stringify({ action: 'stop_coding_worker', chat }) })
  },
  /** Turns the Mac's own summaries of running turns on or off, for all projects. */
  setTurnProgressAutoSummary(base: Base, enabled: boolean): RemoteCommand {
    return make(base, turnProgressAutoPrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'set_turn_progress_auto_summary', enabled }) })
  },
  /** Gives the Mac the interface language that the user chose here. */
  setLanguage(base: Base, language: Language): RemoteCommand {
    return make(base, appLanguagePrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'set_language', language }) })
  },
  /** Clears the Mac's error or warning. `text` is the one the user saw: the Mac keeps a newer one. */
  dismissHostNotice(base: Base, notice: 'error' | 'warning', text?: string | null): RemoteCommand {
    return make(base, hostNoticeDismissPrefix + base.project.toLowerCase(), 'control', {
      text: JSON.stringify({ action: 'dismiss_host_notice', input: notice, ...(text != null ? { digest: text } : {}) }),
    })
  },
  /** Hides the health alert `id` on the web until a newer crash. */
  dismissHostHealthAlert(base: Base, id: string): RemoteCommand {
    return make(base, hostHealthDismissPrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'dismiss_host_health_alert', digest: id }) })
  },
  /** Builds and releases the pool that the user saw; the Mac refuses another one. The Mac app restarts, so ask the user first. */
  flushVerificationPool(base: Base, poolDigest: string): RemoteCommand {
    return make(base, flushPoolPrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'flush_verification_pool', digest: poolDigest }) })
  },
  /** Hides the failure of the release pool that the user saw; the Mac keeps a newer one. */
  dismissPoolFailure(base: Base, id: string): RemoteCommand {
    return make(base, poolFailureDismissPrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'dismiss_pool_failure', digest: id }) })
  },
  /** Makes `model` the default of new chats: the project's, or every project's when `projectOnly` is false. */
  setDefaultModel(base: Base, model: string, effort: string | null | undefined, projectOnly: boolean): RemoteCommand {
    return make(base, defaultModelPrefix + base.project.toLowerCase(), 'control', {
      text: JSON.stringify({ action: 'set_default_model', model, ...(effort ? { effort } : {}), projectOnly }),
    })
  },
  /** Deletes an active or archived chat for good. `confirmed` says that the user confirmed it; the Mac refuses the command without it. */
  deleteChat(base: Base, chat: string, confirmed: boolean): RemoteCommand {
    return make(base, deleteChatPrefix + chat, 'control', { text: JSON.stringify({ action: 'delete_chat', chat, confirmed }) })
  },
  /** Protects or unprotects a chat from hourly auto-archiving on the Mac. */
  setKeepActive(base: Base, chat: string, enabled: boolean): RemoteCommand {
    return make(base, chat, 'queue', { text: chatKeepActivePrefix + (enabled ? '1' : '0') })
  },
  /** Pins or unpins a chat in favorites on the Mac. */
  setPinned(base: Base, chat: string, enabled: boolean): RemoteCommand {
    return make(base, chat, 'queue', { text: chatPinPrefix + (enabled ? '1' : '0') })
  },
  /** Enables or disables verify build for a chat on the Mac. */
  setSkipVerifyBuild(base: Base, chat: string, skip: boolean): RemoteCommand {
    return make(base, chat, 'queue', { text: chatSkipVerifyBuildPrefix + (skip ? '1' : '0') })
  },
  /** Acknowledges reading a chat's unread completion on the Mac. */
  markRead(base: Base, chat: string, completionID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: chatReadPrefix + completionID })
  },
  /** Marks an open important message (`AttentionItem`) resolved on the Mac. */
  resolveAttention(base: Base, attentionID: string): RemoteCommand {
    const id = attentionID.toLowerCase()
    return make(base, attentionChatPrefix + id, 'queue', { text: attentionResolvePrefix + id })
  },
  /** The Mac's "Run now" of a scheduled job (`RemoteOverview.routines`). */
  runJob(base: Base, job: string): RemoteCommand {
    const id = job.toLowerCase()
    return make(base, jobChatPrefix + id, 'control', { text: JSON.stringify({ action: 'run_job', job: id }) })
  },
  /** Turns the schedule of a routine on or off. */
  toggleJob(base: Base, job: string, enabled: boolean): RemoteCommand {
    const id = job.toLowerCase()
    return make(base, jobTogglePrefix + id, 'control', { text: JSON.stringify({ action: 'toggle_job', job: id, enabled }) })
  },
  /** Stops an active run of a routine, or cancels its wait for quota. */
  stopJobRun(base: Base, job: string, run: string): RemoteCommand {
    const request = run.toLowerCase()
    return make(base, jobStopPrefix + request, 'control', { text: JSON.stringify({ action: 'stop_job_run', job: job.toLowerCase(), request }) })
  },
  /** Checks the quota for a waiting run now; the run goes on when there is some. */
  checkJobQuota(base: Base, job: string, run: string): RemoteCommand {
    const request = run.toLowerCase()
    return make(base, jobQuotaPrefix + request, 'control', { text: JSON.stringify({ action: 'check_job_quota', job: job.toLowerCase(), request }) })
  },
  /** Deletes a routine with its run history; the chats of its runs stay. */
  deleteJob(base: Base, job: string): RemoteCommand {
    const id = job.toLowerCase()
    return make(base, jobDeletePrefix + id, 'control', { text: JSON.stringify({ action: 'delete_job', job: id }) })
  },
  /** One click on a project card. The Mac refuses it when the card no longer has this digest.
   *  `bodyLoaded`: the page showed the whole body of this digest from `fetchOverviewCardBody`. */
  cardAction(base: Base, card: string, digest: string, cardAction: string, input: string | null, bodyLoaded = false): RemoteCommand {
    return make(base, cardChatPrefix + digest, 'control', {
      text: JSON.stringify({ action: 'card_action', card, digest, cardAction, ...(input === null ? {} : { input }), ...(bodyLoaded ? { bodyLoaded: true } : {}) }),
    })
  },
  /** The user checked an unconfirmed card action, or takes back one that has not started. */
  unlockCard(base: Base, digest: string, request: string): RemoteCommand {
    return make(base, cardChatPrefix + digest, 'control', { text: JSON.stringify({ action: 'unlock_card', digest, request }) })
  },
  /** Cancels an auto-ready light item (queued/running -> needs_decision, finished -> manual review). */
  cancelAutoReady(base: Base, itemKey: string): RemoteCommand {
    return make(base, autoReadyChatPrefix + itemKey, 'control', { text: JSON.stringify({ action: 'cancel_auto_ready', itemKey }) })
  },
  /** A click on a backlog card. `answers` holds the chosen option of each question, -1 for none; `input` the user's own answer. */
  backlogAction(base: Base, card: { id: string; digest: string }, action: RemoteBacklogActionID | RemoteBacklogDeliveryActionID, answers?: number[], input?: string): RemoteCommand {
    return make(base, backlogChatPrefix + card.id, 'control', {
      text: JSON.stringify({ action: 'backlog_action', card: card.id, cardAction: action, digest: card.digest, ...(answers?.length ? { answers } : {}), ...(input ? { input } : {}) }),
    })
  },
  /** A click on an open backlog item of `RemoteBacklogCardsPage`; `input` is the user's question for `ask_coordinator`. */
  backlogCardAction(base: Base, card: { id: string; digest: string }, action: RemoteBacklogCardEntryAction, input?: string): RemoteCommand {
    return make(base, backlogCardPrefix + card.id, 'control', {
      text: JSON.stringify({ action: 'backlog_card_action', card: card.id, cardAction: action, digest: card.digest, ...(input ? { input } : {}) }),
    })
  },
  /** Prepares an open backlog item with `groomingFailed` again. */
  retryBacklogGrooming(base: Base, card: { id: string; digest: string }): RemoteCommand {
    return make(base, backlogCardPrefix + card.id, 'control', { text: JSON.stringify({ action: 'retry_backlog_grooming', card: card.id, digest: card.digest }) })
  },
  /** Closes one entry of the briefing (`item` by its episode key or ID, `decision` by its ID) or everything that a block shows.
   *  With `projectOnly` only what belongs to the command's project. */
  assistantBriefingDismiss(base: Base, scope: AssistantBriefingDismissScope, { id, episodeKey, projectOnly }: { id?: string; episodeKey?: string; projectOnly?: boolean } = {}): RemoteCommand {
    return make(base, assistantDismissPrefix + (dismissedEntry(scope, id, episodeKey) ?? ''), 'control', {
      text: JSON.stringify({ action: 'assistant_briefing_dismiss', scope, id, episodeKey, projectOnly }),
    })
  },
  /** Answers the waiting plan of a run; `digest` is the plan the user saw. */
  assistantPlanAction(base: Base, runID: string, planAction: AssistantPlanUserAction, digest: string): RemoteCommand {
    return make(base, assistantPlanPrefix + runID.toLowerCase(), 'control', { text: JSON.stringify({ action: 'assistant_plan_action', runID, planAction, digest }) })
  },
  /** Saves what the user thinks of a decision of the assistant. */
  assistantDecisionFeedback(base: Base, decisionID: string, input: string, overrideReason?: string): RemoteCommand {
    return make(base, assistantDecisionPrefix + decisionID.toLowerCase(), 'control', {
      text: JSON.stringify({ action: 'assistant_decision_feedback', decisionID, input, overrideReason }),
    })
  },
  /** Takes back an unpublished decision; `digest` is its `redoDigest`. A published one needs the dangerous action of the same name. */
  assistantRedoDecision(base: Base, decisionID: string, input: string, digest: string): RemoteCommand {
    return make(base, assistantRedoPrefix + decisionID.toLowerCase(), 'control', { text: JSON.stringify({ action: 'assistant_redo_decision', decisionID, input, digest }) })
  },
  /** Lowers the assistant's mode. The Mac refuses a higher one, which needs the dangerous action of the same name. */
  setAssistantMode(base: Base, mode: AssistantMode): RemoteCommand {
    return make(base, setAssistantModePrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'set_assistant_mode', mode }) })
  },
  /** Takes the network from the project's backlog workers. The Mac refuses `false`, which needs the dangerous action of the same name. */
  setOfflineBacklogWorker(base: Base, enabled: boolean): RemoteCommand {
    return make(base, setOfflineBacklogWorkerPrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'set_offline_backlog_worker', enabled }) })
  },
  /** Keeps autonomous work of the project off its main branch. The Mac refuses `own`, which needs the dangerous action of the same name. */
  setProjectDeliveryBoundary(base: Base, deliveryBoundary: ProjectDeliveryBoundary): RemoteCommand {
    return make(base, setProjectDeliveryBoundaryPrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'set_project_delivery_boundary', deliveryBoundary }) })
  },
  /** Takes the project away from the assistant. The Mac refuses `true`, which needs the dangerous action of the same name. */
  setAssistantProjectEnabled(base: Base, enabled: boolean): RemoteCommand {
    return make(base, setAssistantProjectEnabledPrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'set_assistant_project_enabled', enabled }) })
  },
  /** Removes one deliverables event from Overview, or all of them with `allDeliverables`. */
  dismissAutonomyEvent(base: Base, eventID: string): RemoteCommand {
    return make(base, autonomyEventChatPrefix + eventID, 'control', { text: JSON.stringify({ action: 'dismiss_autonomy_event', eventID }) })
  },
  /** Marks one open autonomy event as resolved; it stays in the list. */
  resolveAutonomyEvent(base: Base, eventID: string): RemoteCommand {
    return make(base, autonomyEventChatPrefix + eventID, 'control', { text: JSON.stringify({ action: 'resolve_autonomy_event', eventID }) })
  },
  /** Moves one note of the backlog inbox to its `done` folder. */
  archiveInboxNote(base: Base, file: string): RemoteCommand {
    return make(base, inboxNotePrefix + file, 'control', { text: JSON.stringify({ action: 'archive_inbox_note', file }) })
  },
  /** Reports Web/mobile focus or typing presence so 5-minute idle chat takeover stays paused. */
  presenceHeartbeat(base: Base, chat?: string | null, typing = false): RemoteCommand {
    return make(base, presenceChatPrefix + (chat ?? 'app'), 'control', {
      text: JSON.stringify({ action: 'presence_heartbeat', ...(chat ? { chat } : {}), typing }),
    })
  },
  /** Toggles per-chat opt-out ("Don't answer for me") for 5-minute idle coordinator auto-replies. */
  setIdleTakeoverOptOut(base: Base, chat: string, disabled: boolean): RemoteCommand {
    return make(base, takeoverOptOutChatPrefix + chat, 'control', {
      text: JSON.stringify({ action: 'set_idle_takeover_opt_out', chat, disabled }),
    })
  },
  /** Sends a privacy-safe batch of Web UI interaction events to the Mac's local UX ledger. */
  uiActions(base: Base, session: string, events: unknown[]): RemoteCommand {
    return make(base, uiActionsChatPrefix + session, 'control', {
      text: JSON.stringify({ action: 'ui_actions', events }),
    })
  },
  /** Starts a new conversation with the Overview coordinator; its chat is `webChatID(command.id)`. `expectedChatID` is the
   *  coordinator chat on screen, which the Mac archives; the Mac refuses the command when it has another one.
   *  `agent` is one of `RemoteProject.coordinatorAgents`; without it the coordinator keeps its agent. */
  startCoordinator(base: Base, text: string, expectedChatID?: string | null, agent?: string): RemoteCommand {
    return make(base, coordinatorStartChat, 'control', { text: coordinatorStartText(text, expectedChatID, agent) })
  },
  /** Gives the coordinator another agent; the Mac archives its conversation. `chat` is the coordinator chat on screen. */
  setCoordinatorAgent(base: Base, agent: string, chat?: string | null): RemoteCommand {
    return make(base, coordinatorAgentPrefix + base.project.toLowerCase(), 'control', {
      text: JSON.stringify({ action: 'set_coordinator_agent', agent, ...(chat ? { chat } : {}) }),
    })
  },
  /** Turns the coordinator's autonomy off. The Mac refuses `true`, which needs `enable_autonomy`. */
  setAutonomyEnabled(base: Base, enabled: boolean): RemoteCommand {
    return make(base, autonomyEnabledPrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'set_autonomy_enabled', enabled }) })
  },
  /** Lowers the project's autonomy mode. The Mac refuses a higher one, which needs `raise_project_autonomy_mode`. */
  setProjectAutonomyMode(base: Base, mode: ProjectAutonomyMode): RemoteCommand {
    return make(base, autonomyModePrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'set_project_autonomy_mode', input: mode }) })
  },
  /** Gives the finished and stuck autonomous tasks of the project, or of all projects, to one chat; it merges nothing.
   *  A new chat is `webChatID(command.id)`; a chat that already has the same tasks stays (`RemoteAutonomyState.triageChats`). */
  handOffAutonomousTasks(base: Base, allProjects: boolean): RemoteCommand {
    const scope = allProjects ? allProjectsScope : base.project.toLowerCase()
    return make(base, autonomyHandoffPrefix + scope, 'control', { text: JSON.stringify({ action: 'hand_off_autonomous_tasks', scope }) })
  },
  /** Settles a waiting chat (`reply`, `failed`, `coordinatorPaused`, or `important` with `resolved`) without sending a message to it. */
  dismissChatWaiting(base: Base, chat: string, resolved = true): RemoteCommand {
    return make(base, chatWaitingPrefix + chat, 'control', { text: JSON.stringify({ action: 'dismiss_chat_waiting', chat, resolved }) })
  },
  /** Sends one offered quick-reply option from `TurnCheck.question` to a waiting chat, guarded by `checkedAt`. */
  answerChatQuestion(base: Base, chat: string, option: string, checkedAt: string): RemoteCommand {
    return make(base, chatAnswerPrefix + chat, 'control', { text: JSON.stringify({ action: 'answer_chat_question', chat, input: option, digest: checkedAt }) })
  },
  /** Refreshes account limits on the Mac for one provider (`codex`, `claude`, `antigravity`) or all installed providers when omitted. */
  refreshAccountLimits(base: Base, provider?: string | null): RemoteCommand {
    const target = provider?.trim() || ''
    const payload = target ? { action: 'refresh_account_limits', input: target } : { action: 'refresh_account_limits' }
    return make(base, accountLimitsChatPrefix + (target || allAccountLimits), 'control', { text: JSON.stringify(payload) })
  },
  /** Starts a backup of the Mac's databases. */
  runBackupNow(base: Base): RemoteCommand {
    return make(base, backupNowChat, 'control', { text: JSON.stringify({ action: 'run_backup_now' }) })
  },
  /** Replaces the non-secret backup settings. */
  configureBackup(base: Base, config: RemoteBackupConfig): RemoteCommand {
    return make(base, backupConfigChat, 'control', { text: JSON.stringify({ action: 'configure_backup', backupConfig: normalizeBackupConfig(config) }) })
  },
  /** Brings the session of a chat back from Google Drive; `RemoteChat.coldSession` reports the result. */
  restoreColdSession(base: Base, chat: string): RemoteCommand {
    return make(base, restoreColdSessionPrefix + chat, 'control', { text: JSON.stringify({ action: 'restore_cold_session', chat }) })
  },
  /** Moves the sessions of old chats to Google Drive now, also while the nightly run is off. */
  runColdOffloadNow(base: Base): RemoteCommand {
    return coldOffload(base, 'run_cold_offload_now')
  },
  /** Stops the running offload; the sessions that are already in Google Drive stay there. */
  cancelColdOffload(base: Base): RemoteCommand {
    return coldOffload(base, 'cancel_cold_offload')
  },
  /** Lets the Mac try the chats again that it gave up on. */
  resetSkippedColdSessions(base: Base): RemoteCommand {
    return coldOffload(base, 'reset_skipped_cold_sessions')
  },
  /** Requests an immediate live progress digest refresh on the Mac for the observed running turn. */
  refreshProgress(base: Base, chat: string, turnID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: progressRefreshPrefix + turnID })
  },
  /** Dismisses a non-running cross-review tracker on the Mac and clears its saved artifacts. */
  dismissCrossReview(base: Base, chat: string, reviewID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: crossReviewDismissPrefix + reviewID })
  },
  /** Dismisses a staged handoff confirmation card (`HandoffProposal`) on the Mac. */
  dismissHandoff(base: Base, chat: string, proposalID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: handoffDismissPrefix + proposalID })
  },
  /** Collapses or expands a staged handoff card (`HandoffProposal`) without dismissing it. */
  setHandoffHidden(base: Base, chat: string, proposalID: string, hidden: boolean): RemoteCommand {
    return make(base, handoffHiddenChatPrefix + proposalID, 'control', {
      text: JSON.stringify({ action: 'set_handoff_hidden', chat, proposalID, hidden }),
    })
  },
  /** Hides the project in the Mac's sidebar or shows it again. */
  setProjectHidden(base: Base, hidden: boolean): RemoteCommand {
    return make(base, projectHiddenPrefix + base.project.toLowerCase(), 'control', { text: JSON.stringify({ action: 'set_project_hidden', hidden }) })
  },
  /** Takes a right away from the project. `value` is the role, add-on, folder or access set. */
  narrowProjectAccess(base: Base, operation: NarrowingOperation, value: string): RemoteCommand {
    return make(base, projectNarrowPrefix + base.project.toLowerCase(), 'control', {
      text: JSON.stringify({ action: 'narrow_project_access', cardAction: operation, input: value }),
    })
  },
  /** Launches a staged handoff confirmation card (`HandoffProposal`) on the Mac. */
  launchHandoff(base: Base, chat: string, payload: RemoteHandoffLaunch): RemoteCommand {
    const clean: RemoteHandoffLaunch = {
      id: payload.id,
      project: payload.project,
      agent: payload.agent,
      title: payload.title,
      prompt: payload.prompt,
    }
    if (payload.role) clean.role = payload.role
    if (payload.model) clean.model = payload.model
    if (payload.effort) clean.effort = payload.effort
    if (payload.useDefaultModel != null) clean.useDefaultModel = payload.useDefaultModel
    if (payload.roleAddOns != null) clean.roleAddOns = payload.roleAddOns
    if (payload.skipVerifyBuild != null) clean.skipVerifyBuild = payload.skipVerifyBuild
    if (payload.worktree) clean.worktree = true
    return make(base, chat, 'queue', { text: handoffLaunchPrefix + JSON.stringify(clean) })
  },
  /** Enables, disables, resumes, or re-approves `/handoff-plan` auto-advance on the Mac. */
  handoffPlanAuto(base: Base, chat: string, payload: RemoteHandoffPlanAuto): RemoteCommand {
    const clean: RemoteHandoffPlanAuto = {
      planID: payload.planID.toLowerCase(),
      action: payload.action,
    }
    if (payload.planDigest) clean.planDigest = payload.planDigest.toLowerCase()
    if (payload.agent) clean.agent = payload.agent
    if (payload.model) clean.model = payload.model
    if (payload.effort) clean.effort = payload.effort
    if (payload.useDefaultModel != null) clean.useDefaultModel = payload.useDefaultModel
    if (payload.roleAddOns != null) clean.roleAddOns = payload.roleAddOns
    if (payload.stepSelections && payload.stepSelections.length > 0) {
      clean.stepSelections = payload.stepSelections.map((item) => {
        const entry: NonNullable<RemoteHandoffPlanAuto['stepSelections']>[number] = {
          stepID: item.stepID.toLowerCase(),
        }
        if (item.agent) entry.agent = item.agent
        if (item.model) entry.model = item.model
        if (item.effort) entry.effort = item.effort
        if (item.useDefaultModel != null) entry.useDefaultModel = item.useDefaultModel
        if (item.roleAddOns != null) entry.roleAddOns = item.roleAddOns
        if (item.skipVerifyBuild != null) entry.skipVerifyBuild = item.skipVerifyBuild
        return entry
      })
    }
    if (payload.openChat != null) clean.openChat = payload.openChat
    return make(base, chat, 'queue', { text: handoffPlanAutoPrefix + JSON.stringify(clean) })
  },
  /** Updates a pending step's model, reasoning effort, and/or add-ons on the Mac. */
  handoffPlanStepConfig(base: Base, chat: string, payload: RemoteHandoffPlanStepConfig): RemoteCommand {
    const clean: RemoteHandoffPlanStepConfig = {
      planID: payload.planID.toLowerCase(),
      stepID: payload.stepID.toLowerCase(),
    }
    if (payload.agent) clean.agent = payload.agent
    if (payload.model) clean.model = payload.model
    if (payload.effort) clean.effort = payload.effort
    if (payload.useDefaultModel != null) clean.useDefaultModel = payload.useDefaultModel
    if (payload.useDefaultEffort != null) clean.useDefaultEffort = payload.useDefaultEffort
    if (payload.roleAddOns != null) clean.roleAddOns = payload.roleAddOns
    if (payload.inheritProjectAddOns != null) clean.inheritProjectAddOns = payload.inheritProjectAddOns
    if (payload.skipVerifyBuild != null) clean.skipVerifyBuild = payload.skipVerifyBuild
    return make(base, chat, 'queue', { text: handoffPlanStepConfigPrefix + JSON.stringify(clean) })
  },
  /** Pauses `/handoff-plan` auto-advance and cancels any active 5-second countdown on the Mac. */
  handoffPlanPause(base: Base, chat: string, planID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: handoffPlanPausePrefix + planID.toLowerCase() })
  },
  /** Cancels a `/handoff-plan` on the Mac. */
  handoffPlanCancel(base: Base, chat: string, planID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: handoffPlanCancelPrefix + planID.toLowerCase() })
  },
  /** Recovers, restores, skips or returns a plan step. No action launches a step. `chat` may be any chat of the plan. */
  handoffPlanStepAction(base: Base, chat: string, { planID, stepID, action }: RemoteHandoffPlanStepAction): RemoteCommand {
    const clean: RemoteHandoffPlanStepAction = { planID: planID.toLowerCase(), stepID: stepID.toLowerCase(), action }
    return make(base, chat, 'queue', { text: handoffPlanStepActionPrefix + JSON.stringify(clean) })
  },
  /** Takes a plan out of the plan queue. */
  handoffPlanDequeue(base: Base, chat: string, planID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: handoffPlanDequeuePrefix + planID.toLowerCase() })
  },
  /** Closes an unfinished plan; the Mac can restore it. */
  handoffPlanClose(base: Base, chat: string, planID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: handoffPlanClosePrefix + planID.toLowerCase() })
  },
  /** Starts the first step of a queued plan now. The Mac answers with the ID of the new chat as the command's status. */
  handoffPlanLaunchQueued(base: Base, chat: string, planID: string): RemoteCommand {
    return make(base, chat, 'queue', { text: handoffPlanLaunchQueuedPrefix + planID.toLowerCase() })
  },
  /** Sets whether all steps of a plan share one branch. A change of an approved plan pauses its auto-advance. */
  handoffPlanDeliveryPolicy(base: Base, chat: string, { planID, deliveryPolicy }: RemoteHandoffPlanDeliveryPolicy): RemoteCommand {
    const clean: RemoteHandoffPlanDeliveryPolicy = { planID: planID.toLowerCase(), deliveryPolicy }
    return make(base, chat, 'queue', { text: handoffPlanDeliveryPolicyPrefix + JSON.stringify(clean) })
  },
  /** Manually marks the current step complete and stages the next step card on the Mac. */
  handoffPlanStageNext(base: Base, chat: string, payload: RemoteHandoffPlanStageNext): RemoteCommand {
    const clean: RemoteHandoffPlanStageNext = {
      planID: payload.planID.toLowerCase(),
      stepID: payload.stepID.toLowerCase(),
    }
    if (payload.summary) clean.summary = payload.summary
    return make(base, chat, 'queue', { text: handoffPlanStageNextPrefix + JSON.stringify(clean) })
  },
  /** Answers a question or form with the exact request handle it was published with. */
  answer(base: Base, chat: string, interaction: string, answers: Record<string, string>): RemoteCommand {
    return make(base, chat, 'answer', { approval: interaction, answers })
  },
  /** Answers a form that is too large for `answer`, after all of it was loaded; `digest` names what the user saw. */
  answerInteraction(base: Base, chat: string, interaction: string, digest: string, answers: Record<string, string>): RemoteCommand {
    return make(base, interactionAnswerPrefix + chat, 'control', { text: JSON.stringify({ action: 'answer_interaction', chat, interaction, digest, answers }) })
  },
  /** A new web chat: the chat ID is `web:<command id>`. */
  create(base: Base, text: string, options: RemoteChatOptions): RemoteCommand {
    const id = newCommandID()
    const clean: RemoteChatOptions = { model: options.model }
    if (options.effort) clean.effort = options.effort
    if (options.role) clean.role = options.role
    if (options.addOns != null) clean.addOns = [...options.addOns]
    return make(base, webChatID(id), 'create', { text, settings: { options: clean } }, id)
  },
  /** Starts an archive search chat on the Mac; its answers carry `switchboard-chat:` links. */
  search(base: Base, text: string): RemoteCommand {
    const id = newCommandID()
    return make(base, webChatID(id), 'search', { text }, id)
  },
  original(base: Base, chat: string, id: string): RemoteCommand {
    return make(base, chat, 'file', { text: 'original:' + id })
  },
  /** Brings an existing app chat back to the web. */
  restore(base: Base, chat: string): RemoteCommand {
    return make(base, chat, 'restore')
  },
  /** Changes model, role or add-ons of an idle chat, mirroring `RemoteCommand.configure`. */
  configure(base: Base, chat: string, options: RemoteChatOptions, expected: RemoteChatSettings): RemoteCommand {
    const next: RemoteChatOptions = { model: options.model }
    if (options.access != null) next.access = options.access
    if (options.role != null) next.role = options.role
    const seen: RemoteChatOptions = { model: expected.options.model }
    if (expected.options.access != null) seen.access = expected.options.access
    if (expected.options.role != null) seen.role = expected.options.role
    if (options.effort != null && options.effort !== expected.options.effort) {
      next.effort = options.effort
      if (expected.options.effort != null) seen.effort = expected.options.effort
    }

    const nextAddOns = options.addOns
    const seenAddOns = expected.options.addOns
    const sameAddOns = nextAddOns != null && seenAddOns != null
      && nextAddOns.length === seenAddOns.length
      && new Set(nextAddOns).size === new Set(seenAddOns).size
      && nextAddOns.every((id) => seenAddOns.includes(id))
    if (expected.addOns != null && nextAddOns != null && !sameAddOns) {
      next.addOns = [...nextAddOns]
      seen.addOns = seenAddOns ? [...seenAddOns] : []
    }
    return make(base, chat, 'configure', {
      settings: { options: next, expected: seen, expectedProjectAccess: expected.projectAccess },
    })
  },
}

function coldOffload(base: Base, action: string): RemoteCommand {
  return make(base, coldOffloadChats.get(action)!, 'control', { text: JSON.stringify({ action }) })
}

function fail(reason: string): never {
  throw new InvalidCommandError(reason)
}

export type BackupConfigField = 'endpoint' | 'bucket' | 'region' | 'prefix' | 'nightlyHour' | 'googleDriveRootPath' | 'remoteRetentionDays' | 'coldOffloadInactivityDays'

/** Mirrors `SQLiteBackupConfig.normalized()`, but keeps invalid numbers for validation. Copies the known fields only, and the optional ones only when they are set. */
export function normalizeBackupConfig(config: RemoteBackupConfig): RemoteBackupConfig {
  const prefix = config.prefix.trim().replace(/^\/+/, '') || 'switchboard-backups/'
  return {
    localEnabled: config.localEnabled,
    remoteEnabled: config.remoteEnabled,
    endpoint: config.endpoint.trim().replace(/\/+$/, ''),
    bucket: config.bucket.trim(),
    region: config.region.trim() || 'auto',
    prefix: prefix.endsWith('/') ? prefix : prefix + '/',
    nightlyHour: config.nightlyHour,
    ...(config.remoteProvider != null && { remoteProvider: config.remoteProvider }),
    ...(config.googleDriveRootPath != null && { googleDriveRootPath: config.googleDriveRootPath.replace(/^[\s/]+|[\s/]+$/g, '') || 'Switchboard' }),
    ...(config.remoteRetentionDays != null && { remoteRetentionDays: config.remoteRetentionDays }),
    ...(config.coldOffloadEnabled != null && { coldOffloadEnabled: config.coldOffloadEnabled }),
    ...(config.coldOffloadInactivityDays != null && { coldOffloadInactivityDays: config.coldOffloadInactivityDays }),
  }
}

function isHTTPSOrigin(value: string): boolean {
  const match = /^https:\/\/([a-z0-9.-]{1,253})(?::(\d{1,5}))?$/i.exec(value)
  if (!match) return false
  const labels = match[1].split('.')
  return labels.length >= 2 && labels.every((label) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(label))
    && (match[2] === undefined || (Number(match[2]) >= 1 && Number(match[2]) <= 65_535))
}

const isDayCount = (value: number) => Number.isInteger(value) && value >= 1 && value <= 3650

/** The first field that `SQLiteBackupConfig.validated()` refuses. An empty endpoint and bucket are allowed while S3 uploads are off. */
export function invalidBackupField(config: RemoteBackupConfig): BackupConfigField | null {
  if (!Number.isInteger(config.nightlyHour) || config.nightlyHour < 0 || config.nightlyHour > 23) return 'nightlyHour'
  const { remoteEnabled, endpoint, bucket, region, prefix, remoteProvider, googleDriveRootPath, remoteRetentionDays, coldOffloadInactivityDays } = normalizeBackupConfig(config)
  if (remoteRetentionDays != null && !isDayCount(remoteRetentionDays)) return 'remoteRetentionDays'
  if (coldOffloadInactivityDays != null && !isDayCount(coldOffloadInactivityDays)) return 'coldOffloadInactivityDays'
  const needsS3 = remoteEnabled && remoteProvider !== 'google_drive'
  if ((needsS3 || endpoint) && !isHTTPSOrigin(endpoint)) return 'endpoint'
  if ((needsS3 || bucket) && (!/^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$/.test(bucket) || bucket.includes('..'))) return 'bucket'
  if (!/^[a-z0-9-]{1,32}$/.test(region)) return 'region'
  if (!/^[A-Za-z0-9/_.-]{1,128}$/.test(prefix) || prefix.includes('..') || prefix.includes('//')) return 'prefix'
  if (googleDriveRootPath != null && (!/^[\p{L}\p{N}/_. -]{1,128}$/u.test(googleDriveRootPath)
    || googleDriveRootPath.split('/').some((folder) => ['', '.', '..'].includes(folder)))) return 'googleDriveRootPath'
  return null
}

type BackupOptionalField = 'remoteProvider' | 'googleDriveRootPath' | 'remoteRetentionDays' | 'coldOffloadEnabled' | 'coldOffloadInactivityDays'
const backupConfigTypes: Record<Exclude<keyof RemoteBackupConfig, BackupOptionalField>, string> = {
  localEnabled: 'boolean', remoteEnabled: 'boolean', endpoint: 'string', bucket: 'string', region: 'string', prefix: 'string', nightlyHour: 'number',
}
const backupOptionalTypes: Record<BackupOptionalField, string> = {
  remoteProvider: 'string', googleDriveRootPath: 'string', remoteRetentionDays: 'number', coldOffloadEnabled: 'boolean', coldOffloadInactivityDays: 'number',
}

/** Only the known fields: anything else, such as a key, must not reach the cloud queue. */
function isBackupConfig(value: unknown): value is RemoteBackupConfig {
  if (typeof value !== 'object' || value === null) return false
  const fields = value as Record<string, unknown>
  const types: Record<string, string> = { ...backupConfigTypes, ...backupOptionalTypes }
  return Object.keys(backupConfigTypes).every((key) => Object.hasOwn(fields, key))
    && Object.entries(fields).every(([key, field]) => Object.hasOwn(types, key) && typeof field === types[key])
    && (fields.remoteProvider === undefined || fields.remoteProvider === 's3' || fields.remoteProvider === 'google_drive')
}

function validateOptions(options: RemoteChatOptions | null | undefined): void {
  if (!options || typeof options.model !== 'string') fail('settings.options')
  if (!options.model || utf8Length(options.model) > limits.modelBytes) fail('model')
  if (options.effort != null && (!options.effort || utf8Length(options.effort) > limits.effortBytes)) fail('effort')
  if (options.role != null && (!options.role || utf8Length(options.role) > limits.roleBytes)) fail('role')
  if (options.addOns != null) {
    const addOns = options.addOns
    if (addOns.length > limits.addOnLimit || new Set(addOns).size !== addOns.length
      || !addOns.every((id) => id.length > 0 && utf8Length(id) <= limits.addOnBytes)) fail('addOns')
  }
}

/** Client-side mirror of `RemoteCommand.validate()` plus the web kinds. Throws `InvalidCommandError`. */
export function validateCommand(command: RemoteCommand): void {
  const { kind, text, approval, turn, settings, answers } = command
  if (!isUUID(command.id) || !isUUID(command.project) || !isUUID(command.device)) fail('identity')
  if (!command.owner) fail('owner')
  if (!command.chat || command.chat.length > limits.chatLength) fail('chat')
  if (utf8Length(text) > limits.textBytes) fail('text too long')
  if (!kinds.has(kind)) fail('kind')
  if (command.status !== 'pending') fail('status')
  if (messageKinds.has(kind) && text.trim() === '' && !command.photos?.length && !command.attachment_ids?.length) fail('empty message')
  if (['allow', 'deny', 'answer'].includes(kind) && !isUUID(approval)) fail('approval')
  if (kind === 'allow' && text.includes(':')) {
    const [scope, digest, ...rest] = text.split(':')
    if (!(Object.values(fullApprovalScopes) as string[]).includes(scope!) || !isValidSHA256Hex(digest) || rest.length > 0) fail('full approval')
  }
  if (turn != null && utf8Length(turn) > limits.turnBytes) fail('turn')
  const photos = command.photos ?? []
  if (photos.length > 4 || (photos.length > 0 && !messageKinds.has(kind)) || new Set(photos.map(p => p.id)).size !== photos.length) fail('photos')
  for (const photo of photos) {
    if (!isUUID(photo.id) || !/^[A-Za-z0-9+/]+={0,2}$/.test(photo.data) || photo.data.length % 4 !== 0 || photo.data.length > 699052) fail('photo')
    const bytes = atob(photo.data)
    if (bytes.length > 524288 || !bytes.startsWith('\xff\xd8\xff')) fail('photo')
  }
  if (kind === 'answer') {
    if (!answers || text !== '' || turn != null || settings != null) fail('answer')
    const entries = Object.entries(answers)
    if (entries.length > limits.questionLimit) fail('answers count')
    let total = 0
    for (const [key, value] of entries) {
      if (typeof value !== 'string' || !key || utf8Length(key) > limits.answerKeyBytes || utf8Length(value) > limits.answerBytes) fail('answer value')
      total += utf8Length(key) + utf8Length(value)
    }
    if (total > limits.answersTotalBytes) fail('answers size')
  } else if (answers != null) fail('answers')
  if (kind === 'control') {
    let action: unknown, input: unknown, chat: unknown, proposalID: unknown, hidden: unknown, backupConfig: unknown, confirmed: unknown, model: unknown, effort: unknown, projectOnly: unknown, digest: unknown, enabled: unknown, cardAction: unknown, interaction: unknown, formAnswers: unknown, job: unknown, request: unknown, agent: unknown, scope: unknown, language: unknown,
      decisionID: unknown, overrideReason: unknown, id: unknown, episodeKey: unknown, runID: unknown, planAction: unknown, mode: unknown, deliveryBoundary: unknown
    try {
      ({ action, input, chat, proposalID, hidden, backupConfig, confirmed, model, effort, projectOnly, digest, enabled, cardAction, interaction, answers: formAnswers, job, request, agent, scope, language,
        decisionID, overrideReason, id, episodeKey, runID, planAction, mode, deliveryBoundary } = (JSON.parse(text) as Record<string, unknown> | null) ?? {})
    } catch {
      fail('control json')
    }
    if (typeof action !== 'string' || !/^[a-z][a-z0-9_]{0,39}$/.test(action) || utf8Length(text) > limits.controlBytes
      || approval != null || turn != null || settings != null || (command.attachment_ids?.length ?? 0) > 0) fail('control')
    if (action === 'start_coordinator' && (command.chat !== coordinatorStartChat || typeof input !== 'string' || input.trim() === ''
      || (chat !== undefined && (typeof chat !== 'string' || chat === '')) || (agent !== undefined && (typeof agent !== 'string' || agent === '')))) fail('coordinator start')
    if (action === 'set_coordinator_agent' && (typeof agent !== 'string' || agent === '' || (chat !== undefined && (typeof chat !== 'string' || chat === '')))) fail('coordinator agent')
    if (action === 'set_autonomy_enabled' && typeof enabled !== 'boolean') fail('autonomy enabled')
    if (action === 'set_project_autonomy_mode' && !(projectAutonomyModes as readonly unknown[]).includes(input)) fail('autonomy mode')
    if (action === 'hand_off_autonomous_tasks' && ((scope !== allProjectsScope && scope !== command.project.toLowerCase())
      || command.chat !== autonomyHandoffPrefix + scope)) fail('autonomy handoff')
    if (action === 'set_handoff_hidden' && (!isValidHandoffID(typeof proposalID === 'string' ? proposalID : null)
      || command.chat !== handoffHiddenChatPrefix + proposalID
      || typeof chat !== 'string' || chat === ''
      || typeof hidden !== 'boolean')) fail('handoff hidden')
    if (action === 'set_project_hidden' && (typeof hidden !== 'boolean'
      || command.chat !== projectHiddenPrefix + command.project.toLowerCase())) fail('project hidden')
    if (action === 'set_default_model' && (command.chat !== defaultModelPrefix + command.project.toLowerCase()
      || typeof projectOnly !== 'boolean'
      || typeof model !== 'string' || model.trim() === '' || utf8Length(model) > limits.modelBytes
      || (effort != null && (typeof effort !== 'string' || utf8Length(effort) > limits.effortBytes)))) fail('default model')
    const chatPrefix = chatControlPrefixes.get(action)
    if (chatPrefix !== undefined && (typeof chat !== 'string' || chat === '' || command.chat !== chatPrefix + chat)) fail('chat control')
    if (action === 'retry_stuck_turn' && (typeof digest !== 'string' || digest === '' || utf8Length(digest) > limits.turnBytes)) fail('retry stuck turn')
    if (action === 'limit_resume' && !limitResumeChoices.has(input)) fail('limit resume')
    if (action === 'stop_background_task' && input !== undefined && (typeof input !== 'string' || input === '' || [...input].length > limits.taskIDLength)) fail('stop task')
    if (action === 'answer_interaction' && (!isUUID(typeof interaction === 'string' ? interaction : null)
      || !isValidSHA256Hex(typeof digest === 'string' ? digest : null)
      || typeof formAnswers !== 'object' || formAnswers === null || Array.isArray(formAnswers)
      || !Object.values(formAnswers).every((value) => typeof value === 'string' && utf8Length(value) <= limits.answerBytes))) fail('answer interaction')
    const projectPrefix = projectControlPrefixes.get(action)
    if (projectPrefix !== undefined && command.chat !== projectPrefix + command.project.toLowerCase()) fail('project control')
    if (action === 'set_turn_progress_auto_summary' && typeof enabled !== 'boolean') fail('auto summary')
    if (action === 'set_language' && language !== 'ru' && language !== 'en') fail('language')
    if (action === 'narrow_project_access' && (!(narrowingOperations as readonly unknown[]).includes(cardAction)
      || typeof input !== 'string' || input === '' || utf8Length(input) > limits.narrowingValueBytes || asciiControlPattern.test(input))) fail('narrow project access')
    if (action === 'dismiss_host_notice' && ((input !== 'error' && input !== 'warning') || (digest !== undefined && typeof digest !== 'string'))) fail('host notice')
    if (action === 'dismiss_host_health_alert' && (typeof digest !== 'string' || digest === '')) fail('host health')
    if (action === 'dismiss_pool_failure' && (typeof digest !== 'string' || digest === '')) fail('pool failure')
    if (action === 'flush_verification_pool' && !isValidSHA256Hex(typeof digest === 'string' ? digest : null)) fail('flush pool')
    if (action === 'assistant_briefing_dismiss') {
      const entry = dismissedEntry(scope, id, episodeKey)
      if (typeof entry !== 'string' || entry === '' || command.chat !== assistantDismissPrefix + entry || (projectOnly !== undefined && typeof projectOnly !== 'boolean')) fail('assistant dismiss')
    }
    if (action === 'assistant_plan_action' && (typeof runID !== 'string' || !isUUID(runID) || command.chat !== assistantPlanPrefix + runID.toLowerCase()
      || !assistantPlanActions.has(planAction) || typeof digest !== 'string' || digest === '')) fail('assistant plan')
    if (action === 'assistant_decision_feedback' && (typeof decisionID !== 'string' || !isUUID(decisionID) || command.chat !== assistantDecisionPrefix + decisionID.toLowerCase()
      || !isAssistantFeedback(input) || (overrideReason !== undefined && (typeof overrideReason !== 'string' || [...overrideReason].length > limits.assistantFeedbackLength)))) fail('assistant feedback')
    if (action === 'assistant_redo_decision' && (typeof decisionID !== 'string' || !isUUID(decisionID) || command.chat !== assistantRedoPrefix + decisionID.toLowerCase()
      || !isAssistantFeedback(input) || !isValidSHA256Hex(typeof digest === 'string' ? digest : null))) fail('assistant redo')
    if (action === 'set_assistant_mode' && !assistantModes.has(mode)) fail('assistant mode')
    if (action === 'set_offline_backlog_worker' && typeof enabled !== 'boolean') fail('offline backlog worker')
    if (action === 'set_project_delivery_boundary' && !(projectDeliveryBoundaries as readonly unknown[]).includes(deliveryBoundary)) fail('delivery boundary')
    if (action === 'set_assistant_project_enabled' && typeof enabled !== 'boolean') fail('assistant project')
    const jobControl = jobControls.get(action)
    if (jobControl) {
      const id = jobControl.id === 'job' ? job : request
      if (typeof job !== 'string' || !isUUID(job) || typeof id !== 'string' || !isUUID(id) || command.chat !== jobControl.prefix + id.toLowerCase()) fail('job control')
      if (action === 'toggle_job' && typeof enabled !== 'boolean') fail('toggle job')
    }
    if (action === 'delete_chat' && confirmed !== true) fail('unconfirmed delete')
    if (action === 'refresh_account_limits') {
      const validTarget = input === undefined || (typeof input === 'string' && /^[a-z0-9._-]{1,64}$/i.test(input))
      const expectedChat = accountLimitsChatPrefix + (typeof input === 'string' ? input : allAccountLimits)
      if (!validTarget || command.chat !== expectedChat) fail('refresh account limits')
    }
    if (action === 'run_backup_now' && (command.chat !== backupNowChat || backupConfig !== undefined)) fail('run backup')
    if (action === 'configure_backup' && (command.chat !== backupConfigChat || !isBackupConfig(backupConfig)
      || invalidBackupField(backupConfig) !== null)) fail('configure backup')
    const offloadChat = coldOffloadChats.get(action)
    if (offloadChat !== undefined && command.chat !== offloadChat) fail('cold offload')
  }
  if (kind === 'interrupt' && !turn) fail('interrupt turn')
  if ((kind === 'queue' || kind === 'interrupt') && approval != null) fail('approval')
  if (kind === 'queue' && text.startsWith(chatReadPrefix)) {
    const completionID = text.slice(chatReadPrefix.length)
    if (!completionID.trim() || utf8Length(completionID) > limits.unreadCompletionIDBytes
      || /[\u0000-\u001f\u007f]/.test(completionID)
      || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('chatRead')
    }
  }
  if (kind === 'queue' && text.startsWith(attentionResolvePrefix)) {
    const rawID = text.slice(attentionResolvePrefix.length)
    if (!isUUID(rawID) || command.chat !== attentionChatPrefix + rawID.toLowerCase()
      || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('attention')
    }
  }
  if (kind === 'queue' && text.startsWith(progressRefreshPrefix)) {
    const requestedTurn = text.slice(progressRefreshPrefix.length)
    if (!requestedTurn.trim() || utf8Length(requestedTurn) > limits.turnBytes || requestedTurn.includes('\n') || requestedTurn.includes('\0')
      || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('progress')
    }
  }
  if (kind === 'queue' && text.startsWith(crossReviewDismissPrefix)) {
    const reviewID = text.slice(crossReviewDismissPrefix.length)
    if (!reviewID.trim() || utf8Length(reviewID) > limits.turnBytes || reviewID.includes('\n') || reviewID.includes('\0')
      || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('crossReview')
    }
  }
  if (kind === 'queue' && text.startsWith(handoffDismissPrefix)) {
    const proposalID = text.slice(handoffDismissPrefix.length)
    if (!isValidHandoffID(proposalID) || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('handoff dismiss')
    }
  }
  if (kind === 'queue' && text.startsWith(handoffLaunchPrefix)) {
    if (turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('handoff launch')
    }
    let parsed: Partial<RemoteHandoffLaunch>
    try {
      parsed = JSON.parse(text.slice(handoffLaunchPrefix.length)) as Partial<RemoteHandoffLaunch>
    } catch {
      fail('handoff launch json')
    }
    if (!parsed || typeof parsed !== 'object'
      || !isValidHandoffID(parsed.id)
      || !isUUID(parsed.project)
      || typeof parsed.agent !== 'string' || !parsed.agent || utf8Length(parsed.agent) > limits.handoffAgentBytes
      || (parsed.role != null && (typeof parsed.role !== 'string' || !parsed.role || utf8Length(parsed.role) > limits.roleBytes))
      || (parsed.useDefaultModel != null && typeof parsed.useDefaultModel !== 'boolean')
      || (parsed.useDefaultModel === true && (parsed.model != null || parsed.effort != null))
      || (parsed.model != null && !isValidSelectionField(parsed.model, limits.modelBytes))
      || (parsed.effort != null && !isValidSelectionField(parsed.effort, limits.effortBytes))
      || (parsed.roleAddOns != null && !isValidRoleAddOns(parsed.roleAddOns))
      || (parsed.skipVerifyBuild != null && typeof parsed.skipVerifyBuild !== 'boolean')
      || typeof parsed.title !== 'string' || parsed.title.trim() === '' || [...parsed.title.trim()].length > limits.handoffTitleLength
      || typeof parsed.prompt !== 'string' || parsed.prompt.trim() === '' || utf8Length(parsed.prompt.trim()) > limits.handoffPromptBytes
      || (parsed.worktree != null && typeof parsed.worktree !== 'boolean')) {
      fail('handoff launch payload')
    }
  }
  if (kind === 'queue' && text.startsWith(handoffPlanAutoPrefix)) {
    if (turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('handoff plan auto')
    }
    let parsed: Partial<RemoteHandoffPlanAuto>
    try {
      parsed = JSON.parse(text.slice(handoffPlanAutoPrefix.length)) as Partial<RemoteHandoffPlanAuto>
    } catch {
      fail('handoff plan auto json')
    }
    if (!parsed || typeof parsed !== 'object'
      || !isUUID(parsed.planID)
      || typeof parsed.action !== 'string' || !handoffPlanAutoActions.has(parsed.action)
      || (parsed.openChat != null && typeof parsed.openChat !== 'boolean')
      || (parsed.useDefaultModel != null && typeof parsed.useDefaultModel !== 'boolean')) {
      fail('handoff plan auto payload')
    }
    if (parsed.action === 'enable' || parsed.action === 'reapprove') {
      if (!isValidSHA256Hex(parsed.planDigest)
        || typeof parsed.agent !== 'string' || !parsed.agent || utf8Length(parsed.agent) > limits.handoffAgentBytes
        || (parsed.useDefaultModel === true && (parsed.model != null || parsed.effort != null))
        || (parsed.model != null && !isValidSelectionField(parsed.model, limits.modelBytes))
        || (parsed.effort != null && !isValidSelectionField(parsed.effort, limits.effortBytes))
        || (parsed.roleAddOns != null && !isValidRoleAddOns(parsed.roleAddOns))) {
        fail('handoff plan auto payload')
      }
      if (parsed.stepSelections != null) {
        if (!Array.isArray(parsed.stepSelections) || parsed.stepSelections.length > 15) {
          fail('handoff plan auto stepSelections')
        }
        const seen = new Set<string>()
        for (const item of parsed.stepSelections) {
          if (!item || typeof item !== 'object'
            || !isUUID(item.stepID)
            || seen.has(item.stepID.toLowerCase())
            || (item.agent != null && (typeof item.agent !== 'string' || !item.agent || utf8Length(item.agent) > limits.handoffAgentBytes))
            || (item.useDefaultModel != null && typeof item.useDefaultModel !== 'boolean')
            || (item.useDefaultModel === true && (item.model != null || item.effort != null))
            || (item.model != null && !isValidSelectionField(item.model, limits.modelBytes))
            || (item.effort != null && !isValidSelectionField(item.effort, limits.effortBytes))
            || (item.roleAddOns != null && !isValidRoleAddOns(item.roleAddOns))
            || (item.skipVerifyBuild != null && typeof item.skipVerifyBuild !== 'boolean')) {
            fail('handoff plan auto step selection')
          }
          seen.add(item.stepID.toLowerCase())
        }
      }
    } else if (parsed.action === 'resume') {
      if (!isValidSHA256Hex(parsed.planDigest)
        || parsed.model != null || parsed.effort != null || parsed.useDefaultModel != null
        || parsed.roleAddOns != null || parsed.stepSelections != null) {
        fail('handoff plan auto payload')
      }
    } else {
      if ((parsed.planDigest != null && !isValidSHA256Hex(parsed.planDigest))
        || parsed.model != null || parsed.effort != null || parsed.useDefaultModel != null
        || parsed.roleAddOns != null || parsed.stepSelections != null) {
        fail('handoff plan auto payload')
      }
    }
    if (parsed.agent != null && (typeof parsed.agent !== 'string' || !parsed.agent || utf8Length(parsed.agent) > limits.handoffAgentBytes)) {
      fail('handoff plan auto payload')
    }
  }
  if (kind === 'queue' && text.startsWith(handoffPlanPausePrefix)) {
    const planID = text.slice(handoffPlanPausePrefix.length)
    if (!isUUID(planID) || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('handoff plan pause')
    }
  }
  if (kind === 'queue' && text.startsWith(handoffPlanCancelPrefix)) {
    const planID = text.slice(handoffPlanCancelPrefix.length)
    if (!isUUID(planID) || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('handoff plan cancel')
    }
  }
  for (const prefix of [handoffPlanDequeuePrefix, handoffPlanClosePrefix, handoffPlanLaunchQueuedPrefix]) {
    if (kind === 'queue' && text.startsWith(prefix) && (!isUUID(text.slice(prefix.length))
      || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null)) fail(prefix)
  }
  if (kind === 'queue' && text.startsWith(handoffPlanStepActionPrefix)) {
    let parsed: Partial<RemoteHandoffPlanStepAction> | null
    try {
      parsed = JSON.parse(text.slice(handoffPlanStepActionPrefix.length)) as Partial<RemoteHandoffPlanStepAction> | null
    } catch {
      fail('handoff plan step action json')
    }
    if (!isUUID(parsed?.planID) || !isUUID(parsed?.stepID) || !handoffPlanStepActions.has(parsed?.action ?? '')
      || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('handoff plan step action')
    }
  }
  if (kind === 'queue' && text.startsWith(handoffPlanDeliveryPolicyPrefix)) {
    let parsed: Partial<RemoteHandoffPlanDeliveryPolicy> | null
    try {
      parsed = JSON.parse(text.slice(handoffPlanDeliveryPolicyPrefix.length)) as Partial<RemoteHandoffPlanDeliveryPolicy> | null
    } catch {
      fail('handoff plan delivery policy json')
    }
    if (!isUUID(parsed?.planID) || !handoffPlanDeliveryPolicies.has(parsed?.deliveryPolicy ?? '')
      || turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('handoff plan delivery policy')
    }
  }
  if (kind === 'queue' && text.startsWith(handoffPlanStageNextPrefix)) {
    if (turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('handoff plan stage next')
    }
    let parsed: Partial<RemoteHandoffPlanStageNext>
    try {
      parsed = JSON.parse(text.slice(handoffPlanStageNextPrefix.length)) as Partial<RemoteHandoffPlanStageNext>
    } catch {
      fail('handoff plan stage next json')
    }
    if (!parsed || typeof parsed !== 'object'
      || !isUUID(parsed.planID)
      || !isUUID(parsed.stepID)
      || (parsed.summary != null && (typeof parsed.summary !== 'string' || utf8Length(parsed.summary) > limits.handoffPlanSummaryBytes || parsed.summary.includes('\0')))) {
      fail('handoff plan stage next payload')
    }
  }
  if (kind === 'queue' && text.startsWith(handoffPlanStepConfigPrefix)) {
    if (turn != null || photos.length > 0 || (command.attachment_ids?.length ?? 0) > 0 || settings != null) {
      fail('handoff plan step config')
    }
    let parsed: Partial<RemoteHandoffPlanStepConfig>
    try {
      parsed = JSON.parse(text.slice(handoffPlanStepConfigPrefix.length)) as Partial<RemoteHandoffPlanStepConfig>
    } catch {
      fail('handoff plan step config json')
    }
    if (!parsed || typeof parsed !== 'object'
      || !isUUID(parsed.planID)
      || !isUUID(parsed.stepID)
      || (parsed.agent != null && (typeof parsed.agent !== 'string' || !parsed.agent || utf8Length(parsed.agent) > limits.handoffAgentBytes))
      || (parsed.useDefaultModel != null && typeof parsed.useDefaultModel !== 'boolean')
      || (parsed.useDefaultEffort != null && typeof parsed.useDefaultEffort !== 'boolean')
      || (parsed.inheritProjectAddOns != null && typeof parsed.inheritProjectAddOns !== 'boolean')
      || (parsed.useDefaultModel === true && parsed.model != null)
      || (parsed.useDefaultEffort === true && parsed.effort != null)
      || (parsed.inheritProjectAddOns === true && parsed.roleAddOns != null)
      || (parsed.model != null && !isValidSelectionField(parsed.model, limits.modelBytes))
      || (parsed.effort != null && !isValidSelectionField(parsed.effort, limits.effortBytes))
      || (parsed.roleAddOns != null && !isValidRoleAddOns(parsed.roleAddOns))
      || (parsed.skipVerifyBuild != null && typeof parsed.skipVerifyBuild !== 'boolean')) {
      fail('handoff plan step config payload')
    }
  }
  if (kind === 'file') {
    if (text.trim() === '' || text.includes('\n') || text.includes('\0') || approval != null || turn != null || settings != null) fail('file')
  }
  if (kind === 'create' || kind === 'configure') {
    if (!settings || approval != null || turn != null) fail('settings')
    validateOptions(settings.options)
    if (kind === 'create') {
      if (!createsChat(command) || settings.expected != null || settings.expectedProjectAccess != null) fail('create')
    } else {
      if (text !== '' || !settings.expected || settings.expectedProjectAccess == null) fail('configure')
      if (settings.options.addOns != null && settings.expected.addOns == null) fail('configure addOns')
      validateOptions(settings.expected)
    }
  } else if (settings != null) fail('settings')
  if (kind === 'search') {
    // The cloud accepts a search request of 1 to 2000 characters (trimmed).
    if (!createsChat(command) || !command.chat.startsWith('web:') || approval != null || turn != null
      || [...text.trim()].length > limits.searchCharacters) fail('search')
  }
  if (kind === 'restore') {
    // Any existing app chat ID, including an expired web chat's `web:` ID.
    if (text !== '' || approval != null || turn != null) fail('restore')
  }
}

/** The row inserted into `remote_commands`: null and absent fields are omitted. */
export function commandRow(command: RemoteCommand): Record<string, unknown> {
  const row: Record<string, unknown> = {}
  for (const key of ['id', 'owner', 'device', 'project', 'chat', 'kind', 'text', 'approval', 'turn', 'status', 'settings', 'answers', 'photos', 'attachment_ids'] as const) {
    const value = command[key]
    if (value !== null && value !== undefined) row[key] = value
  }
  return row
}

/** Mirror of `RemoteInteraction.validate(answers:)`. Throws `InvalidAnswerError`. */
export function validateAnswers(interaction: RemoteInteraction, answers: Record<string, string>): void {
  const kind = interaction.kind
  if (!interaction.canAnswer || (kind !== 'questions' && kind !== 'form')) throw new InvalidCommandError('not answerable')
  const ids = new Set(interaction.questions.map((question) => question.id))
  const keys = Object.keys(answers)
  if (!keys.every((key) => ids.has(key))) throw new InvalidAnswerError('unknown question')
  if (kind === 'questions' && (keys.length !== ids.size)) throw new InvalidAnswerError('every question')
  for (const question of interaction.questions) {
    const value = Object.prototype.hasOwnProperty.call(answers, question.id) ? answers[question.id] : undefined
    const blank = (value ?? '').trim() === ''
    if (question.required && blank) throw new InvalidAnswerError('required')
    if (value !== undefined && (utf8Length(value) > limits.answerBytes || value.includes('\0'))) throw new InvalidAnswerError('value')
    if (value !== undefined && !blank && !question.allowsOther && question.options.length > 0
      && !question.options.some((option) => option.label === value)) throw new InvalidAnswerError('option')
  }
}

export function isValidAnswers(interaction: RemoteInteraction, answers: Record<string, string>): boolean {
  try {
    validateAnswers(interaction, answers)
    return true
  } catch {
    return false
  }
}
