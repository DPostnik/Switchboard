// Wire types of the Switchboard remote protocol (snapshot version 1).
// Source of truth: Sources/AppCore/MobileRemote.swift and MobileRealtime.swift.
// Unknown fields are ignored; every field added after the first version is optional.

export interface RemoteModelOption {
  id: string
  name: string
  /** Engine that runs the model; absent means Codex. */
  agent?: string | null
  /** Supported reasoning effort levels for this model; absent when not selectable. */
  efforts?: string[] | null
  /** Default reasoning effort for this model. */
  defaultEffort?: string | null
}

export type RemoteAccessMode = 'standard' | 'fullAccess'

export interface RemoteChatOptions {
  model: string
  effort?: string | null
  access?: RemoteAccessMode | null
  role?: string | null
  addOns?: string[] | null
}

export interface RemoteRoleOption {
  id: string
  name: string
}

export interface RemoteAddOnOption {
  id: string
  name: string
  summary?: string | null
  symbol?: string | null
}

export interface RemoteChatSettings {
  options: RemoteChatOptions
  projectAccess: RemoteAccessMode
  canEdit: boolean
  projectRole?: string | null
  roles?: RemoteRoleOption[] | null
  /** The cloud copy left `roles` out: they are those of the first project's settings. `snapshot.ts` fills them in. */
  sharesRoles?: boolean | null
  addOns?: RemoteAddOnOption[] | null
  projectAddOns?: string[] | null
}

export type AttentionKind = 'blocker' | 'runProblem' | 'quotaWait'

export interface RemoteAttentionItem {
  id: string
  kind: AttentionKind | string
  jobName: string
  text: string
  detail?: string | null
  threadID?: string | null
  canRestoreChat?: boolean | null
  created: string
  lastSeen: string
  occurrences: number
}

/** What the app may do by itself in a project, the least first. */
export type ProjectAutonomyMode = 'off' | 'groomingOnly' | 'branchOnly' | 'fullCycle'

/** Where autonomous work may go: `client` keeps it on separate branches, `own` also allows the main branch. */
export type ProjectDeliveryBoundary = 'own' | 'client'

/** The switch of the coordinator's autonomy, what holds it back, and the Watchdog. */
export interface RemoteAutonomyState {
  enabled: boolean
  /** Why autonomy does less than usual now, in the language of the Mac; absent when nothing holds it. */
  pauseReason?: string | null
  pauseReasons?: Partial<Record<'ru' | 'en', string>> | null
  /** Repeated failures stopped autonomous work; `clear_autonomy_pause` resets it. */
  breakerOpen: boolean
  /** The saved state of the breaker is damaged. */
  breakerCorrupt?: boolean | null
  /** `not_installed`, `current` or `changed`. */
  watchdogStatus: string
  watchdogCanInstall: boolean
  /** Why the last installation failed. */
  watchdogError?: string | null
  /** The active chat that already has the current finished and stuck tasks, by scope: `all` or a project ID. */
  triageChats?: Record<string, string> | null
}

export interface RemoteProject {
  id: string
  name: string
  canCreateChat?: boolean | null
  models?: RemoteModelOption[] | null
  newChatModels?: RemoteModelOption[] | null
  /** The cloud copy left `models` and `newChatModels` out: they are those of the first project. `snapshot.ts` fills them in. */
  sharesModels?: boolean | null
  settings?: RemoteChatSettings | null
  /** 1: audio and images; 2: any file up to 128 MB. Absent when the Mac takes no originals. */
  attachmentVersion?: number | null
  canReadFiles?: boolean | null
  /** Web additions. */
  canSearchChats?: boolean | null
  canUseWeb?: boolean | null
  /** Open important messages belonging to this project; absent on older hosts or when empty. */
  attention?: RemoteAttentionItem[] | null
  /** True when this project uses `scripts/verify-project.py` and supports verify-build toggling. */
  supportsVerifyBuild?: boolean | null
  /** True when the project is hidden in the Mac sidebar; the sidebar lists it in a separate section. */
  hidden?: boolean | null
  /** The Switchboard build running on the Mac, the same for every project; absent on older hosts. */
  appVersion?: RemoteAppVersion | null
  /** What waits for the user besides chats, `attention` and `overview.cards`. */
  waiting?: RemoteWaitingItem[] | null
  /** The latest events of the Mac's autonomy, resolved ones too; absent on older hosts. */
  autonomyEvents?: RemoteAutonomyEvent[] | null
  /** Rollout-safe auto-ready light items (queued, running, finished) with 1-click Cancel; absent when empty or on older hosts. */
  autoReadyItems?: RemoteAutoReadyItem[] | null
  /** Decisions, finished branches and runs of the backlog autonomy; absent when empty or on older hosts. */
  backlogCards?: RemoteBacklogCard[] | null
  /** How many of them did not fit. */
  backlogCardsOmitted?: number | null
  /** @deprecated Superseded by `assistantBriefing` (`assistant_briefing_v1`); kept for one release cycle for cached Web clients. */
  backlogItems?: RemoteBacklogItem[] | null
  /** @deprecated Superseded by `assistantBriefing` (`assistant_briefing_v1`); how many open backlog items did not fit. */
  backlogItemsOmitted?: number | null
  /** Counts of the open backlog items; absent when there are none or on older hosts. */
  backlogSummary?: RemoteBacklogSummary | null
  /** `RemoteSnapshot.remoteCapabilities`, on the first shared project only: the cloud's partial update carries only projects and chats. */
  remoteCapabilities?: string[] | null
  /** The coordinator lives in this project and the Mac can start a new conversation with it; absent otherwise and on older hosts. */
  canStartCoordinator?: boolean | null
  /** The Overview module. Its presence also means that the Mac and the cloud accept `control` commands. */
  overview?: RemoteOverview | null
  /** Account usage limits of every installed provider on the Mac, carried on the first shared project; absent on older hosts. */
  accountLimits?: RemoteAccountLimits | null
  /** Database backups of the Mac, carried on the first shared project; absent on older hosts and before the Mac loads their state. */
  backupStatus?: RemoteBackupStatus | null
  /** The verification train, a broken base branch or a recent rollback; absent when idle and on older hosts. */
  verificationTrain?: RemoteVerificationTrain | null
  /** Roles that an agent refuses here: agent -> role ID -> missing requirements (`prompts`, `fileWrites`, `shell`, `network`).
   *  Absent when every pair works and on older hosts. */
  roleRefusals?: Record<string, Record<string, string[]>> | null
  /** Absent outside a git repository, for a hidden project and on older hosts. */
  git?: RemoteGitStatus | null
  /** True when the project's folder is gone. */
  folderMissing?: boolean | null
  /** Chats that `project_chats` lists for the project; the snapshot can carry fewer. Absent on older hosts. */
  chatCount?: number | null
  /** Unfinished handoff plans whose current step works in the project, without step prompts and countdown; absent when none or on older hosts. */
  activePlans?: RemoteHandoffPlan[] | null
  /** What the user settled within the last hour, the newest first; absent when none or on older hosts. */
  recentDone?: RemoteRecentDoneItem[] | null
  /** The Mac summarizes the progress of running turns on its own; on the first shared project, absent on older hosts. */
  turnProgressAutoSummary?: boolean | null
  /** What the Mac's window reports outside the chats, on the first shared project; absent when nothing or on older hosts. */
  hostNotices?: RemoteHostNotices | null
  /** Whether the Mac can run routines now, on the first shared project; absent on older hosts. */
  scheduler?: RemoteSchedulerState | null
  /** Every routine of the project; absent on older hosts, which publish only `overview.routines`. */
  routines?: RemoteRoutine[] | null
  /** Repeated crashes of a macOS service, on the first shared project; absent when none, after a dismissal or on older hosts. */
  hostHealthAlert?: RemoteHostHealthAlert | null
  /** The release pool, on the project the Mac app is built from; absent when idle and empty, and on older hosts. */
  readyPool?: RemoteReadyPoolSummary | null
  /** IDs of the access sets that are on in the project; absent on older hosts. */
  accessPresets?: string[] | null
  /** Read-only `user@host[:port]` destinations, never key file names; absent when empty or on older hosts. */
  sshTargets?: string[] | null
  /** Roles the project can take with `narrow_project_access`; any other one needs a confirmation of the Mac. Absent on older hosts. */
  narrowerProjectRoles?: string[] | null
  /** Every access set the Mac knows, on the first shared project; absent on older hosts. */
  accessPresetCatalog?: RemoteAccessPresetOption[] | null
  /** On the first shared project; absent on older hosts. */
  autonomy?: RemoteAutonomyState | null
  /** A `ProjectAutonomyMode`; a newer Mac can send others. `set_project_autonomy_mode` lowers it, `raise_project_autonomy_mode` raises it. */
  autonomyMode?: string | null
  /** On the project with `canStartCoordinator`: the coordinator's agent, the agents it can have, and whether it can change now. */
  coordinatorAgent?: string | null
  coordinatorAgents?: string[] | null
  canChangeCoordinatorAgent?: boolean | null
  /** The app-wide settings, read-only, on the first shared project; absent on older hosts. */
  appSettings?: RemoteAppSettingsSummary | null
  /** The project's other settings, read-only; absent on older hosts. */
  projectSettings?: RemoteProjectSettingsSummary | null
  /** The briefing about all shared projects and the state of the assistant, on the first shared project. Absent on older hosts. */
  assistantBriefing?: RemoteAssistantBriefing | null
  assistantStatus?: RemoteAssistantStatus | null
  /** Backlog workers of the project run without network. Absent on older hosts. */
  allowOfflineBacklogWorker?: boolean | null
  /** A `ProjectDeliveryBoundary`; a newer Mac can send others. Absent on older hosts. */
  deliveryBoundary?: string | null
}

export interface RemoteFolderSummary {
  path: string
  writable: boolean
}

export interface RemoteCodingWorkerSettingsSummary {
  enabled: boolean
  model: string
  effort: string
  maxTurns: number
  timeoutSeconds: number
}

export interface RemoteVisualTaskRoutingSummary {
  enabled: boolean
  model: string
}

export interface RemoteAutoArchiveSummary {
  enabled: boolean
  timeoutMinutes: number
}

/** The app-wide settings without host-only secrets. */
export interface RemoteAppSettingsSummary {
  codingWorker: RemoteCodingWorkerSettingsSummary
  visualTaskRouting: RemoteVisualTaskRoutingSummary
  semanticMemory: boolean
  turnProgressAutoSummary: boolean
  /** `off`, `shadow` or `live`; newer hosts can send others. */
  autonomySelfHealing: string
  sharedRootsCount: number
  /** Only on the direct connection, like `backlogHubPath`. */
  sharedRoots?: RemoteFolderSummary[] | null
  backlogHubConfigured: boolean
  backlogHubPath?: string | null
  /** Relative to the hub, like `backlogHubInbox`. */
  backlogHubFile?: string | null
  backlogHubInbox?: string | null
  autoArchive: RemoteAutoArchiveSummary
}

export interface RemoteModelChoiceSummary {
  model?: string | null
  effort?: string | null
}

export interface RemoteCodingWorkerOverrideSummary {
  enabled?: boolean | null
  model?: string | null
  effort?: string | null
}

/** The name of a Keychain item, never its secret. */
export interface RemoteKeychainItemSummary {
  service: string
  account?: string | null
}

/** A project's settings without host-only secrets. Empty lists and texts are absent. */
export interface RemoteProjectSettingsSummary {
  /** By agent ID. */
  chatModels?: Record<string, RemoteModelChoiceSummary> | null
  /** Absent when the project follows the app. */
  codingWorker?: RemoteCodingWorkerOverrideSummary | null
  jobRole: string
  commandSandbox: boolean
  sandboxCommands?: string[] | null
  developmentEnvFiles: boolean
  /** `isolated`, `personal`, `off` or `shared:<slug>`. */
  memoryScope: string
  allowedDomains?: string[] | null
  cookieSites?: string[] | null
  keychainItems?: RemoteKeychainItemSummary[] | null
  /** Names of the approved servers. */
  mcpServers?: string[] | null
  autonomyVerifyCommand?: string | null
  autonomyPrepareCommand?: string | null
  autonomyHotspots?: string[] | null
  autonomyProtectedPaths?: string[] | null
  extraRootsCount: number
}

/** What the assistant and the app did without the user, and what still waits for the user. Dates are ISO 8601. */
export interface RemoteAssistantBriefing {
  generatedAt: string
  windowDays: number
  shipped: RemoteAssistantBriefingShippedItem[]
  decisionsMade: RemoteAssistantBriefingDecisionItem[]
  fixedInBackground: RemoteAssistantBriefingFixedItem[]
  trulyNeedsYou: RemoteAssistantBriefingNeedsYouItem[]
  /** Decisions of the shadow period, which the user judges. */
  shadowReviewItems: RemoteAssistantBriefingDecisionItem[]
  needsYouCount: number
  /** By project ID; a matter of no project is only in `needsYouCount`. */
  needsYouByProject: Record<string, number>
}

export interface RemoteAssistantBriefingShippedItem {
  id: string
  episodeKey: string
  /** `batch_pool`, `backlog_execution`, `handoff_plan`, `assistant_briefing` or `child_chat`. */
  sourceKind: string
  projectID: string
  projectName: string
  title: string
  summary: string
  detail?: string | null
  chatID?: string | null
  planID?: string | null
  itemKey?: string | null
  shippedSHA?: string | null
  timestamp: string
  /** What changed, in at most three short lines. */
  recapBullets?: string[] | null
  /** The snapshot only names the video; the file comes over the Direct connection. */
  hasVideoGuide?: boolean | null
  videoGuideID?: string | null
}

export interface RemoteAssistantBriefingDecisionItem {
  /** The ID of the decision, or `groomer:<item key>`. */
  id: string
  decisionID?: string | null
  episodeKey: string
  /** `assistant_live`, `assistant_shadow` or `groomer_ready_light`. */
  sourceKind: string
  projectID: string
  projectName: string
  action: string
  title: string
  rationale?: string | null
  itemKey?: string | null
  chatID?: string | null
  shippedSHA?: string | null
  userFeedback?: string | null
  overrideReason?: string | null
  outcomeStatus?: string | null
  redoState?: string | null
  canRedo: boolean
  /** True: `assistant_redo_decision` needs the direct connection; false: the command of the same name does it. */
  redoRequiresDirect: boolean
  redoDigest?: string | null
  timestamp: string
}

export interface RemoteAssistantBriefingFixedItem {
  id: string
  episodeKey: string
  /** `assistant_briefing`, `self_healing`, `batch_integrator`, `stall_recovery` or `orphan_train`. */
  sourceKind: string
  projectID: string
  projectName: string
  title: string
  detail?: string | null
  chatID?: string | null
  timestamp: string
}

export interface RemoteAssistantPlanStep {
  title: string
  instructions: string
  files: string[]
}

export interface RemoteAssistantBriefingNeedsYouItem {
  id: string
  dedupKey: string
  /** 0 is the most urgent, 5 the least. */
  priority: number
  /** `AssistantNeedsYouKind`; a newer Mac can send one this client does not know. */
  kind: string
  /** Absent for a matter of the whole app. */
  projectID?: string | null
  projectName?: string | null
  title: string
  summary: string
  detail?: string | null
  createdAt: string
  updatedAt: string
  episodeKey?: string | null
  chatID?: string | null
  itemKey?: string | null
  runID?: string | null
  releaseID?: string | null
  planID?: string | null
  trainID?: string | null
  cardID?: string | null
  /** The version the user sees; an answer names it. */
  digest?: string | null
  /** The same for an action that needs a confirmation. */
  confirmDigest?: string | null
  planSteps?: RemoteAssistantPlanStep[] | null
  files?: string[] | null
  workerRoleID?: string | null
  canDirectApprove: boolean
  /** Stable codes of what the user may do. */
  actions: string[]
}

export interface RemoteAssistantBudgetSummary {
  investigationsLastHour: number
  investigationsPerHour: number
  investigationsToday: number
  investigationsPerDay: number
  reversibleDecisionsToday: number
  reversibleDecisionsPerDay: number
  nonUrgentFixesToday: number
  nonUrgentFixesPerDay: number
  urgentFixesToday: number
  urgentFixesPerDay: number
}

export interface RemoteAssistantStatus {
  /** `AssistantMode`. */
  mode: string
  enabledProjectIDs: string[]
  shadowStartedAt?: string | null
  shadowExpiresAt?: string | null
  shadowExtended: boolean
  shadowDaysRemaining?: number | null
  liveEnabledAt?: string | null
  rampRaised: boolean
  shadowEvaluatedCount: number
  shadowTotalCount: number
  shadowRecommendedTarget: number
  evalsPassed: boolean
  evalsPassedAt?: string | null
  canEnableEarlyLive: boolean
  budget: RemoteAssistantBudgetSummary
  openRunsCount: number
  waitingUserPlansCount: number
  activeRedoCount: number
}

export type AssistantBriefingDismissScope = 'item' | 'decision' | 'shipped' | 'decisionsMade' | 'fixedInBackground' | 'allViewed'
export type AssistantPlanUserAction = 'approve' | 'dismiss'
export type AssistantMode = 'off' | 'shadow' | 'live'

/** Routine commands other than stopping an active run need `ready`. */
export interface RemoteSchedulerState {
  ready: boolean
  /** `lock_busy`, `storage`, `stopping` or `starting`; newer hosts can send others. */
  errorKind?: string | null
  /** The Mac's own text for `lock_busy` and `storage`. */
  error?: string | null
}

/** One scheduled job. Its instructions and history come on demand (`RemoteRoutineDetail`). */
export interface RemoteRoutine {
  id: string
  name: string
  enabled: boolean
  /** It has no schedule and starts only by hand. */
  manual?: boolean | null
  /** RRULE of a recurring job, or the ISO 8601 time of a one-time job. */
  scheduleRule?: string | null
  scheduleOnce?: string | null
  timeZone: string
  /** Absent when it is paused or manual. */
  next?: string | null
  /** The active, waiting or latest run: its `JobRunStatus`, when it ended or started, and its ID. */
  status?: string | null
  at?: string | null
  runID?: string | null
  /** The chat of the latest run that still has one. */
  chat?: string | null
  canRestoreChat?: boolean | null
  /** Why it cannot start now: `running`, `quota`, `scheduler` or `limit`. */
  blocker?: string | null
  /** For a run that waits for quota; the reset is absent when the Mac does not know it. */
  quotaResetAt?: string | null
  quotaNextCheckAt?: string | null
  quotaChecking?: boolean | null
  keepsChatsFromAutoArchive?: boolean | null
}

/** One run, or consecutive checks that found nothing new. */
export interface RemoteRoutineRun {
  /** For joined checks, of the newest one. */
  id: string
  status: string
  started: string
  finished?: string | null
  /** How many checks the entry joins and when the oldest one started; absent for a run. */
  skippedCount?: number | null
  skippedSince?: string | null
  chat?: string | null
  canRestoreChat?: boolean | null
  output?: string | null
  outputTruncated?: boolean | null
  /** Later occurrences that joined this run's wait for quota. */
  coalescedOccurrences?: number | null
}

/** Instructions, settings and run history of one routine, loaded from the Mac on demand (`routine_detail`). */
export interface RemoteRoutineDetail {
  project: string
  job: string
  /** The project has no such routine. */
  notFound?: boolean | null
  engine?: string | null
  engineTitle?: string | null
  model?: string | null
  effort?: string | null
  /** The role a run gets now, and whether the agent can only audit it. */
  roleID?: string | null
  roleTitle?: string | null
  roleAudit?: boolean | null
  prompt?: string | null
  promptTruncated?: boolean | null
  hasPrecondition?: boolean | null
  preconditionCommand?: string | null
  /** The site whose Chrome sign-in a run may import; `*` is any site. */
  browserSessionImport?: string | null
  keepsChatsFromAutoArchive?: boolean | null
  allowsRemoteConnectors?: boolean | null
  /** Newest first. */
  runs: RemoteRoutineRun[]
  /** Runs the Mac keeps for this routine, each joined check counted. */
  totalRuns: number
  /** `runs` leaves out older entries. */
  hasMoreRuns?: boolean | null
}

export interface RemoteAccessPresetOption {
  id: string
  name: string
}

export interface RemoteHostNotices {
  error?: string | null
  warning?: string | null
}

export interface RemoteHostHealthAlert {
  id: string
  crashCount: number
  threshold: number
  /** ISO 8601. */
  latestCrashAt: string
  latestReportName: string
  lastFixture?: string | null
}

/** Parked branches that wait for a common build, and the step of the batch under way. Codes only: the client writes the text. */
export interface RemoteReadyPoolSummary {
  /** `idle`, `building`, `waiting_for_queue`, `integrating`, `staged_awaiting_restart`, `soak`, `reverted`, `failed`;
   *  a newer Mac can send others. */
  phaseCode: string
  errorCode?: string | null
  readyCount: number
  /** Names what `flush_verification_pool` would release. */
  poolDigest?: string | null
  blockingChatTitle?: string | null
  /** The Mac accepts `flush_verification_pool` now. */
  canFlush: boolean
  /** The failure that `dismiss_pool_failure` hides; absent when there is nothing to hide or the Mac is older. */
  failureID?: string | null
  /** Changes that are installed but not published, and the digest that publishes them. */
  unpublishedCount?: number | null
  unpublishedConfirmDigest?: string | null
}

/** One settled entry of the Mac's "Done" page. */
export interface RemoteRecentDoneItem {
  id: string
  projectID?: string | null
  chatID?: string | null
  title: string
  /** ISO 8601. */
  at: string
}

export interface RemoteGitStatus {
  /** The branch, or the short commit when `detached`. */
  branch: string
  detached?: boolean | null
  /** Commits ahead of and behind the upstream, and changed files; absent when zero. */
  ahead?: number | null
  behind?: number | null
  changed?: number | null
}

/** The batch of tasks that the verification queue builds, installs and publishes together. */
export interface RemoteVerificationTrain {
  id: string
  /** Raw queue state; a newer Mac can send values this client does not know. */
  state: string
  taskCount: number
  survivorCount?: number | null
  culpritCount?: number | null
  conflictCount?: number | null
  baseBroken?: boolean | null
  detail?: string | null
  /** ISO 8601. */
  updatedAt?: string | null
  /** Nobody leads or owns the train, so `cancel_orphan_train` may end it. */
  canCancelOrphanTrain?: boolean | null
}

export interface RemoteLimitWindow {
  id: string
  remainingPercent?: number | null
  durationMinutes?: number | null
  /** ISO 8601. */
  resetsAt?: string | null
}

export interface RemoteLimitBucket {
  id: string
  name: string
  windows: RemoteLimitWindow[]
}

export interface RemoteAccountLimitProvider {
  /** `codex`, `claude`, `antigravity`, or raw AgentID. */
  id: string
  /** Product display name as on Mac (e.g. "Codex", "Claude Code", "Antigravity"). */
  name: string
  connected: boolean
  authenticated: boolean
  connecting?: boolean | null
  connectsOnDemand?: boolean | null
  refreshing?: boolean | null
  error?: string | null
  ordinaryUsageAllowed?: boolean | null
  /** ISO 8601 timestamp when limits were last fetched on the Mac. */
  fetchedAt?: string | null
  buckets: RemoteLimitBucket[]
}

export interface RemoteAccountLimits {
  providers: RemoteAccountLimitProvider[]
  /** True when the Mac and cloud schema accept `refresh_account_limits`. */
  canRefresh?: boolean | null
}

export type BackupProvider = 's3' | 'google_drive'

/** The non-secret backup settings, sent whole by `configure_backup`. Keys never travel this way. */
export interface RemoteBackupConfig {
  localEnabled: boolean
  remoteEnabled: boolean
  /** HTTPS origin of the S3-compatible storage. */
  endpoint: string
  bucket: string
  region: string
  prefix: string
  /** 0–23, in the time zone of the Mac. */
  nightlyHour: number
  /** Absent, like the two fields below, on older hosts, which know only S3. */
  remoteProvider?: BackupProvider | null
  googleDriveRootPath?: string | null
  /** 1–3650, for the archives in Google Drive only. */
  remoteRetentionDays?: number | null
  /** Offloads old sessions every night. Sent only to a Mac that publishes `coldOffload`. */
  coldOffloadEnabled?: boolean | null
  /** 1–3650 days without activity before a session is offloaded. */
  coldOffloadInactivityDays?: number | null
}

/** Where the agent's session of a chat is. The Mac publishes `cold` and `restoring`. */
export type ColdSessionState = 'hot' | 'offloading' | 'verifyingUpload' | 'cold' | 'restoring'

/** Why a session was not offloaded or restored. */
export type ColdSessionErrorCode =
  | 'too_large' | 'key_export_required' | 'unsupported_provider' | 'unsupported_agent' | 'session_busy' | 'session_missing'
  | 'remote_missing' | 'archive_damaged' | 'key_missing' | 'cancelled' | 'failed'
  | 'auth_required' | 'network' | 'quota_exceeded' | 'rclone_not_installed' | 'checksum_mismatch' | 'keychain_unavailable'

/** The session of a chat that is not on the Mac. */
export interface RemoteColdSession {
  state: ColdSessionState
  /** Why the last restore failed; absent when none did. */
  errorCode?: ColdSessionErrorCode | null
  /** ISO 8601. */
  offloadedAt?: string | null
  originalBytes?: number | null
}

/** Offloading of old sessions to Google Drive, with the progress of the current or last run. */
export interface RemoteColdOffloadStatus {
  /** The nightly run. */
  enabled: boolean
  inactivityDays: number
  /** Google Drive is selected and connected, and the user has the current recovery key. */
  canEnable: boolean
  running: boolean
  completed: number
  total: number
  candidateCount: number
  coldCount: number
  /** Chats that the Mac gave up on until `commands.resetSkippedColdSessions`. */
  skippedCount: number
  freedBytes: number
  lastErrorCode?: ColdSessionErrorCode | null
}

export interface RemoteBackupStatus extends RemoteBackupConfig {
  running: boolean
  /** Whether the Mac Keychain holds the access keys; their values never leave the Mac. */
  credentialsConfigured: boolean
  encryptionKeyConfigured: boolean
  /** ISO 8601. */
  lastBackupAt?: string | null
  /** `daily` or `weekly`. */
  lastBackupTier?: string | null
  lastCompressedBytes?: number | null
  localCount: number
  /** `disabled`, `not_configured`, `uploading`, `ok` or `error`; a newer Mac can send values this client does not know. */
  remoteStatus: string
  /** ISO 8601. */
  lastRemoteUploadAt?: string | null
  remoteCount?: number | null
  lastError?: string | null
  /** Kind of `lastError`, such as `auth_required`; a newer Mac can send codes this client does not know. */
  lastErrorCode?: string | null
  rcloneInstalled?: boolean | null
  googleDriveConfigured?: boolean | null
  /** Whether the user has exported the current recovery key on the Mac. */
  keyExportConfirmed?: boolean | null
  /** Absent on older hosts. */
  coldOffload?: RemoteColdOffloadStatus | null
  /** True when the Mac and cloud schema accept `run_backup_now` and `configure_backup`. */
  canControl?: boolean | null
}

/** Actions that only the assistant's briefing offers; the other cards leave finished branches to an agent. */
export type RemoteBacklogDeliveryActionID = 'deliver' | 'retryPublish'

export type RemoteBacklogActionID =
  | 'approve' | 'coordinator' | 'postpone' | 'confirm'
  | 'retry' | 'fixMerge' | 'resume' | 'stop' | 'closePending' | 'discard'
  /** A new chat of the user goes on with the work of a run. */
  | 'takeOver'
  /** Ends the automatic work on a run; its chat and checkout stay for the user. */
  | 'releaseToUser'
  /** Hides an incident. */
  | 'dismiss'
  /** Closes the backlog item of a decision without starting it. */
  | 'close'
  /** Prepares the backlog item of a decision again. */
  | 'regroom'

export interface RemoteBacklogQuestion {
  question: string
  options: string[]
  /** Index in `options`. */
  recommended?: number | null
  /** The recommendation when it names none of the options. */
  recommendation?: string | null
  /** What each option does: `close`, `defer`, `waiting` or `ready`. Absent when every option is `ready`, and from an older Mac. */
  outcomes?: string[] | null
}

export interface RemoteBacklogTexts {
  tag?: string
  title?: string
  detail?: string
  chips?: string[]
  confirmation?: { title: string; message: string; button: string }
}

/** One decision, finished branch or run of the backlog autonomy, as the Mac's Overview shows it. */
export interface RemoteBacklogCard {
  id: string
  /** The Mac's category; a future one shows under "Needs attention". */
  category: string
  tag: string
  /** `tag` is a warning, whatever the category's colour is. */
  warns?: boolean | null
  title: string
  detail?: string | null
  chips: string[]
  /** The Mac's own texts in its other language, only where they differ. */
  texts?: Partial<Record<'ru' | 'en', RemoteBacklogTexts>> | null
  questions: RemoteBacklogQuestion[]
  /** The version the user sees; an action names it. */
  digest: string
  /** Primary `RemoteBacklogActionID`s, the main one first; an unknown one gets no button. */
  actions: string[]
  /** Secondary `RemoteBacklogActionID`s placed inside the `…` overflow menu. */
  secondaryActions?: string[] | null
  confirmation?: { title: string; message: string; button: string } | null
  /** It may be approved together with others. */
  batch?: boolean | null
  busy?: boolean | null
  error?: string | null
  chatID?: string | null
  canRestoreChat?: boolean | null
  /** Stable code of why the card waits or stopped; a newer Mac can send one this client does not know. */
  reasonCode?: string | null
  /** Protected files behind `reasonCode`, at most 20. */
  matchedFiles?: string[] | null
  /** A page with the change of the branch; only `https` opens. */
  diffURL?: string | null
  /** What started the run when it was no backlog item; `self_healing` is the repair of an incident. */
  sourceCode?: string | null
}

/** One open structured backlog item (from local or hub backlog), displayed as a card on Web Overview. */
export interface RemoteBacklogItem {
  id: string
  title: string
  details?: string | null
  /** Markdown section or project heading where the item lives. */
  section?: string | null
  /** `local` or `hub`. */
  source: string
  /** Structured readiness status (`raw`, `needs_decision`, `waiting_external`, `ready`, `deferred`), or absent when untagged. */
  readiness?: string | null
  /** Effort estimate (`light`, `medium`, `heavy`), or absent when unset. */
  effort?: string | null
  /** Relative backlog file path (e.g. `BACKLOG.md` or `wiki/backlog.md`). */
  file?: string | null
  /** True when an inbox note already asks the hub to close this item. */
  pendingClose?: boolean | null
}

/** How many open backlog items a project has; the cards themselves come on demand (`RemoteBacklogCardsPage`). */
export interface RemoteBacklogSummary {
  total: number
  /** By the status that counts on the Mac, not by the tag in the file. */
  raw: number
  needsDecision: number
  waitingExternal: number
  ready: number
  deferred: number
  untagged: number
  /** Items with an inbox note that the hub has not applied yet. */
  pendingInbox: number
}

export type RemoteBacklogCardEntryAction =
  | 'approve_ready' | 'defer' | 'waiting_external'
  /** Closes the item; it never starts work. */
  | 'close_duplicate'
  /** Sends a question about the item; it changes nothing by itself. */
  | 'ask_coordinator'

/** One open backlog item in `RemoteBacklogCardsPage`. `RemoteBacklogCard` is something else: a decision or a run of the autonomy. */
export interface RemoteBacklogCardEntry {
  /** Unique in its project. */
  id: string
  project: string
  title: string
  summary?: string | null
  section?: string | null
  /** `local` or `hub`. */
  source: string
  file?: string | null
  /** `raw`, `needs_decision`, `waiting_external`, `ready` or `deferred`; absent for an item without a status. */
  status?: string | null
  /** `light`, `medium` or `heavy`. */
  effort?: string | null
  /** `green`, `yellow` or `red`; absent when no files are predicted. */
  zone?: string | null
  /** `yyyy-MM-dd`. */
  added?: string | null
  /** State of the latest run, or of its branch in the release pool. */
  phase?: string | null
  /** Where the status comes from. */
  provenance?: string | null
  /** True while an inbox note waits for the hub. */
  pendingInbox?: boolean | null
  /** True when the item has questions with options: it is approved in Decisions, with an answer. */
  needsAnswer?: boolean | null
  /** True when every attempt to prepare the item failed; `retryBacklogGrooming` starts again. */
  groomingFailed?: boolean | null
  /** The content the user sees. An action names it, and the Mac refuses an older one. */
  digest: string
  /** `RemoteBacklogCardEntryAction`s that the Mac accepts now; an unknown one gets no button. */
  actions: string[]
}

/** One page of open backlog items, loaded from the Mac on demand (`backlog_cards`). */
export interface RemoteBacklogCardsPage {
  cards: RemoteBacklogCardEntry[]
  /** Position of the first card of this page among all matching cards. */
  offset: number
  /** All matching cards. */
  total: number
  /** `offset` of the next page; absent on the last one. A page with long cards holds fewer than 20. */
  nextOffset?: number | null
}

/** What a `backlog_cards` request asks for. The Mac uses its default for an absent field and gives no answer to an unknown value. */
export interface RemoteBacklogCardsFilter {
  /** Absent or empty for every shared project. */
  project?: string
  /** `active` is everything but deferred items. */
  status?: 'active' | 'all' | 'raw' | 'needs_decision' | 'waiting_external' | 'ready' | 'deferred' | 'untagged'
  zone?: 'all' | 'green' | 'yellow' | 'red'
  effort?: 'all' | 'light' | 'medium' | 'heavy'
  origin?: 'all' | 'hub' | 'local'
  query?: string
  sort?: 'priority' | 'added_desc' | 'file'
}

/** One rollout-safe auto-ready light backlog item shown in the Overview Auto-ready section. */
export interface RemoteAutoReadyItem {
  id: string
  title: string
  summary?: string | null
  /** `queued`, `running`, or `finished`. */
  state: 'queued' | 'running' | 'finished' | string
  branch?: string | null
  chatID?: string | null
  canRestoreChat?: boolean | null
  canCancel: boolean
  at: string
}

/** Something the Mac did or could not do without the user. */
export interface RemoteAutonomyEvent {
  id: string
  kind: string
  /** `info`, `success`, `warning` or `critical`. */
  tone: string
  title: string
  detail?: string | null
  chatID?: string | null
  canRestoreChat?: boolean | null
  planID?: string | null
  needsAttention: boolean
  resolved?: boolean | null
  occurrences: number
  at: string
  /** The open event of the backlog inbox only: the notes that wait for the user. */
  inboxNotes?: RemoteBacklogInboxNote[] | null
}

/** A note of the hub inbox that the Mac did not apply. Its texts come from an agent, redacted and short. */
export interface RemoteBacklogInboxNote {
  file: string
  /** A code, for example `target_already_closed`. */
  reason: string
  title?: string | null
  detail?: string | null
  preview?: string | null
}

export interface RemoteWaitingItem {
  id: string
  /** `browser`, `pullRequest`, `autonomyEvent` or `notice`. */
  kind: string
  title: string
  detail?: string | null
  /** Pull request: what happened. Browser tab: `done` or `uncertain`. Autonomy event: its tone. */
  state?: string | null
  chat?: string | null
  /** Autonomy event: its chat is in this project and can be restored. */
  canRestoreChat?: boolean | null
  url?: string | null
}

/** Concrete question and quick-reply options from `TurnCheck` for a `.waiting(.reply)` chat. */
export interface RemoteChatQuestion {
  text: string
  context?: string | null
  options: string[]
  /** ISO 8601 timestamp of `TurnCheck.checkedUpdatedAt`, echoed back when answering an option. */
  checkedAt: string
  /** Non-null when an option was already sent with an unknown outcome. */
  reply?: string | null
}

/** Where a chat stands, decided by the Mac (`ChatState`). */
export interface RemoteChatState {
  /** `waiting`, `progress` or `done`. */
  section: string
  reason?: string | null
  summary?: string | null
  question?: RemoteChatQuestion | null
  /** The reason has its own card on the page, so the chat is not listed or counted a second time. */
  ownCard?: boolean | null
  /** A routine's chat that belongs to the project's routines block, not to the sidebar. */
  routine?: boolean | null
}

export interface RemoteOverviewCard {
  id: string
  /** `reply`, `browser_assist`, `meeting` or `task`. */
  kind: string
  title: string
  summary?: string | null
  body?: string | null
  /** The body did not fit into the published copy. */
  bodyOnMac?: boolean | null
  url?: string | null
  createdAt?: string | null
  expiresAt?: string | null
  /** Names the version of the card the user sees; an action carries it back. Absent from older Macs, which run no actions. */
  digest?: string | null
  actions?: RemoteOverviewAction[] | null
  /** The card's started action. */
  run?: RemoteOverviewRun | null
}

export interface RemoteOverviewAction {
  id: string
  label: string
  /** `primary` or `destructive`. */
  style?: string | null
  confirm?: boolean | null
  /** The user must be able to read the whole body first. */
  usesBody?: boolean | null
  input?: { type: string; prefillsBody?: boolean | null; required?: boolean | null; options?: { id: string; label: string }[] | null } | null
  /** Why it cannot start from the web: `mac`, `noScript` or `unknown`. */
  blocker?: string | null
}

export interface RemoteOverviewRun {
  /** The request ID: the ID of the command that started it, when the web did. */
  id: string
  /** `waiting`, `running`, `failed` or `notConfirmed`. */
  state: string
  label: string
  message?: string | null
  chat?: string | null
}

export interface RemoteOverviewEvent {
  id: string
  at: string
  text: string
  /** `neutral`, `good` or `problem`. */
  tone: string
  url?: string | null
}

export interface RemoteOverviewRoutine {
  id: string
  name: string
  enabled: boolean
  manual?: boolean | null
  next?: string | null
  /** `JobRunStatus` of the active, waiting or latest run, and when that run ended or started. */
  status?: string | null
  at?: string | null
  chat?: string | null
  canRestoreChat?: boolean | null
  /** Why it cannot start now: `running`, `quota`, `scheduler` or `limit`. */
  blocker?: string | null
}

export interface RemoteOverview {
  generatedAt?: string | null
  /** Why the newest data file cannot be used, with the file or the field it is about. */
  problem?: string | null
  problemDetail?: string | null
  skippedCards?: number | null
  skippedEvents?: number | null
  metricsInvalid?: boolean | null
  cards?: RemoteOverviewCard[] | null
  metrics?: { title?: string | null; columns: string[]; rows: { label: string; values: number[] }[] } | null
  events?: RemoteOverviewEvent[] | null
  routines: RemoteOverviewRoutine[]
  /** The chat that carries out card actions. */
  handlerChat?: string | null
  /** Left out of the published copy; they are on the Mac. */
  droppedCards?: number | null
  droppedEvents?: number | null
  droppedRoutines?: number | null
}

export interface RemoteAppVersion {
  /** "1.0.0 (263)" */
  label: string
  /** Short commit, with "+" when the build has uncommitted changes. */
  commit?: string | null
  builtAt?: string | null
}

/** Bounded previews delivered by the authenticated host, never arbitrary Markdown URLs. */
export interface RemoteImage {
  id: string
  name: string
  mimeType: string
  data: string
  /** Opaque FNV-1a hashes of Markdown targets (`![alt](href)` or `[label](href)`) that resolved to this image. */
  refs?: string[] | null
  /** `data` is the poster frame of a video; the video itself comes as an original by `id`. */
  video?: boolean | null
}

/** Who wrote a user message; absent means the user or an older Mac app. */
export type MessageOrigin = 'user' | 'coordinator' | 'coordinatorAutoReply' | 'system'

/** `refusal`: the model declined to answer. */
export type MessageRole = 'user' | 'assistant' | 'refusal' | (string & {})

export interface RemoteMessage {
  id: string
  role: MessageRole
  text: string
  truncated?: boolean | null
  images?: RemoteImage[] | null
  imageError?: boolean | null
  origin?: MessageOrigin | null
  /** ISO 8601 timestamp (reply completion time or turn start time); absent on older hosts. */
  at?: string | null
  /** Elapsed turn duration in whole seconds for assistant replies; absent on older hosts. */
  duration?: number | null
}

export interface RemoteApproval {
  id: string
  details: string
  canAllow: boolean
  canAllowTurn?: boolean | null
  canAllowChat?: boolean | null
  projectSettings?: boolean | null
  /** Why the agent asks, in its own words: data. */
  reason?: string | null
  /** Why the Mac asks although the project allows similar commands, in Russian and in English. */
  explanation?: string | null
  explanationEn?: string | null
  /** `details` is only the start of a request of `detailsLength` characters; the rest comes from `Engine.fetchApprovalDetail`. */
  detailsTruncated?: boolean | null
  detailsLength?: number | null
  /** For cut details: the Mac accepts `fullApprovalDecision`. `canAllowTurn` and `canAllowChat` then name the wider scopes. */
  canAllowAfterLoad?: boolean | null
  /** The parts of a settings request (`projectSettings`); absent for tool approvals and on older hosts. */
  settingsProposal?: RemoteSettingsProposalPayload | null
}

/** Whether a change may widen what agents reach or do on their own; the Mac computes it. */
export type SettingsProposalRisk = 'safe' | 'boundary'

/** One changed setting, in the language of the Mac. Values are data. */
export interface RemoteSettingsProposalItem {
  scope: 'app' | 'project'
  projectID?: string | null
  projectName?: string | null
  /** Stable identifier of the setting, independent of the language. */
  field: string
  label: string
  before: string
  after: string
  risk: SettingsProposalRisk
}

export interface RemoteSettingsProposalPayload {
  /** With `digest`, names the request in `settingsProposalActionTarget`. */
  handle: string
  digest: string
  risk: SettingsProposalRisk
  /** Approving needs `apply_settings_proposal` on the direct connection; declining works over every connection. */
  directRequired: boolean
  reason?: string | null
  /** Cut for a request too long to approve remotely. */
  items: RemoteSettingsProposalItem[]
  skipped?: string[] | null
}

/** One page of the whole text of an approval that the snapshot cut (`approval_detail`). Offsets count the Mac's characters, not UTF-16 units. */
export interface RemoteApprovalDetail {
  chat: string
  approval: string
  offset: number
  text: string
  /** `offset` of the next page; absent on the last one. */
  nextOffset?: number
  totalChars: number
  /** Names the whole text; only the last page has it. */
  digest?: string
  /** The approval no longer waits. */
  notFound?: boolean
}

export interface RemoteQuestionOption {
  label: string
  description?: string | null
  preview?: string | null
}

export interface RemoteQuestion {
  id: string
  header?: string | null
  text: string
  options: RemoteQuestionOption[]
  multiSelect?: boolean | null
  allowsOther: boolean
  secret?: boolean | null
  required: boolean
}

export type InteractionKind = 'questions' | 'form' | 'link' | 'unsupported'
export type MacOnlyReason = 'secret' | 'tooLarge' | 'unsupported' | 'link' | 'setup'

export interface RemoteInteraction {
  id: string
  kind: string
  message?: string | null
  questions: RemoteQuestion[]
  canAnswer: boolean
  canDecline: boolean
  macOnly?: string | null
}

/** One page of a form that is too large for the snapshot (`interaction_detail`). The joined `chunk`s are the JSON of a `RemoteInteraction`. */
export interface RemoteInteractionDetail {
  chat: string
  interaction: string
  offset: number
  chunk: string
  nextOffset?: number
  totalChars: number
  /** Names the whole form; only the last page has it, and `commands.answerInteraction` sends it back. */
  digest?: string
  /** The request no longer waits, or it can be answered only on the Mac. */
  notFound?: boolean
}

/** A whole large form, joined from its pages. */
export type LoadedInteraction = { notFound: true } | { notFound?: undefined; interaction: RemoteInteraction; digest: string }

/** Messages of a chat's queue from `offset`, in delivery order (`queue_list`). */
export interface RemoteQueueList {
  chat: string
  offset: number
  items: RemoteQueuedMessage[]
  /** All messages of the queue. */
  total: number
  nextOffset?: number
}

export interface RemoteQueuedMessage {
  id: string
  /** The start of the message when `truncated`; the full text comes from `Engine.fetchQueueMessageText`. */
  text: string
  truncated?: boolean | null
  command?: string | null
  claimed?: boolean | null
  origin?: MessageOrigin | null
}

/** Full text of one queued message, loaded from the Mac on demand (`queue_detail`). */
export interface RemoteQueuedMessageDetail {
  id?: string | null
  text?: string | null
  /** The version of `text` that an edit names, so the Mac refuses it when the message changed since. */
  baseHash?: string | null
  /** The message is too long for a live packet; `text` is absent. */
  truncated?: boolean | null
  /** The message is no longer in the queue. */
  notFound?: boolean | null
}

/** Source of one backlog decision, loaded from the Mac on demand (`backlog_detail`). Only `project` and `item` are set when it no longer waits. */
export interface RemoteBacklogDetail {
  project: string
  item: string
  summary?: string | null
  /** The item's full text in the backlog file. */
  sourceText?: string | null
  section?: string | null
  file?: string | null
  predictedFiles?: string[] | null
  protectedFiles?: string[] | null
  /** The texts or the file lists are cut. */
  truncated?: boolean | null
}

/** Body of a project card that the snapshot left on the Mac, loaded on demand (`overview_card_body`). `body` is absent when the card changed. */
export interface RemoteOverviewCardBody {
  project: string
  card: string
  digest: string
  body?: string | null
  /** `body` is cut, so it does not count as read. */
  truncated?: boolean | null
}

/** One skill of the composer's `/` list. */
export interface RemoteSkillItem {
  name: string
  /** What the composer inserts, with a trailing space. */
  invocation: string
  description: string
  /** `project` for a skill of the project; other values name where the Mac found it. */
  origin: string
}

/** The skills a chat of one project and agent can use, loaded from the Mac on demand (`skills_list`). */
export interface RemoteSkillsList {
  skills: RemoteSkillItem[]
  /** The list does not have every skill. */
  truncated?: boolean | null
}

/** One archived chat of the Archive page. */
export interface RemoteArchiveChat {
  id: string
  project: string
  title: string
  /** ISO 8601 time of the last update. */
  updated: string
  agent?: string | null
  /** The part of a message that matches the search; absent when only the title or the project matches. */
  snippet?: string | null
  /** A `send` command to this chat restores it and delivers the message. */
  canSend: boolean
  /** The Mac accepts `commands.deleteChat` for this chat. */
  canDelete: boolean
}

/** One page of archived chats, loaded from the Mac on demand (`archive_list`). */
export interface RemoteArchiveList {
  chats: RemoteArchiveChat[]
  /** Position of the first chat of this page among all matching chats. */
  offset: number
  /** All matching chats. */
  total: number
  /** `offset` of the next page; absent on the last one. */
  nextOffset?: number | null
}

/** One sidebar row of `RemoteProjectChatsPage`; the fields mean the same as in `RemoteChat`. */
export interface RemoteSidebarChat {
  id: string
  project: string
  title: string
  updated: string
  sidebarOrder?: number | null
  agent?: string | null
  running: boolean
  pinned?: boolean | null
  keepActive?: boolean | null
  unread?: boolean | null
  unreadCompletionID?: string | null
  chatSearch?: boolean | null
  coordinator?: boolean | null
  state?: RemoteChatState | null
  limitContinueAt?: string | null
  restartWaiting?: boolean | null
  restartInterruptedAt?: string | null
  canArchive?: boolean | null
  archiveBlockReason?: string | null
  canDelete?: boolean | null
}

/** One page of a project's active chats in sidebar order, loaded from the Mac on demand (`project_chats`). */
export interface RemoteProjectChatsPage {
  chats: RemoteSidebarChat[]
  /** Position of the first chat of this page among the project's chats. */
  offset: number
  /** All listed chats of the project. */
  total: number
  /** `offset` of the next page; absent on the last one. */
  nextOffset?: number | null
}

/** One page of an archived chat's messages, loaded from the Mac on demand (`archive_chat`); the chat stays archived. */
export interface RemoteArchiveChatDetail {
  chat?: RemoteArchiveChat | null
  /** Oldest first. */
  messages: RemoteMessage[]
  /** Message ID to send as `before` for the previous page; absent when nothing older is left. */
  before?: string | null
  /** The chat is not in the archive of a shared project. */
  notFound?: boolean | null
  /** The Mac could not read the stored messages. */
  unavailable?: boolean | null
}

/** What the agent did in one turn besides its messages, in counts only; `RemoteTurnDetail` has the bodies. */
export interface RemoteTurnSummary {
  /** The first agent message of the turn; its user message while there is none; `leading` for what precedes the first message. */
  id: string
  /** `id` is a user message, so the summary goes after it; otherwise it goes before the message. */
  after?: boolean | null
  actions?: number | null
  thinking?: boolean | null
  thinkingSeconds?: number | null
  planDone?: number | null
  planTotal?: number | null
}

/** One page of a chat's messages, loaded from the Mac on demand (`chat_history`). */
export interface RemoteChatHistoryPage {
  /** Oldest first. */
  messages: RemoteMessage[]
  turnSummaries?: RemoteTurnSummary[] | null
  compactions?: RemoteCompactionMarker[] | null
  /** Message ID to send as `before` for the previous page; absent when nothing older is left. */
  before?: string | null
  /** All user and agent messages of the chat. */
  total: number
  /** The chat is not in a shared project. */
  notFound?: boolean | null
  /** The Mac could not read the stored messages. */
  unavailable?: boolean | null
}

/** One shell command or tool call of a turn, together with its result. */
export interface RemoteTurnActionStep {
  id: string
  title: string
  /** First line of a shell command. */
  command?: string | null
  badge?: string | null
  status?: 'pending' | 'inProgress' | 'completed' | 'failed' | 'awaitingApproval' | 'rejected' | 'cancelled' | (string & {}) | null
  exitCode?: number | null
  failed?: boolean | null
  seconds?: number | null
  locations?: string[] | null
  /** The `step` section has more than this row. */
  hasDetail?: boolean | null
}

export type RemoteTurnDetailSection = 'thinking' | 'actions' | 'step' | 'plan'

/** A part of one turn, loaded from the Mac on demand (`turn_detail`). */
export interface RemoteTurnDetail {
  /** The thinking, or the output of a step, from `offset` on. */
  text?: string | null
  /** Unicode scalars of the text, or rows of the actions list; not a length of a JavaScript string. */
  offset?: number | null
  /** `offset` of the next page; absent on the last one. */
  nextOffset?: number | null
  totalChars?: number | null
  thinkingSeconds?: number | null
  steps?: RemoteTurnActionStep[] | null
  totalSteps?: number | null
  title?: string | null
  command?: string | null
  inputSummary?: string | null
  status?: RemoteTurnActionStep['status']
  exitCode?: number | null
  failed?: boolean | null
  seconds?: number | null
  locations?: string[] | null
  plan?: RemoteChatPlan | null
  /** The Mac stores a long text or command without a part of it. */
  capped?: boolean | null
  /** The chat was archived, so the Mac keeps only the first line. */
  archived?: boolean | null
  notFound?: boolean | null
  unavailable?: boolean | null
}

export interface RemoteTurnProgressStep {
  title: string
  status: 'pending' | 'in_progress' | 'completed' | 'skipped' | 'failed' | string
}

export interface RemoteChatPlanStep {
  title: string
  status: 'pending' | 'in_progress' | 'completed' | 'skipped' | 'failed' | string
}

export interface RemoteChatPlan {
  turnID?: string | null
  explanation?: string | null
  steps: RemoteChatPlanStep[]
}

export interface RemoteTurnProgressCheckpoint {
  id: string
  current: string
  done: string[]
  next?: string | null
  elapsedSeconds: number
  generatedAt: string
}

export interface RemoteTurnProgress {
  turnID: string
  current?: string | null
  done: string[]
  next?: string | null
  updatedAt?: string | null
  startedAt?: string | null
  activeTool?: string | null
  refreshing?: boolean | null
  model?: string | null
  steps?: RemoteTurnProgressStep[] | null
  history?: RemoteTurnProgressCheckpoint[] | null
}

export interface RemoteCrossReviewStage {
  kind: 'draft' | 'review' | 'feedback' | string
  status: 'pending' | 'in_progress' | 'completed' | 'interrupted' | 'failed' | string
  startedAt?: string | null
  finishedAt?: string | null
  summary?: string | null
  error?: string | null
  model?: string | null
  modelTitle?: string | null
  effort?: string | null
}

export interface RemoteCrossReviewRound {
  number: number
  reviewerModel?: string | null
  reviewerModelTitle?: string | null
  reviewerEffort?: string | null
  draft: RemoteCrossReviewStage
  review: RemoteCrossReviewStage
  feedback: RemoteCrossReviewStage
}

export interface RemoteCrossReview {
  id: string
  task: string
  totalRounds: number
  currentRound: number
  status: 'running' | 'paused' | 'completed' | 'failed' | string
  authorModel?: string | null
  authorModelTitle?: string | null
  authorEffort?: string | null
  defaultReviewerModel: string
  defaultReviewerModelTitle: string
  defaultReviewerEffort: string
  startedAt: string
  updatedAt: string
  finishedAt?: string | null
  pauseReason?: string | null
  finalSummary?: string | null
  resumable: boolean
  /** The Mac accepts `commands.stopCrossReview` now; absent otherwise and on older hosts. */
  canStop?: boolean | null
  rounds: RemoteCrossReviewRound[]
}

export interface RemoteHandoffProposal {
  id: string
  targetProjectID: string
  targetProjectName: string
  title: string
  prompt: string
  useWorktree?: boolean | null
  createdAt: string
  defaultAgent?: string | null
  defaultModel?: string | null
  defaultEffort?: string | null
  defaultRoleAddOns?: string[] | null
  defaultSkipVerifyBuild?: boolean | null
  supportsVerifyBuild?: boolean | null
  launching?: boolean | null
  planID?: string | null
  stepID?: string | null
  stepPosition?: number | null
  totalSteps?: number | null
  countdownSeconds?: number | null
  countdownFireAt?: string | null
  selectionIssue?: string | null
  hasSuggestedSelection?: boolean | null
  hidden?: boolean | null
  /** The chat that holds the card. */
  sourceChatID?: string | null
  sourceChatTitle?: string | null
  /** Report of the plan step before this one; absent for a standalone card and on older hosts. */
  previousStepSummary?: string | null
  previousStepNotes?: string | null
}

/** A chat linked to another one by a handoff. */
export interface RemoteHandoffLink {
  id: string
  title: string
  projectID?: string | null
}

export interface RemoteHandoffPlanStep {
  id: string
  position: number
  title: string
  targetProjectID: string
  targetProjectName: string
  prompt: string
  acceptanceCriteria?: string | null
  useWorktree?: boolean | null
  status: 'pending' | 'staged' | 'running' | 'preparing' | 'launching' | 'uncertain' | 'completed' | 'skipped' | 'cancelled' | string
  result?: 'done' | 'not_done' | string | null
  chatID?: string | null
  summary?: string | null
  commitSHA?: string | null
  effectiveRoleID?: string | null
  effectiveRoleName?: string | null
  isOperatorRole?: boolean | null
  canStageNext?: boolean | null
  isDismissed?: boolean | null
  agent?: string | null
  suggestedModel?: string | null
  suggestedEffort?: string | null
  model?: string | null
  effort?: string | null
  hasModelOverride?: boolean | null
  hasEffortOverride?: boolean | null
  roleAddOns?: string[] | null
  effectiveRoleAddOns?: string[] | null
  skipVerifyBuild?: boolean | null
  disableIdleTakeover?: boolean | null
  supportsVerifyBuild?: boolean | null
  selectionIssue?: string | null
  /** What the step's agent left for the next step. */
  nextStepNotes?: string | null
}

export interface RemoteHandoffPlanCountdown {
  planID: string
  nextStepID: string
  nextStepPosition: number
  totalSteps: number
  nextStepTitle: string
  targetProjectName: string
  proposalID: string
  remainingSeconds: number
  fireAt: string
  summary?: string | null
  nextStepNotes?: string | null
}

export interface RemoteHandoffPlan {
  id: string
  title: string
  sourceChatID: string
  documentPath?: string | null
  completedCount: number
  totalSteps: number
  cancelled?: boolean | null
  finished?: boolean | null
  closed?: boolean | null
  autoAdvanceEnabled?: boolean | null
  autoAdvanceOpenChat?: boolean | null
  autoAdvanceAgent?: string | null
  autoAdvanceModel?: string | null
  autoAdvanceEffort?: string | null
  pausedReason?: string | null
  pausedDetail?: string | null
  pausedRequiresReapproval?: boolean | null
  pausedIsTransient?: boolean | null
  operatorBlocked?: boolean | null
  planImmutableDigest: string
  countdown?: RemoteHandoffPlanCountdown | null
  steps: RemoteHandoffPlanStep[]
  /** The project the current step works in. */
  projectID?: string | null
  /** Place in the plan queue; absent when the plan is not queued. */
  queueState?: 'waiting' | 'predecessorFailed' | 'expired' | (string & {}) | null
  queuedAfterPlanID?: string | null
  /** Title of the plan or chat that must end first; absent when it is not shared. */
  queuedAfterPlanTitle?: string | null
  /** The Mac accepts `commands.handoffPlanClose` now. */
  canClose?: boolean | null
  /** How the steps deliver their work now; absent on older hosts. */
  deliveryPolicy?: RemoteHandoffPlanDeliveryPolicyID | (string & {}) | null
  /** The branch the steps share; absent before the first step starts. */
  planBranch?: string | null
  /** The Mac accepts `commands.handoffPlanDeliveryPolicy` now. */
  canToggleDeliveryPolicy?: boolean | null
}

export type RemoteHandoffPlanDeliveryPolicyID = 'plan_branch' | 'per_step'

export interface RemoteHandoffPlanDeliveryPolicy {
  planID: string
  deliveryPolicy: RemoteHandoffPlanDeliveryPolicyID
}

export type RemoteHandoffPlanStepActionID = 'reset_uncertain' | 'restore_dismissed' | 'skip' | 'unskip'

export interface RemoteHandoffPlanStepAction {
  planID: string
  stepID: string
  action: RemoteHandoffPlanStepActionID
}

export type RemoteHandoffPlanAutoAction = 'enable' | 'disable' | 'resume' | 'reapprove'

export interface RemoteHandoffPlanAutoStep {
  stepID: string
  agent?: string | null
  model?: string | null
  effort?: string | null
  useDefaultModel?: boolean | null
  roleAddOns?: string[] | null
  skipVerifyBuild?: boolean | null
  disableIdleTakeover?: boolean | null
}

export interface RemoteHandoffPlanStepConfig {
  planID: string
  stepID: string
  agent?: string | null
  model?: string | null
  effort?: string | null
  useDefaultModel?: boolean | null
  useDefaultEffort?: boolean | null
  roleAddOns?: string[] | null
  inheritProjectAddOns?: boolean | null
  skipVerifyBuild?: boolean | null
  disableIdleTakeover?: boolean | null
}

export interface RemoteHandoffPlanAuto {
  planID: string
  action: RemoteHandoffPlanAutoAction
  planDigest?: string | null
  agent?: string | null
  model?: string | null
  effort?: string | null
  useDefaultModel?: boolean | null
  roleAddOns?: string[] | null
  stepSelections?: RemoteHandoffPlanAutoStep[] | null
  openChat?: boolean | null
}

export interface RemoteHandoffPlanStageNext {
  planID: string
  stepID: string
  summary?: string | null
}

export interface RemoteHandoffLaunch {
  id: string
  project: string
  agent: string
  role?: string | null
  model?: string | null
  effort?: string | null
  useDefaultModel?: boolean | null
  roleAddOns?: string[] | null
  skipVerifyBuild?: boolean | null
  disableIdleTakeover?: boolean | null
  title: string
  prompt: string
  worktree?: boolean | null
}

export type RemoteWorkStatus = 'running' | 'completed' | 'failed' | 'stopped'

export interface RemoteSubagent {
  id: string
  title: string
  type?: string | null
  status: RemoteWorkStatus | string
  stalled?: boolean | null
  background?: boolean | null
  startedAt: string
  endedAt?: string | null
  activity?: string | null
  toolUses?: number | null
  tokens?: number | null
  pendingTools?: string[] | null
}

export type RemoteBackgroundTaskKind = 'shell' | 'monitor' | 'workflow' | 'mcp' | 'other'

export interface RemoteBackgroundTask {
  id: string
  kind: RemoteBackgroundTaskKind | string
  title: string
  command?: string | null
  status: RemoteWorkStatus | string
  stalled?: boolean | null
  parentID?: string | null
  startedAt: string
  endedAt?: string | null
  activity?: string | null
  hasOutput?: boolean | null
}

export interface RemoteWorkDetailStep {
  id: string
  kind: 'message' | 'tool' | 'result' | string
  title?: string | null
  text?: string | null
  command?: string | null
  resultText?: string | null
  status?: 'running' | 'completed' | 'failed' | string | null
  isError?: boolean | null
}

export interface RemoteWorkDetail {
  prompt?: string | null
  report?: string | null
  droppedSteps?: number | null
  steps?: RemoteWorkDetailStep[] | null
  command?: string | null
  output?: string | null
  outputTotalBytes?: number | null
  outputTruncated?: boolean | null
  outputError?: string | null
  truncated?: boolean | null
  notFound?: boolean | null
  /** Coding workers only, like the three below: `git diff --stat` of the workspace after the run. */
  diffStat?: string | null
  /** `git status --short` lines of the workspace after the run. */
  changedFiles?: string[] | null
  error?: string | null
  verificationStatus?: RemoteCodingWorkerVerification | (string & {}) | null
}

export type RemoteWorkDetailTarget = 'subagent' | 'task' | 'coding_worker'

export type RemoteCodingWorkerStatus =
  | 'running' | 'completed' | 'blocked' | 'max_turns' | 'timed_out' | 'cancelled' | 'rate_limited' | 'auth_error' | 'failed'
export type RemoteCodingWorkerVerification = 'passed' | 'passed_then_modified' | 'failed' | 'in_flight' | 'ran_unverified' | 'not_run'

/** One coding worker run without its steps and result, which `work_detail` brings. */
export interface RemoteCodingWorker {
  id: string
  goal: string
  model: string
  effort: string
  status: RemoteCodingWorkerStatus | (string & {})
  currentTurn: number
  maxTurns: number
  activity?: string | null
  startedAt: string
  finishedAt?: string | null
  changedFilesCount?: number | null
  error?: string | null
  /** Absent when unknown. */
  verificationStatus?: RemoteCodingWorkerVerification | (string & {}) | null
}

/** The offer to continue a chat after a usage limit resets. */
export interface RemoteLimitResume {
  /** ISO 8601; absent when the Mac does not know the reset time. */
  resetsAt?: string | null
  /** ISO 8601 time of the scheduled continuation; absent until the user arms it. */
  continueAt?: string | null
  /** The Mac accepts `commands.limitResume` with `arm` now. */
  canArm: boolean
}

export type LimitResumeChoice = 'arm' | 'cancel' | 'dismiss'

/** Why a chat's queue does not move (`QueueWaitReasonCode` on the Mac); a newer Mac may send other codes. */
export type QueueWaitReasonCode =
  | 'worktreeMissing' | 'codingWorkerHoldsChat' | 'chatUnavailable' | 'isChangingChat' | 'chatNotAcceptingMessages' | 'queuePaused'
  | 'missingProject' | 'agentConnecting' | 'agentOffline' | 'authRequired' | 'queueWaiting' | 'restoringSession'

export interface RemoteChat {
  /** The Overview coordinator started this chat. */
  launchedByCoordinator?: boolean | null
  audioJobs?: { id: string; stage: string; path?: string }[]
  id: string
  project: string
  title: string
  running: boolean
  turn?: string | null
  messages: RemoteMessage[]
  approvals: RemoteApproval[]
  supportsPhotos?: boolean | null
  settings?: RemoteChatSettings | null
  readOnly?: boolean | null
  agent?: string | null
  activity?: string | null
  runningSince?: string | null
  /** ISO 8601 timestamp of the running turn's last observed event; absent when idle or on older hosts. */
  lastActivityAt?: string | null
  /** ISO 8601 timestamp when the running turn became stalled on the Mac; absent when progressing, idle, or on older hosts. */
  stalledSince?: string | null
  /** The running turn is stuck and the Mac accepts `commands.retryStuckTurn` for it now. */
  canRetryStuckTurn?: boolean | null
  interactions?: RemoteInteraction[] | null
  queue?: RemoteQueuedMessage[] | null
  queueCount?: number | null
  queuePaused?: boolean | null
  /** Absent while the queue moves or is empty, and on older hosts. */
  queueWaitReasonCode?: QueueWaitReasonCode | (string & {}) | null
  /** ISO 8601 time since which the queue does not move. */
  queueWaitingSince?: string | null
  /** The chat's worktree folder is gone: the chat takes no messages, only `commands.archiveChat` or a new chat. */
  worktreeMissing?: boolean | null
  /** The unsent text of such a chat, without Mac folder paths and cut to 4000 characters. */
  worktreeMissingText?: string | null
  canQueue?: boolean | null
  canInterrupt?: boolean | null
  skipVerifyBuild?: boolean | null
  disableIdleTakeover?: boolean | null
  /** Web additions. */
  web?: boolean | null
  webMessages?: number | null
  chatSearch?: boolean | null
  /** The Overview coordinator: its handoffs never keep its own model. */
  coordinator?: boolean | null
  /** Archived wakeup audit log: hidden from sidebar/chat lists, openable by link. */
  wakeupAudit?: boolean | null
  pinned?: boolean | null
  keepActive?: boolean | null
  updated?: string | null
  sidebarOrder?: number | null
  unread?: boolean | null
  unreadCompletionID?: string | null
  progress?: RemoteTurnProgress | null
  /** The latest agent plan, also while the chat is idle; absent on older hosts or without a plan. */
  plan?: RemoteChatPlan | null
  crossReview?: RemoteCrossReview | null
  handoffs?: RemoteHandoffProposal[] | null
  handoffPlan?: RemoteHandoffPlan | null
  /** The chat whose handoff card started this one; absent when there is none, it is not shared, and on older hosts. */
  handoffParentChatID?: string | null
  handoffParentChatTitle?: string | null
  /** The latest active chats started from this chat's handoff cards. */
  handoffChildren?: RemoteHandoffLink[] | null
  /** The card that started this chat, so the page that launched it can open the chat. */
  handoffProposalID?: string | null
  /** Context use of the chat; absent on older hosts and until its agent reports token counts. */
  context?: RemoteChatContext | null
  /** The latest context compactions, oldest first; absent when there are none and on older hosts. */
  compactions?: RemoteCompactionMarker[] | null
  /** All user and agent messages on the Mac, which `chat_history` pages through; absent on older hosts. */
  totalMessages?: number | null
  /** The turns that `messages` belong to; absent on older hosts. */
  turnSummaries?: RemoteTurnSummary[] | null
  /** Compact current state of sub-agents in this chat; absent when empty or on older hosts. */
  subagents?: RemoteSubagent[] | null
  /** Compact current state of background tasks in this chat; absent when empty or on older hosts. */
  backgroundTasks?: RemoteBackgroundTask[] | null
  /** The latest coding workers of this chat, newest first; absent when none or on older hosts. */
  codingWorkers?: RemoteCodingWorker[] | null
  /** Set while the chat's session is in Google Drive or its restore failed; absent otherwise and on older hosts. */
  coldSession?: RemoteColdSession | null
  /** Set while the idle chat stopped on a usage limit; absent otherwise and on older hosts. */
  limitResume?: RemoteLimitResume | null
  /** True when the idle chat stopped (last turn cancelled) and can be resumed with one click; absent otherwise and on older hosts. */
  stopped?: boolean | null
  /** Absent on older hosts. */
  state?: RemoteChatState | null
  /** The Mac accepts `commands.archiveChat` for this chat now; absent on older hosts and for a chat that is never archived this way. */
  canArchive?: boolean | null
  /** The work that keeps the chat out of the archive, in the Mac's language. */
  archiveBlockReason?: string | null
  /** The Mac accepts `commands.deleteChat` for this chat now; absent on older hosts and for a chat that is never deleted this way. */
  canDelete?: boolean | null
  /** ISO 8601 time when the Mac continues the chat after a usage limit; absent unless the user scheduled it. */
  limitContinueAt?: string | null
  /** True when the chat waits for the app restart. */
  restartWaiting?: boolean | null
  /** ISO 8601 time of the app restart that interrupted the chat's work; absent while it runs, once a later turn finishes, and on older hosts. */
  restartInterruptedAt?: string | null
}

/** Context use of a chat with the Mac's own percentages and thresholds. A flag is true or absent. */
export interface RemoteChatContext {
  /** Share of the window in use; absent while the window is unknown. */
  percent?: number | null
  /** Tokens in use, and the size of the window. */
  last?: number | null
  window?: number | null
  /** Token totals of the conversation; `cached` is part of `input`. */
  input?: number | null
  cached?: number | null
  cachedPercent?: number | null
  output?: number | null
  measuredAt: string
  /** The prompt cache expires `cacheTTL` seconds after this time. */
  lastRequestAt?: string | null
  cacheTTL?: number | null
  high?: boolean | null
  suggestCompact?: boolean | null
  /** The Mac accepts `commands.compactChat` for this chat now. */
  canCompact?: boolean | null
  /** Suggest a new chat for the next task, naming `nudgeTokensText` tokens. */
  nudgeNewChat?: boolean | null
  nudgeTokensText?: string | null
}

/** A context compaction, placed after the message `afterMessageID`. */
export interface RemoteCompactionMarker {
  id: string
  /** The last message before the compaction; absent when there is none. The page may not list it. */
  afterMessageID?: string | null
  /** Context tokens before and after, when known. */
  before?: number | null
  after?: number | null
  /** The engine's own value, such as `auto` or `manual`. */
  trigger?: string | null
  inProgress?: boolean | null
}

export interface RemoteSnapshot {
  version: number
  projects: RemoteProject[]
  chats: RemoteChat[]
  /** What the Mac supports beyond `version`; absent on older hosts. Read it with `hasRemoteCapability`. */
  remoteCapabilities?: string[] | null
}

export interface RemoteDevice {
  id: string
  owner: string
  name: string
  seen: string
  snapshot: RemoteSnapshot
  projects: string[]
  revision?: number | null
}

/** Result of `read_remote_updates(device_id, since_revision)`: the device with an empty chat list, the chats changed after
 *  `since_revision`, and the full chat order. `projects` is missing when the list did not change after that revision. */
export interface RemoteSnapshotDelta {
  device: Omit<RemoteDevice, 'snapshot'> & { snapshot: Omit<RemoteSnapshot, 'projects'> & Partial<Pick<RemoteSnapshot, 'projects'>> }
  chats: RemoteChat[]
  order: string[]
}

export type CommandKind =
  | 'send' | 'stop' | 'allow' | 'deny' | 'create' | 'configure' | 'file'
  | 'answer' | 'queue' | 'interrupt' | 'restore' | 'search' | 'control'

export type CommandStatus = 'pending' | 'claimed' | 'submitted' | 'stop_requested' | 'rejected' | 'uncertain'

export interface RemoteSettingsChange {
  options: RemoteChatOptions
  expected?: RemoteChatOptions | null
  expectedProjectAccess?: RemoteAccessMode | null
}

export interface RemotePhoto { id: string; data: string }

export interface RemoteCommand {
  attachment_ids?: string[]
  photos?: RemotePhoto[] | null
  id: string
  owner: string
  device: string
  project: string
  chat: string
  kind: CommandKind | string
  text: string
  approval?: string | null
  turn?: string | null
  status: CommandStatus | string
  settings?: RemoteSettingsChange | null
  answers?: Record<string, string> | null
}

/** A full message of a web chat (`remote_web_messages`). */
export interface WebMessage {
  id: string
  seq: number
  role: MessageRole
  text: string
  truncated?: boolean | null
  images?: RemoteImage[] | null
  imageError?: boolean | null
  origin?: MessageOrigin | null
  /** ISO 8601 timestamp of the message (send time, stage time, or reply completion time); absent on older hosts/schemas. */
  at?: string | null
  /** Elapsed turn duration in whole seconds for assistant replies; absent on older hosts/schemas. */
  duration?: number | null
  updated?: string | null
}

/** Lightweight `(id, updated)` row returned by reconciliation index queries. */
export interface WebMessageStub {
  id: string
  updated?: string | null
}

/** Cheap safety-probe result (`count` + latest `updated`) for active chats. */
export interface WebMessagesProbe {
  count: number
  maxUpdated: string | null
}

/** Realtime invalidation (`changed` broadcast on `remote:<owner>`). */
export interface RemoteInvalidation {
  entity: string
  device: string
  id?: string
  status?: string
  chat?: string
}
