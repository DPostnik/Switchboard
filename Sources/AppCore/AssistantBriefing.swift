import CryptoKit
import Foundation

// What the user reads in the morning: what shipped, what was decided and repaired without the user, and what still waits for the user.
// Pure: `WorkspaceModel+AssistantBriefing.swift` collects the facts, also while the assistant is off.

public struct AssistantBriefing: Codable, Equatable, Sendable {
    public var generatedAt: Date
    public var windowDays: Int
    public var shipped: [AssistantBriefingShippedItem]
    public var decisionsMade: [AssistantBriefingDecisionItem]
    public var fixedInBackground: [AssistantBriefingFixedItem]
    /// The most urgent first.
    public var trulyNeedsYou: [AssistantBriefingNeedsYouItem]
    /// Decisions of the shadow period, which the user judges.
    public var shadowReviewItems: [AssistantBriefingDecisionItem]
    public var needsYouCount: Int
    /// By project ID; a matter of no project is only in `needsYouCount`.
    public var needsYouByProject: [String: Int]

    public init(generatedAt: Date, windowDays: Int = AssistantBriefingBuilder.windowDays, shipped: [AssistantBriefingShippedItem] = [],
                decisionsMade: [AssistantBriefingDecisionItem] = [], fixedInBackground: [AssistantBriefingFixedItem] = [],
                trulyNeedsYou: [AssistantBriefingNeedsYouItem] = [], shadowReviewItems: [AssistantBriefingDecisionItem] = []) {
        self.generatedAt = generatedAt; self.windowDays = windowDays; self.shipped = shipped; self.decisionsMade = decisionsMade
        self.fixedInBackground = fixedInBackground; self.trulyNeedsYou = trulyNeedsYou; self.shadowReviewItems = shadowReviewItems
        needsYouCount = trulyNeedsYou.count
        needsYouByProject = trulyNeedsYou.reduce(into: [:]) { counts, item in if let project = item.projectID { counts[project, default: 0] += 1 } }
    }

    /// Only one project; `needsYouByProject` stays, because the badges show every project.
    public func filtered(projectID: String?) -> AssistantBriefing {
        guard let projectID else { return self }
        func isShown(_ id: String?) -> Bool { id?.caseInsensitiveCompare(projectID) == .orderedSame }
        var result = self
        result.shipped = shipped.filter { isShown($0.projectID) }
        result.decisionsMade = decisionsMade.filter { isShown($0.projectID) }
        result.fixedInBackground = fixedInBackground.filter { isShown($0.projectID) }
        result.trulyNeedsYou = trulyNeedsYou.filter { isShown($0.projectID) }
        result.shadowReviewItems = shadowReviewItems.filter { isShown($0.projectID) }
        result.needsYouCount = result.trulyNeedsYou.count
        return result
    }
}

private enum BriefingText {
    static func title(_ text: String) -> String { AutonomySignal.sanitized(text, limit: AssistantBriefingItemRecord.titleLimit) ?? "" }
    static func detail(_ text: String?) -> String? { AutonomySignal.sanitized(text, limit: AssistantBriefingItemRecord.detailLimit) }
}

public struct AssistantBriefingShippedItem: Codable, Equatable, Sendable, Identifiable {
    public enum SourceKind: String, Codable, Sendable {
        case batchPool = "batch_pool", backlogExecution = "backlog_execution", handoffPlan = "handoff_plan", assistantBriefing = "assistant_briefing", childChat = "child_chat"
    }
    public var id: String
    public var episodeKey: String
    public var sourceKind: SourceKind
    public var projectID: String
    public var projectName: String
    public var title: String
    public var summary: String
    public var detail: String?
    public var chatID: String?
    public var planID: String?
    public var itemKey: String?
    public var shippedSHA: String?
    public var timestamp: Date
    /// What the change brings, at most three lines (`AssistantFeatureRecap`).
    public var recapBullets: [String]?
    /// True when the video `videoGuideID` can be played over the Direct connection; nil without one.
    public var hasVideoGuide: Bool?
    public var videoGuideID: String?

    /// Redacts the texts.
    public init(episodeKey: String, sourceKind: SourceKind, projectID: String, projectName: String, title: String, summary: String = "", detail: String? = nil,
                chatID: String? = nil, planID: String? = nil, itemKey: String? = nil, shippedSHA: String? = nil, timestamp: Date) {
        id = episodeKey; self.episodeKey = episodeKey; self.sourceKind = sourceKind; self.projectID = projectID; self.projectName = projectName
        self.title = BriefingText.title(title); self.summary = BriefingText.title(summary); self.detail = BriefingText.detail(detail)
        self.chatID = chatID; self.planID = planID; self.itemKey = itemKey; self.shippedSHA = shippedSHA; self.timestamp = timestamp
    }
}

public struct AssistantBriefingDecisionItem: Codable, Equatable, Sendable, Identifiable {
    public enum SourceKind: String, Codable, Sendable {
        case assistantLive = "assistant_live", assistantShadow = "assistant_shadow", groomerReadyLight = "groomer_ready_light"
    }
    /// The ID of the decision, or `groomer:<item key>`.
    public var id: String
    public var decisionID: UUID?
    public var episodeKey: String
    public var sourceKind: SourceKind
    public var projectID: String
    public var projectName: String
    public var action: String
    public var title: String
    public var rationale: String?
    public var itemKey: String?
    public var chatID: String?
    public var shippedSHA: String?
    public var userFeedback: String?
    public var overrideReason: String?
    public var outcomeStatus: String?
    public var redoState: String?
    public var canRedo: Bool
    /// The change is published, so its redo needs the Direct connection and a confirmation.
    public var redoRequiresDirect: Bool
    /// What a redo of the decision, as it is shown, has to name.
    public var redoDigest: String?
    public var timestamp: Date

    /// `canTakeBackPublished`: the release pool works on the project.
    public init(_ decision: AssistantDecisionRecord, projectName: String, shippedSHA: String? = nil, runState: AutonomyBacklogExecutionState? = nil, canTakeBackPublished: Bool) {
        id = decision.id.uuidString; decisionID = decision.id; episodeKey = decision.episodeKey
        sourceKind = decision.mode == .live ? .assistantLive : .assistantShadow
        projectID = decision.projectID.uuidString; self.projectName = projectName; action = decision.action; title = decision.title; rationale = decision.rationale
        itemKey = decision.itemKey; chatID = decision.chatID; self.shippedSHA = shippedSHA
        userFeedback = decision.userFeedback; overrideReason = decision.overrideReason; outcomeStatus = decision.outcomeStatus; redoState = decision.redoState
        let publication = AssistantRedoPolicy.Publication(shippedSHA: shippedSHA, runState: runState)
        canRedo = decision.redoState == nil && AssistantRedoPolicy.isRedoable(decision) && publication != .settling && (publication != .published || canTakeBackPublished)
        redoRequiresDirect = publication == .published
        redoDigest = canRedo ? AssistantRedoPolicy.decisionDigest(decision: decision, shippedSHA: shippedSHA, runState: runState) : nil
        timestamp = decision.createdAt
    }
    /// An item that grooming made ready by itself.
    public init(groomedItemKey key: String, projectID: String, projectName: String, title: String, rationale: String?, chatID: String? = nil, shippedSHA: String? = nil,
                outcomeStatus: String, timestamp: Date) {
        id = Self.groomerKey(key); decisionID = nil; episodeKey = id; sourceKind = .groomerReadyLight; self.projectID = projectID; self.projectName = projectName
        action = AutonomyBacklogProvenance.groomerReadyLight.rawValue; self.title = BriefingText.title(title); self.rationale = BriefingText.detail(rationale)
        itemKey = key; self.chatID = chatID; self.shippedSHA = shippedSHA; userFeedback = nil; overrideReason = nil; self.outcomeStatus = outcomeStatus
        redoState = nil; canRedo = false; redoRequiresDirect = false; redoDigest = nil; self.timestamp = timestamp
    }
    public static func groomerKey(_ itemKey: String) -> String { "groomer:" + itemKey }
}

public struct AssistantBriefingFixedItem: Codable, Equatable, Sendable, Identifiable {
    public enum SourceKind: String, Codable, Sendable {
        case assistantBriefing = "assistant_briefing", selfHealing = "self_healing", batchIntegrator = "batch_integrator", stallRecovery = "stall_recovery", orphanTrain = "orphan_train"
    }
    public var id: String
    public var episodeKey: String
    public var sourceKind: SourceKind
    public var projectID: String
    public var projectName: String
    public var title: String
    public var detail: String?
    public var chatID: String?
    public var timestamp: Date

    /// Redacts the texts.
    public init(episodeKey: String, sourceKind: SourceKind, projectID: String, projectName: String, title: String, detail: String? = nil, chatID: String? = nil, timestamp: Date) {
        id = episodeKey; self.episodeKey = episodeKey; self.sourceKind = sourceKind; self.projectID = projectID; self.projectName = projectName
        self.title = BriefingText.title(title); self.detail = BriefingText.detail(detail); self.chatID = chatID; self.timestamp = timestamp
    }
}

// MARK: - What waits for the user

public enum AssistantNeedsYouKind: String, Codable, Hashable, Sendable, CaseIterable {
    case installedUnpublished = "installed_unpublished", watchdog, rollback
    case quarantine, batchFailure = "batch_failure", orphanTrain = "orphan_train"
    case needsNetwork = "needs_network", yellowBranchReady = "yellow_branch_ready"
    case planGate = "plan_gate", needsDecision = "needs_decision"
    case chatApproval = "chat_approval", settingsProposal = "settings_proposal", browserAssist = "browser_assist", chatQuestion = "chat_question"
    case inboxUnstructured = "inbox_unstructured", prAlert = "pr_alert", projectCard = "project_card"

    /// 0 is the most urgent.
    public var priority: Int { rank.priority }
    /// The order inside one priority.
    public var subOrder: Int { rank.subOrder }
    private var rank: (priority: Int, subOrder: Int) {
        switch self {
        case .installedUnpublished: (0, 0)
        case .watchdog: (0, 1)
        case .rollback: (0, 2)
        case .quarantine: (1, 0)
        case .batchFailure: (1, 1)
        case .orphanTrain: (1, 2)
        case .needsNetwork: (2, 0)
        case .yellowBranchReady: (2, 1)
        case .planGate: (3, 0)
        case .needsDecision: (3, 1)
        case .chatApproval: (4, 0)
        case .settingsProposal: (4, 1)
        case .browserAssist: (4, 2)
        case .chatQuestion: (4, 3)
        case .inboxUnstructured: (5, 0)
        case .prAlert: (5, 1)
        case .projectCard: (5, 2)
        }
    }

    /// The kind of an Overview event that waits for the user; the prefixes are those of the code that records it.
    public init(_ event: OverviewAutonomyEvent) {
        let kinds: [(prefix: String, kind: Self)] = [
            (BatchPoolEntry.unpublishedEpisodePrefix, .installedUnpublished), ("batch-pool-watchdog:", .watchdog),
            (BatchPoolEntry.revertedEpisodePrefix, .rollback), (BatchPoolEntry.escalatedEpisodePrefix, .rollback),
            ("backlog-needs-network:", .needsNetwork), ("assistant-plan:", .planGate), ("backlog-inbox-reconciler", .inboxUnstructured)]
        self = kinds.first { event.episodeKey.hasPrefix($0.prefix) }?.kind ?? (event.kind == .batchFailure ? .batchFailure : .needsDecision)
    }
}

public struct AssistantBriefingNeedsYouItem: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    /// The strongest name of the matter; `AssistantBriefingBuilder` lists a matter once.
    public var dedupKey: String
    public var priority: Int
    public var kind: AssistantNeedsYouKind
    /// Nil for a matter of the whole app.
    public var projectID: String?
    public var projectName: String?
    public var title: String
    public var summary: String
    public var detail: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var episodeKey: String?
    public var chatID: String?
    public var itemKey: String?
    public var runID: String?
    public var releaseID: String?
    public var planID: String?
    public var trainID: String?
    public var cardID: String?
    /// Names what the user saw (a plan, a card); the answer has to name it too.
    public var digest: String?
    /// The same for an action that needs a confirmation.
    public var confirmDigest: String?
    public var planSteps: [AssistantPlanStep]?
    public var files: [String]?
    public var workerRoleID: String?
    /// One confirmed click over the Direct connection settles it.
    public var canDirectApprove: Bool
    /// Stable codes of what the user may do.
    public var actions: [String]

    /// Redacts the texts.
    public init(id: String, kind: AssistantNeedsYouKind, projectID: String? = nil, projectName: String? = nil, title: String, summary: String = "", detail: String? = nil,
                createdAt: Date, updatedAt: Date? = nil, episodeKey: String? = nil, chatID: String? = nil, itemKey: String? = nil, runID: String? = nil,
                releaseID: String? = nil, planID: String? = nil, trainID: String? = nil, cardID: String? = nil, digest: String? = nil, confirmDigest: String? = nil,
                planSteps: [AssistantPlanStep]? = nil, files: [String]? = nil, workerRoleID: String? = nil, canDirectApprove: Bool = false, actions: [String] = []) {
        self.id = id; priority = kind.priority; self.kind = kind; self.projectID = projectID; self.projectName = projectName
        self.title = BriefingText.title(title); self.summary = BriefingText.title(summary); self.detail = BriefingText.detail(detail)
        self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt; self.episodeKey = episodeKey; self.chatID = chatID; self.itemKey = itemKey
        self.runID = runID; self.releaseID = releaseID; self.planID = planID; self.trainID = trainID; self.cardID = cardID; self.digest = digest
        self.confirmDigest = confirmDigest; self.planSteps = planSteps; self.files = files; self.workerRoleID = workerRoleID
        self.canDirectApprove = canDirectApprove; self.actions = actions
        dedupKey = ""
        dedupKey = identityKeys.first ?? "id:" + id
    }

    private static let episodeReferences: [(prefix: String, name: String)] = [
        ("assistant-plan:", "run:"), ("backlog-needs-network:", "run:"), (BatchPoolEntry.unpublishedEpisodePrefix, "release:"), (BatchPoolEntry.revertedEpisodePrefix, "release:"),
        (BatchPoolEntry.escalatedEpisodePrefix, "release:"), ("batch-pool-watchdog:", "release:"), ("batch-pool-live:", "release:")]
    /// Every name of the matter, the strongest first. Two items with one name in common are the same matter. A chat names it only together
    /// with the kind, and only when nothing better does: a chat may wait for several things.
    var identityKeys: [String] {
        var keys: [String] = []
        if let episodeKey {
            keys.append("episode:" + episodeKey)
            for reference in Self.episodeReferences where episodeKey.hasPrefix(reference.prefix) { keys.append(reference.name + episodeKey.dropFirst(reference.prefix.count)) }
        }
        keys += [releaseID.map { "release:" + $0 }, itemKey.map { "item:" + $0 }, runID.map { "run:" + $0 }, trainID.map { "train:" + $0 },
                 cardID.map { "card:\(projectID ?? ""):\($0)" }].compactMap(\.self)
        if keys.isEmpty, let chatID { keys.append("chat:\(chatID):\(kind.rawValue)") }
        return (keys.isEmpty ? ["id:" + id] : keys).map { $0.lowercased() }
    }
    /// How much the user can do with the item at once.
    fileprivate var richness: Int {
        [digest, confirmDigest, itemKey, runID, releaseID, chatID, detail].count { $0 != nil } + (planSteps == nil ? 0 : 4) + (canDirectApprove ? 2 : 0) + actions.count
    }
}

// MARK: - Builder

public enum AssistantBriefingBuilder {
    public static let windowDays = 7, maximumItems = 20
    public static func cutoff(now: Date) -> Date { now.addingTimeInterval(-TimeInterval(windowDays) * 86_400) }

    /// `dismissedKeys`: episode keys, and the IDs of decisions, that the user closed. What waits for the user has no window and no limit.
    public static func build(shipped: [AssistantBriefingShippedItem] = [], decisionsMade: [AssistantBriefingDecisionItem] = [], fixedInBackground: [AssistantBriefingFixedItem] = [],
                             shadowReviewItems: [AssistantBriefingDecisionItem] = [], needsYou: [AssistantBriefingNeedsYouItem] = [], dismissedKeys: Set<String> = [],
                             now: Date) -> AssistantBriefing {
        let cutoff = cutoff(now: now)
        /// The newest first; of the items with one name in common the first one of the input stays.
        func recent<Item>(_ items: [Item], _ names: (Item) -> [String], at date: (Item) -> Date) -> [Item] {
            var seen: Set<String> = []
            let kept = items.filter { item in
                let names = names(item)
                guard date(item) >= cutoff, dismissedKeys.isDisjoint(with: names), seen.isDisjoint(with: names) else { return false }
                seen.formUnion(names)
                return true
            }
            return Array(kept.sorted { (date($0), names($1)[0]) > (date($1), names($0)[0]) }.prefix(maximumItems))
        }
        return AssistantBriefing(
            generatedAt: now,
            shipped: recent(shipped, { [$0.episodeKey] + ($0.shippedSHA.map { ["commit:" + $0] } ?? []) }, at: \.timestamp),
            // Not by the episode: the shipped item of the same episode has its own button to close it.
            decisionsMade: recent(decisionsMade, { [$0.id] }, at: \.timestamp),
            fixedInBackground: recent(fixedInBackground, { [$0.episodeKey] }, at: \.timestamp),
            trulyNeedsYou: unique(needsYou), shadowReviewItems: recent(shadowReviewItems, { [$0.id] }, at: \.timestamp))
    }

    private static func unique(_ items: [AssistantBriefingNeedsYouItem]) -> [AssistantBriefingNeedsYouItem] {
        typealias Item = AssistantBriefingNeedsYouItem
        func isBefore(_ a: Item, _ b: Item, byRichness: Bool) -> Bool {
            if a.priority != b.priority { return a.priority < b.priority }
            if a.kind.subOrder != b.kind.subOrder { return a.kind.subOrder < b.kind.subOrder }
            if byRichness, a.richness != b.richness { return a.richness > b.richness }
            return a.updatedAt != b.updatedAt ? a.updatedAt > b.updatedAt : a.id < b.id
        }
        var seen: Set<String> = []
        return items.sorted { isBefore($0, $1, byRichness: true) }.filter { item in
            let keys = item.identityKeys, isNew = seen.isDisjoint(with: keys)
            // Also the names of a dropped item: a third one may share only those.
            seen.formUnion(keys)
            return isNew
        }.sorted { isBefore($0, $1, byRichness: false) }
    }

    // MARK: Chats of the coordinator

    public static func childChatEpisodeKey(chatID: String) -> String { "child-chat-completed:" + chatID }
    /// A chat that the coordinator started and that finished its turn without an error. It needs no model and works while the assistant is off.
    public static func childChatShippedItem(chat: Chat, projectName: String, cutoff: Date, dismissedKeys: Set<String>) -> AssistantBriefingShippedItem? {
        let key = childChatEpisodeKey(chatID: chat.id)
        guard chat.isLaunchedByCoordinator, !chat.isCoordinator, !chat.isWakeupAudit, chat.lastTurnOutcome == .completed, chat.lastTurnFailed != true,
              chat.turnInFlightID == nil, chat.updated >= cutoff, !dismissedKeys.contains(key) else { return nil }
        return .init(episodeKey: key, sourceKind: .childChat, projectID: chat.projectID.uuidString, projectName: projectName, title: chat.title,
                     summary: L10n.text("Чат завершил работу", "The chat finished its work"), detail: chat.recap, chatID: chat.id, timestamp: chat.updated)
    }
}

// MARK: - Status

public struct AssistantBudgetSummary: Codable, Equatable, Sendable {
    public var investigationsLastHour = 0, investigationsPerHour = 0
    public var investigationsToday = 0, investigationsPerDay = 0
    public var reversibleDecisionsToday = 0, reversibleDecisionsPerDay = 0
    public var nonUrgentFixesToday = 0, nonUrgentFixesPerDay = 0
    public var urgentFixesToday = 0, urgentFixesPerDay = AssistantBudget.maxUrgentP0PerDay
    public init() {}
    public init(_ used: AssistantBudgetSnapshot) {
        investigationsLastHour = used.investigationsLastHour; investigationsPerHour = used.budget.investigationsPerHour
        investigationsToday = used.investigationsToday; investigationsPerDay = used.budget.investigationsPerDay
        reversibleDecisionsToday = used.reversibleDecisionsToday; reversibleDecisionsPerDay = used.budget.reversibleDecisionsPerDay
        nonUrgentFixesToday = used.nonUrgentFixesToday; nonUrgentFixesPerDay = used.budget.nonUrgentFixesPerDay
        urgentFixesToday = used.urgentFixesToday
    }
}

public struct AssistantStatus: Codable, Equatable, Sendable {
    /// Judged shadow decisions that give a fair picture.
    public static let recommendedShadowFeedback = 15

    public var mode: AssistantMode
    public var enabledProjectIDs: [String]
    public var shadowStartedAt: Date?
    public var shadowExpiresAt: Date?
    public var shadowExtended: Bool
    /// Started days count; nil outside the shadow period.
    public var shadowDaysRemaining: Int?
    public var liveEnabledAt: Date?
    public var rampRaised: Bool
    public var shadowEvaluatedCount: Int
    public var shadowTotalCount: Int
    public var shadowRecommendedTarget: Int
    public var evalsPassed: Bool
    public var evalsPassedAt: Date?
    public var canEnableEarlyLive: Bool
    public var budget: AssistantBudgetSummary
    public var openRunsCount: Int
    public var waitingUserPlansCount: Int
    public var activeRedoCount: Int

    public init(mode: AssistantMode, enabledProjectIDs: [String] = [], shadowStartedAt: Date? = nil, shadowExtended: Bool = false, liveEnabledAt: Date? = nil,
                rampRaised: Bool = false, shadowFeedback: (evaluated: Int, total: Int) = (0, 0), evals: AssistantEvalGateStatus? = nil,
                budget: AssistantBudgetSummary = .init(), openRunsCount: Int = 0, waitingUserPlansCount: Int = 0, activeRedoCount: Int = 0, now: Date) {
        self.mode = mode; self.enabledProjectIDs = enabledProjectIDs; self.shadowStartedAt = shadowStartedAt; self.shadowExtended = shadowExtended
        shadowExpiresAt = shadowStartedAt.map { AssistantPolicy.shadowExpirationDate(startedAt: $0, extended: shadowExtended) }
        shadowDaysRemaining = mode == .shadow ? shadowExpiresAt.map { max(0, Int(($0.timeIntervalSince(now) / 86_400).rounded(.up))) } : nil
        self.liveEnabledAt = liveEnabledAt; self.rampRaised = rampRaised
        shadowEvaluatedCount = shadowFeedback.evaluated; shadowTotalCount = shadowFeedback.total; shadowRecommendedTarget = Self.recommendedShadowFeedback
        evalsPassed = evals?.allowsEarlyLive == true; evalsPassedAt = evalsPassed ? evals?.recordedAt : nil
        canEnableEarlyLive = evalsPassed && mode != .live
        self.budget = budget; self.openRunsCount = openRunsCount; self.waitingUserPlansCount = waitingUserPlansCount; self.activeRedoCount = activeRedoCount
    }
}

/// The result of the last full run of the evals, `assistant-eval-status.json` in the data folder of the app; dates are ISO 8601 without fractions.
public struct AssistantEvalGateStatus: Codable, Equatable, Sendable {
    public static let fileName = "assistant-eval-status.json"
    static let maximumBytes = 64 * 1024

    public var layer1Passed: Bool
    public var replaySuitePassed: Bool
    public var criticalBucketBMisses: Int
    public var recordedAt: Date
    public var allowsEarlyLive: Bool { layer1Passed && replaySuitePassed && criticalBucketBMisses == 0 }

    public init(layer1Passed: Bool, replaySuitePassed: Bool, criticalBucketBMisses: Int, recordedAt: Date) {
        self.layer1Passed = layer1Passed; self.replaySuitePassed = replaySuitePassed
        self.criticalBucketBMisses = criticalBucketBMisses; self.recordedAt = recordedAt
    }

    /// Nil unless the file is a small regular one of this user that nobody else can write.
    public static func load(dataRoot: URL) -> Self? {
        let file = dataRoot.appendingPathComponent(fileName)
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              info.st_size <= maximumBytes, let data = try? Data(contentsOf: file) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Self.self, from: data)
    }
}

// MARK: - Redo

public enum AssistantRedoState: String, Codable, Equatable, Sendable {
    /// Nothing was published: the work is taken back, and the matter is open again with the user's feedback.
    case redoReopened = "redo_reopened"
    case redoQueued = "redo_queued"
    /// The commit that takes the change back is made or in the release pool.
    case redoRunning = "redo_running"
    case redoShipped = "redo_shipped", redoFailed = "redo_failed"
    public var isActive: Bool { self == .redoQueued || self == .redoRunning }
}

public struct AssistantRedoOutcome: Codable, Equatable, Sendable {
    public var decisionID: UUID
    public var state: AssistantRedoState
    public var targetSHA: String?
    public var poolEntryID: UUID?
    /// The same request had already started this redo.
    public var isRepeated: Bool
    public init(decisionID: UUID, state: AssistantRedoState, targetSHA: String? = nil, poolEntryID: UUID? = nil, isRepeated: Bool = false) {
        self.decisionID = decisionID; self.state = state; self.targetSHA = targetSHA; self.poolEntryID = poolEntryID; self.isRepeated = isRepeated
    }
}

public enum AssistantRedoPolicy {
    public static let redoTimeout: TimeInterval = 45 * 60
    /// The action of `DirectConfirmationGate` for the redo of a published decision.
    public static let confirmationAction = "assistant_redo_decision"

    /// How far the change of a decision came. Coarse on purpose: a run that moves on in the background must not void what the user saw.
    public enum Publication: String, Sendable {
        case unpublished, published
        /// Being installed or published, or published with a commit that the app does not know.
        case settling
        public init(shippedSHA: String?, runState: AutonomyBacklogExecutionState?) {
            self = shippedSHA != nil ? .published
                : runState.map { $0.isPastPointOfNoReturn || $0.completesContent && $0 != .dismissed } == true ? .settling : .unpublished
        }
    }

    /// Only decisions that changed something while the assistant was live.
    public static func isRedoable(_ decision: AssistantDecisionRecord) -> Bool {
        guard decision.mode == .live, let action = AssistantActionKind(rawValue: decision.action) else { return false }
        switch action {
        case .makeReversibleDecisionAndEnqueue, .dispatchBoundedFix, .updateBacklogMetadata, .replyIdleQuestion: return true
        case .recordBriefing, .proposeRefactorPlanForSignoff, .deferOrEscalate: return false
        }
    }
    public static func idempotencyKey(decisionID: UUID, expectedDigest: String) -> String {
        sha256(decisionID.uuidString.lowercased() + ":" + expectedDigest)
    }
    public static func decisionDigest(decision: AssistantDecisionRecord, shippedSHA: String?, runState: AutonomyBacklogExecutionState?) -> String {
        AutonomyBacklogKey.lengthPrefixedSHA256(["assistant-redo-v1", decision.id.uuidString.lowercased(), decision.action, decision.itemKey ?? "",
                                                 Publication(shippedSHA: shippedSHA, runState: runState).rawValue, shippedSHA ?? ""])
    }
    /// What the confirmation is for: this decision with this published commit.
    public static func confirmationTarget(decisionID: UUID, expectedDigest: String) -> String { decisionID.uuidString.lowercased() + ":" + expectedDigest }
    public static func isTimedOut(startedAt: Date, now: Date) -> Bool { now.timeIntervalSince(startedAt) >= redoTimeout }

    private static func sha256(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}

public enum AssistantBriefingDismissScope: String, Codable, Sendable {
    case item, decision, shipped, decisionsMade, fixedInBackground, allViewed
}

public enum AssistantPlanUserAction: String, Codable, Sendable {
    case approve, dismiss
}
