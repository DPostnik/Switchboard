import Darwin
import Foundation

/// Status of one step stored inside `handoff-plans/<planID>.json` (written only by `ChatDirectoryRuntime/server.py`
/// in Stages 1a/1b).
public enum HandoffPlanStepStatus: String, Codable, Equatable, Sendable {
    case pending
    case staged
    case completed
}

/// What the agent reported in `complete_handoff_step`: whether the step's task was carried out.
public enum HandoffPlanStepResult: String, Codable, Equatable, Sendable {
    case done
    case notDone = "not_done"
}

/// How the work of a plan reaches the project.
public enum HandoffPlanDeliveryPolicy: String, Codable, Equatable, Sendable, UnknownTolerantEnum {
    /// All steps commit to one branch in one checkout; only release checkpoints build, install and publish it.
    case planBranch = "plan_branch"
    /// Each step delivers its own work.
    case perStep = "per_step"

    public static var unknownFallback: Self { .perStep }
}

/// Effective step status resolved by combining `plan.json` with app-owned `SavedState.handoffPlanControls`
/// and live chats, ordered from highest to lowest priority.
public enum HandoffPlanEffectiveStepStatus: String, Codable, Equatable, Sendable {
    case cancelled
    case skipped
    case completed
    case uncertain
    case launching
    case preparing
    case running
    case staged
    case pending
}

/// App-owned launch-gate state for a plan step (`SavedState.handoffPlanControls`).
public enum HandoffPlanStepLaunchState: String, Codable, Equatable, Sendable, UnknownTolerantEnum {
    case preparing
    case launching
    case launched
    case uncertain

    public static var unknownFallback: Self { .uncertain }
}

/// Persisted link on `Chat` identifying which handoff plan step the chat executes.
public struct HandoffPlanRef: Codable, Equatable, Hashable, Sendable {
    public var planID: String
    public var stepID: String

    public init(planID: String, stepID: String) {
        self.planID = planID.lowercased()
        self.stepID = stepID.lowercased()
    }
}

/// Record of a manual fallback completion in `SavedState` (never mutates `plan.json`).
public struct HandoffPlanManualCompletion: Codable, Equatable, Sendable {
    public var summary: String?
    public var completedAt: Date

    public init(summary: String? = nil, completedAt: Date = Date()) {
        self.summary = summary
        self.completedAt = completedAt
    }
}

/// User-configured per-step overrides stored in `HandoffPlanControl.stepOverrides` (`metadata.sqlite`).
/// Takes precedence over `HandoffPlanStep.model`/`effort` suggestions from `plan.json` and persists across restarts
/// even when `autoAdvance` is disabled. `roleAddOns` is user-only (never written by `create_handoff_plan`).
public struct HandoffPlanStepOverride: Codable, Equatable, Sendable {
    public var agent: AgentConnectionID?
    /// True when the user explicitly chose a model (or explicit project default when `model == nil`).
    public var hasModelOverride: Bool
    public var model: String?
    /// True when the user explicitly chose a reasoning effort (or explicit project default when `effort == nil`).
    public var hasEffortOverride: Bool
    public var effort: String?
    /// Canonical sorted `RoleAddOn` raw values; `nil` means inherit the target project's `chatRoleAddOns`.
    public var roleAddOns: [String]?
    /// Explicit user override for verify build (`true` = disable verify build, `false` = force enabled, `nil` = inherit step suggestion / default ON).
    public var skipVerifyBuild: Bool?

    public init(
        agent: AgentConnectionID? = nil,
        hasModelOverride: Bool = false,
        model: String? = nil,
        hasEffortOverride: Bool = false,
        effort: String? = nil,
        roleAddOns: [String]? = nil,
        skipVerifyBuild: Bool? = nil
    ) {
        self.agent = agent
        self.hasModelOverride = hasModelOverride
        self.model = hasModelOverride ? HandoffPlanAutoAdvance.normalizedSelection(model) : nil
        self.hasEffortOverride = hasEffortOverride
        self.effort = hasEffortOverride ? HandoffPlanAutoAdvance.normalizedSelection(effort) : nil
        self.roleAddOns = HandoffPlanAutoAdvance.normalizedRoleAddOns(roleAddOns)
        self.skipVerifyBuild = skipVerifyBuild
    }

    public var isEmpty: Bool {
        agent == nil && !hasModelOverride && !hasEffortOverride && roleAddOns == nil && skipVerifyBuild == nil
    }

    private enum CodingKeys: String, CodingKey {
        case agent, hasModelOverride, model, hasEffortOverride, effort, roleAddOns, skipVerifyBuild
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agent = try container.decodeIfPresent(AgentConnectionID.self, forKey: .agent)
        let decodedModel = HandoffPlanAutoAdvance.normalizedSelection(try container.decodeIfPresent(String.self, forKey: .model))
        let decodedEffort = HandoffPlanAutoAdvance.normalizedSelection(try container.decodeIfPresent(String.self, forKey: .effort))
        hasModelOverride = try container.decodeIfPresent(Bool.self, forKey: .hasModelOverride) ?? (decodedModel != nil)
        model = hasModelOverride ? decodedModel : nil
        hasEffortOverride = try container.decodeIfPresent(Bool.self, forKey: .hasEffortOverride) ?? (decodedEffort != nil)
        effort = hasEffortOverride ? decodedEffort : nil
        roleAddOns = HandoffPlanAutoAdvance.normalizedRoleAddOns(try container.decodeIfPresent([String].self, forKey: .roleAddOns))
        skipVerifyBuild = try container.decodeIfPresent(Bool.self, forKey: .skipVerifyBuild)
    }
}

/// Place of a plan in the queue behind another plan or chat, stored in `HandoffPlanControl.queueState`.
public enum HandoffPlanQueueState: String, Codable, Equatable, CaseIterable, Sendable, UnknownTolerantEnum {
    case waiting, predecessorFailed, expired
    /// An unknown state never starts a plan.
    public static var unknownFallback: Self { .predecessorFailed }
}

/// App-owned control state for one handoff plan, stored in `SavedState.handoffPlanControls` (written only by Swift;
/// read-only from `metadata.sqlite` by `ChatDirectoryRuntime/server.py`).
public struct HandoffPlanControl: Codable, Equatable, Sendable {
    public var stepChatIDs: [String: String]
    public var stepLaunchStates: [String: HandoffPlanStepLaunchState]
    public var dismissedStepIDs: Set<String>
    /// When the coordinator last brought back a closed step card at the user's request, by lowercase step ID.
    public var dismissedRestoredAt: [String: Date]
    public var skippedStepIDs: Set<String>
    public var manualStepCompletions: [String: HandoffPlanManualCompletion]
    public var cancelledAt: Date?
    public var finishedAt: Date?
    /// The user closed the unfinished plan; restoring clears it, unlike `cancelledAt`.
    public var closedAt: Date?
    /// `HandoffPlan.replacedAt` that already closed the plan, so a plan the user restored stays open.
    public var replacedAt: Date?
    /// Cancelled or closed: nothing of the plan may be staged or launched.
    public var isWithdrawn: Bool { cancelledAt != nil || closedAt != nil }
    public var autoAdvanceEnabled: Bool
    public var autoAdvanceOpenChat: Bool
    public var planImmutableDigest: String?
    public var approvedSteps: [String: HandoffPlanApprovedStep]
    public var stepOverrides: [String: HandoffPlanStepOverride]
    public var pausedReason: HandoffPlanPauseReason? {
        didSet { if pausedReason?.keepsDetail != true { pausedDetail = nil } }
    }
    /// What exactly is unavailable, refused or awaited, in the app language of that moment. Only for reasons with `keepsDetail`.
    public var pausedDetail: String?
    public var evaluatedAutoAdvanceStepIDs: Set<String>
    /// Step IDs (lowercased) whose chat was already evaluated for auto-mark-read and archive after plan completion.
    public var completionArchiveEvaluatedStepIDs: Set<String>
    /// User-facing media and document deliverables extracted from completed steps, by lowercase step ID.
    public var stepDeliverables: [String: [HandoffPlanDeliverable]]
    /// When the plan's deliverables were surfaced in Overview, so resolving the event does not re-create it.
    public var deliverablesSurfacedAt: Date?
    /// When the user dismissed the plan's deliverables: nothing lists or surfaces them any more.
    public var deliverablesDismissedAt: Date?
    /// User-facing final summary of the completed plan (from coordinator digest or deterministic step synthesis).
    public var finalSummary: String?
    /// When the user dismissed the missing video-guide prompt for this plan.
    public var videoGuideDismissedAt: Date?
    /// Set on plans made since digests exist; an earlier plan never gets one.
    public var coordinatorDigestEligible: Bool?
    /// The coordinator turned auto-advance on: each launch also needs its mandate, budget and quota. An approval by the user clears it.
    public var coordinatorManagedAutoAdvance: Bool?
    /// Place in the plan queue. All queue fields stay outside the plan and step digests.
    public var queueState: HandoffPlanQueueState?
    /// The plan that must end first; nil when the plan waits for `queuedAfterChatID`.
    public var queuedAfterPlanID: String?
    /// The chat that must end first; nil when the plan waits for `queuedAfterPlanID`.
    public var queuedAfterChatID: String?
    public var queuedForProjectID: UUID?
    public var queuedAt: Date?
    /// Since when the predecessor no longer holds the project; the queue's time limit counts from here.
    public var queuedEligibleSince: Date?
    /// Since when the plan has waited for the release pool to publish the work before it.
    public var awaitingBatchPublishSince: Date?
    public var queuedAutoAdvance: Bool?
    public var queuedByCoordinatorChatID: String?
    /// Set while the queue checks and launches the plan; one left by a crash marks an unfinished launch.
    public var queuedLaunchClaimID: String?
    /// The user asked for this plan, so background plans of the same project give way to it. Nil on older plans means false.
    public var userPriority: Bool?
    public var isUserPriority: Bool { userPriority == true }
    /// The earliest time of the next try after `.queuedQuotaWait`.
    public var resumeAfter: Date?
    /// Start of the current quota or slot wait.
    public var transientWaitSince: Date?
    /// Since when that wait has no known end, because the limits are unknown or name no reset.
    public var quotaUnknownSince: Date?
    /// HEAD of the plan's checkout when each step started, by lowercase step ID; only for steps on the plan's branch.
    public var stepBaseSHAs: [String: String]

    public init(
        stepChatIDs: [String: String] = [:],
        stepLaunchStates: [String: HandoffPlanStepLaunchState] = [:],
        dismissedStepIDs: Set<String> = [],
        dismissedRestoredAt: [String: Date] = [:],
        skippedStepIDs: Set<String> = [],
        manualStepCompletions: [String: HandoffPlanManualCompletion] = [:],
        cancelledAt: Date? = nil,
        finishedAt: Date? = nil,
        closedAt: Date? = nil,
        autoAdvanceEnabled: Bool = false,
        autoAdvanceOpenChat: Bool = false,
        planImmutableDigest: String? = nil,
        approvedSteps: [String: HandoffPlanApprovedStep] = [:],
        stepOverrides: [String: HandoffPlanStepOverride] = [:],
        pausedReason: HandoffPlanPauseReason? = nil,
        pausedDetail: String? = nil,
        evaluatedAutoAdvanceStepIDs: Set<String> = [],
        completionArchiveEvaluatedStepIDs: Set<String> = [],
        stepDeliverables: [String: [HandoffPlanDeliverable]] = [:],
        deliverablesSurfacedAt: Date? = nil,
        deliverablesDismissedAt: Date? = nil,
        finalSummary: String? = nil,
        videoGuideDismissedAt: Date? = nil,
        coordinatorDigestEligible: Bool? = nil,
        coordinatorManagedAutoAdvance: Bool? = nil,
        queueState: HandoffPlanQueueState? = nil,
        queuedAfterPlanID: String? = nil,
        queuedForProjectID: UUID? = nil,
        queuedAt: Date? = nil,
        queuedEligibleSince: Date? = nil,
        queuedAutoAdvance: Bool? = nil,
        queuedByCoordinatorChatID: String? = nil,
        queuedLaunchClaimID: String? = nil,
        resumeAfter: Date? = nil,
        transientWaitSince: Date? = nil,
        quotaUnknownSince: Date? = nil,
        queuedAfterChatID: String? = nil,
        userPriority: Bool? = nil,
        stepBaseSHAs: [String: String] = [:]
    ) {
        self.stepChatIDs = stepChatIDs
        self.stepLaunchStates = stepLaunchStates
        self.dismissedStepIDs = dismissedStepIDs
        self.dismissedRestoredAt = dismissedRestoredAt
        self.skippedStepIDs = skippedStepIDs
        self.manualStepCompletions = manualStepCompletions
        self.cancelledAt = cancelledAt
        self.finishedAt = finishedAt
        self.closedAt = closedAt
        self.autoAdvanceEnabled = autoAdvanceEnabled
        self.autoAdvanceOpenChat = autoAdvanceOpenChat
        self.planImmutableDigest = planImmutableDigest
        self.approvedSteps = approvedSteps
        self.stepOverrides = stepOverrides
        self.pausedReason = pausedReason
        self.pausedDetail = pausedDetail
        self.evaluatedAutoAdvanceStepIDs = evaluatedAutoAdvanceStepIDs
        self.completionArchiveEvaluatedStepIDs = completionArchiveEvaluatedStepIDs
        self.stepDeliverables = stepDeliverables
        self.deliverablesSurfacedAt = deliverablesSurfacedAt
        self.deliverablesDismissedAt = deliverablesDismissedAt
        self.finalSummary = finalSummary
        self.videoGuideDismissedAt = videoGuideDismissedAt
        self.coordinatorDigestEligible = coordinatorDigestEligible
        self.coordinatorManagedAutoAdvance = coordinatorManagedAutoAdvance
        self.queueState = queueState
        self.queuedAfterPlanID = queuedAfterPlanID
        self.queuedForProjectID = queuedForProjectID
        self.queuedAt = queuedAt
        self.queuedEligibleSince = queuedEligibleSince
        self.queuedAutoAdvance = queuedAutoAdvance
        self.queuedByCoordinatorChatID = queuedByCoordinatorChatID
        self.queuedLaunchClaimID = queuedLaunchClaimID
        self.resumeAfter = resumeAfter
        self.transientWaitSince = transientWaitSince
        self.quotaUnknownSince = quotaUnknownSince
        self.queuedAfterChatID = queuedAfterChatID
        self.userPriority = userPriority
        self.stepBaseSHAs = stepBaseSHAs
    }

    private enum CodingKeys: String, CodingKey {
        case stepChatIDs, stepLaunchStates, dismissedStepIDs, dismissedRestoredAt, skippedStepIDs, manualStepCompletions, cancelledAt, finishedAt, closedAt, replacedAt
        case autoAdvanceEnabled, autoAdvanceOpenChat, planImmutableDigest, approvedSteps, stepOverrides, pausedReason, pausedDetail, evaluatedAutoAdvanceStepIDs, completionArchiveEvaluatedStepIDs, stepDeliverables, deliverablesSurfacedAt, deliverablesDismissedAt, finalSummary, videoGuideDismissedAt
        case coordinatorDigestEligible, coordinatorManagedAutoAdvance
        case queueState, queuedAfterPlanID, queuedForProjectID, queuedAt, queuedEligibleSince, awaitingBatchPublishSince, queuedAutoAdvance, queuedByCoordinatorChatID
        case queuedLaunchClaimID, resumeAfter, transientWaitSince, quotaUnknownSince
        case queuedAfterChatID, userPriority, stepBaseSHAs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        stepChatIDs = try container.decodeIfPresent([String: String].self, forKey: .stepChatIDs) ?? [:]
        stepLaunchStates = try container.decodeIfPresent([String: HandoffPlanStepLaunchState].self, forKey: .stepLaunchStates) ?? [:]
        dismissedStepIDs = try container.decodeIfPresent(Set<String>.self, forKey: .dismissedStepIDs) ?? []
        dismissedRestoredAt = try container.decodeIfPresent([String: Date].self, forKey: .dismissedRestoredAt) ?? [:]
        skippedStepIDs = try container.decodeIfPresent(Set<String>.self, forKey: .skippedStepIDs) ?? []
        manualStepCompletions = try container.decodeIfPresent([String: HandoffPlanManualCompletion].self, forKey: .manualStepCompletions) ?? [:]
        cancelledAt = try container.decodeIfPresent(Date.self, forKey: .cancelledAt)
        finishedAt = try container.decodeIfPresent(Date.self, forKey: .finishedAt)
        closedAt = try container.decodeIfPresent(Date.self, forKey: .closedAt)
        replacedAt = try container.decodeIfPresent(Date.self, forKey: .replacedAt)
        autoAdvanceEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoAdvanceEnabled) ?? false
        autoAdvanceOpenChat = try container.decodeIfPresent(Bool.self, forKey: .autoAdvanceOpenChat) ?? false
        planImmutableDigest = try container.decodeIfPresent(String.self, forKey: .planImmutableDigest)
        approvedSteps = try container.decodeIfPresent([String: HandoffPlanApprovedStep].self, forKey: .approvedSteps) ?? [:]
        stepOverrides = try container.decodeIfPresent([String: HandoffPlanStepOverride].self, forKey: .stepOverrides) ?? [:]
        pausedReason = try container.decodeIfPresent(HandoffPlanPauseReason.self, forKey: .pausedReason)
        pausedDetail = try container.decodeIfPresent(String.self, forKey: .pausedDetail)
        evaluatedAutoAdvanceStepIDs = try container.decodeIfPresent(Set<String>.self, forKey: .evaluatedAutoAdvanceStepIDs) ?? []
        completionArchiveEvaluatedStepIDs = try container.decodeIfPresent(Set<String>.self, forKey: .completionArchiveEvaluatedStepIDs) ?? []
        stepDeliverables = try container.decodeIfPresent([String: [HandoffPlanDeliverable]].self, forKey: .stepDeliverables) ?? [:]
        deliverablesSurfacedAt = try container.decodeIfPresent(Date.self, forKey: .deliverablesSurfacedAt)
        deliverablesDismissedAt = try container.decodeIfPresent(Date.self, forKey: .deliverablesDismissedAt)
        finalSummary = try container.decodeIfPresent(String.self, forKey: .finalSummary)
        videoGuideDismissedAt = try container.decodeIfPresent(Date.self, forKey: .videoGuideDismissedAt)
        coordinatorDigestEligible = try container.decodeIfPresent(Bool.self, forKey: .coordinatorDigestEligible)
        coordinatorManagedAutoAdvance = try container.decodeIfPresent(Bool.self, forKey: .coordinatorManagedAutoAdvance)
        queueState = try container.decodeIfPresent(HandoffPlanQueueState.self, forKey: .queueState)
        queuedAfterPlanID = try container.decodeIfPresent(String.self, forKey: .queuedAfterPlanID)
        queuedForProjectID = try container.decodeIfPresent(UUID.self, forKey: .queuedForProjectID)
        queuedAt = try container.decodeIfPresent(Date.self, forKey: .queuedAt)
        queuedEligibleSince = try container.decodeIfPresent(Date.self, forKey: .queuedEligibleSince)
        awaitingBatchPublishSince = try container.decodeIfPresent(Date.self, forKey: .awaitingBatchPublishSince)
        queuedAutoAdvance = try container.decodeIfPresent(Bool.self, forKey: .queuedAutoAdvance)
        queuedByCoordinatorChatID = try container.decodeIfPresent(String.self, forKey: .queuedByCoordinatorChatID)
        queuedLaunchClaimID = try container.decodeIfPresent(String.self, forKey: .queuedLaunchClaimID)
        resumeAfter = try container.decodeIfPresent(Date.self, forKey: .resumeAfter)
        transientWaitSince = try container.decodeIfPresent(Date.self, forKey: .transientWaitSince)
        quotaUnknownSince = try container.decodeIfPresent(Date.self, forKey: .quotaUnknownSince)
        queuedAfterChatID = try container.decodeIfPresent(String.self, forKey: .queuedAfterChatID)
        userPriority = try container.decodeIfPresent(Bool.self, forKey: .userPriority)
        stepBaseSHAs = try container.decodeIfPresent([String: String].self, forKey: .stepBaseSHAs) ?? [:]
    }
}

/// One step inside a multi-step handoff plan (`handoff-plans/<planID>.json`).
public struct HandoffPlanStep: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var targetProjectID: UUID
    public var targetProjectName: String
    public var prompt: String
    public var useWorktree: Bool
    public var acceptanceCriteria: String?
    /// Optional agent-suggested model ID from `create_handoff_plan` (overridden by manual UI selection).
    public var model: String?
    /// Optional agent-suggested reasoning effort from `create_handoff_plan` (overridden by manual UI selection).
    public var effort: String?
    /// Optional suggestion from `create_handoff_plan` to disable verify build for this step (overridden by manual UI selection).
    public var skipVerifyBuild: Bool?
    /// Keychain services the step cannot work without. Any of the three needs keeps the step from starting without secrets.
    public var requiredKeychainItems: [String]?
    /// Folders outside the project the step cannot work without.
    public var requiredExtraRoots: [String]?
    /// The step cannot work without the project's `.env*` files.
    public var requiredDevEnvFiles: Bool?
    /// Whether the step builds, installs and publishes the plan's branch; nil means only the last step does.
    public var isReleaseCheckpoint: Bool?
    public var status: HandoffPlanStepStatus
    public var proposalID: String?
    /// Nil for an unfinished step and for steps completed before results existed.
    public var result: HandoffPlanStepResult?
    public var summary: String?
    public var commitSHA: String?
    /// Files of `commitSHA`, collected and capped by `complete_handoff_step`.
    public var changedFiles: [String]?
    public var nextStepNotes: String?
    public var completedAt: Date?
    public var completedByChatID: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        title: String,
        targetProjectID: UUID,
        targetProjectName: String,
        prompt: String,
        useWorktree: Bool = false,
        acceptanceCriteria: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        skipVerifyBuild: Bool? = nil,
        requiredKeychainItems: [String]? = nil,
        requiredExtraRoots: [String]? = nil,
        requiredDevEnvFiles: Bool? = nil,
        isReleaseCheckpoint: Bool? = nil,
        status: HandoffPlanStepStatus = .pending,
        proposalID: String? = nil,
        result: HandoffPlanStepResult? = nil,
        summary: String? = nil,
        commitSHA: String? = nil,
        changedFiles: [String]? = nil,
        nextStepNotes: String? = nil,
        completedAt: Date? = nil,
        completedByChatID: String? = nil
    ) {
        self.id = id.lowercased()
        self.title = title
        self.targetProjectID = targetProjectID
        self.targetProjectName = targetProjectName
        self.prompt = prompt
        self.useWorktree = useWorktree
        self.acceptanceCriteria = acceptanceCriteria
        self.model = HandoffPlanAutoAdvance.normalizedSelection(model)
        self.effort = HandoffPlanAutoAdvance.normalizedSelection(effort)
        self.skipVerifyBuild = skipVerifyBuild == true ? true : nil
        self.requiredKeychainItems = requiredKeychainItems
        self.requiredExtraRoots = requiredExtraRoots
        self.requiredDevEnvFiles = requiredDevEnvFiles
        self.isReleaseCheckpoint = isReleaseCheckpoint
        self.status = status
        self.proposalID = proposalID
        self.result = result
        self.summary = summary
        self.commitSHA = commitSHA
        self.changedFiles = changedFiles
        self.nextStepNotes = nextStepNotes
        self.completedAt = completedAt
        self.completedByChatID = completedByChatID
    }

    public func isEffectiveReleaseCheckpoint(at index: Int, in plan: HandoffPlan) -> Bool {
        isReleaseCheckpoint ?? (index == plan.steps.count - 1)
    }
}

/// A multi-step handoff plan stored in `~/Library/Application Support/Switchboard/handoff-plans/<planID>.json`.
public struct HandoffPlan: Codable, Identifiable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maximumFileBytes = 1_048_576
    public static let maximumTitleBytes = 240
    public static let maximumDocumentPathBytes = 512
    public static let maximumSharedContextBytes = 8_192
    public static let maximumPromptBytes = 16_384
    public static let maximumAcceptanceCriteriaBytes = 4_096
    public static let maximumSummaryBytes = 4_096
    public static let maximumNextStepNotesBytes = 4_096
    public static let maximumSteps = 15
    public static let maximumActivePlansPerChat = 10
    public static let perStepReservationBytes = 16_896
    public static let maximumPreviousReportsBytes = 8_192
    public static let earlierReportTruncationBytes = 200
    public static let retentionDays = 30

    public var version: Int
    public var id: String
    public var sourceChatID: String
    public var title: String
    public var documentPath: String?
    public var documentProjectID: UUID?
    public var documentProjectName: String?
    public var sharedContext: String?
    public var steps: [HandoffPlanStep]
    public var createdAt: Date
    public var updatedAt: Date
    /// When a newer plan or card of the same chat replaced this plan, and its ID.
    public var replacedAt: Date?
    public var replacedByID: String?
    /// Nil in plans made before the policy existed; read `effectiveDeliveryPolicy`.
    public var deliveryPolicy: HandoffPlanDeliveryPolicy?
    /// The branch and checkout of a `planBranch` plan, set by the app when the first step starts.
    public var planBranch: String?
    public var planWorktreePath: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        sourceChatID: String,
        title: String,
        documentPath: String? = nil,
        documentProjectID: UUID? = nil,
        documentProjectName: String? = nil,
        sharedContext: String? = nil,
        steps: [HandoffPlanStep],
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        version: Int = HandoffPlan.currentVersion,
        deliveryPolicy: HandoffPlanDeliveryPolicy? = nil,
        planBranch: String? = nil,
        planWorktreePath: String? = nil
    ) {
        self.version = version
        self.id = id.lowercased()
        self.sourceChatID = sourceChatID
        self.title = title
        self.documentPath = documentPath
        self.documentProjectID = documentProjectID
        self.documentProjectName = documentProjectName
        self.sharedContext = sharedContext
        self.steps = steps
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deliveryPolicy = deliveryPolicy
        self.planBranch = planBranch
        self.planWorktreePath = planWorktreePath
    }

    /// One branch needs several steps, all in one project; any other plan delivers each step on its own.
    public var effectiveDeliveryPolicy: HandoffPlanDeliveryPolicy {
        deliveryPolicy == .planBranch && steps.count > 1 && Set(steps.map(\.targetProjectID)).count == 1 ? .planBranch : .perStep
    }

    /// Normalizes a UUID string to lowercase canonical form, returning nil for non-UUID strings.
    public static func normalizedUUID(_ raw: String) -> String? {
        UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.uuidString.lowercased()
    }

    /// Deterministic proposal ID shared by Swift and Python: `hp-<planHex12>-<stepHex12>` (all lowercase).
    public static func deterministicProposalID(planID: String, stepID: String) -> String {
        let planHex = planID.lowercased().filter(\.isHexDigit).prefix(12)
        let stepHex = stepID.lowercased().filter(\.isHexDigit).prefix(12)
        return "hp-\(planHex)-\(stepHex)"
    }

    /// Effective status of a step combining `plan.json` and `SavedState.handoffPlanControls`.
    /// Priority: cancelled -> skipped -> completed -> uncertain -> launching -> preparing -> running -> staged -> pending.
    public func effectiveStatus(
        for step: HandoffPlanStep,
        control: HandoffPlanControl?,
        activeChatIDs: Set<String>
    ) -> HandoffPlanEffectiveStepStatus {
        let stepKey = step.id.lowercased()
        if control?.cancelledAt != nil { return .cancelled }
        if control?.skippedStepIDs.contains(stepKey) == true || control?.skippedStepIDs.contains(step.id) == true {
            return .skipped
        }
        if step.status == .completed
            || control?.manualStepCompletions[stepKey] != nil
            || control?.manualStepCompletions[step.id] != nil {
            return .completed
        }
        let launchState = control?.stepLaunchStates[stepKey] ?? control?.stepLaunchStates[step.id]
        switch launchState {
        case .uncertain: return .uncertain
        case .launching: return .launching
        case .preparing: return .preparing
        case .launched, nil: break
        }
        if let chatID = control?.stepChatIDs[stepKey] ?? control?.stepChatIDs[step.id],
           activeChatIDs.contains(chatID) {
            return .running
        }
        if step.status == .staged { return .staged }
        return .pending
    }

    public func step(id stepID: String) -> HandoffPlanStep? {
        let target = stepID.lowercased()
        return steps.first { $0.id.lowercased() == target }
    }

    public func stepIndex(id stepID: String) -> Int? {
        let target = stepID.lowercased()
        return steps.firstIndex { $0.id.lowercased() == target }
    }

    /// First step after `stepID` that is neither completed (in plan or manually) nor skipped.
    public func nextPendingStep(after stepID: String, control: HandoffPlanControl?) -> HandoffPlanStep? {
        guard let index = stepIndex(id: stepID) else { return nil }
        let afterIndex = steps.index(after: index)
        guard afterIndex < steps.endIndex else { return nil }
        for candidate in steps[afterIndex...] {
            let key = candidate.id.lowercased()
            let skipped = control?.skippedStepIDs.contains(key) == true || control?.skippedStepIDs.contains(candidate.id) == true
            let completed = candidate.status == .completed
                || control?.manualStepCompletions[key] != nil
                || control?.manualStepCompletions[candidate.id] != nil
            if !skipped && !completed {
                return candidate
            }
        }
        return nil
    }

    /// Whether every step in the plan is completed or skipped, or the plan is cancelled.
    public func isFinished(control: HandoffPlanControl?) -> Bool {
        if control?.cancelledAt != nil { return true }
        return steps.allSatisfy { step in
            let key = step.id.lowercased()
            return step.status == .completed
                || control?.manualStepCompletions[key] != nil
                || control?.manualStepCompletions[step.id] != nil
                || control?.skippedStepIDs.contains(key) == true
                || control?.skippedStepIDs.contains(step.id) == true
        }
    }

    /// The replacement date the app has not applied to `control` yet.
    public func unhandledReplacement(control: HandoffPlanControl?) -> Date? {
        replacedAt == control?.replacedAt ? nil : replacedAt
    }

    /// Replaced and not restored by the user since.
    public func isReplaced(control: HandoffPlanControl?) -> Bool {
        replacedAt != nil && (control?.closedAt != nil || unhandledReplacement(control: control) != nil)
    }

    /// Steps to show as done; a step reported as not done is finished but does not count.
    public func completedCount(control: HandoffPlanControl?) -> Int {
        steps.filter { step in
            if step.result == .notDone { return false }
            let key = step.id.lowercased()
            return step.status == .completed
                || control?.manualStepCompletions[key] != nil
                || control?.manualStepCompletions[step.id] != nil
        }.count
    }

    // MARK: - Sanitization & Prompt Isolation Helpers

    /// Rejects control characters `< 0x20` (including newlines and tabs), trims whitespace, and enforces UTF-8 byte cap.
    public static func sanitizeSingleLine(_ raw: String, maxBytes: Int) -> String? {
        guard !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else { return nil }
        return trimmed
    }

    /// Rejects control characters `< 0x20` except `\n` and `\t` (and `\r`, which is normalized to `\n`), trims, and enforces UTF-8 byte cap.
    public static func sanitizeMultiLine(_ raw: String, maxBytes: Int) -> String? {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.unicodeScalars.contains(where: { scalar in
            (scalar.value < 0x20 && scalar != "\n" && scalar != "\t") || scalar.value == 0x7F
        }) else { return nil }
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else { return nil }
        return trimmed
    }

    /// Validates a repository-relative document path reference (never grants filesystem access).
    /// Rejects leading `/`, `~`, `\`, `..` segments, NUL, newlines, control characters, and lengths > 512 UTF-8 bytes.
    public static func sanitizeDocumentPath(_ raw: String) -> String? {
        guard let cleaned = sanitizeSingleLine(raw, maxBytes: maximumDocumentPathBytes) else { return nil }
        if cleaned.hasPrefix("/") || cleaned.hasPrefix("~") || cleaned.contains("\\") { return nil }
        let components = cleaned.split(separator: "/", omittingEmptySubsequences: false)
        if components.contains(where: { $0 == ".." }) { return nil }
        return cleaned
    }

    /// Validates an optional git commit SHA or branch/tag ref (no `..`, no leading `-`, no whitespace/control chars).
    public static func sanitizeCommitSHA(_ raw: String) -> String? {
        guard let cleaned = sanitizeSingleLine(raw, maxBytes: 64) else { return nil }
        if cleaned.hasPrefix("-") || cleaned.hasPrefix("/") || cleaned.hasSuffix("/") || cleaned.contains("..") {
            return nil
        }
        let hexAllowed = cleaned.count >= 7 && cleaned.count <= 64 && cleaned.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x46)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
        }
        if hexAllowed { return cleaned }
        let refAllowed = cleaned.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar == "." || scalar == "_" || scalar == "/" || scalar == "-"
        }
        return refAllowed ? cleaned : nil
    }

    /// Truncates `text` so its UTF-8 representation fits in `maxBytes` without splitting multi-byte characters.
    public static func truncateUTF8(_ text: String, maxBytes: Int, ellipsis: String = "…") -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        let ellipsisBytes = ellipsis.utf8.count
        guard maxBytes > ellipsisBytes else {
            return prefixUTF8(text, maxBytes: maxBytes)
        }
        return prefixUTF8(text, maxBytes: maxBytes - ellipsisBytes) + ellipsis
    }

    private static func prefixUTF8(_ text: String, maxBytes: Int) -> String {
        var bytes = 0
        var end = text.startIndex
        for index in text.indices {
            let charBytes = text[index].utf8.count
            if bytes + charBytes > maxBytes { break }
            bytes += charBytes
            end = text.index(after: index)
        }
        return String(text[..<end])
    }

    /// Generates 12 lowercase hex characters for per-prompt untrusted-data wrapper tags.
    public static func randomNonceHex12() -> String {
        var rng = SystemRandomNumberGenerator()
        let value = rng.next() & 0xFFFF_FFFF_FFFF
        return String(format: "%012llx", value)
    }

    /// Neutralizes any attempt to close or spoof `<previous-step-report-...>` tags inside untrusted text.
    public static func neutralizeReportTags(_ text: String, nonce: String) -> String {
        var cleaned = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        cleaned = String(cleaned.unicodeScalars.filter { scalar in
            (scalar.value >= 0x20 || scalar == "\n" || scalar == "\t") && scalar.value != 0x7F
        })
        // Case-insensitive replacement of `previous-step-report` so no opening/closing tag variant can break out.
        if let regex = try? NSRegularExpression(pattern: "previous-step-report", options: [.caseInsensitive]) {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "previous_step_report")
        }
        if !nonce.isEmpty {
            cleaned = cleaned.replacingOccurrences(of: nonce, with: "[redacted-nonce]", options: [.caseInsensitive])
        }
        return cleaned
    }
}

/// Parses `/handoff-plan`, `$handoff-plan`, and `/project:handoff-plan` user invocations.
public struct HandoffPlanInvocation: Equatable, Sendable {
    public let task: String

    public init(task: String) {
        self.task = task
    }

    public init?(_ text: String) {
        let trimmedStart = text.drop(while: \.isWhitespace)
        let commandEnd = trimmedStart.firstIndex(where: \.isWhitespace) ?? trimmedStart.endIndex
        let command = String(trimmedStart[..<commandEnd])
        guard ["/handoff-plan", "/project:handoff-plan", "$handoff-plan"].contains(command) else { return nil }
        self.task = trimmedStart[commandEnd...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Combines the bundled `Skills/handoff-plan/SKILL.md` instructions with the user's task.
    public func prompt(skillMarkdown: String, language: AppLanguage = L10n.language) -> String {
        let instructions = Self.stripFrontMatter(skillMarkdown).trimmingCharacters(in: .whitespacesAndNewlines)
        let taskSection: String
        if task.isEmpty {
            taskSection = L10n.text(
                "Пользователь вызвал `/handoff-plan` без описания. Уточни задачу или разбей текущую обсуждаемую работу на пошаговый план.",
                "The user invoked `/handoff-plan` without extra text. Clarify the task or break the current discussion into a step-by-step plan.",
                language: language
            )
        } else {
            taskSection = L10n.text("Задача пользователя:\n\(task)", "User task:\n\(task)", language: language)
        }
        guard !instructions.isEmpty else { return taskSection }
        return instructions + "\n\n" + taskSection
    }

    private static func stripFrontMatter(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n"),
              let closing = normalized.range(of: "\n---\n", range: normalized.index(normalized.startIndex, offsetBy: 4)..<normalized.endIndex) else {
            return normalized
        }
        return String(normalized[closing.upperBound...])
    }
}

/// Errors thrown when mutating a pending step in `HandoffPlanStore` under `flock`.
public enum HandoffPlanStoreError: Error, Equatable, Sendable {
    case invalidPlanID
    case planNotFound
    case stepNotFound
    case stepNotPending
    case invalidTitle
    case invalidPrompt
    case invalidAcceptanceCriteria
    case invalidProjectName
    case tooManySteps
    case fileTooLarge
    case lockFailed
    case writeFailed
}

/// Store for `~/Library/Application Support/Switchboard/handoff-plans/<planID>.json`, synchronized with
/// `ChatDirectoryRuntime/server.py` through exclusive `flock` on `<planID>.lock`.
public enum HandoffPlanStore {
    public static let directoryName = "handoff-plans"
    public static var directory: URL { Locations.root.appendingPathComponent(directoryName, isDirectory: true) }

    public static func isValidPlanID(_ id: String) -> Bool {
        HandoffPlan.normalizedUUID(id) != nil
    }

    public static func planURL(id: String, directory: URL = directory) -> URL {
        directory.appendingPathComponent(id.lowercased() + ".json")
    }

    public static func lockURL(id: String, directory: URL = directory) -> URL {
        directory.appendingPathComponent(id.lowercased() + ".lock")
    }

    public static func load(
        id: String,
        projects: [Project] = [],
        directory: URL = directory,
        manager: FileManager = .default
    ) -> HandoffPlan? {
        guard let normalizedID = HandoffPlan.normalizedUUID(id) else { return nil }
        let file = planURL(id: normalizedID, directory: directory)
        let projectNames = Dictionary(uniqueKeysWithValues: projects.filter { !$0.isRemoved }.map { ($0.id, $0.name) })
        return decodePlan(at: file, expectedStem: normalizedID, projectNames: projectNames, manager: manager)
    }

    public static func loadAll(
        projects: [Project] = [],
        directory: URL = directory,
        manager: FileManager = .default
    ) -> [HandoffPlan] {
        guard let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return [] }
        let projectNames = Dictionary(uniqueKeysWithValues: projects.filter { !$0.isRemoved }.map { ($0.id, $0.name) })
        var plans: [HandoffPlan] = []
        for file in entries where file.pathExtension == "json" {
            let stem = file.deletingPathExtension().lastPathComponent
            guard let normalized = HandoffPlan.normalizedUUID(stem), normalized == stem else { continue }
            if let plan = decodePlan(at: file, expectedStem: normalized, projectNames: projectNames, manager: manager) {
                plans.append(plan)
            }
        }
        return plans.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
    }

    private static func decodePlan(
        at file: URL,
        expectedStem: String,
        projectNames: [UUID: String],
        manager: FileManager
    ) -> HandoffPlan? {
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values?.isSymbolicLink != true, values?.isRegularFile == true else { return nil }
        if let size = values?.fileSize, size > HandoffPlan.maximumFileBytes { return nil }
        guard let data = try? Data(contentsOf: file), data.count <= HandoffPlan.maximumFileBytes else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var plan = try? decoder.decode(HandoffPlan.self, from: data),
              plan.version == HandoffPlan.currentVersion,
              plan.id.lowercased() == expectedStem,
              !plan.steps.isEmpty, plan.steps.count <= HandoffPlan.maximumSteps else {
            return nil
        }
        plan.id = expectedStem
        if let docID = plan.documentProjectID, let currentName = projectNames[docID] {
            plan.documentProjectName = currentName
        }
        for index in plan.steps.indices {
            plan.steps[index].id = plan.steps[index].id.lowercased()
            if let currentName = projectNames[plan.steps[index].targetProjectID] {
                plan.steps[index].targetProjectName = currentName
            }
        }
        return plan
    }

    /// Edits a `pending` step in `<planID>.json` under the same exclusive `flock` on `<planID>.lock` used by
    /// `ChatDirectoryRuntime/server.py`, writing atomically (`0600` temp + `fsync` + `rename`, `<= 1 MiB`).
    @discardableResult
    public static func updatePendingStepLocked(
        planID: String,
        stepID: String,
        title: String,
        prompt: String,
        acceptanceCriteria: String?,
        targetProjectID: UUID,
        targetProjectName: String,
        useWorktree: Bool,
        now: Date = Date(),
        directory: URL = directory,
        manager: FileManager = .default
    ) throws -> HandoffPlan {
        let step = try cleaned(HandoffPlanStep(
            title: title, targetProjectID: targetProjectID, targetProjectName: targetProjectName, prompt: prompt,
            useWorktree: useWorktree, acceptanceCriteria: acceptanceCriteria))
        return try mutatePlanLocked(planID: planID, now: now, directory: directory, manager: manager) { plan in
            guard let index = plan.stepIndex(id: stepID) else { throw HandoffPlanStoreError.stepNotFound }
            guard plan.steps[index].status == .pending else { throw HandoffPlanStoreError.stepNotPending }
            plan.steps[index].title = step.title
            plan.steps[index].prompt = step.prompt
            plan.steps[index].acceptanceCriteria = step.acceptanceCriteria
            plan.steps[index].targetProjectID = step.targetProjectID
            plan.steps[index].targetProjectName = step.targetProjectName
            plan.steps[index].useWorktree = step.useWorktree
        }
    }

    /// Adds a step at the end of the plan, within `maximumSteps` and `maximumFileBytes`.
    @discardableResult
    public static func appendStepLocked(
        planID: String, step: HandoffPlanStep, status: HandoffPlanStepStatus = .pending,
        now: Date = Date(), directory: URL = directory, manager: FileManager = .default
    ) throws -> HandoffPlan {
        let step = try cleaned(step)
        return try mutatePlanLocked(planID: planID, now: now, directory: directory, manager: manager) { plan in
            guard plan.steps.count < HandoffPlan.maximumSteps else { throw HandoffPlanStoreError.tooManySteps }
            let proposalID = status == .staged ? HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step.id) : nil
            plan.steps.append(HandoffPlanStep(
                id: step.id, title: step.title, targetProjectID: step.targetProjectID, targetProjectName: step.targetProjectName,
                prompt: step.prompt, useWorktree: step.useWorktree, acceptanceCriteria: step.acceptanceCriteria,
                model: step.model, effort: step.effort, skipVerifyBuild: step.skipVerifyBuild,
                requiredKeychainItems: step.requiredKeychainItems, requiredExtraRoots: step.requiredExtraRoots,
                requiredDevEnvFiles: step.requiredDevEnvFiles, isReleaseCheckpoint: step.isReleaseCheckpoint,
                status: status, proposalID: proposalID))
        }
    }

    /// Replaces the content of a step that has not started (`pending` or `staged`); its ID, status and card ID stay.
    @discardableResult
    public static func updateUnstartedStepLocked(
        planID: String, step: HandoffPlanStep, now: Date = Date(), directory: URL = directory, manager: FileManager = .default
    ) throws -> HandoffPlan {
        let step = try cleaned(step)
        return try mutatePlanLocked(planID: planID, now: now, directory: directory, manager: manager) { plan in
            guard let index = plan.stepIndex(id: step.id) else { throw HandoffPlanStoreError.stepNotFound }
            let status = plan.steps[index].status
            guard status == .pending || status == .staged else { throw HandoffPlanStoreError.stepNotPending }
            plan.steps[index].title = step.title
            plan.steps[index].prompt = step.prompt
            plan.steps[index].acceptanceCriteria = step.acceptanceCriteria
            plan.steps[index].targetProjectID = step.targetProjectID
            plan.steps[index].targetProjectName = step.targetProjectName
            plan.steps[index].useWorktree = step.useWorktree
            plan.steps[index].model = step.model
            plan.steps[index].effort = step.effort
            plan.steps[index].requiredKeychainItems = step.requiredKeychainItems
            plan.steps[index].requiredExtraRoots = step.requiredExtraRoots
            plan.steps[index].requiredDevEnvFiles = step.requiredDevEnvFiles
        }
    }

    /// Part of the approved plan: a change to or from `planBranch` changes `planImmutableDigest`.
    @discardableResult
    public static func updateDeliveryPolicyLocked(
        planID: String, policy: HandoffPlanDeliveryPolicy, now: Date = Date(), directory: URL = directory, manager: FileManager = .default
    ) throws -> HandoffPlan {
        try mutatePlanLocked(planID: planID, now: now, directory: directory, manager: manager) { $0.deliveryPolicy = policy }
    }

    /// Runtime state outside every digest.
    @discardableResult
    public static func updatePlanWorktreeLocked(
        planID: String, branch: String?, path: String, now: Date = Date(), directory: URL = directory, manager: FileManager = .default
    ) throws -> HandoffPlan {
        try mutatePlanLocked(planID: planID, now: now, directory: directory, manager: manager) {
            $0.planBranch = branch
            $0.planWorktreePath = path
        }
    }

    /// The step with trimmed text, or the error of its first invalid field.
    public static func cleaned(_ step: HandoffPlanStep) throws -> HandoffPlanStep {
        var step = step
        guard let title = HandoffPlan.sanitizeSingleLine(step.title, maxBytes: HandoffPlan.maximumTitleBytes) else {
            throw HandoffPlanStoreError.invalidTitle
        }
        guard let prompt = HandoffPlan.sanitizeMultiLine(step.prompt, maxBytes: HandoffPlan.maximumPromptBytes) else {
            throw HandoffPlanStoreError.invalidPrompt
        }
        if let raw = step.acceptanceCriteria, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let criteria = HandoffPlan.sanitizeMultiLine(raw, maxBytes: HandoffPlan.maximumAcceptanceCriteriaBytes) else {
                throw HandoffPlanStoreError.invalidAcceptanceCriteria
            }
            step.acceptanceCriteria = criteria
        } else {
            step.acceptanceCriteria = nil
        }
        guard let projectName = HandoffPlan.sanitizeSingleLine(step.targetProjectName, maxBytes: HandoffPlan.maximumTitleBytes) else {
            throw HandoffPlanStoreError.invalidProjectName
        }
        step.title = title; step.prompt = prompt; step.targetProjectName = projectName
        return step
    }

    private static func mutatePlanLocked(
        planID: String, now: Date, directory: URL, manager: FileManager, _ change: (inout HandoffPlan) throws -> Void
    ) throws -> HandoffPlan {
        guard let normalizedID = HandoffPlan.normalizedUUID(planID) else { throw HandoffPlanStoreError.invalidPlanID }
        let planPath = planURL(id: normalizedID, directory: directory)
        let lockFD = open(lockURL(id: normalizedID, directory: directory).path, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { throw HandoffPlanStoreError.lockFailed }
        defer {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
        }
        while flock(lockFD, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            throw HandoffPlanStoreError.lockFailed
        }
        guard var plan = decodePlan(at: planPath, expectedStem: normalizedID, projectNames: [:], manager: manager) else {
            throw HandoffPlanStoreError.planNotFound
        }
        try change(&plan)
        plan.updatedAt = now

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let encoded = try? encoder.encode(plan) else { throw HandoffPlanStoreError.writeFailed }
        guard encoded.count <= HandoffPlan.maximumFileBytes else { throw HandoffPlanStoreError.fileTooLarge }
        try writeAtomicPrivate(encoded, to: planPath, directory: directory)
        return plan
    }

    private static func writeAtomicPrivate(_ data: Data, to target: URL, directory: URL) throws {
        let tempURL = directory.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString.lowercased()).tmp")
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { throw HandoffPlanStoreError.writeFailed }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let n = write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw HandoffPlanStoreError.writeFailed
                    }
                    written += n
                }
            }
            if fsync(fd) != 0 {
                throw HandoffPlanStoreError.writeFailed
            }
            if close(fd) != 0 {
                closed = true
                throw HandoffPlanStoreError.writeFailed
            }
            closed = true
            if rename(tempURL.path, target.path) != 0 {
                throw HandoffPlanStoreError.writeFailed
            }
        } catch {
            _ = unlink(tempURL.path)
            throw error
        }
    }

    /// Removes `<planID>.json` and `<planID>.lock` under the same `flock` used by `ChatDirectoryRuntime/server.py`.
    @discardableResult
    public static func deletePlanLocked(
        id: String,
        directory: URL = directory,
        manager: FileManager = .default
    ) -> Bool {
        guard let normalizedID = HandoffPlan.normalizedUUID(id) else { return false }
        let lockPath = lockURL(id: normalizedID, directory: directory)
        let planPath = planURL(id: normalizedID, directory: directory)
        let fd = open(lockPath.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return false }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        guard flock(fd, LOCK_EX) == 0 else { return false }
        var removed = false
        let values = try? planPath.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        if values?.isSymbolicLink != true, values?.isRegularFile == true {
            removed = (try? manager.removeItem(at: planPath)) != nil
        }
        try? manager.removeItem(at: lockPath)
        return removed
    }

    /// Deletes completed or cancelled plans older than `retentionDays` when no active (non-archived) chat references them.
    /// A closed plan stays, because the user can restore it.
    /// Returns the set of plan IDs removed from disk so callers can prune `SavedState.handoffPlanControls`.
    public static func sweepExpiredPlans(
        controls: [String: HandoffPlanControl],
        activeChats: [Chat],
        now: Date = Date(),
        retentionDays: Int = HandoffPlan.retentionDays,
        directory: URL = directory,
        manager: FileManager = .default
    ) -> Set<String> {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        let activePlanIDs = Set(activeChats.compactMap { chat -> String? in
            guard !chat.isArchived else { return nil }
            return chat.handoffPlanRef?.planID.lowercased()
        })
        let plans = loadAll(directory: directory, manager: manager)
        var removed: Set<String> = []
        for plan in plans {
            let planID = plan.id.lowercased()
            guard !activePlanIDs.contains(planID) else { continue }
            let control = controls[planID] ?? controls[plan.id]
            guard control?.closedAt == nil else { continue }
            let terminalDate: Date?
            if let cancelledAt = control?.cancelledAt {
                terminalDate = cancelledAt
            } else if plan.isFinished(control: control) {
                terminalDate = control?.finishedAt ?? plan.updatedAt
            } else {
                terminalDate = nil
            }
            guard let terminalDate, terminalDate < cutoff else { continue }
            if deletePlanLocked(id: planID, directory: directory, manager: manager) {
                removed.insert(planID)
            }
        }
        return removed
    }
}
