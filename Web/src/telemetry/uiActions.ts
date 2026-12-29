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

  // Navigation
  navScreenView: 'nav.screen_view',
  navSidebarToggle: 'nav.sidebar.toggle',

  // Overview cards, attention & jobs
  overviewCardAction: 'overview.card.action',
  overviewCardUnlock: 'overview.card.unlock',
  overviewAttentionResolve: 'overview.attention.resolve',
  overviewAutoReadyCancel: 'overview.auto_ready.cancel',
  overviewBacklogAction: 'overview.backlog.action',
  jobRunNow: 'job.run_now',

  // Handoff proposals & plans
  handoffLaunch: 'handoff.launch',
  handoffHide: 'handoff.hide',
  handoffDismiss: 'handoff.dismiss',
  planStepLaunch: 'plan.step.launch',
  planStepRetry: 'plan.step.retry',
  planAutoAdvanceToggle: 'plan.auto_advance.toggle',
  planPause: 'plan.pause',
  planCancel: 'plan.cancel',

  // Approvals & questions
  approvalAllow: 'approval.allow',
  approvalDeny: 'approval.deny',
  questionSubmit: 'question.submit',
  questionDismiss: 'question.dismiss',

  // Chat
  chatCreate: 'chat.create',
  chatSend: 'chat.send',
  chatQueue: 'chat.queue',
  chatInterrupt: 'chat.interrupt',
  chatModelSelect: 'chat.model.select',
  chatCrossReviewDismiss: 'chat.cross_review.dismiss',
} as const

const MAX_TOKEN_LEN = 64
const MAX_ID_LEN = 128
const MAX_BUFFER = 100
const MAX_BATCH = 50
const AUTO_FLUSH_COUNT = 20
const AUTO_FLUSH_MS = 15_000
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
