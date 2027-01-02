import AgentContract
import CryptoKit
import Foundation

/// How far the app may act on its own in a project; each level includes the ones before it.
public enum ProjectAutonomyMode: String, Codable, Hashable, Sendable, CaseIterable, Comparable, UnknownTolerantEnum {
    case off, groomingOnly, branchOnly, fullCycle
    public static var unknownFallback: Self { .off }
    private var rank: Int {
        switch self {
        case .off: 0
        case .groomingOnly: 1
        case .branchOnly: 2
        case .fullCycle: 3
        }
    }
    public static func < (left: Self, right: Self) -> Bool { left.rank < right.rank }
}

public enum AutonomySelfHealingMode: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case off, shadow, live
    public static var unknownFallback: Self { .off }
}

public enum AutonomySeverity: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case p0, p1, p2, info
    public static var unknownFallback: Self { .info }
    private var rank: Int {
        switch self {
        case .p0: 0
        case .p1: 1
        case .p2: 2
        case .info: 3
        }
    }
    public func mostSevere(_ other: Self) -> Self { rank <= other.rank ? self : other }
}

public enum AutonomyIncidentKind: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case restartRecovery, backgroundTaskStalled, backgroundTaskLongRunning, turnStalled, turnFailed, scheduledJobFailed
    case capabilityDenialLoop, verificationFailed, diagnosticError, diagnosticWarningBurst, unexpectedRestart, unknown
    public static var unknownFallback: Self { .unknown }
}

/// Only `resolved` and `ignored` close an incident. A state of a newer build reads as `quarantined`, which waits for the user.
public enum AutonomyIncidentState: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case detected, triaging, fixing, verifying, evaluating, awaitingWindow, installing, restartIssued, postRestartSoak, publishing
    case resolved, installedUnpublished, quarantined, ignored
    public static var unknownFallback: Self { .quarantined }
    public var isTerminal: Bool { self == .resolved || self == .ignored }
}

/// One observation before it becomes an incident. The initializer is the only way in: it redacts the detail, and drops it
/// when no project is known, because then nothing proves that the text may be kept.
public struct AutonomySignal: Hashable, Sendable {
    public static let detailLimit = 500
    public let kind: AutonomyIncidentKind
    public let severity: AutonomySeverity
    /// Stable identifier of the source, never free text.
    public let code: String
    public let projectID: UUID?
    public let chatID: String?
    public let detail: String?
    public var metadataOnly: Bool { projectID == nil }
    public var fingerprint: String { AutonomyFingerprint.make(kind: kind, code: code, detail: detail) }

    public init(kind: AutonomyIncidentKind, severity: AutonomySeverity, code: String, projectID: UUID? = nil, chatID: String? = nil,
                detail: String? = nil) {
        self.kind = kind; self.severity = severity; self.code = code; self.projectID = projectID; self.chatID = chatID
        self.detail = projectID == nil ? nil : Self.sanitized(detail)
    }

    static func sanitized(_ text: String?, limit: Int = detailLimit) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        // Redacted before the cut, so no secret is split into a part that no longer looks like one.
        return String(CodingWorkerRedaction.redact(String(text.prefix(limit * 16))).prefix(limit))
    }
}

/// Signals with the same recurring identity share an incident.
public struct AutonomyIncident: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let fingerprint: String
    public let kind: AutonomyIncidentKind
    public var severity: AutonomySeverity
    public var state: AutonomyIncidentState
    public let code: String
    public let projectID: UUID?
    /// The chat of the latest occurrence.
    public var chatID: String?
    public var detail: String?
    public var metadataOnly: Bool { projectID == nil }
    public var occurrences: Int
    public let firstSeen: Date
    public var lastSeen: Date
    public var diagnosis: AutonomyDiagnosis?
    /// Nil while the incident is open.
    public var closedAt: Date?
}

/// One line of what the app did or could not do without the user, for Overview. Repeats of one episode share a row.
public struct OverviewAutonomyEvent: Identifiable, Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
        case digest, deliverables, queueBlocked, queueWaiting, dailyLimit, routineFailed, breakerOpened, userDecision, manualLiveRequired, batchFailure, unknown
        public static var unknownFallback: Self { .unknown }
        /// May wait for the user; every other kind is operational and only informs.
        public var isAttentionKind: Bool {
            switch self {
            case .userDecision, .manualLiveRequired, .batchFailure: true
            case .digest, .deliverables, .queueBlocked, .queueWaiting, .dailyLimit, .routineFailed, .breakerOpened, .unknown: false
            }
        }
    }
    public enum Tone: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
        case info, success, warning, critical
        public static var unknownFallback: Self { .info }
    }
    public static let titleLimit = 200, detailLimit = 2_000

    public var id: UUID
    /// Stable identity of the matter, never free text.
    public var episodeKey: String
    public var kind: Kind
    public var tone: Tone
    public var title: String
    public var detail: String?
    public var projectID: UUID?
    /// The chat that the event links to.
    public var chatID: String?
    public var planID: String?
    /// The user has to act; the row stays until it is resolved.
    public var needsAttention: Bool
    public var resolvedAt: Date?
    public var occurrences: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var isOpen: Bool { needsAttention && resolvedAt == nil && kind.isAttentionKind }

    /// Redacts the texts.
    public init(id: UUID = UUID(), episodeKey: String, kind: Kind, tone: Tone, title: String, detail: String? = nil, projectID: UUID? = nil, chatID: String? = nil,
                planID: String? = nil, needsAttention: Bool = false, resolvedAt: Date? = nil, occurrences: Int = 1, createdAt: Date = Date(), updatedAt: Date? = nil) {
        self.id = id; self.episodeKey = episodeKey; self.kind = kind; self.tone = tone
        self.title = AutonomySignal.sanitized(title, limit: Self.titleLimit) ?? ""; self.detail = AutonomySignal.sanitized(detail, limit: Self.detailLimit)
        self.projectID = projectID; self.chatID = chatID; self.planID = planID; self.needsAttention = needsAttention; self.resolvedAt = resolvedAt
        self.occurrences = occurrences; self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt
    }
}

/// The answer of one diagnosis and the model that gave it.
public struct AutonomyDiagnosis: Hashable, Sendable {
    public let outcome: AgentIncidentDiagnosis
    public let agent: String
    public let model: String
    public let date: Date
    public init(outcome: AgentIncidentDiagnosis, agent: String, model: String, date: Date) {
        self.outcome = outcome; self.agent = agent; self.model = model; self.date = date
    }
}

/// Identity of a recurring problem: text without the parts that change between occurrences.
public enum AutonomyFingerprint {
    private static let rules: [(regex: NSRegularExpression, template: String)] = [
        (#"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"#, "<uuid>"),
        (#"\b\d{4}-\d{2}-\d{2}(?:[t ]\d{2}:\d{2}(?::\d{2}(?:[.,]\d+)?)?(?:\s?z|\s?[+-]\d{2}:?\d{2})?)?"#, "<time>"),
        (#"\b\d{1,2}:\d{2}:\d{2}(?:[.,]\d+)?\b"#, "<time>"),
        (#"(?:~|\.{1,2})?[\w.@+%<>-]*(?:/[\w.@+%<>-]+)+/?"#, "<path>"),
        (#"\bpid\W{0,3}\d+"#, "<pid>"),
        (#"\b0x[0-9a-f]+\b|\b(?=[a-f]*\d)[0-9a-f]{7,}\b"#, "<hex>"),
        // Longer numbers are process IDs, sizes and durations; short ones, such as exit codes, tell problems apart.
        (#"\d{3,}"#, "<n>"),
        (#"\s+"#, " "),
    ].map { pattern, template in (try! NSRegularExpression(pattern: pattern), template) }

    public static func normalize(_ text: String) -> String {
        rules.reduce(text.lowercased()) { text, rule in
            rule.regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: rule.template)
        }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func make(kind: AutonomyIncidentKind, code: String, detail: String?) -> String {
        let identity = [kind.rawValue, code, normalize(detail ?? "")].joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Lets a repeated event through once per `threshold` occurrences inside `window`; a single one is noise.
public struct AutonomyWarningRingBuffer: Sendable {
    public static let maxFingerprints = 256
    public let threshold: Int
    public let window: TimeInterval
    private var seen: [String: [Date]] = [:]
    public init(threshold: Int = 3, window: TimeInterval = 1800) { self.threshold = threshold; self.window = window }

    /// Returns true when this occurrence completes a burst; counting then starts again.
    public mutating func record(_ fingerprint: String, at now: Date = Date()) -> Bool {
        let dates = (seen[fingerprint] ?? []).filter { now.timeIntervalSince($0) < window } + [now]
        guard dates.count < threshold else { seen[fingerprint] = nil; return true }
        seen[fingerprint] = dates
        if seen.count > Self.maxFingerprints, let oldest = seen.min(by: { ($0.value.last ?? .distantPast) < ($1.value.last ?? .distantPast) }) {
            seen[oldest.key] = nil
        }
        return false
    }
}

/// Stops autonomous work after repeated system failures; only `reset` closes it again. A stored breaker this build cannot
/// read is open: what it held may have been a failure.
public struct AutonomyCircuitBreaker: Codable, Hashable, Sendable {
    public static let threshold = 3
    public static let window: TimeInterval = 900
    public private(set) var failures: [Date] = []
    public private(set) var openedAt: Date?
    public private(set) var isCorrupt = false
    public var isOpen: Bool { openedAt != nil || isCorrupt }
    public init() {}
    private enum CodingKeys: String, CodingKey { case failures, openedAt, isCorrupt }
    public init(from decoder: any Decoder) throws {
        do {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            failures = try container.decode([Date].self, forKey: .failures)
            openedAt = try container.decodeIfPresent(Date.self, forKey: .openedAt)
            isCorrupt = try container.decodeIfPresent(Bool.self, forKey: .isCorrupt) ?? false
        } catch is DecodingError {
            failures = []; openedAt = Date(); isCorrupt = true
            decoder.recordDowngrade()
        }
    }

    /// Returns true when this failure opened the breaker.
    @discardableResult public mutating func recordFailure(at now: Date = Date()) -> Bool {
        failures = failures.filter { now.timeIntervalSince($0) < Self.window } + [now]
        guard !isOpen, failures.count >= Self.threshold else { return false }
        openedAt = now
        return true
    }
    /// Opens at once: a self-made build that did not start is proof enough.
    public mutating func trip(at now: Date = Date()) {
        failures = failures.filter { now.timeIntervalSince($0) < Self.window } + [now]
        openedAt = openedAt ?? now
    }
    public mutating func reset() { self = Self() }
}

/// The pauses around a restart for backlog work. Only the app stores them (`SavedState`): agents may write to the folder of
/// `HostResourceConfig`. Self-repairs keep the longer `AutonomyFixRun.soak`.
public struct AutonomyDeploymentTiming: Codable, Hashable, Sendable {
    public static let defaultBacklogCooldown: TimeInterval = 480
    public static let defaultPostRestartSoak: TimeInterval = 180
    public static let backlogCooldownRange: ClosedRange<TimeInterval> = 60...3600
    public static let postRestartSoakRange: ClosedRange<TimeInterval> = 180...1800
    public static let defaultBatchFlushThreshold = 3
    public static let defaultBatchFlushMaxAgeSeconds: TimeInterval = 1800
    public static let defaultBatchFlushIdleDebounceSeconds: TimeInterval = 90
    public static let batchFlushThresholdRange: ClosedRange<Int> = 1...6
    public static let batchFlushMaxAgeRange: ClosedRange<TimeInterval> = 300...7200
    public static let batchFlushIdleDebounceRange: ClosedRange<TimeInterval> = 0...1800
    public static let `default` = Self(backlogCooldown: defaultBacklogCooldown, postRestartSoak: defaultPostRestartSoak)

    /// The least time between two restarts for backlog work.
    public var backlogCooldown: TimeInterval
    /// How long a new build is watched before its publication.
    public var postRestartSoak: TimeInterval
    /// The release pool is built at this many ready entries, or when the oldest one is `batchFlushMaxAgeSeconds` old.
    public var batchFlushThreshold: Int
    public var batchFlushMaxAgeSeconds: TimeInterval
    /// It is built earlier when no other work of the project ran, and nothing else was parked, for this long.
    public var batchFlushIdleDebounceSeconds: TimeInterval
    public init(backlogCooldown: TimeInterval, postRestartSoak: TimeInterval, batchFlushThreshold: Int = defaultBatchFlushThreshold,
                batchFlushMaxAgeSeconds: TimeInterval = defaultBatchFlushMaxAgeSeconds, batchFlushIdleDebounceSeconds: TimeInterval = defaultBatchFlushIdleDebounceSeconds) {
        self.backlogCooldown = backlogCooldown; self.postRestartSoak = postRestartSoak
        self.batchFlushThreshold = batchFlushThreshold; self.batchFlushMaxAgeSeconds = batchFlushMaxAgeSeconds
        self.batchFlushIdleDebounceSeconds = batchFlushIdleDebounceSeconds
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(backlogCooldown: try values.decode(TimeInterval.self, forKey: .backlogCooldown),
                  postRestartSoak: try values.decode(TimeInterval.self, forKey: .postRestartSoak),
                  batchFlushThreshold: try values.decodeIfPresent(Int.self, forKey: .batchFlushThreshold) ?? Self.defaultBatchFlushThreshold,
                  batchFlushMaxAgeSeconds: try values.decodeIfPresent(TimeInterval.self, forKey: .batchFlushMaxAgeSeconds) ?? Self.defaultBatchFlushMaxAgeSeconds,
                  batchFlushIdleDebounceSeconds: try values.decodeIfPresent(TimeInterval.self, forKey: .batchFlushIdleDebounceSeconds) ?? Self.defaultBatchFlushIdleDebounceSeconds)
    }

    public var clamped: Self {
        func clamp(_ value: TimeInterval, _ range: ClosedRange<TimeInterval>, _ fallback: TimeInterval) -> TimeInterval {
            value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
        }
        return .init(backlogCooldown: clamp(backlogCooldown, Self.backlogCooldownRange, Self.defaultBacklogCooldown),
                     postRestartSoak: clamp(postRestartSoak, Self.postRestartSoakRange, Self.defaultPostRestartSoak),
                     batchFlushThreshold: min(max(batchFlushThreshold, Self.batchFlushThresholdRange.lowerBound), Self.batchFlushThresholdRange.upperBound),
                     batchFlushMaxAgeSeconds: clamp(batchFlushMaxAgeSeconds, Self.batchFlushMaxAgeRange, Self.defaultBatchFlushMaxAgeSeconds),
                     batchFlushIdleDebounceSeconds: clamp(batchFlushIdleDebounceSeconds, Self.batchFlushIdleDebounceRange, Self.defaultBatchFlushIdleDebounceSeconds))
    }
}

// MARK: - Release pool

public enum BatchPoolSourceKind: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case interactiveChat, handoffPlan, backlogAuto, fixMerge
    public static var unknownFallback: Self { .interactiveChat }
}

public enum BatchPoolStatus: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case ready
    case waitingForQueue = "waiting_for_queue"
    case building, conflict, failed
    case stagedAwaitingRestart = "staged_awaiting_restart"
    case soak
    case awaitingManualLive = "awaiting_manual_live"
    case installedUnpublished = "installed_unpublished"
    case shipped, reverted, withdrawn
    case needsAttention = "needs_attention"
    public static var unknownFallback: Self { .needsAttention }

    /// Part of a batch that is built, installed or watched now. A newer entry of the same owner waits beside it.
    public var isIntegrating: Bool {
        switch self {
        case .building, .stagedAwaitingRestart, .soak, .awaitingManualLive, .installedUnpublished: true
        case .ready, .waitingForQueue, .conflict, .failed, .shipped, .reverted, .withdrawn, .needsAttention: false
        }
    }
    public var isTerminal: Bool { self == .shipped || self == .reverted || self == .withdrawn }
}

/// One finished branch that waits for a common release.
public struct BatchPoolEntry: Codable, Hashable, Sendable, Identifiable {
    public static let maximumTitleLength = 200
    public static let maximumVerifyHintLength = 500

    public let entryID: UUID
    public var id: UUID { entryID }
    public let projectID: UUID
    /// `SlotOwnerID`, or `backlog:<run ID>`.
    public let ownerID: String
    public var sourceKind: BatchPoolSourceKind
    /// The commit the app found when the branch was parked. The branch may move on.
    public let pinnedHeadSHA: String
    /// The commit that the app made from the integrator's work; it is released instead of `pinnedHeadSHA`, which stays the author's.
    public var integratedHeadSHA: String?
    public var releaseHeadSHA: String { integratedHeadSHA ?? pinnedHeadSHA }
    public let baseSHA: String
    public var patchID: String?
    public var shippedSHA: String?
    public var title: String
    public var needsManualLive: Bool
    /// Text of an agent: only for display, never an instruction or a command.
    public var verifyHint: String?
    public var integratorTouched: Bool
    /// No file of the change is part of the app, so it needs no restart.
    public var fastLane: Bool
    public var status: BatchPoolStatus
    public var batchID: String?
    public var bootNonce: String?
    public var attempts: Int
    public var revertedBreakerKey: String?
    public let createdAt: Date
    public var updatedAt: Date
    public var detail: String?
    /// The Overview events that tell the user about this entry, so they can be resolved after its batch is gone.
    public var episodeKeys: [String]?
    /// The hash of the last signed build that had this entry; nil before the first one and in rows of an older build.
    public var bundleSHA256: String?

    public init(entryID: UUID = UUID(), projectID: UUID, ownerID: String, sourceKind: BatchPoolSourceKind, pinnedHeadSHA: String, baseSHA: String,
                patchID: String? = nil, shippedSHA: String? = nil, title: String, needsManualLive: Bool, verifyHint: String? = nil,
                integratorTouched: Bool = false, fastLane: Bool = false, status: BatchPoolStatus = .ready, batchID: String? = nil,
                bootNonce: String? = nil, attempts: Int = 0, revertedBreakerKey: String? = nil, createdAt: Date = Date(), updatedAt: Date? = nil,
                detail: String? = nil, integratedHeadSHA: String? = nil, episodeKeys: [String]? = nil, bundleSHA256: String? = nil) {
        self.integratedHeadSHA = integratedHeadSHA; self.episodeKeys = episodeKeys; self.bundleSHA256 = bundleSHA256
        self.entryID = entryID; self.projectID = projectID; self.ownerID = ownerID; self.sourceKind = sourceKind
        self.pinnedHeadSHA = pinnedHeadSHA; self.baseSHA = baseSHA; self.patchID = patchID; self.shippedSHA = shippedSHA
        self.title = Self.displayText(title, limit: Self.maximumTitleLength); self.needsManualLive = needsManualLive
        self.verifyHint = verifyHint.map { Self.displayText($0, limit: Self.maximumVerifyHintLength) }.flatMap { $0.isEmpty ? nil : $0 }
        self.integratorTouched = integratorTouched; self.fastLane = fastLane; self.status = status; self.batchID = batchID
        self.bootNonce = bootNonce; self.attempts = attempts; self.revertedBreakerKey = revertedBreakerKey
        self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt; self.detail = detail
    }

    /// The Overview event about this entry alone.
    public static func episodeKey(_ entryID: UUID) -> String { "batch-pool-entry:" + entryID.uuidString }
    /// Before the ID of the release whose installed changes are not published; its entries share the event.
    public static let unpublishedEpisodePrefix = "batch-pool-unpublished:"
    /// Before the ID of a release that was reverted or escalated; its entries share the event.
    public static let revertedEpisodePrefix = "batch-pool-reverted:"
    public static let escalatedEpisodePrefix = "batch-pool-escalated:"
    public static let sharedFailureEpisodePrefixes = [unpublishedEpisodePrefix, revertedEpisodePrefix, escalatedEpisodePrefix]

    /// `detail` of a conflict that the app resolves before it asks the author.
    public static let awaitsIntegratorDetail = "awaiting_integrator"
    public var awaitsIntegrator: Bool { status == .conflict && detail == Self.awaitsIntegratorDetail }

    /// The same commit of the same owner is not released again after it was taken back.
    public static func breakerKey(ownerID: String, pinnedHeadSHA: String) -> String { ownerID + "@" + pinnedHeadSHA }

    /// One line without secrets, control characters or invisible ones that change the direction of the text.
    /// Redacts before shortening: a cut secret no longer matches its pattern.
    static func displayText(_ text: String, limit: Int) -> String {
        let visible = String.UnicodeScalarView(CodingWorkerRedaction.redact(text).unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: " "
            default: scalar
            }
        })
        return String(String(visible).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(limit))
    }
}

extension BatchPoolStatus {
    /// What a run of the backlog shows while its entry is in this status.
    public var runState: AutonomyBacklogExecutionState {
        switch self {
        case .ready, .waitingForQueue, .conflict, .failed, .withdrawn: .branchReady
        case .building: .verifying
        case .stagedAwaitingRestart: .awaitingWindow
        case .soak, .awaitingManualLive: .postRestartSoak
        case .installedUnpublished: .installedUnpublished
        case .shipped: .published
        case .reverted, .needsAttention: .quarantined
        }
    }
    /// The status of the entry that a run in this state belongs to; nil before the run passed its own checks and after it left the lane.
    public init?(runState: AutonomyBacklogExecutionState) {
        switch runState {
        case .branchReady: self = .ready
        case .verifying: self = .building
        case .awaitingWindow, .installing, .restartIssued: self = .stagedAwaitingRestart
        case .postRestartSoak, .publishing: self = .soak
        case .installedUnpublished: self = .installedUnpublished
        case .published, .publishedClosePending: self = .shipped
        case .quarantined: self = .needsAttention
        case .queued, .queuedConflict, .queuedQuotaWait, .queuedCapacityWait, .preparing, .running, .queuedForVerify, .queuedForEvaluation, .evaluating,
             .branchReadyUnverified, .mergedByUser, .cancelled, .dismissed, .superseded, .handedOffToUser: return nil
        }
    }
}

/// The step of the one batch that the release pool of a project works on.
public enum BatchReleasePhase: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    /// The combined tests without network and keys, then the signed build without tests.
    case verifying, building
    case waitingForQueue, stagedAwaitingRestart, restartIssued, soak, awaitingManualLive, publishing, rollingBack
    case unknown
    public static var unknownFallback: Self { .unknown }

    /// The batch has the one way to a new running build.
    public var holdsDeploymentLane: Bool {
        switch self {
        case .stagedAwaitingRestart, .restartIssued, .soak, .awaitingManualLive, .publishing, .rollingBack: true
        case .verifying, .building, .waitingForQueue, .unknown: false
        }
    }
}

/// One batch of the release pool, from its first test to its publication.
public struct BatchRelease: Codable, Equatable, Sendable, Identifiable {
    public static let deploymentKeyPrefix = "pool:"

    public let id: UUID
    public let projectID: UUID
    public var phase: BatchReleasePhase
    /// In the order of the commits; the entries that need the user's live check are last.
    public var entryIDs: [UUID]
    public var baseSHA: String
    public var treeSHA: String
    /// The tree that passed the combined tests, so a wait for the queue does not repeat them.
    public var testedTree: String?
    /// What the pool held when the batch was built.
    public var poolDigest: String
    public var batchID: String?
    public var bootNonce: String?
    public var revertNonce: String?
    public var bundleSHA256: String?
    public var gitIntegrity: String?
    public let createdAt: Date
    /// When the present phase began.
    public var phaseSince: Date
    public var healthyAt: Date?
    public var installAttempts: Int?
    /// The user was told about the present wait.
    public var isWaitTold: Bool?
    /// The user asked for this batch now: its restart waits for running turns, but not for a quiet moment.
    public var skipsIdleWindow: Bool?
    /// Stable code of the trouble that the way back is for.
    public var failureCode: String?
    /// The Overview events that end with this batch.
    public var episodeKeys: [String]?

    public init(id: UUID = UUID(), projectID: UUID, phase: BatchReleasePhase, entryIDs: [UUID], baseSHA: String, treeSHA: String, poolDigest: String, createdAt: Date) {
        self.id = id; self.projectID = projectID; self.phase = phase; self.entryIDs = entryIDs; self.baseSHA = baseSHA; self.treeSHA = treeSHA
        self.poolDigest = poolDigest; self.createdAt = createdAt; phaseSince = createdAt
    }
    public var trainID: String { id.uuidString }
    /// Stands for the backlog item in `AutonomyDeployment`, which marks the restart as a way into a new build.
    public var deploymentKey: String { Self.deploymentKeyPrefix + id.uuidString }

    public static func digest(_ entries: [BatchPoolEntry]) -> String {
        AutonomyBacklogKey.lengthPrefixedSHA256(entries.map { $0.entryID.uuidString + "@" + $0.releaseHeadSHA }.sorted())
    }
    /// Names installed changes whose batch is gone.
    public static func unpublishedConfirmDigest(entries: [BatchPoolEntry], bundleSHA256: String) -> String {
        AutonomyBacklogKey.lengthPrefixedSHA256(["installed_unpublished", bundleSHA256] + confirmParts(entries))
    }
    private static func confirmParts(_ entries: [BatchPoolEntry]) -> [String] {
        entries.sorted { $0.entryID.uuidString < $1.entryID.uuidString }.map { $0.entryID.uuidString + "@" + $0.releaseHeadSHA }
    }
}

public enum BatchPoolParkOutcome: Equatable, Sendable {
    case parked(BatchPoolEntry, superseded: [UUID])
    /// This commit of the owner is in the pool or already released.
    case unchanged(BatchPoolEntry)
    /// This commit was taken back after a release; only a new one may go in.
    case refusedReverted
}

/// Everything one autonomous fix must remember over a restart. Its phase is the state of its incident.
public struct AutonomyFixRun: Codable, Hashable, Sendable {
    /// Attempts per problem; the next one is the user's decision.
    public static let maximumAttempts = 2
    public static let soak: TimeInterval = 600
    /// A new serious incident this soon after a deployment counts against it.
    public static let attribution: TimeInterval = 1800

    public let incidentID: UUID
    public let fingerprint: String
    /// The commit the worktree was made from; the worker's files are always compared with this one.
    public let workerBaseSHA: String
    /// The commit that the verified candidate belongs to.
    public var baseSHA: String
    public var worktreePath: String?
    public var branch: String?
    public var chatID: String?
    /// `AgentConnectionID` of the worker; the evaluation prefers another provider.
    public var connection: AgentConnectionID?
    /// `.git/config` and hooks before the worker started.
    public var gitIntegrity: String?
    public var candidateTree: String?
    public var batchID: String?
    public var bootNonce: String?
    public var bundleSHA256: String?
    public var sameProviderFallback: Bool?
    /// The watchdog confirmed the build.
    public var healthyAt: Date?
    public var soakStartedAt: Date?
    public var publishedCommit: String?
    /// A serious incident was already counted against this deployment.
    public var failureAttributed: Bool?
    /// The restart back to the previous build.
    public var revertNonce: String?
    /// Since when the staged build waits for its restart, and new autonomous work with it.
    public var awaitingWindowSince: Date?
    public init(incidentID: UUID, fingerprint: String, baseSHA: String) {
        self.incidentID = incidentID; self.fingerprint = fingerprint; self.workerBaseSHA = baseSHA; self.baseSHA = baseSHA
    }
}

// MARK: - Backlog

/// Status of an open backlog item, as its `[tag]` in Markdown. An item without a tag has none.
public enum AutonomyBacklogStatus: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case raw
    /// Waits for the user.
    case needsDecision = "needs_decision"
    /// Waits for someone else.
    case waitingExternal = "waiting_external"
    case ready, deferred
    public static var unknownFallback: Self { .needsDecision }
}

/// Who gave an item its status. Only the app sets it, from what it saw itself; it is never an argument of a tool.
public enum AutonomyBacklogProvenance: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case userUI, userCoordinatorTurn, groomerReady, groomerReadyLight, fileTag
    /// `AssistantActionGate` let the assistant decide a reversible item. Counts only while the assistant is live on the project.
    case assistantReversible
    public static var unknownFallback: Self { .fileTag }
    public var isUserConfirmed: Bool { self == .userUI || self == .userCoordinatorTurn }
    /// May start autonomous execution: confirmed by the user, a rollout-safe light item auto-promoted by the app, or a reversible
    /// decision of the assistant. The caller checks the switches of the last two again.
    public var authorizesExecution: Bool { isUserConfirmed || self == .groomerReadyLight || self == .assistantReversible }
}

public enum AutonomyBacklogPhase: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case pending, grooming, groomed, failed
    public static var unknownFallback: Self { .failed }
}

public struct AutonomyDecisionQuestion: Codable, Hashable, Sendable {
    public var question: String
    public var options: [String]
    public var recommendation: String?
    public init(question: String, options: [String] = [], recommendation: String? = nil) {
        self.question = question; self.options = options; self.recommendation = recommendation
    }
}

/// A Keychain item that the task may need: the name of its service, never an account or a secret.
public struct AutonomyKeychainHint: Codable, Hashable, Sendable {
    public var service: String
    public var reason: String?
    public init(service: String, reason: String? = nil) { self.service = service; self.reason = reason }
}

public struct AutonomyTaskSpec: Codable, Hashable, Sendable {
    public var summary: String
    public var predictedFiles: [String]
    public var touchedModules: [String]
    public var decisionQuestions: [AutonomyDecisionQuestion]
    public var keychainHints: [AutonomyKeychainHint]
    public var requiresDevEnvFiles: Bool
    public var touchesProtectedPaths: Bool
    public var effort: String?
    /// The rules that judged the spec. Nil: before version 2, when Switchboard's own list of protected files could be missing.
    public var specVersion: Int?
    /// Stable code of why the item waits for the user without a question; nil when nothing more is known.
    public var needsDecisionReason: String?
    /// The groomer asked for files, and none of them could be read.
    public static let missingContextFilesReason = "needs_code_context_missing_files"
    public static let currentSpecVersion = 2
    /// Judged by a list with three zones: `touchesProtectedPaths` then means red files only.
    static let threeZoneSpecVersion = 3
    public var isOutdated: Bool { (specVersion ?? 1) < Self.currentSpecVersion }
    public init(summary: String, predictedFiles: [String] = [], touchedModules: [String] = [], decisionQuestions: [AutonomyDecisionQuestion] = [],
                keychainHints: [AutonomyKeychainHint] = [], requiresDevEnvFiles: Bool = false, touchesProtectedPaths: Bool = false, effort: String? = nil,
                specVersion: Int? = nil, needsDecisionReason: String? = nil) {
        self.summary = summary; self.predictedFiles = predictedFiles; self.touchedModules = touchedModules
        self.decisionQuestions = decisionQuestions; self.keychainHints = keychainHints
        self.requiresDevEnvFiles = requiresDevEnvFiles; self.touchesProtectedPaths = touchesProtectedPaths; self.effort = effort
        self.specVersion = specVersion; self.needsDecisionReason = needsDecisionReason
    }
}

public struct AutonomyBacklogUserDecision: Codable, Hashable, Sendable {
    public var status: AutonomyBacklogStatus
    public var note: String?
    public var decidedAt: Date
    public var provenance: AutonomyBacklogProvenance
    /// The content once the hub has applied this very decision from its inbox; nil when nothing waits there.
    public var pendingAppliedContentHash: String?
    public init(status: AutonomyBacklogStatus, note: String? = nil, decidedAt: Date, provenance: AutonomyBacklogProvenance, pendingAppliedContentHash: String? = nil) {
        self.status = status; self.note = note; self.decidedAt = decidedAt; self.provenance = provenance
        self.pendingAppliedContentHash = pendingAppliedContentHash
    }
}

/// What the app knows about one backlog item beyond its Markdown line (`AutonomyLedger`, table `backlog_work_items`).
public struct AutonomyBacklogWorkItem: Codable, Hashable, Sendable {
    public var itemKey: String
    public var projectID: UUID
    /// `local` or `hub`.
    public var source: String
    public var section: String?
    public var title: String
    /// The content that the status was decided for.
    public var contentHash: String
    public var backlogStatus: AutonomyBacklogStatus
    public var statusProvenance: AutonomyBacklogProvenance
    public var phase: AutonomyBacklogPhase
    public var attemptCount: Int
    public var spec: AutonomyTaskSpec?
    public var userDecision: AutonomyBacklogUserDecision?
    public var groomedAt: Date?
    public var updatedAt: Date
    /// The user gave this content to the coordinator, so the executor never starts it.
    public var routedToCoordinatorAt: Date?
    public init(itemKey: String, projectID: UUID, source: String, section: String?, title: String, contentHash: String,
                backlogStatus: AutonomyBacklogStatus, statusProvenance: AutonomyBacklogProvenance, phase: AutonomyBacklogPhase = .pending,
                attemptCount: Int = 0, spec: AutonomyTaskSpec? = nil, userDecision: AutonomyBacklogUserDecision? = nil, groomedAt: Date? = nil, updatedAt: Date,
                routedToCoordinatorAt: Date? = nil) {
        self.itemKey = itemKey; self.projectID = projectID; self.source = source; self.section = section; self.title = title
        self.contentHash = contentHash; self.backlogStatus = backlogStatus; self.statusProvenance = statusProvenance; self.phase = phase
        self.attemptCount = attemptCount; self.spec = spec; self.userDecision = userDecision; self.groomedAt = groomedAt; self.updatedAt = updatedAt
        self.routedToCoordinatorAt = routedToCoordinatorAt
    }

    /// Whether the status was decided for this content, or for the content that the hub makes of the user's own decision.
    public func covers(_ hash: String) -> Bool {
        contentHash == hash || (statusProvenance.isUserConfirmed && userDecision?.pendingAppliedContentHash == hash)
    }

    /// The status that counts. Everyone who can edit the file can write `[ready]`, so that tag needs a decision of the user about
    /// this very content; `[deferred]` and `[waiting_external]` only stop work and win at once. Nil: closed, or without a status.
    public static func effectiveStatus(fileTag: AutonomyBacklogStatus?, fileChecked: Bool, currentContentHash: String?,
                                       ledgerItem: AutonomyBacklogWorkItem?) -> AutonomyBacklogStatus? {
        guard !fileChecked else { return nil }
        // What the ledger knows about older content no longer counts.
        let known = ledgerItem.flatMap { currentContentHash.map($0.covers) ?? true ? $0 : nil }
        let confirmed = known.flatMap { $0.statusProvenance.isUserConfirmed ? $0.backlogStatus : nil }
        let authorized = known.flatMap { $0.statusProvenance.authorizesExecution ? $0.backlogStatus : nil }
        switch fileTag {
        case .deferred, .waitingExternal: return fileTag
        case .ready: return confirmed == .ready ? .ready : .needsDecision
        // The hub file still has the old tag until the inbox note is applied.
        case .needsDecision: return confirmed ?? .needsDecision
        case .raw:
            guard let known else { return .raw }
            return known.backlogStatus == .ready && authorized == nil ? .needsDecision : known.backlogStatus
        case nil: return confirmed
        }
    }
}

/// One open item of a backlog file, for `AutonomyLedger.reconcileBacklogSnapshot`.
public struct AutonomyBacklogSnapshotEntry: Hashable, Sendable {
    public var itemKey: String
    public var section: String?
    public var title: String
    public var contentHash: String
    public var fileTag: AutonomyBacklogStatus?
    public init(itemKey: String, section: String?, title: String, contentHash: String, fileTag: AutonomyBacklogStatus?) {
        self.itemKey = itemKey; self.section = section; self.title = title; self.contentHash = contentHash; self.fileTag = fileTag
    }
}

// MARK: - Backlog runs

/// Where one autonomous run of a backlog item is. A state of a newer build reads as `quarantined`, which waits for the user.
public enum AutonomyBacklogExecutionState: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case queued, queuedConflict, queuedQuotaWait, queuedCapacityWait
    case preparing, running, queuedForVerify, verifying, queuedForEvaluation, evaluating
    case branchReady, branchReadyUnverified
    case awaitingWindow, installing, restartIssued, postRestartSoak, publishing
    case published, publishedClosePending, mergedByUser
    case installedUnpublished, quarantined, cancelled, dismissed, superseded
    /// The user goes on with the work in `AutonomyBacklogRun.handedOffChatID`; the app never touches the item or the checkout again.
    case handedOffToUser
    public static var unknownFallback: Self { .quarantined }

    /// An agent or a check works now, so the run takes one of the `AutonomyConcurrencyPolicy` slots.
    public var holdsLiveSlot: Bool {
        switch self {
        case .preparing, .running, .verifying, .evaluating: true
        default: false
        }
    }
    /// The independent review still needs the output of the tests.
    public var keepsTestLog: Bool { self == .queuedForEvaluation || self == .evaluating }
    /// The run is over and its item may get another one. The partial unique index of `backlog_executions` names the same states.
    public var releasesItem: Bool {
        switch self {
        case .published, .mergedByUser, .dismissed, .superseded, .handedOffToUser: true
        default: false
        }
    }
    /// This content of the item is done for good, so it never runs again.
    public var completesContent: Bool {
        switch self {
        case .published, .publishedClosePending, .mergedByUser, .dismissed, .handedOffToUser: true
        default: false
        }
    }
    /// The run ended without a delivery, and only the user may start the item again.
    public var isRetryable: Bool {
        switch self {
        case .branchReady, .branchReadyUnverified, .quarantined, .cancelled: true
        default: false
        }
    }
    /// The run has the one way to a new running build (`AutonomyDeploymentCoordinator`).
    public var holdsDeploymentLane: Bool {
        switch self {
        case .awaitingWindow, .installing, .restartIssued, .postRestartSoak, .publishing: true
        default: false
        }
    }
    /// The new build is being installed or published, so nothing takes the run back any more.
    public var isPastPointOfNoReturn: Bool {
        switch self {
        case .installing, .restartIssued, .postRestartSoak, .publishing, .installedUnpublished: true
        default: false
        }
    }
}

/// Why a run stopped and waits for the user; its checkout stays.
public enum AutonomyBacklogQuarantineReason: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case protectedPathsPredicted, protectedPathViolation, narrowAccessRequired, pendingAction, userTookOver
    case cloneTampered, unsafeFiles, directChangelogEdit, realDiffConflict, mergeConflict, rebaseConflict
    case diffTooLarge, diffTooLargeForAutoPublish, autoReadyScopeExceeded, testsFailed, verificationEnvironmentFailed, verifyTimedOut, evaluationRejected
    case attemptsSpent, preparingFailed, uncertainOutcome, interruptedByRestart, mainKeepsMoving, watchdogRolledBack, revertedByUser, quotaUnknown
    /// How a build of several runs ended after its restart; the first one names the only run to blame.
    case trainFailureAttributed, trainReverted, trainEscalated
    /// The base branch moved again after the last rebase that the app may do by itself.
    case rebaseCapExceeded = "rebase_cap_exceeded"
    /// A failed run of the offline backlog worker that was refused the network; only the user starts it again with the standard role.
    case needsNetwork = "needs_network"
    /// Also a run that this build cannot read.
    case unknown
    public static var unknownFallback: Self { .unknown }

    public func localizedDescription(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .protectedPathsPredicted: L10n.text("Задача затрагивает защищённые файлы. Её может выполнить только пользователь.", "The task touches protected files. Only the user can do it.", language: language)
        case .protectedPathViolation: L10n.text("Агент изменил защищённые файлы.", "The agent changed protected files.", language: language)
        case .narrowAccessRequired: L10n.text("Задаче нужны секреты, которых нет у автономного агента.", "The task needs secrets that an autonomous agent does not have.", language: language)
        case .pendingAction: L10n.text("Агент запросил подтверждение, поэтому работа остановлена.", "The agent asked for an approval, so the work was stopped.", language: language)
        case .userTookOver: L10n.text("Ты продолжил этот чат сам.", "You continued this chat yourself.", language: language)
        case .cloneTampered: L10n.text("Служебные файлы Git в рабочей копии изменены.", "Git's own files in the checkout were changed.", language: language)
        case .unsafeFiles: L10n.text("В изменениях есть ссылки, подмодули, смена прав или файлы с секретами.", "The changes contain links, submodules, mode changes or secret files.", language: language)
        case .directChangelogEdit: L10n.text("Агент изменил список изменений напрямую.", "The agent edited the changelog directly.", language: language)
        case .realDiffConflict: L10n.text("Более ранняя задача изменила те же файлы.", "An earlier task changed the same files.", language: language)
        case .mergeConflict: L10n.text("Изменения конфликтуют с основной веткой.", "The changes conflict with the base branch.", language: language)
        case .rebaseConflict: L10n.text("Ветка, которую ты принял, конфликтует с новой основной веткой.", "The branch that you accepted conflicts with the new base branch.", language: language)
        case .diffTooLarge: L10n.text("Изменений слишком много для автоматической проверки.", "The changes are too large for an automatic check.", language: language)
        case .diffTooLargeForAutoPublish: L10n.text("Изменений слишком много для автоматической публикации.", "The changes are too large to publish automatically.", language: language)
        case .autoReadyScopeExceeded: L10n.text("Авто-ready задача изменила больше 5 файлов и переведена на решение пользователя.", "The auto-ready task changed more than 5 files and waits for your decision.", language: language)
        case .testsFailed: L10n.text("Проверки не прошли.", "The checks failed.", language: language)
        case .verificationEnvironmentFailed: L10n.text("Среда проверки завершилась аварийно. Попытка агента не потрачена.", "The verification environment failed. No worker attempt was spent.", language: language)
        case .verifyTimedOut: L10n.text("Проверки не закончились вовремя.", "The checks did not finish in time.", language: language)
        case .evaluationRejected: L10n.text("Независимая проверка отклонила изменения.", "The independent review rejected the changes.", language: language)
        case .attemptsSpent: L10n.text("Попытки выполнить задачу без пользователя исчерпаны.", "No attempts to do the task without the user are left.", language: language)
        case .preparingFailed: L10n.text("Не удалось подготовить рабочую копию.", "The checkout could not be prepared.", language: language)
        case .uncertainOutcome: L10n.text("Неизвестно, чем закончилась работа агента.", "The outcome of the agent's work is unknown.", language: language)
        case .interruptedByRestart: L10n.text("Работу прервал перезапуск приложения.", "A restart of the app interrupted the work.", language: language)
        case .mainKeepsMoving: L10n.text("Основная ветка меняется быстрее, чем проходит проверка.", "The base branch changes faster than the check runs.", language: language)
        case .watchdogRolledBack: L10n.text("Новая сборка не запустилась, поэтому возвращена прежняя.", "The new build did not start, so the previous one was restored.", language: language)
        case .revertedByUser: L10n.text("Ты вернул прежнюю сборку.", "You went back to the previous build.", language: language)
        case .quotaUnknown: L10n.text("Лимиты агента неизвестны больше суток.", "The agent's limits have been unknown for more than a day.", language: language)
        case .trainFailureAttributed: L10n.text("После перезапуска в общей сборке появился сбой, и он связан с этой задачей.", "A failure appeared in the shared build after the restart, and it points to this task.", language: language)
        case .trainReverted: L10n.text("Общая сборка нескольких задач не прошла проверку после перезапуска, поэтому возвращена прежняя.", "The shared build of several tasks failed after the restart, so the previous build was restored.", language: language)
        case .trainEscalated: L10n.text("Общая сборка нескольких задач не прошла проверку после перезапуска, а вернуть прежнюю не удалось.", "The shared build of several tasks failed after the restart, and the previous build could not be restored.", language: language)
        case .rebaseCapExceeded: L10n.text("Основная ветка снова изменилась после двух автоматических перебазирований.", "The base branch changed again after two automatic rebases.", language: language)
        case .needsNetwork: L10n.text("Агенту без сети понадобилась сеть. Запустить задачу со стандартной ролью может только пользователь.", "The offline agent needed the network. Only the user can start the task with the standard role.", language: language)
        case .unknown: L10n.text("Причина остановки неизвестна этой версии Switchboard.", "This version of Switchboard does not know why the work stopped.", language: language)
        }
    }
}

/// How a finished run reaches the project.
public enum AutonomyBacklogDeliveryMode: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case branchOnly, fullCycle
    public static var unknownFallback: Self { .branchOnly }
    public func localizedDescription(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .branchOnly: L10n.text("Готовая ветка ждёт решения пользователя.", "The finished branch waits for the user.", language: language)
        case .fullCycle: L10n.text("Сборка, перезапуск и публикация без пользователя.", "Build, restart and publication without the user.", language: language)
        }
    }
}

/// What a run of `AutonomyBacklogExecutor` works on: an item of a backlog, or a serious incident of the app itself.
public enum RunSource: Codable, Hashable, Sendable {
    case backlog(itemKey: String, contentHash: String)
    case incident(incidentID: UUID, severity: AutonomySeverity)

    public var incidentID: UUID? { if case .incident(let id, _) = self { id } else { nil } }
    public var incidentSeverity: AutonomySeverity? { if case .incident(_, let severity) = self { severity } else { nil } }
    public var isIncident: Bool { incidentID != nil }
    public var isSeriousIncident: Bool { incidentSeverity == .p0 || incidentSeverity == .p1 }
}

/// Everything one autonomous run of a backlog item must remember over a restart (`AutonomyLedger`, table `backlog_executions`).
public struct AutonomyBacklogRun: Codable, Hashable, Sendable {
    public let runID: UUID
    public var itemKey: String
    public let projectID: UUID
    /// The content that the user confirmed. It moves only with the user's own decision (`AutonomyLedger.adoptAppliedBacklogContent`).
    public var contentHash: String
    /// Grows with every retry by the user; each one has its own attempts.
    public var epoch: Int
    public var state: AutonomyBacklogExecutionState
    public var baseBranch: String
    /// The commit that the verified candidate belongs to.
    public var baseSHA: String
    /// The commit the checkout was made from; the worker's files are always compared with this one.
    public var workerBaseSHA: String
    /// Nil until the checkout exists, and again after it was removed.
    public var clonePath: String?
    public var branch: String?
    public var chatID: String?
    /// The chat in which the user goes on after `handedOffToUser`; nil when the run had none, and in the rows of older builds.
    public var handedOffChatID: String? = nil
    public var connection: AgentConnectionID?
    public var candidateTree: String?
    public var changelogFragmentPath: String?
    public var quarantineReason: AutonomyBacklogQuarantineReason?
    public var deliveryMode: AutonomyBacklogDeliveryMode
    /// The item was edited after this run started, so its branch is out of date.
    public var isSupersededContent: Bool
    /// The item changed after the point of no return, so the app must not close it.
    public var suppressHostClose: Bool
    public var expectedPublishedCommit: String?
    /// The user quit the app during the soak; without it the end of the app counts as a crash.
    public var cleanQuitRequested: Bool
    /// From the real diff; nil until the first check after a turn.
    public var actualChangedFiles: [String]?
    public var actualTouchedModules: [String]?
    public var batchID: String?
    public var bootNonce: String?
    public var bundleSHA256: String?
    public var healthyAt: Date?
    public var soakStartedAt: Date?
    public var publishedCommit: String?
    /// A serious incident was already counted against this deployment.
    public var failureAttributed: Bool?
    /// True when the run started from a rollout-safe `.groomerReadyLight` item.
    public var isAutoReadyLight: Bool?
    /// True when the user cancelled a finished auto-ready branch into manual review (blocks `fullCycle` auto-deploy).
    public var autoReadyManualReview: Bool?
    /// True when the run started from an `.assistantReversible` item.
    public var isAssistantReversible: Bool?
    /// `.git/config` and hooks of the user's repository before the build.
    public var gitIntegrity: String?
    /// Since when the staged build waits for its restart, and new autonomous work with it.
    public var awaitingWindowSince: Date?
    /// Stable code: why an installed build was not published.
    public var unpublishedReason: String?
    /// One short, redacted line of the command that failed last, such as a compiler error.
    public var lastFailureDetail: String?
    /// The runs that share one build, restart and publication; nil for a run on its own.
    public var trainID: String?
    /// The restart back to the previous build.
    public var revertNonce: String?
    /// The redacted end of the last test run, for the independent review; only while `AutonomyBacklogExecutionState.keepsTestLog`.
    public var lastTestLog: String?
    /// The checks passed, but no other provider judged the change.
    public var skippedReview: Bool?
    /// What the last independent review said.
    public var evaluationSummary: String?
    /// Since when no independent reviewer has been available.
    public var reviewQuotaWaitSince: Date?
    /// Restarts into this build that never began.
    public var installAttempts: Int?
    /// Times the app itself put the verified candidate on a base that had moved before the build or the restart.
    public var hostRebases: Int?
    /// Automatic repetitions of the publication, and of the closing of the item.
    public var publishRetries: Int?
    public var closeRetries: Int?
    /// Windows that ended because the restart itself did not work. Waiting for the user does not count.
    public var windowFailureAttempts: Int?
    /// Since when the branch has waited for the user to be away; it is built again only in such a moment.
    public var windowWaitSince: Date?
    /// The worker already got its one return for red files in this epoch (`AutonomyPathZonePolicy.postTurnRedAction`).
    public var redPathRetried: Bool?
    /// Returns to the worker in this epoch; counted only with a list of three zones.
    public var epochRetries: Int?
    /// Red files that the item would change or the worker changed.
    public var redProtectedFiles: [String]?
    /// Yellow files in the change, which only the user may let out.
    public var yellowProtectedFiles: [String]?
    /// The user's click on this very change; new work of the worker takes it back.
    public var userApprovedYellowDelivery: Bool?
    public var isYellowBranch: Bool { !(yellowProtectedFiles ?? []).isEmpty }
    public var awaitsYellowApproval: Bool { isYellowBranch && userApprovedYellowDelivery != true }
    /// Nil in the rows of older builds, which knew only backlog items.
    public var runSource: RunSource?
    public var source: RunSource { runSource ?? .backlog(itemKey: itemKey, contentHash: contentHash) }
    /// The code of the incident, and its kind with the code; identifiers, never free text.
    public var incidentCode: String?
    public var incidentTitle: String?
    /// The entry of the release pool that builds, installs and publishes this run; `state` then only follows it.
    public var poolEntryID: UUID?
    /// The role of the last worker chat; nil in the rows of older builds.
    public var workerRoleID: String?
    /// The user started this run with the standard role although the project uses the offline one.
    public var useStandardRoleOverride: Bool?
    public let createdAt: Date
    public var updatedAt: Date
    public init(runID: UUID = UUID(), itemKey: String, projectID: UUID, contentHash: String, epoch: Int = 0, state: AutonomyBacklogExecutionState = .queued,
                baseBranch: String, baseSHA: String, deliveryMode: AutonomyBacklogDeliveryMode = .branchOnly, createdAt: Date) {
        self.runID = runID; self.itemKey = itemKey; self.projectID = projectID; self.contentHash = contentHash; self.epoch = epoch; self.state = state
        self.baseBranch = baseBranch; self.baseSHA = baseSHA; self.workerBaseSHA = baseSHA; self.deliveryMode = deliveryMode
        isSupersededContent = false; suppressHostClose = false; cleanQuitRequested = false
        self.createdAt = createdAt; self.updatedAt = createdAt
    }
    /// The repair of an incident. Its problem stands for the content, so a problem that comes back is known again.
    public init(runID: UUID = UUID(), incident: AutonomyIncident, projectID: UUID, baseBranch: String = "", baseSHA: String = "", createdAt: Date) {
        self.init(runID: runID, itemKey: Self.incidentItemKey(incident.id), projectID: projectID, contentHash: incident.fingerprint, baseBranch: baseBranch, baseSHA: baseSHA, createdAt: createdAt)
        runSource = .incident(incidentID: incident.id, severity: incident.severity)
        incidentCode = incident.code; incidentTitle = "\(incident.kind.rawValue) (\(incident.code))"
    }

    private static let incidentKeyPrefix = "incident:"
    /// The key of an incident in `itemKey`; the key of a backlog item is a hash without a colon.
    public static func incidentItemKey(_ incidentID: UUID) -> String { incidentKeyPrefix + incidentID.uuidString.lowercased() }
    /// The part of `itemKey` that names branches and changelog fragments.
    public static func shortKey(_ itemKey: String) -> String {
        itemKey.hasPrefix(incidentKeyPrefix) ? "incident-" + itemKey.dropFirst(incidentKeyPrefix.count).prefix(8) : String(itemKey.prefix(8))
    }
}

/// The keys of `ChatDirectoryRuntime/backlog.py`, byte for byte.
public enum AutonomyBacklogKey {
    public static func lengthPrefixedSHA256(_ parts: [String]) -> String {
        var hash = SHA256()
        for part in parts {
            let bytes = Data(part.utf8)
            hash.update(data: Data("\(bytes.count):".utf8)); hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    /// Python's `" ".join(text.split()).lower()`.
    public static func normalize(_ text: String) -> String {
        let words = text.unicodeScalars.split(whereSeparator: isPythonSpace).map { String(String.UnicodeScalarView($0)) }
        return lowercased(words.joined(separator: " "))
    }
    public static func stripStatusTags(_ text: String) -> String {
        statusTag.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    }
    public static func itemKey(projectID: UUID, source: String, section: String?, title: String) -> String {
        lengthPrefixedSHA256([projectID.uuidString.lowercased(), source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                              normalize(section ?? ""), normalize(title)])
    }
    public static func contentHash(title: String, details: String?) -> String {
        lengthPrefixedSHA256([normalize(stripStatusTags(title)), normalize(stripStatusTags(details ?? ""))])
    }

    /// Written out letter by letter: a case-insensitive match would also accept other letters, such as `ſ`.
    private static let statusTag: NSRegularExpression = {
        let names = AutonomyBacklogStatus.allCases.map { $0.rawValue.map { $0.isLetter ? "[\($0)\($0.uppercased())]" : String($0) }.joined() }
        return try! NSRegularExpression(pattern: "\\[(?:" + names.joined(separator: "|") + ")\\]")
    }()
    /// `str.split()` also splits at the four ASCII separators, which Unicode does not count as white space.
    private static func isPythonSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || (0x1C...0x1F).contains(scalar.value)
    }
    /// `str.lower()` writes a sigma at the end of a word as `ς`; Swift does not.
    private static func lowercased(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.contains("Σ") else { return scalars.map(\.properties.lowercaseMapping).joined() }
        return scalars.indices.map { index in
            guard scalars[index] == "Σ" else { return scalars[index].properties.lowercaseMapping }
            let before = scalars[..<index].last { !$0.properties.isCaseIgnorable }, after = scalars[(index + 1)...].first { !$0.properties.isCaseIgnorable }
            return before?.properties.isCased == true && after?.properties.isCased != true ? "ς" : "σ"
        }.joined()
    }
}

// MARK: - Assistant

public enum AssistantMode: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case off
    /// Decisions are only recorded.
    case shadow
    case live
    public static var unknownFallback: Self { .off }
}

public enum AssistantRunState: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case queued, investigating, interrupted, validating
    case budgetWait = "budget_wait", quotaWait = "quota_wait"
    /// The side effect may have started; the intent was saved before it.
    case acting
    case waitingWorker = "waiting_worker", waitingUserPlan = "waiting_user_plan"
    /// Also the end of a shadow run: `AssistantRunRecord.mode` tells them apart.
    case completed
    case escalated, cancelled, expired, dismissed, approved
    case clearedByKillSwitch = "cleared_by_kill_switch", uncertainStop = "uncertain_stop", digestMismatch = "digest_mismatch"
    case unknown
    public static var unknownFallback: Self { .unknown }
    public var isClosed: Bool {
        switch self {
        case .completed, .escalated, .cancelled, .clearedByKillSwitch, .uncertainStop, .expired, .digestMismatch, .dismissed, .approved: true
        case .queued, .investigating, .interrupted, .validating, .budgetWait, .quotaWait, .acting, .waitingWorker, .waitingUserPlan, .unknown: false
        }
    }
}

/// One episode that the assistant works on.
public struct AssistantRunRecord: Identifiable, Hashable, Sendable {
    public let id: UUID
    /// Stable identity of the matter, never free text. An episode has one open run.
    public let episodeKey: String
    public let projectID: UUID
    public let mode: AssistantMode
    /// Stable identifier of the event, never free text.
    public let trigger: String
    public var state: AssistantRunState
    /// Saved before the side effect starts, so a restart knows what may have happened.
    public var intentPhase: String?
    public var intentJSON: String?
    /// Investigations that a restart of the app cut off.
    public var interruptedAttempts: Int
    public var auditChatID: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), episodeKey: String, projectID: UUID, mode: AssistantMode, trigger: String, state: AssistantRunState = .queued,
                intentPhase: String? = nil, intentJSON: String? = nil, interruptedAttempts: Int = 0, auditChatID: String? = nil,
                createdAt: Date = Date(), updatedAt: Date? = nil) {
        self.id = id; self.episodeKey = episodeKey; self.projectID = projectID; self.mode = mode; self.trigger = trigger; self.state = state
        self.intentPhase = intentPhase; self.intentJSON = intentJSON; self.interruptedAttempts = interruptedAttempts; self.auditChatID = auditChatID
        self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt
    }
}

/// What the assistant decided, and what the user and the outcome said about it.
public struct AssistantDecisionRecord: Identifiable, Hashable, Sendable {
    public static let titleLimit = 200, textLimit = 2_000

    public let id: UUID
    public let runID: UUID?
    public let episodeKey: String
    public let projectID: UUID
    public let mode: AssistantMode
    /// Stable identifier of the action, never free text.
    public let action: String
    public let title: String
    public let rationale: String?
    public let itemKey: String?
    public let chatID: String?
    public let userFeedback: String?
    public let overrideReason: String?
    public let feedbackAt: Date?
    public let outcomeStatus: String?
    /// `AssistantRedoState`.
    public let redoState: String?
    /// The request that started the redo (`AssistantRedoPolicy.idempotencyKey`), so the same one starts nothing twice.
    public let redoIdempotencyKey: String?
    /// The entry of the release pool that takes a published change back.
    public let redoRunID: UUID?
    public let redoStartedAt: Date?
    /// The published commit that the redo takes back; nil when nothing was published.
    public let redoTargetSHA: String?
    public let dismissedAt: Date?
    public let createdAt: Date
    public let updatedAt: Date

    /// Redacts the texts.
    public init(id: UUID = UUID(), runID: UUID? = nil, episodeKey: String, projectID: UUID, mode: AssistantMode, action: String, title: String,
                rationale: String? = nil, itemKey: String? = nil, chatID: String? = nil, userFeedback: String? = nil, overrideReason: String? = nil,
                feedbackAt: Date? = nil, outcomeStatus: String? = nil, redoState: String? = nil, dismissedAt: Date? = nil,
                createdAt: Date = Date(), updatedAt: Date? = nil, redoIdempotencyKey: String? = nil, redoRunID: UUID? = nil, redoStartedAt: Date? = nil,
                redoTargetSHA: String? = nil) {
        self.id = id; self.runID = runID; self.episodeKey = episodeKey; self.projectID = projectID; self.mode = mode; self.action = action
        self.title = AutonomySignal.sanitized(title, limit: Self.titleLimit) ?? ""; self.rationale = AutonomySignal.sanitized(rationale, limit: Self.textLimit)
        self.itemKey = itemKey; self.chatID = chatID; self.userFeedback = AutonomySignal.sanitized(userFeedback, limit: Self.textLimit)
        self.overrideReason = AutonomySignal.sanitized(overrideReason, limit: Self.textLimit); self.feedbackAt = feedbackAt
        self.outcomeStatus = outcomeStatus; self.redoState = redoState; self.dismissedAt = dismissedAt
        self.redoIdempotencyKey = redoIdempotencyKey; self.redoRunID = redoRunID; self.redoStartedAt = redoStartedAt; self.redoTargetSHA = redoTargetSHA
        self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt
    }
}

public enum AssistantBriefingItemKind: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case shipped, fixedBackground = "fixed_background", unknown
    public static var unknownFallback: Self { .unknown }
}

/// Finished work that the briefing tells the user about.
public struct AssistantBriefingItemRecord: Identifiable, Hashable, Sendable {
    public static let titleLimit = 200, detailLimit = 2_000

    public let id: UUID
    public let kind: AssistantBriefingItemKind
    /// Stable identity of the matter, never free text. An episode has one item of each kind.
    public let episodeKey: String
    public let projectID: UUID
    public let title: String
    public let detail: String?
    public let chatID: String?
    public let dismissedAt: Date?
    public let createdAt: Date
    public let updatedAt: Date

    /// Redacts the texts.
    public init(id: UUID = UUID(), kind: AssistantBriefingItemKind, episodeKey: String, projectID: UUID, title: String, detail: String? = nil,
                chatID: String? = nil, dismissedAt: Date? = nil, createdAt: Date = Date(), updatedAt: Date? = nil) {
        self.id = id; self.kind = kind; self.episodeKey = episodeKey; self.projectID = projectID
        self.title = AutonomySignal.sanitized(title, limit: Self.titleLimit) ?? ""; self.detail = AutonomySignal.sanitized(detail, limit: Self.detailLimit)
        self.chatID = chatID; self.dismissedAt = dismissedAt; self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt
    }
}
