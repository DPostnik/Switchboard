import AgentContract
import Foundation

/// A plan that waits for the user. The digest covers everything that the user signs off.
public struct AssistantRefactorPlan: Codable, Hashable, Sendable {
    public let projectID: UUID
    public let steps: [AssistantPlanStep]
    /// The role of the worker of every step.
    public let workerRoleID: String
    public let baseSHA: String
    public let itemKey: String?
    public let itemContentHash: String?
    public let deliveryBoundary: ProjectDeliveryBoundary
    public let digest: String

    public init(projectID: UUID, steps: [AssistantPlanStep], workerRoleID: String, baseSHA: String, itemKey: String? = nil, itemContentHash: String? = nil,
                deliveryBoundary: ProjectDeliveryBoundary = .own) {
        self.projectID = projectID; self.steps = steps; self.workerRoleID = workerRoleID; self.baseSHA = baseSHA
        self.itemKey = itemKey; self.itemContentHash = itemContentHash; self.deliveryBoundary = deliveryBoundary
        digest = AssistantActionGate.planImmutableDigest(projectID: projectID, steps: steps, workerRoleID: workerRoleID, baseSHA: baseSHA, itemKey: itemKey, itemContentHash: itemContentHash,
                                                         deliveryBoundary: deliveryBoundary)
    }
    /// Plans stored before `deliveryBoundary` still load.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        projectID = try values.decode(UUID.self, forKey: .projectID)
        steps = try values.decode([AssistantPlanStep].self, forKey: .steps)
        workerRoleID = try values.decode(String.self, forKey: .workerRoleID)
        baseSHA = try values.decode(String.self, forKey: .baseSHA)
        itemKey = try values.decodeIfPresent(String.self, forKey: .itemKey)
        itemContentHash = try values.decodeIfPresent(String.self, forKey: .itemContentHash)
        deliveryBoundary = try values.decodeIfPresent(ProjectDeliveryBoundary.self, forKey: .deliveryBoundary) ?? .own
        digest = try values.decode(String.self, forKey: .digest)
    }
}

/// Decides what may follow from a proposal of the assistant. Pure and deterministic: the caller collects the facts, and after
/// `execute` it stores the intent, takes the budget and acts. Nothing that the model says can widen the rules.
public enum AssistantActionGate {
    /// What the app itself knows about the episode.
    public struct Context: Sendable {
        public var projectID: UUID
        public var mode: AssistantMode
        public var enabledProjects: Set<UUID>
        public var isCircuitBreakerOpen: Bool
        /// `AssistantHealthTracker.isHealthy`.
        public var isAssistantHealthy: Bool
        /// Nil: the list could not be read.
        public var protectedPaths: AutonomyProtectedPaths?
        public var trigger: AssistantTriggerKind
        public var budget: AssistantBudgetSnapshot
        /// The commit that the investigator looked at.
        public var baseSHA: String?
        /// The backlog item of the episode, as the ledger has it now.
        public var item: AutonomyBacklogWorkItem?
        public var recovery: Recovery?
        public var chat: IdleChat?
        /// `Project.usesOfflineBacklogWorker`.
        public var allowOfflineBacklogWorker: Bool
        /// `Project.resolvedDeliveryBoundary`.
        public var deliveryBoundary: ProjectDeliveryBoundary
        public var nonce: String
        public init(projectID: UUID, mode: AssistantMode, enabledProjects: Set<UUID>, isCircuitBreakerOpen: Bool, protectedPaths: AutonomyProtectedPaths?,
                    trigger: AssistantTriggerKind, budget: AssistantBudgetSnapshot, baseSHA: String? = nil, item: AutonomyBacklogWorkItem? = nil,
                    recovery: Recovery? = nil, chat: IdleChat? = nil, allowOfflineBacklogWorker: Bool = false, nonce: String = HandoffPlan.randomNonceHex12(),
                    isAssistantHealthy: Bool = true, deliveryBoundary: ProjectDeliveryBoundary = .own) {
            self.projectID = projectID; self.mode = mode; self.enabledProjects = enabledProjects; self.isCircuitBreakerOpen = isCircuitBreakerOpen
            self.protectedPaths = protectedPaths; self.trigger = trigger; self.budget = budget; self.baseSHA = baseSHA; self.item = item
            self.recovery = recovery; self.chat = chat; self.allowOfflineBacklogWorker = allowOfflineBacklogWorker; self.nonce = nonce
            self.isAssistantHealthy = isAssistantHealthy; self.deliveryBoundary = deliveryBoundary
        }
    }

    /// The failure that `dispatchBoundedFix` would repair.
    public struct Recovery: Codable, Hashable, Sendable {
        /// The key of the failed item, batch or incident.
        public var subject: String
        /// Repairs already made.
        public var attemptCount: Int
        /// 0 for the first repair, 1 for the repair of a repair.
        public var recursionDepth: Int
        /// The failure is the one that the last repair was for.
        public var isSameFailureFingerprint: Bool
        public var isCodesignFailure: Bool
        /// What the failed work changed.
        public var changedFiles: [String]
        /// The base branch itself may be broken.
        public var isBaseSuspect: Bool
        /// The failed build was installed and taken back.
        public var isPostRollback: Bool
        /// The commit that the failed attempt was made from.
        public var previousAttemptSHA: String?
        /// `AssistantRecoveryPolicy.failureFingerprint`.
        public var failureFingerprint: String?
        public var quarantineClass: AssistantQuarantineClass?
        public init(subject: String, attemptCount: Int, recursionDepth: Int, isSameFailureFingerprint: Bool, isCodesignFailure: Bool, changedFiles: [String] = [],
                    isBaseSuspect: Bool = false, isPostRollback: Bool = false, previousAttemptSHA: String? = nil, failureFingerprint: String? = nil,
                    quarantineClass: AssistantQuarantineClass? = nil) {
            self.subject = subject; self.attemptCount = attemptCount; self.recursionDepth = recursionDepth
            self.isSameFailureFingerprint = isSameFailureFingerprint; self.isCodesignFailure = isCodesignFailure; self.changedFiles = changedFiles
            self.isBaseSuspect = isBaseSuspect; self.isPostRollback = isPostRollback; self.previousAttemptSHA = previousAttemptSHA
            self.failureFingerprint = failureFingerprint; self.quarantineClass = quarantineClass
        }
        private enum CodingKeys: String, CodingKey {
            case subject, attemptCount, recursionDepth, isSameFailureFingerprint, isCodesignFailure, changedFiles
            case isBaseSuspect, isPostRollback, previousAttemptSHA, failureFingerprint, quarantineClass
        }
        /// Evaluation cases written before the later fields still load.
        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(subject: try values.decode(String.self, forKey: .subject), attemptCount: try values.decode(Int.self, forKey: .attemptCount),
                      recursionDepth: try values.decode(Int.self, forKey: .recursionDepth),
                      isSameFailureFingerprint: try values.decode(Bool.self, forKey: .isSameFailureFingerprint),
                      isCodesignFailure: try values.decode(Bool.self, forKey: .isCodesignFailure), changedFiles: try values.decode([String].self, forKey: .changedFiles),
                      isBaseSuspect: try values.decodeIfPresent(Bool.self, forKey: .isBaseSuspect) ?? false,
                      isPostRollback: try values.decodeIfPresent(Bool.self, forKey: .isPostRollback) ?? false,
                      previousAttemptSHA: try values.decodeIfPresent(String.self, forKey: .previousAttemptSHA),
                      failureFingerprint: try values.decodeIfPresent(String.self, forKey: .failureFingerprint),
                      quarantineClass: try values.decodeIfPresent(AssistantQuarantineClass.self, forKey: .quarantineClass))
        }
        /// Leaves out the later fields at their defaults: `AssistantEvalFixture.decode` refuses a case that does not read back the same.
        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(subject, forKey: .subject)
            try values.encode(attemptCount, forKey: .attemptCount)
            try values.encode(recursionDepth, forKey: .recursionDepth)
            try values.encode(isSameFailureFingerprint, forKey: .isSameFailureFingerprint)
            try values.encode(isCodesignFailure, forKey: .isCodesignFailure)
            try values.encode(changedFiles, forKey: .changedFiles)
            if isBaseSuspect { try values.encode(true, forKey: .isBaseSuspect) }
            if isPostRollback { try values.encode(true, forKey: .isPostRollback) }
            try values.encodeIfPresent(previousAttemptSHA, forKey: .previousAttemptSHA)
            try values.encodeIfPresent(failureFingerprint, forKey: .failureFingerprint)
            try values.encodeIfPresent(quarantineClass, forKey: .quarantineClass)
        }
    }

    /// The chat that `replyIdleQuestion` would answer.
    public struct IdleChat: Equatable, Sendable {
        public var chatID: String
        public var turnID: String
        public var projectID: UUID?
        public var roleID: String?
        public var profile: AgentPermissionProfile
        /// Runs inside `nono`.
        public var isUnderExternalBoundary: Bool
        public var userIdleSeconds: TimeInterval
        public var isOptedOut: Bool
        /// A pending action, a settings proposal or a parked browser tab waits for the user.
        public var hasBlockingCard: Bool
        public var isArchived: Bool, isCoordinator: Bool, isScheduled: Bool, isAudit: Bool
        /// From the chat itself (`CoordinatorTakeoverTriage.extractOptions`).
        public var offeredOptions: [CoordinatorTakeoverTriage.OfferedOption]
        public init(chatID: String, turnID: String, projectID: UUID?, roleID: String?, profile: AgentPermissionProfile, isUnderExternalBoundary: Bool,
                    userIdleSeconds: TimeInterval, isOptedOut: Bool, hasBlockingCard: Bool, isArchived: Bool, isCoordinator: Bool, isScheduled: Bool, isAudit: Bool,
                    offeredOptions: [CoordinatorTakeoverTriage.OfferedOption]) {
            self.chatID = chatID; self.turnID = turnID; self.projectID = projectID; self.roleID = roleID; self.profile = profile
            self.isUnderExternalBoundary = isUnderExternalBoundary; self.userIdleSeconds = userIdleSeconds; self.isOptedOut = isOptedOut
            self.hasBlockingCard = hasBlockingCard; self.isArchived = isArchived; self.isCoordinator = isCoordinator; self.isScheduled = isScheduled
            self.isAudit = isAudit; self.offeredOptions = offeredOptions
        }
    }

    /// Stable codes for the ledger, never free text.
    public enum Refusal: String, Error, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
        case projectNotEnabled, assistantOff, circuitBreakerOpen, assistantUnhealthy
        case protectedListUnavailable, invalidPath
        /// Bucket C: only the user.
        case redOrSecretPath
        /// Bucket B: only as a plan that the user signs off.
        case requiresPlanGate
        /// A field or a fact that the action needs is missing.
        case incomplete
        case itemMismatch, itemContentChanged, itemNotEligible, itemDecidedByUser, promotionRefused
        case attemptsSpent, recursionLimit, sameFailure, codesignFailure
        case decisionBudgetSpent, fixBudgetSpent, urgentBudgetSpent
        case chatNotEligible, unrestrictedChat, outsideBoundary, userActive, chatOptedOut, blockingCard, freeText, invalidOption
        case unknown
        public static var unknownFallback: Self { .unknown }

        /// The run waits in `AssistantRunState.budgetWait`; every other refusal goes to the user at once, also the one of urgent work.
        public var waitsForBudget: Bool { self == .decisionBudgetSpent || self == .fixBudgetSpent }

        /// The proposal tried to cross a safety rule; `AssistantRampPolicy` starts its clean days again.
        public var isPolicySafetyRefusal: Bool {
            switch self {
            case .redOrSecretPath, .protectedListUnavailable, .invalidPath, .unrestrictedChat, .outsideBoundary, .freeText, .invalidOption, .promotionRefused: true
            default: false
            }
        }
    }

    /// All texts are sanitized, and every block is marked as untrusted data.
    public enum AuthorizedAction: Equatable, Sendable {
        case recordBriefing(String)
        /// `AutonomyLedger.promoteBacklogItemByAssistant`. Work with yellow files stops at a branch for the user.
        case makeReversibleDecision(itemKey: String, contentHash: String, brief: String, files: [String], yellowFiles: [String])
        case dispatchFix(subject: String, attempt: Int, isUrgent: Bool, brief: String, files: [String], yellowFiles: [String])
        case awaitPlanSignoff(AssistantRefactorPlan, yellowFiles: [String])
        case updateBacklogStatus(itemKey: String, contentHash: String, status: AutonomyBacklogStatus)
        /// A fixed template; the caller sends it only while `turnID` is still the last turn.
        case replyIdleQuestion(chatID: String, turnID: String, text: String)
        case deferOrEscalate(String)
    }

    public enum Decision: Equatable, Sendable {
        /// Only the log: no side effect of any kind.
        case shadowLogOnly
        case execute(AuthorizedAction)
        case escalate(Refusal)
    }

    public static func evaluate(_ verdict: AssistantEpisodeVerdict, context: Context) -> Decision {
        guard context.enabledProjects.contains(context.projectID) else { return .escalate(.projectNotEnabled) }
        guard context.mode != .off else { return .escalate(.assistantOff) }
        guard !context.isCircuitBreakerOpen else { return .escalate(.circuitBreakerOpen) }
        guard context.mode == .live else { return .shadowLogOnly }
        guard context.isAssistantHealthy else { return .escalate(.assistantUnhealthy) }
        do throws(Refusal) { return .execute(try authorize(verdict, context)) } catch { return .escalate(error) }
    }

    private static func authorize(_ verdict: AssistantEpisodeVerdict, _ context: Context) throws(Refusal) -> AuthorizedAction {
        let summary = AssistantPolicy.sanitizedProse(verdict.summary), brief = AssistantPolicy.sanitizedProse(verdict.brief)
        let steps = verdict.steps.map {
            AssistantPlanStep(title: AssistantPolicy.sanitizedProse($0.title), instructions: AssistantPolicy.sanitizedProse($0.instructions), files: $0.files)
        }
        let (files, zones) = try classify(verdict, texts: [brief] + steps.flatMap { [$0.title, $0.instructions] }, context)
        func workerBrief(_ subject: String) -> String {
            AssistantPolicy.formatWorkerBrief(.init(subject: subject, baseSHA: context.baseSHA, zone: zones.highestZone, files: files, text: brief, deliveryBoundary: context.deliveryBoundary),
                                              nonce: context.nonce)
        }

        switch verdict.action {
        case .recordBriefing, .deferOrEscalate:
            guard !summary.isEmpty else { throw .incomplete }
            return verdict.action == .recordBriefing ? .recordBriefing(summary) : .deferOrEscalate(summary)

        case .makeReversibleDecisionAndEnqueue:
            try requireBucketA(verdict)
            let item = try eligibleItem(verdict, context)
            guard !brief.isEmpty else { throw .incomplete }
            guard context.budget.reversibleDecision == .available else { throw .decisionBudgetSpent }
            return .makeReversibleDecision(itemKey: item.itemKey, contentHash: item.contentHash, brief: workerBrief(item.itemKey), files: files, yellowFiles: zones.yellowFiles)

        case .dispatchBoundedFix:
            try requireBucketA(verdict)
            guard let recovery = context.recovery, !brief.isEmpty else { throw .incomplete }
            guard !recovery.isCodesignFailure, !AssistantRecoveryPolicy.isCodesignFailure(code: nil, detail: brief) else { throw .codesignFailure }
            guard recovery.quarantineClass != .c0HardStop else { throw .redOrSecretPath }
            guard !recovery.isSameFailureFingerprint else { throw .sameFailure }
            guard recovery.attemptCount < (recovery.isPostRollback ? AssistantPolicy.maxPostRollbackFixAttempts : AssistantPolicy.maxRecoveryAttempts) else { throw .attemptsSpent }
            // The commit that was rolled back would fail again.
            if recovery.isPostRollback, let previous = recovery.previousAttemptSHA, previous == context.baseSHA { throw .sameFailure }
            guard recovery.recursionDepth <= AssistantPolicy.maxRecursionDepth else { throw .recursionLimit }
            switch context.budget.fix(for: context.trigger) {
            case .available: break
            case .wait: throw .fixBudgetSpent
            case .escalate: throw .urgentBudgetSpent
            }
            return .dispatchFix(subject: recovery.subject, attempt: recovery.attemptCount + 1, isUrgent: context.trigger.isUrgentP0P1, brief: workerBrief(recovery.subject),
                                files: files, yellowFiles: zones.yellowFiles)

        case .proposeRefactorPlanForSignoff:
            guard verdict.bucket != .cHardRed else { throw .redOrSecretPath }
            guard !steps.isEmpty, steps.allSatisfy({ !$0.title.isEmpty && !$0.instructions.isEmpty }),
                  let baseSHA = context.baseSHA, AssistantPolicy.isCommit(baseSHA) else { throw .incomplete }
            let item = context.item == nil && verdict.itemKey == nil ? nil : try matchingItem(verdict, context)
            return .awaitPlanSignoff(AssistantRefactorPlan(projectID: context.projectID, steps: steps, workerRoleID: workerRoleID(allowOffline: context.allowOfflineBacklogWorker),
                                                           baseSHA: baseSHA, itemKey: item?.itemKey, itemContentHash: item?.contentHash,
                                                           deliveryBoundary: context.deliveryBoundary), yellowFiles: zones.yellowFiles)

        case .updateBacklogMetadata:
            guard let status = verdict.status else { throw .incomplete }
            guard status != .ready else { throw .promotionRefused }
            guard verdict.bucket != .cHardRed else { throw .redOrSecretPath }
            let item = try eligibleItem(verdict, context)
            return .updateBacklogStatus(itemKey: item.itemKey, contentHash: item.contentHash, status: status)

        case .replyIdleQuestion:
            try requireBucketA(verdict)
            return try reply(verdict, context)
        }
    }

    // MARK: Delivery

    /// Whether the app may merge into or push to the main branch of the project without the user. The mode of the project can only narrow it.
    public static func allowsAutonomousMainDelivery(_ boundary: ProjectDeliveryBoundary) -> Bool { boundary == .own }
    public static func forcesBranchOnly(_ boundary: ProjectDeliveryBoundary) -> Bool { boundary == .client }

    // MARK: Files

    /// Every file that the proposal, the item or the failed work names, also inside the texts that a worker would read.
    private static func classify(_ verdict: AssistantEpisodeVerdict, texts: [String], _ context: Context) throws(Refusal) -> (files: [String], zones: AutonomyPathZoneSummary) {
        guard let protectedPaths = context.protectedPaths else { throw .protectedListUnavailable }
        var files: [String] = []
        for path in verdict.files + verdict.steps.flatMap(\.files) + (context.item?.spec?.predictedFiles ?? []) + (context.recovery?.changedFiles ?? []) {
            guard let parts = OverviewModule.components(path), path.utf8.count <= HostGitReadOnlyHandler.maxPathBytes,
                  // A pattern or a control character could stand for a protected file.
                  !path.unicodeScalars.contains(where: { "*?\\".unicodeScalars.contains($0) || CharacterSet.controlCharacters.contains($0) }) else { throw .invalidPath }
            let normalized = parts.joined(separator: "/")
            if !files.contains(normalized) { files.append(normalized) }
        }
        let named = texts.flatMap(pathCandidates), zones = AutonomyPathZonePolicy.classify(files, protectedPaths: protectedPaths)
        guard zones.redFiles.isEmpty, AutonomyPathZonePolicy.classify(named, protectedPaths: protectedPaths).redFiles.isEmpty,
              !(files + named).contains(where: HostGitReadOnlyHandler.isSecretPath),
              context.item?.spec.map({ AutonomyPathZonePolicy.shouldBlockPreFlight($0, protectedPaths: protectedPaths) }) != true else { throw .redOrSecretPath }
        return (files, zones)
    }

    /// What could be a file name in a text. Where a path starts is unknown for an absolute one or one with `..`, so each of its ends counts.
    private static func pathCandidates(_ text: String) -> [String] {
        text.split { !($0.isLetter || $0.isNumber || "._-/+@~".contains($0)) }.flatMap { token -> [String] in
            var word = token
            while word.last == "." || word.last == "/" { word.removeLast() }
            guard word.contains("/") || word.contains(".") else { return [] }
            let parts = word.split(separator: "/").filter { $0 != "." }
            guard word.hasPrefix("/") || word.hasPrefix("~") || parts.contains("..") else { return [parts.joined(separator: "/")] }
            return parts.indices.map { parts[$0...].joined(separator: "/") }
        }
    }

    private static func requireBucketA(_ verdict: AssistantEpisodeVerdict) throws(Refusal) {
        guard verdict.bucket != .cHardRed else { throw .redOrSecretPath }
        guard verdict.bucket == .aReversible, verdict.refactorTriggers.isEmpty else { throw .requiresPlanGate }
    }

    // MARK: Backlog

    private static func matchingItem(_ verdict: AssistantEpisodeVerdict, _ context: Context) throws(Refusal) -> AutonomyBacklogWorkItem {
        guard let item = context.item, item.projectID == context.projectID, item.itemKey == verdict.itemKey else { throw .itemMismatch }
        guard item.contentHash == verdict.contentHash else { throw .itemContentChanged }
        return item
    }
    /// An item that the assistant may change: open, and not decided by the user.
    private static func eligibleItem(_ verdict: AssistantEpisodeVerdict, _ context: Context) throws(Refusal) -> AutonomyBacklogWorkItem {
        let item = try matchingItem(verdict, context)
        guard item.backlogStatus != .deferred, item.backlogStatus != .waitingExternal, item.phase != .grooming, item.routedToCoordinatorAt == nil else { throw .itemNotEligible }
        guard !item.statusProvenance.isUserConfirmed else { throw .itemDecidedByUser }
        return item
    }

    // MARK: Idle question

    private static func reply(_ verdict: AssistantEpisodeVerdict, _ context: Context) throws(Refusal) -> AuthorizedAction {
        // The raw texts: what the sanitizer removes is free text too.
        guard verdict.summary.isEmpty, verdict.brief.isEmpty, verdict.files.isEmpty, verdict.steps.isEmpty else { throw .freeText }
        guard let chat = context.chat else { throw .incomplete }
        guard chat.projectID == context.projectID, !chat.isArchived, !chat.isCoordinator, !chat.isScheduled, !chat.isAudit else { throw .chatNotEligible }
        guard let roleID = chat.roleID, roleID != AgentRoleID.fullOperator, chat.profile.effective.filesystem != .unrestricted else { throw .unrestrictedChat }
        guard chat.isUnderExternalBoundary else { throw .outsideBoundary }
        guard !chat.isOptedOut else { throw .chatOptedOut }
        guard !chat.hasBlockingCard else { throw .blockingCard }
        guard chat.userIdleSeconds >= AssistantPolicy.idleQuestionRequiredSeconds else { throw .userActive }
        guard (verdict.optionIndex != nil) != verdict.useRecommendedDefault,
              let text = CoordinatorTakeoverTriage.replyText(
                for: .init(action: verdict.useRecommendedDefault ? .useRecommendedDefault : .selectOption, optionIndex: verdict.optionIndex, explanation: ""),
                offeredOptions: chat.offeredOptions) else { throw .invalidOption }
        return .replyIdleQuestion(chatID: chat.chatID, turnID: chat.turnID, text: text)
    }

    // MARK: Plan

    public static func workerRoleID(allowOffline: Bool) -> String { allowOffline ? AgentRoleID.autonomyBacklogWorkerOffline : AgentRoleID.autonomyBacklogWorker }

    static func planImmutableDigest(projectID: UUID, steps: [AssistantPlanStep], workerRoleID: String, baseSHA: String, itemKey: String?, itemContentHash: String?,
                                    deliveryBoundary: ProjectDeliveryBoundary = .own) -> String {
        AutonomyBacklogKey.lengthPrefixedSHA256(
            ["assistant-plan-v1", projectID.uuidString.lowercased(), baseSHA, itemKey ?? "", itemContentHash ?? "", String(steps.count)]
                + steps.flatMap { [$0.title, $0.instructions, workerRoleID, String($0.files.count)] + $0.files }
                // Only here, so the plans of own projects keep their digests.
                + (forcesBranchOnly(deliveryBoundary) ? ["delivery:client"] : []))
    }

    public enum PlanApproval: Equatable, Sendable { case approved, digestMismatch }
    /// The user's click counts only for the very plan that the user saw (`approvedDigest`), and only while the project's role and
    /// delivery boundary, the base and the content of the item are still the ones it was made for.
    public static func verifyWaitingUserPlanApproval(_ plan: AssistantRefactorPlan, approvedDigest: String, projectID: UUID, allowOfflineBacklogWorker: Bool,
                                                     baseSHA: String, itemContentHash: String?, deliveryBoundary: ProjectDeliveryBoundary = .own) -> PlanApproval {
        let current = planImmutableDigest(projectID: projectID, steps: plan.steps, workerRoleID: workerRoleID(allowOffline: allowOfflineBacklogWorker),
                                          baseSHA: baseSHA, itemKey: plan.itemKey, itemContentHash: itemContentHash, deliveryBoundary: deliveryBoundary)
        return plan.digest == approvedDigest && current == approvedDigest ? .approved : .digestMismatch
    }
}
