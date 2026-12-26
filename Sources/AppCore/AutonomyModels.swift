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
    case capabilityDenialLoop, verificationFailed, diagnosticError, diagnosticWarningBurst, unknown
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

    static func sanitized(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        // Redacted before the cut, so no secret is split into a part that no longer looks like one.
        return String(CodingWorkerRedaction.redact(String(text.prefix(detailLimit * 16))).prefix(detailLimit))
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
    public init(incidentID: UUID, fingerprint: String, baseSHA: String) {
        self.incidentID = incidentID; self.fingerprint = fingerprint; self.workerBaseSHA = baseSHA; self.baseSHA = baseSHA
    }

    /// The incident counts against this deployment: it is serious and new, or it is the very problem the fix should have removed.
    public func isBlamed(for incident: AutonomyIncident) -> Bool {
        guard let healthyAt, failureAttributed != true, incident.severity == .p0 || incident.severity == .p1 || incident.id == incidentID else { return false }
        let seen = incident.id == incidentID ? incident.lastSeen : incident.firstSeen
        return seen > healthyAt && seen <= healthyAt.addingTimeInterval(Self.attribution)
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
    case userUI, userCoordinatorTurn, groomerReady, fileTag
    public static var unknownFallback: Self { .fileTag }
    public var isUserConfirmed: Bool { self == .userUI || self == .userCoordinatorTurn }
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
    public init(summary: String, predictedFiles: [String] = [], touchedModules: [String] = [], decisionQuestions: [AutonomyDecisionQuestion] = [],
                keychainHints: [AutonomyKeychainHint] = [], requiresDevEnvFiles: Bool = false, touchesProtectedPaths: Bool = false, effort: String? = nil) {
        self.summary = summary; self.predictedFiles = predictedFiles; self.touchedModules = touchedModules
        self.decisionQuestions = decisionQuestions; self.keychainHints = keychainHints
        self.requiresDevEnvFiles = requiresDevEnvFiles; self.touchesProtectedPaths = touchesProtectedPaths; self.effort = effort
    }
}

public struct AutonomyBacklogUserDecision: Codable, Hashable, Sendable {
    public var status: AutonomyBacklogStatus
    public var note: String?
    public var decidedAt: Date
    public var provenance: AutonomyBacklogProvenance
    public init(status: AutonomyBacklogStatus, note: String? = nil, decidedAt: Date, provenance: AutonomyBacklogProvenance) {
        self.status = status; self.note = note; self.decidedAt = decidedAt; self.provenance = provenance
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
    public init(itemKey: String, projectID: UUID, source: String, section: String?, title: String, contentHash: String,
                backlogStatus: AutonomyBacklogStatus, statusProvenance: AutonomyBacklogProvenance, phase: AutonomyBacklogPhase = .pending,
                attemptCount: Int = 0, spec: AutonomyTaskSpec? = nil, userDecision: AutonomyBacklogUserDecision? = nil, groomedAt: Date? = nil, updatedAt: Date) {
        self.itemKey = itemKey; self.projectID = projectID; self.source = source; self.section = section; self.title = title
        self.contentHash = contentHash; self.backlogStatus = backlogStatus; self.statusProvenance = statusProvenance; self.phase = phase
        self.attemptCount = attemptCount; self.spec = spec; self.userDecision = userDecision; self.groomedAt = groomedAt; self.updatedAt = updatedAt
    }

    /// The status that counts. Everyone who can edit the file can write `[ready]`, so that tag needs a decision of the user about
    /// this very content; `[deferred]` and `[waiting_external]` only stop work and win at once. Nil: closed, or without a status.
    public static func effectiveStatus(fileTag: AutonomyBacklogStatus?, fileChecked: Bool, currentContentHash: String?,
                                       ledgerItem: AutonomyBacklogWorkItem?) -> AutonomyBacklogStatus? {
        guard !fileChecked else { return nil }
        // What the ledger knows about older content no longer counts.
        let known = ledgerItem.flatMap { currentContentHash == nil || $0.contentHash == currentContentHash ? $0 : nil }
        let confirmed = known.flatMap { $0.statusProvenance.isUserConfirmed ? $0.backlogStatus : nil }
        switch fileTag {
        case .deferred, .waitingExternal: return fileTag
        case .ready: return confirmed == .ready ? .ready : .needsDecision
        // The hub file still has the old tag until the inbox note is applied.
        case .needsDecision: return confirmed ?? .needsDecision
        case .raw:
            guard let known else { return .raw }
            return known.backlogStatus == .ready && confirmed == nil ? .needsDecision : known.backlogStatus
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
