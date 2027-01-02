// Lightweight, strictly privacy-safe Web UI interaction and UX friction tracker.
// Records only stable screen/element IDs, action kinds, timestamps, and optional UUIDs — never message text or secrets.

export type UIActionKind =
  | 'screen_view'
  | 'click'
  | 'toggle'
  | 'dismiss'
  | 'submit'
  | 'retry'
  | 'cancel'
  | 'open'
  | 'close'
  | 'shortcut'

export type UIActionCategory =
  | 'navigation'
  | 'card'
  | 'plan'
  | 'handoff'
  | 'approval'
  | 'chat'
  | 'autonomy'
  | 'job'
  | 'palette'
  | 'friction'

export type UIFrictionSignal =
  | 'manual_plan_retry'
  | 'repeated_click'
  | 'card_dismissed'
  | 'handoff_dismissed'
  | 'turn_interrupted'
  | 'auto_ready_cancelled'
  | 'proposal_denied'
  | 'quick_back_navigation'
  | 'cross_review_dismissed'

export interface RemoteUIActionEvent {
  ts: number
  session: string
  screen: string
  element: string
  action: UIActionKind
  category: UIActionCategory
  friction?: UIFrictionSignal
  project?: string
  chat?: string
  target?: string
  outcome?: string
  durationMs?: number
}

export interface UIActionInput {
  screen?: string
  element: string
  action: UIActionKind
  category: UIActionCategory
  friction?: UIFrictionSignal
  project?: string | null
  chat?: string | null
  target?: string | null
  outcome?: string | null
}

/** Canonical screen and UI element identifiers shared with Mac (`UIElementID` in `UIActionLedger.swift`). */
export const UIElementID = {
  // Screens
  screenOverviewProjects: 'overview.projects',
  screenOverviewNeedsYou: 'overview.needs_you',
  screenOverviewProject: 'overview.project',
  screenChat: 'chat',
  screenNewChat: 'new_chat',
  screenSearch: 'search',
  screenLimits: 'limits',
  screenSettings: 'settings',
  screenArchive: 'archive',
  screenJobs: 'jobs',

  // Navigation
  navScreenView: 'nav.screen_view',
  navBack: 'nav.back',
  navForward: 'nav.forward',
  navOverview: 'nav.overview',
  navNewChat: 'nav.new_chat',
  navLimits: 'nav.limits',
  navSettings: 'nav.settings',
  navArchive: 'nav.archive',
  navJobs: 'nav.jobs',
  navOverviewTabProjects: 'overview.tab.projects',
  navOverviewTabNeedsYou: 'overview.tab.needs_you',
  navOverviewProject: 'overview.project.open',
  navCoordinator: 'overview.coordinator.open',
  navChat: 'nav.chat.open',
  navSidebarToggle: 'nav.sidebar.toggle',
  navSidebarProjectToggle: 'nav.sidebar.project_toggle',
  navSidebarProjectHidden: 'nav.sidebar.project_hidden',
  navSidebarProjectPin: 'nav.sidebar.project_pin',
  navSidebarShowMore: 'nav.sidebar.show_more',

  // Quick search / palette
  paletteOpen: 'palette.open',
  paletteSelect: 'palette.select',

  // Overview cards, categories, attention, decisions & jobs
  overviewCategoryOpen: 'overview.category.open',
  overviewCoordinatorToggle: 'overview.coordinator.toggle',
  overviewCoordinatorNew: 'overview.coordinator.new',
  coordinatorAgentSelect: 'overview.coordinator.agent',
  overviewAutonomyHandoff: 'overview.autonomy.hand_off',
  overviewCardAction: 'overview.card.action',
  overviewCardUnlock: 'overview.card.unlock',
  overviewAttentionResolve: 'overview.attention.resolve',
  overviewWaitingDismiss: 'overview.waiting.dismiss',
  overviewAutoReadyCancel: 'overview.auto_ready.cancel',
  overviewBacklogAction: 'overview.backlog.action',
  overviewBacklogBatchAccept: 'overview.backlog.batch_accept',
  autonomyEventDismiss: 'autonomy.event.dismiss',
  autonomyEventResolve: 'autonomy.event.resolve',
  autonomyDecisionsOpen: 'autonomy.decisions.open',
  autonomyDecisionsStep: 'autonomy.decisions.step',
  autonomyDecisionsDiscuss: 'autonomy.decisions.discuss',
  autonomyDecisionsClose: 'autonomy.decisions.close',
  jobRunNow: 'job.run_now',
  jobToggle: 'job.toggle',
  jobStop: 'job.stop',
  jobQuotaCheck: 'job.quota.check',
  jobDelete: 'job.delete',

  // Handoff proposals & plans
  handoffLaunch: 'handoff.launch',
  handoffHide: 'handoff.hide',
  handoffDismiss: 'handoff.dismiss',
  planStepLaunch: 'plan.step.launch',
  planStepRetry: 'plan.step.retry',
  planStepDismiss: 'plan.step.dismiss',
  planAutoAdvanceToggle: 'plan.auto_advance.toggle',
  planPause: 'plan.pause',
  planCancel: 'plan.cancel',
  planQueueCancel: 'plan.queue.cancel',
  planStepAction: 'plan.step.action',
  planClose: 'plan.close',
  planDeliveryPolicyToggle: 'plan.delivery_policy.toggle',

  // Approvals & questions
  approvalAllow: 'approval.allow',
  approvalDeny: 'approval.deny',
  questionSubmit: 'question.submit',
  questionDismiss: 'question.dismiss',

  // Chat & composer
  chatCreate: 'chat.create',
  chatSend: 'chat.send',
  chatQueue: 'chat.queue',
  chatInterrupt: 'chat.interrupt',
  chatContinueStopped: 'chat.continue_stopped',
  chatModelSelect: 'chat.model.select',
  chatRoleSelect: 'chat.role.select',
  chatEffortSelect: 'chat.effort.select',
  chatVoiceToggle: 'chat.voice.toggle',
  chatAttachOpen: 'chat.attach.open',
  chatCrossReviewDismiss: 'chat.cross_review.dismiss',
  chatCrossReviewResume: 'chat.cross_review.resume',
  chatCrossReviewStop: 'chat.cross_review.stop',
  chatRetryStuckTurn: 'chat.retry_stuck_turn',
  chatLimitResume: 'chat.limit_resume',
  chatTurnProgressToggle: 'chat.turn_progress.toggle',
  chatPlanSheetOpen: 'chat.plan_sheet.open',
  chatLightboxOpen: 'chat.lightbox.open',
  chatWorkPanelOpen: 'chat.work_panel.open',
  chatWorkPanelClose: 'chat.work_panel.close',
  chatWorkPanelSelect: 'chat.work_panel.select',
  chatWorkPanelRetry: 'chat.work_panel.retry',
  chatWorkStop: 'chat.work_panel.stop',
  chatScrollBottom: 'chat.scroll_bottom',
  chatCopyMessage: 'chat.copy_message',
  chatPinToggle: 'chat.pin.toggle',
  chatKeepActiveToggle: 'chat.keep_active.toggle',
  chatIdleTakeoverToggle: 'chat.idle_takeover.toggle',
  chatCopyRef: 'chat.copy_ref',
  chatArchive: 'chat.archive',

  // Search, Limits & Settings
  searchSubmit: 'search.submit',
  limitsProviderSelect: 'limits.provider.select',
  limitsRefresh: 'limits.refresh',
  settingsThemeSelect: 'settings.theme.select',
  settingsLanguageToggle: 'settings.language.toggle',
  settingsPushToggle: 'settings.push.toggle',
  settingsRemarqToggle: 'settings.remarq.toggle',
  settingsDeviceSelect: 'settings.device.select',
  settingsBackupRun: 'settings.backup.run',
  settingsBackupSave: 'settings.backup.save',
  settingsAutoSummaryToggle: 'settings.auto_summary.toggle',
  settingsAutonomyToggle: 'settings.autonomy.toggle',
  hostAlertsToggle: 'host_alerts.toggle',
  hostNoticeDismiss: 'host_notice.dismiss',
  releasePoolFlush: 'release_pool.flush',
  releasePoolDismiss: 'release_pool.dismiss',
  releasePoolConfirmManualLive: 'release_pool.confirm_manual_live',
} as const

const MAX_TOKEN_LEN = 64
const MAX_ID_LEN = 128
const MAX_BUFFER = 100
const MAX_BATCH = 50
const AUTO_FLUSH_COUNT = 20
const AUTO_FLUSH_MS = 15_000
const QUICK_BACK_MS = 5_000
const REPEATED_CLICK_MS = 2_500
const MAX_FLOW_GAP_MS = 1_800_000

const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

function sanitize(value: string | null | undefined, maxLen: number): string | undefined {
  if (typeof value !== 'string') return undefined
  // Strip control characters and trim whitespace.
  let cleaned = ''
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i)
    if (code >= 0x20 && code !== 0x7f) cleaned += value[i]
  }
  const trimmed = cleaned.trim()
  if (!trimmed) return undefined
  return trimmed.length <= maxLen ? trimmed : trimmed.slice(0, maxLen)
}

function makeSessionID(): string {
  try {
    if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
      return crypto.randomUUID().toLowerCase()
    }
  } catch {
    // Fall back to timestamp-based ID in restricted environments.
  }
  return `web-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`
}

export type UIActionSender = (session: string, batch: RemoteUIActionEvent[]) => Promise<unknown> | void

export class UIActionTracker {
  readonly sessionID: string
  private buffer: RemoteUIActionEvent[] = []
  private currentScreen: string = UIElementID.screenOverviewProjects
  private hasScreenView = false
  private lastScreenKey: string | null = null
  private lastScreenChangedAt: number | null = null
  private lastActionTs: number | null = null
  private lastClickedElement: string | null = null
  private lastClickedTs: number | null = null
  private sender: UIActionSender | null = null
  private timer: ReturnType<typeof setTimeout> | null = null
  private now: () => number

  constructor(options?: { sessionID?: string; now?: () => number }) {
    this.sessionID = sanitize(options?.sessionID, MAX_TOKEN_LEN) ?? makeSessionID()
    this.now = options?.now ?? (() => Date.now())
  }

  attach(sender: UIActionSender | null): void {
    this.sender = sender
    if (sender && this.buffer.length > 0) this.scheduleFlush()
  }

  setScreen(screen: string): void {
    const clean = sanitize(screen, MAX_TOKEN_LEN)
    if (clean) this.currentScreen = clean
  }

  pendingCount(): number {
    return this.buffer.length
  }

  /**
   * Records a screen transition with `from:<previousScreen>` outcome (parity with Mac `recordLocationChangeUIAction`).
   * Deduplicates consecutive identical `(screen, project, chat, target)` transitions caused by re-renders.
   */
  recordScreenView(
    screen: string,
    options?: { project?: string | null; chat?: string | null; target?: string | null; force?: boolean },
  ): RemoteUIActionEvent | null {
    const cleanScreen = sanitize(screen, MAX_TOKEN_LEN) ?? this.currentScreen
    const project = typeof options?.project === 'string' && uuidPattern.test(options.project)
      ? options.project.toLowerCase()
      : ''
    const chat = sanitize(options?.chat, MAX_ID_LEN) ?? ''
    const target = sanitize(options?.target, MAX_ID_LEN) ?? ''
    const key = `${cleanScreen}|${project}|${chat}|${target}`
    if (!options?.force && this.lastScreenKey === key) return null

    const previousScreen = this.hasScreenView ? this.currentScreen : null
    const outcome = previousScreen && previousScreen !== cleanScreen ? `from:${previousScreen}` : undefined
    this.hasScreenView = true
    this.lastScreenKey = key
    return this.record({
      screen: cleanScreen,
      element: UIElementID.navScreenView,
      action: 'screen_view',
      category: 'navigation',
      project: options?.project,
      chat: options?.chat,
      target: options?.target,
      outcome,
    })
  }

  /** Records a Back navigation step and flags `quick_back_navigation` if within 5s of entering the current screen. */
  recordBackNavigation(options?: {
    screen?: string
    project?: string | null
    chat?: string | null
    target?: string | null
    outcome?: string | null
  }): RemoteUIActionEvent {
    const ts = this.now()
    const quickBack = this.lastScreenChangedAt !== null && ts - this.lastScreenChangedAt <= QUICK_BACK_MS
    return this.record({
      screen: options?.screen,
      element: UIElementID.navBack,
      action: 'click',
      category: 'navigation',
      friction: quickBack ? 'quick_back_navigation' : undefined,
      project: options?.project,
      chat: options?.chat,
      target: options?.target,
      outcome: options?.outcome,
    })
  }

  record(input: UIActionInput): RemoteUIActionEvent {
    const ts = this.now()
    const screen = sanitize(input.screen, MAX_TOKEN_LEN) ?? this.currentScreen
    const element = sanitize(input.element, MAX_ID_LEN) ?? 'unknown'
    let durationMs: number | undefined
    if (this.lastActionTs !== null) {
      const delta = ts - this.lastActionTs
      if (delta >= 0 && delta <= MAX_FLOW_GAP_MS) durationMs = Math.round(delta)
    }

    let friction = input.friction
    if (!friction && input.action !== 'screen_view' && this.lastClickedElement === element
      && this.lastClickedTs !== null && ts - this.lastClickedTs <= REPEATED_CLICK_MS) {
      friction = 'repeated_click'
    }

    this.lastActionTs = ts
    if (input.action === 'screen_view') {
      this.currentScreen = screen
      this.hasScreenView = true
      this.lastScreenChangedAt = ts
    } else {
      this.lastClickedElement = element
      this.lastClickedTs = ts
    }

    const project = typeof input.project === 'string' && uuidPattern.test(input.project)
      ? input.project.toLowerCase()
      : undefined

    const event: RemoteUIActionEvent = {
      ts,
      session: this.sessionID,
      screen,
      element,
      action: input.action,
      category: input.category,
      ...(friction ? { friction } : {}),
      ...(project ? { project } : {}),
      ...(sanitize(input.chat, MAX_ID_LEN) ? { chat: sanitize(input.chat, MAX_ID_LEN) } : {}),
      ...(sanitize(input.target, MAX_ID_LEN) ? { target: sanitize(input.target, MAX_ID_LEN) } : {}),
      ...(sanitize(input.outcome, MAX_TOKEN_LEN) ? { outcome: sanitize(input.outcome, MAX_TOKEN_LEN) } : {}),
      ...(durationMs !== undefined ? { durationMs } : {}),
    }

    this.buffer.push(event)
    if (this.buffer.length > MAX_BUFFER) {
      this.buffer.splice(0, this.buffer.length - MAX_BUFFER)
    }

    if (this.buffer.length >= AUTO_FLUSH_COUNT) {
      void this.flush()
    } else {
      this.scheduleFlush()
    }
    return event
  }

  flush(): void {
    if (this.timer !== null) {
      clearTimeout(this.timer)
      this.timer = null
    }
    if (!this.sender || this.buffer.length === 0) return
    const batch = this.buffer.splice(0, MAX_BATCH)
    try {
      void Promise.resolve(this.sender(this.sessionID, batch)).catch(() => {
        // Best-effort telemetry: never surface errors or block the UI.
      })
    } catch {
      // Best-effort telemetry: never throw synchronously.
    }
    if (this.buffer.length > 0) this.scheduleFlush()
  }

  dispose(): void {
    if (this.timer !== null) {
      clearTimeout(this.timer)
      this.timer = null
    }
    this.sender = null
  }

  private scheduleFlush(): void {
    if (this.timer !== null || !this.sender) return
    this.timer = setTimeout(() => {
      this.timer = null
      this.flush()
    }, AUTO_FLUSH_MS)
  }
}

export const uiActions = new UIActionTracker()
