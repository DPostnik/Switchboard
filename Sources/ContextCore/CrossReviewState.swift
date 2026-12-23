import Foundation
import AgentContract

/// Overall lifecycle state of a chat's `/cross-review` run, persisted on `Chat` so progress survives
/// turn interruptions and app restarts.
public enum CrossReviewStatus: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
    case running
    case paused
    case completed
    case failed

    public static var unknownFallback: Self { .paused }
}

/// The three user-visible stages inside each cross-review round.
public enum CrossReviewStageKind: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
    /// Stage 1: author drafts (round 1) or revises (round 2+) the plan.
    case draft
    /// Stage 2: isolated reviewer evaluates the submitted plan.
    case review
    /// Stage 3: author triages reviewer findings and updates the plan / prepares next step.
    case feedback

    /// Only a label (a round knows its stages by property); this one does not claim that a review took place.
    public static var unknownFallback: Self { .draft }
}

/// Status of an individual stage within a cross-review round.
public enum CrossReviewStageStatus: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
    case pending
    case inProgress = "in_progress"
    case completed
    case interrupted
    case failed

    public static var unknownFallback: Self { .interrupted }
}

/// One stage inside a cross-review round, with timing, concise summary, and optional reviewer metadata.
public struct CrossReviewStage: Codable, Hashable, Sendable {
    public var kind: CrossReviewStageKind
    public var status: CrossReviewStageStatus
    public var startedAt: Date?
    public var finishedAt: Date?
    public var summary: String?
    public var error: String?
    public var model: String?
    public var effort: String?

    public init(kind: CrossReviewStageKind, status: CrossReviewStageStatus = .pending,
                startedAt: Date? = nil, finishedAt: Date? = nil, summary: String? = nil,
                error: String? = nil, model: String? = nil, effort: String? = nil) {
        self.kind = kind
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.summary = summary
        self.error = error
        self.model = model
        self.effort = effort
    }

    public func elapsedSeconds(now: Date = Date()) -> Int? {
        guard let startedAt else { return nil }
        let end = finishedAt ?? (status == .inProgress ? now : startedAt)
        return max(0, Int(end.timeIntervalSince(startedAt)))
    }
}

/// One review round (1...totalRounds) containing its three ordered stages and durable artifact names.
public struct CrossReviewRound: Codable, Hashable, Identifiable, Sendable {
    public var id: Int { number }
    public var number: Int
    public var reviewerModel: String?
    public var reviewerEffort: String?
    public var draft: CrossReviewStage
    public var review: CrossReviewStage
    public var feedback: CrossReviewStage
    /// File name inside the durable cross-review artifact directory (e.g. `1.request`).
    public var requestArtifact: String?
    /// File name inside the durable cross-review artifact directory (e.g. `1.result`).
    public var resultArtifact: String?

    public init(number: Int, reviewerModel: String? = nil, reviewerEffort: String? = nil,
                draft: CrossReviewStage = CrossReviewStage(kind: .draft),
                review: CrossReviewStage = CrossReviewStage(kind: .review),
                feedback: CrossReviewStage = CrossReviewStage(kind: .feedback),
                requestArtifact: String? = nil, resultArtifact: String? = nil) {
        self.number = number
        self.reviewerModel = reviewerModel
        self.reviewerEffort = reviewerEffort
        self.draft = draft
        self.review = review
        self.feedback = feedback
        self.requestArtifact = requestArtifact
        self.resultArtifact = resultArtifact
    }

    public var stages: [CrossReviewStage] { [draft, review, feedback] }
}

/// Durable, per-chat cross-review progress state. Stored on `Chat.crossReview` in `SavedState`
/// and synced to Switchboard Web via `RemoteChat.crossReview`.
public struct CrossReviewState: Codable, Hashable, Identifiable, Sendable {
    public static let maxTaskChars = 400
    public static let maxSummaryChars = 420
    public static let maxErrorChars = 280

    public var id: String
    public var task: String
    public var totalRounds: Int
    public var currentRound: Int
    public var status: CrossReviewStatus
    public var authorModel: String?
    public var authorEffort: String?
    public var defaultReviewerModel: String
    public var defaultReviewerEffort: String
    public var reviewerModelLocked: Bool
    public var reviewerEffortLocked: Bool
    public var startedAt: Date
    public var updatedAt: Date
    public var finishedAt: Date?
    public var pauseReason: String?
    public var finalSummary: String?
    public var rounds: [CrossReviewRound]
    /// Monotonic attempt counter incremented on `--resume` so wake IDs never collide across resumed runs.
    public var wakeAttempt: Int
    /// Round numbers for which Switchboard has already committed an automatic wakeup in the current attempt (Invariant 13).
    public var deliveredWakeRounds: [Int]

    public init(id: String = UUID().uuidString, task: String, totalRounds: Int, currentRound: Int = 1,
                status: CrossReviewStatus = .running, authorModel: String? = nil, authorEffort: String? = nil,
                defaultReviewerModel: String, defaultReviewerEffort: String,
                reviewerModelLocked: Bool = false, reviewerEffortLocked: Bool = false,
                startedAt: Date = Date(), updatedAt: Date = Date(), finishedAt: Date? = nil,
                pauseReason: String? = nil, finalSummary: String? = nil, rounds: [CrossReviewRound],
                wakeAttempt: Int = 0, deliveredWakeRounds: [Int] = []) {
        self.id = id
        self.task = CrossReviewSummary.clip(task, limit: Self.maxTaskChars)
        self.totalRounds = max(1, min(3, totalRounds))
        self.currentRound = max(1, min(self.totalRounds, currentRound))
        self.status = status
        self.authorModel = authorModel
        self.authorEffort = authorEffort
        self.defaultReviewerModel = defaultReviewerModel
        self.defaultReviewerEffort = defaultReviewerEffort
        self.reviewerModelLocked = reviewerModelLocked
        self.reviewerEffortLocked = reviewerEffortLocked
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.finishedAt = finishedAt
        self.pauseReason = pauseReason.map { CrossReviewSummary.clip($0, limit: Self.maxErrorChars) }
        self.finalSummary = finalSummary.map { CrossReviewSummary.clip($0, limit: Self.maxSummaryChars) }
        self.rounds = rounds
        self.wakeAttempt = max(0, wakeAttempt)
        self.deliveredWakeRounds = deliveredWakeRounds
    }

    private enum CodingKeys: String, CodingKey {
        case id, task, totalRounds, currentRound, status, authorModel, authorEffort
        case defaultReviewerModel, defaultReviewerEffort, reviewerModelLocked, reviewerEffortLocked
        case startedAt, updatedAt, finishedAt, pauseReason, finalSummary, rounds
        case wakeAttempt, deliveredWakeRounds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        task = try container.decode(String.self, forKey: .task)
        totalRounds = try container.decode(Int.self, forKey: .totalRounds)
        currentRound = try container.decode(Int.self, forKey: .currentRound)
        status = try container.decode(CrossReviewStatus.self, forKey: .status)
        authorModel = try container.decodeIfPresent(String.self, forKey: .authorModel)
        authorEffort = try container.decodeIfPresent(String.self, forKey: .authorEffort)
        defaultReviewerModel = try container.decode(String.self, forKey: .defaultReviewerModel)
        defaultReviewerEffort = try container.decode(String.self, forKey: .defaultReviewerEffort)
        reviewerModelLocked = try container.decode(Bool.self, forKey: .reviewerModelLocked)
        reviewerEffortLocked = try container.decode(Bool.self, forKey: .reviewerEffortLocked)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        finishedAt = try container.decodeIfPresent(Date.self, forKey: .finishedAt)
        pauseReason = try container.decodeIfPresent(String.self, forKey: .pauseReason)
        finalSummary = try container.decodeIfPresent(String.self, forKey: .finalSummary)
        rounds = try container.decode([CrossReviewRound].self, forKey: .rounds)
        wakeAttempt = try container.decodeIfPresent(Int.self, forKey: .wakeAttempt) ?? 0
        deliveredWakeRounds = try container.decodeIfPresent([Int].self, forKey: .deliveredWakeRounds) ?? []
    }

    public static func start(task: String, totalRounds: Int, authorModel: String?, authorEffort: String?,
                             reviewerModel: String, reviewerEffort: String,
                             reviewerModelLocked: Bool, reviewerEffortLocked: Bool,
                             now: Date = Date()) -> CrossReviewState {
        let count = max(1, min(3, totalRounds))
        var rounds: [CrossReviewRound] = []
        for number in 1...count {
            let draft = CrossReviewStage(kind: .draft,
                                         status: number == 1 ? .inProgress : .pending,
                                         startedAt: number == 1 ? now : nil,
                                         model: authorModel, effort: authorEffort)
            let review = CrossReviewStage(kind: .review, status: .pending,
                                          model: reviewerModel, effort: reviewerEffort)
            let feedback = CrossReviewStage(kind: .feedback, status: .pending,
                                            model: authorModel, effort: authorEffort)
            rounds.append(CrossReviewRound(number: number, reviewerModel: reviewerModel, reviewerEffort: reviewerEffort,
                                           draft: draft, review: review, feedback: feedback))
        }
        return CrossReviewState(task: task, totalRounds: count, currentRound: 1, status: .running,
                                authorModel: authorModel, authorEffort: authorEffort,
                                defaultReviewerModel: reviewerModel, defaultReviewerEffort: reviewerEffort,
                                reviewerModelLocked: reviewerModelLocked, reviewerEffortLocked: reviewerEffortLocked,
                                startedAt: now, updatedAt: now, rounds: rounds)
    }

    public var isResumable: Bool {
        status == .paused || status == .failed
    }

    public var completedReviewRounds: Int {
        rounds.filter { $0.review.status == .completed }.count
    }

    /// First round number whose isolated review has not completed yet, or `nil` when all reviews finished.
    public var nextIncompleteReviewRound: Int? {
        rounds.first(where: { $0.review.status != .completed })?.number
    }

    public static let wakeLocalIDPrefix = "cross-review-wake:"

    public func wakeLocalIDPrefixForReview() -> String {
        "\(Self.wakeLocalIDPrefix)\(id):"
    }

    public func wakeLocalID(for round: Int) -> String {
        "\(Self.wakeLocalIDPrefix)\(id):a\(wakeAttempt):r\(round)"
    }

    public func hasDeliveredWake(for round: Int) -> Bool {
        deliveredWakeRounds.contains(round)
    }

    /// Commits wakeup delivery for `round` in the current attempt. Returns `false` if already delivered (Invariant 13).
    @discardableResult
    public mutating func markWakeDelivered(for round: Int, now: Date = Date()) -> Bool {
        guard !deliveredWakeRounds.contains(round) else { return false }
        deliveredWakeRounds.append(round)
        updatedAt = now
        return true
    }

    /// The currently active (or most relevant) stage for compact strip headlines.
    public var activeStage: (round: Int, stage: CrossReviewStage)? {
        for round in rounds {
            for stage in round.stages where stage.status == .inProgress {
                return (round.number, stage)
            }
        }
        for round in rounds {
            for stage in round.stages where stage.status == .interrupted || stage.status == .failed {
                return (round.number, stage)
            }
        }
        if let last = rounds.last {
            return (last.number, last.feedback)
        }
        return nil
    }

    /// Records that the author submitted `round` material to `review_plan` and the isolated reviewer is starting.
    public mutating func markDraftSubmitted(round number: Int, material: String, explicitSummary: String?,
                                            explicitFeedbackSummary: String?, reviewerModel: String,
                                            reviewerEffort: String, requestArtifact: String?,
                                            now: Date = Date()) {
        guard let index = rounds.firstIndex(where: { $0.number == number }) else { return }
        if number > 1, let prevIndex = rounds.firstIndex(where: { $0.number == number - 1 }) {
            if rounds[prevIndex].feedback.status != .completed {
                rounds[prevIndex].feedback.status = .completed
                if rounds[prevIndex].feedback.startedAt == nil {
                    rounds[prevIndex].feedback.startedAt = rounds[prevIndex].review.finishedAt ?? now
                }
                rounds[prevIndex].feedback.finishedAt = now
                rounds[prevIndex].feedback.summary = CrossReviewSummary.fromFeedback(material, explicit: explicitFeedbackSummary)
                rounds[prevIndex].feedback.error = nil
            }
        }
        let draftSummary = CrossReviewSummary.fromDraft(material, explicit: explicitSummary)
        if rounds[index].draft.startedAt == nil {
            let prevEnd = number > 1 ? rounds.first(where: { $0.number == number - 1 })?.review.finishedAt : startedAt
            rounds[index].draft.startedAt = prevEnd ?? now
        }
        rounds[index].draft.status = .completed
        rounds[index].draft.finishedAt = now
        rounds[index].draft.summary = draftSummary
        rounds[index].draft.error = nil
        rounds[index].requestArtifact = requestArtifact ?? rounds[index].requestArtifact

        rounds[index].reviewerModel = reviewerModel
        rounds[index].reviewerEffort = reviewerEffort
        rounds[index].review.status = .inProgress
        rounds[index].review.startedAt = now
        rounds[index].review.finishedAt = nil
        rounds[index].review.error = nil
        rounds[index].review.model = reviewerModel
        rounds[index].review.effort = reviewerEffort

        currentRound = number
        status = .running
        pauseReason = nil
        finishedAt = nil
        updatedAt = now
    }

    /// Records that the isolated reviewer finished `round` and the author is now triaging findings.
    public mutating func markReviewCompleted(round number: Int, reviewerModel: String, reviewerEffort: String,
                                             findings: String, resultArtifact: String?, now: Date = Date()) {
        guard let index = rounds.firstIndex(where: { $0.number == number }) else { return }
        rounds[index].reviewerModel = reviewerModel
        rounds[index].reviewerEffort = reviewerEffort
        rounds[index].review.status = .completed
        if rounds[index].review.startedAt == nil { rounds[index].review.startedAt = now }
        rounds[index].review.finishedAt = now
        rounds[index].review.model = reviewerModel
        rounds[index].review.effort = reviewerEffort
        rounds[index].review.summary = CrossReviewSummary.fromFindings(findings)
        rounds[index].review.error = nil
        rounds[index].resultArtifact = resultArtifact ?? rounds[index].resultArtifact

        rounds[index].feedback.status = .inProgress
        rounds[index].feedback.startedAt = now
        rounds[index].feedback.finishedAt = nil
        rounds[index].feedback.error = nil

        currentRound = number
        updatedAt = now
    }

    /// Records an isolated reviewer failure for `round`. Completed earlier rounds stay intact.
    public mutating func markReviewFailed(round number: Int, error: String, now: Date = Date()) {
        guard let index = rounds.firstIndex(where: { $0.number == number }) else { return }
        let clipped = CrossReviewSummary.clip(error, limit: Self.maxErrorChars)
        rounds[index].review.status = .failed
        if rounds[index].review.startedAt == nil { rounds[index].review.startedAt = now }
        rounds[index].review.finishedAt = now
        rounds[index].review.error = clipped
        status = .failed
        pauseReason = clipped
        updatedAt = now
    }

    /// Updates state when the author turn ends (clean completion, user interruption, or turn error).
    public mutating func markTurnEnded(outcome: AgentExecutionOutcome, hasError: Bool,
                                       finalMessage: String?, now: Date = Date()) {
        guard status == .running else { return }
        let allReviewsDone = rounds.allSatisfy { $0.review.status == .completed }
        if outcome == .completed, !hasError, allReviewsDone {
            if let lastIndex = rounds.indices.last {
                if rounds[lastIndex].feedback.startedAt == nil {
                    rounds[lastIndex].feedback.startedAt = rounds[lastIndex].review.finishedAt ?? now
                }
                rounds[lastIndex].feedback.status = .completed
                rounds[lastIndex].feedback.finishedAt = now
                if let text = finalMessage, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let summary = CrossReviewSummary.fromFeedback(text, explicit: nil)
                    rounds[lastIndex].feedback.summary = summary
                    finalSummary = summary
                }
            }
            status = .completed
            pauseReason = nil
            finishedAt = now
            updatedAt = now
            return
        }

        interruptActiveStages(now: now)
        if outcome == .cancelled {
            status = .paused
            pauseReason = L10n.text("Ход остановлен пользователем. Прогресс и артефакты сохранены.",
                                    "Turn stopped by user. Progress and artifacts are preserved.")
        } else if outcome == .completed && !hasError {
            status = .paused
            pauseReason = L10n.text("Ход завершился до окончания всех раундов. Можно продолжить с сохранённого этапа.",
                                    "Turn ended before all rounds finished. You can resume from the saved stage.")
        } else {
            status = .paused
            pauseReason = L10n.text("Ход прервался. Прогресс и артефакты сохранены.",
                                    "Turn interrupted. Progress and artifacts are preserved.")
        }
        updatedAt = now
    }

    /// Marks an active review as interrupted by user stop before turn completion arrives.
    public mutating func markInterrupted(reason: String, now: Date = Date()) {
        guard status == .running else { return }
        interruptActiveStages(now: now)
        status = .paused
        pauseReason = CrossReviewSummary.clip(reason, limit: Self.maxErrorChars)
        updatedAt = now
    }

    /// Normalizes a review that was `.running` when the app quit or restarted.
    public mutating func markInterruptedForRestart(now: Date = Date()) {
        guard status == .running else { return }
        interruptActiveStages(now: now)
        status = .paused
        pauseReason = L10n.text("Приложение было перезапущено. Прогресс и артефакты сохранены.",
                                "App restarted. Progress and artifacts are preserved.")
        updatedAt = now
    }

    /// Transitions a paused or failed review back to `.running` at the earliest incomplete stage.
    public mutating func prepareResume(now: Date = Date()) {
        status = .running
        pauseReason = nil
        finishedAt = nil
        wakeAttempt += 1
        deliveredWakeRounds = []
        updatedAt = now
        if let roundIndex = rounds.firstIndex(where: { $0.review.status != .completed }) {
            currentRound = rounds[roundIndex].number
            if rounds[roundIndex].draft.status == .completed {
                // Draft already saved; author will submit/confirm it to run this round's review.
                rounds[roundIndex].review.status = .pending
                rounds[roundIndex].review.error = nil
                rounds[roundIndex].review.startedAt = nil
                rounds[roundIndex].review.finishedAt = nil
            } else {
                rounds[roundIndex].draft.status = .inProgress
                rounds[roundIndex].draft.startedAt = now
                rounds[roundIndex].draft.finishedAt = nil
                rounds[roundIndex].draft.error = nil
                rounds[roundIndex].review.status = .pending
                rounds[roundIndex].review.error = nil
            }
            return
        }
        if let lastIndex = rounds.indices.last {
            currentRound = rounds[lastIndex].number
            rounds[lastIndex].feedback.status = .inProgress
            rounds[lastIndex].feedback.startedAt = now
            rounds[lastIndex].feedback.finishedAt = nil
            rounds[lastIndex].feedback.error = nil
        }
    }

    private mutating func interruptActiveStages(now: Date) {
        for i in rounds.indices {
            if rounds[i].draft.status == .inProgress {
                rounds[i].draft.status = .interrupted
                rounds[i].draft.finishedAt = now
            }
            if rounds[i].review.status == .inProgress {
                rounds[i].review.status = .interrupted
                rounds[i].review.finishedAt = now
            }
            if rounds[i].feedback.status == .inProgress {
                rounds[i].feedback.status = .interrupted
                rounds[i].feedback.finishedAt = now
            }
        }
    }
}

/// Deterministic, bounded summary extraction for cross-review stages so the tracker always shows
/// readable summaries even when an author omits optional summary parameters.
public enum CrossReviewSummary {
    public static func fromDraft(_ material: String, explicit: String?) -> String {
        if let explicit = cleanedExplicit(explicit) { return explicit }
        return extractDigest(from: material, limit: 360)
    }

    public static func fromFindings(_ findings: String) -> String {
        extractDigest(from: findings, limit: 420)
    }

    public static func fromFeedback(_ text: String, explicit: String?) -> String {
        if let explicit = cleanedExplicit(explicit) { return explicit }
        return extractDigest(from: text, limit: 360)
    }

    public static func clip(_ text: String, limit: Int) -> String {
        let stripped = String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        }))
        let collapsed = stripped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(max(1, limit - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func cleanedExplicit(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = clip(value, limit: CrossReviewState.maxSummaryChars)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Extracts up to 3 concise highlights (preferring list items / headings / lead sentences) from Markdown text.
    static func extractDigest(from raw: String, limit: Int) -> String {
        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") && !$0.allSatisfy({ $0 == "-" || $0 == "=" || $0 == "*" }) }

        var bullets: [String] = []
        for line in lines {
            if let item = stripBulletPrefix(line), item.count >= 12 {
                bullets.append(stripMarkdownInline(item))
                if bullets.count == 3 { break }
            }
        }
        if !bullets.isEmpty {
            return clip(bullets.joined(separator: " · "), limit: limit)
        }

        var paragraphs: [String] = []
        for line in lines {
            let cleaned = stripMarkdownInline(stripHeadingPrefix(line))
            guard !cleaned.isEmpty else { continue }
            paragraphs.append(cleaned)
            if paragraphs.joined(separator: " ").count >= limit { break }
        }
        return clip(paragraphs.joined(separator: " "), limit: limit)
    }

    private static func stripBulletPrefix(_ line: String) -> String? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
            return String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        if let dot = line.firstIndex(of: "."), dot > line.startIndex {
            let prefix = line[..<dot]
            if prefix.allSatisfy(\.isNumber), prefix.count <= 2 {
                let rest = line[line.index(after: dot)...].drop(while: \.isWhitespace)
                if !rest.isEmpty { return String(rest) }
            }
        }
        return nil
    }

    private static func stripHeadingPrefix(_ line: String) -> String {
        var rest = line[...]
        while rest.first == "#" { rest = rest.dropFirst() }
        return String(rest.drop(while: \.isWhitespace))
    }

    private static func stripMarkdownInline(_ text: String) -> String {
        text
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
    }
}
