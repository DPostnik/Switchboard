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
