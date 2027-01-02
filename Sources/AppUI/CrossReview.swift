import Foundation
import AgentContract
import AppCore

/// One explicitly requested review loop. The app-owned chat MCP server exchanges bounded data
/// through the ephemeral per-turn folder `directory` (deleted on stop to enforce strict per-turn
/// revocation). Durable round artifacts are mirrored to `artifactsDirectory` so progress and
/// drafts/findings survive turn interruptions and app restarts.
@MainActor final class CrossReview {
    struct RoundRequest: Equatable, Sendable {
        let round: Int
        let input: String
        let rawMaterial: String
        let summary: String?
        let feedbackSummary: String?
        let reviewer: String?
        let effort: String?
    }

    struct RoundResponse: Equatable, Sendable {
        let findings: String
        let reviewer: String
        let effort: String
    }

    enum RoundOutcome: Equatable, Sendable {
        case completed(RoundResponse)
        case failed(String)
    }

    let reviewID: String
    let chatID: String?
    let directory: URL
    let artifactsDirectory: URL?
    let invocation: PlanReview.Invocation
    let startRound: Int
    let prompt: String
    let authorModel: String?
    let authorEffort: String?
    let reviewer: PlanReviewer
    let reviewerModelLocked: Bool
    let reviewerEffortLocked: Bool
    private(set) var activeReviewer: PlanReviewer
    private(set) var activeRound: Int?
    private var claimedWakeRounds: Set<Int> = []
    var targetContexts: [AgentConnectionID: AgentContext] = [:]
    private var worker: Task<Void, Never>?

    var arguments: [String] {
        ["--plan-review", directory.path, "--plan-review-rounds", String(invocation.rounds)]
    }

    static func defaultArtifactsRoot() -> URL {
        Locations.root.appendingPathComponent("cross-reviews", isDirectory: true)
    }

    static func artifactsFolder(chatID: String, reviewID: String, root: URL = defaultArtifactsRoot()) -> URL {
        root.appendingPathComponent(chatID, isDirectory: true).appendingPathComponent(reviewID, isDirectory: true)
    }

    static func removeArtifacts(chatID: String, reviewID: String? = nil, root: URL = defaultArtifactsRoot()) {
        let target = reviewID.map { artifactsFolder(chatID: chatID, reviewID: $0, root: root) }
            ?? root.appendingPathComponent(chatID, isDirectory: true)
        try? FileManager.default.removeItem(at: target)
    }

    init(_ invocation: PlanReview.Invocation, reviewer: PlanReviewer, resources: URL,
         authorModel: String? = nil, authorEffort: String? = nil,
         reviewerModelLocked: Bool = false, reviewerEffortLocked: Bool = false,
         reviewID: String = UUID().uuidString, chatID: String? = nil,
         resuming: CrossReviewState? = nil, artifactsRoot: URL? = nil) throws {
        self.reviewID = resuming?.id ?? reviewID
        self.chatID = chatID
        self.authorModel = authorModel ?? resuming?.authorModel
        self.authorEffort = authorEffort ?? resuming?.authorEffort
        self.reviewer = reviewer
        self.activeReviewer = reviewer
        self.reviewerModelLocked = reviewerModelLocked
        self.reviewerEffortLocked = reviewerEffortLocked
        self.invocation = invocation
        self.startRound = resuming.map { $0.nextIncompleteReviewRound ?? ($0.totalRounds + 1) } ?? 1

        let durableDir: URL?
        if let chatID {
            let folder = Self.artifactsFolder(chatID: chatID, reviewID: self.reviewID, root: artifactsRoot ?? Self.defaultArtifactsRoot())
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            durableDir = folder
        } else {
            durableDir = nil
        }
        self.artifactsDirectory = durableDir

        let skill = resources.appendingPathComponent("Skills/cross-review")
        let instructions = try String(contentsOf: skill.appendingPathComponent("SKILL.md"), encoding: .utf8)
        let planning = try String(contentsOf: skill.appendingPathComponent("references/write-plan.md"), encoding: .utf8)
        let language = L10n.language
        let effectiveTask = resuming?.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? resuming!.task
            : invocation.task
        let task = effectiveTask.isEmpty
            ? L10n.text("Используй текущую задачу из чата.", "Use the current task from this chat.", language: language)
            : effectiveTask
        let reviewerNote: String
        if reviewerModelLocked && reviewerEffortLocked {
            reviewerNote = L10n.text("Ревьюер зафиксирован командой: \(reviewer.model) (\(reviewer.effort)).",
                                     "Reviewer fixed by command: \(reviewer.model) (\(reviewer.effort)).", language: language)
        } else if reviewerModelLocked {
            reviewerNote = L10n.text("Модель ревьюера зафиксирована командой: \(reviewer.model) (по умолчанию effort \(reviewer.effort)).",
                                     "Reviewer model fixed by command: \(reviewer.model) (default effort \(reviewer.effort)).", language: language)
        } else if reviewerEffortLocked {
            reviewerNote = L10n.text("Ревьюер по умолчанию: \(reviewer.model); effort зафиксирован командой: \(reviewer.effort).",
                                     "Default reviewer: \(reviewer.model); effort fixed by command: \(reviewer.effort).", language: language)
        } else {
            reviewerNote = L10n.text("Ревьюер по умолчанию: \(reviewer.model) (\(reviewer.effort)). Если пользователь явно указал в этом чате другого ревьюера или effort, передай reviewer и/или effort в review_plan при отправке материала.",
                                     "Default reviewer: \(reviewer.model) (\(reviewer.effort)). If the user explicitly requested another reviewer or effort in this chat, pass reviewer and/or effort in review_plan when submitting material.", language: language)
        }
        let workflow = instructions.components(separatedBy: "\n---\n").last ?? instructions
        let resumeBlock = resuming.map { Self.resumePromptBlock(state: $0, artifacts: durableDir, language: language) } ?? ""
        prompt = workflow + "\n\n" + planning + "\n\n"
            + L10n.text("Раундов ревью: \(invocation.rounds). ", "Review rounds: \(invocation.rounds). ", language: language)
            + reviewerNote + "\n"
            + L10n.text("Задача:\n", "Task:\n", language: language)
            + task
            + (resumeBlock.isEmpty ? "" : "\n\n" + resumeBlock)

        let reviewRoot = artifactsRoot ?? Locations.root
        if artifactsRoot != nil {
            try FileManager.default.createDirectory(at: reviewRoot, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        directory = reviewRoot.appendingPathComponent("plan-review-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        if let resuming, let durableDir {
            Self.seedCompletedRounds(from: durableDir, into: directory, state: resuming)
        }
    }

    func resolveRoundReviewer(overrideModel: String?, overrideEffort: String?, author: AgentConnectionID,
                              models: (AgentConnectionID) -> [AgentModelInfo]) throws -> PlanReviewer {
        if overrideModel == nil && overrideEffort == nil { return activeReviewer }
        guard let spec = PlanReview.ModelSpec.combine(model: overrideModel, effort: overrideEffort) else {
            throw ClientFailure(L10n.text("Недопустимые параметры ревьюера в review_plan.",
                                          "Invalid reviewer arguments in review_plan."))
        }
        let candidate = try AgentIntegrationFactory.planReview.resolveReviewer(for: author, spec: spec, base: activeReviewer, models: models)
        if reviewerModelLocked, candidate.connection != reviewer.connection || candidate.model != reviewer.model {
            throw ClientFailure(L10n.text("Модель ревьюера зафиксирована командой (\(reviewer.model)). Не переопределяй её в review_plan.",
                                          "Reviewer model was fixed by command (\(reviewer.model)). Do not override it in review_plan."))
        }
        if reviewerEffortLocked, candidate.effort != reviewer.effort {
            throw ClientFailure(L10n.text("Уровень усилий ревьюера зафиксирован командой (\(reviewer.effort)). Не переопределяй его в review_plan.",
                                          "Reviewer effort was fixed by command (\(reviewer.effort)). Do not override it in review_plan."))
        }
        activeReviewer = candidate
        return candidate
    }

    /// An unlocked review goes on with another reviewer; later rounds keep it.
    func fallBack(to reviewer: PlanReviewer) {
        guard !reviewerModelLocked else { return }
        activeReviewer = reviewer
    }

    func claimWakeDelivery(for round: Int) -> Bool {
        claimedWakeRounds.insert(round).inserted
    }

    func hasPendingSubmittedRound(nextRound: Int) -> Bool {
        if activeRound != nil { return true }
        guard nextRound >= 1, nextRound <= invocation.rounds else { return false }
        let fm = FileManager.default
        let req = directory.appendingPathComponent("\(nextRound).request").path
        let res = directory.appendingPathComponent("\(nextRound).result").path
        return fm.fileExists(atPath: req) && !fm.fileExists(atPath: res)
    }

    func start(review: @escaping @MainActor (RoundRequest) async throws -> RoundResponse,
               onRoundFinished: (@MainActor (Int, RoundOutcome) -> Void)? = nil) {
        guard startRound <= invocation.rounds else { return }
        worker = Task { [weak self, directory, artifactsDirectory, invocation, startRound] in
            for round in startRound...invocation.rounds {
                do {
                    let request = directory.appendingPathComponent("\(round).request")
                    while !FileManager.default.fileExists(atPath: request.path) {
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    try Task.checkCancellation()
                    self?.activeRound = round
                    let handle = try FileHandle(forReadingFrom: request)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: AgentGenerationRequest.maximumInputBytes + 1) ?? Data()
                    // Validate shape in the app as well as in the MCP server.
                    let allowedKeys: Set<String> = ["material", "summary", "feedback_summary", "reviewer", "effort"]
                    guard data.count <= AgentGenerationRequest.maximumInputBytes,
                          let payload = try? JSONDecoder().decode([String: String].self, from: data),
                          Set(payload.keys).isSubset(of: allowedKeys),
                          let material = payload["material"],
                          !material.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ClientFailure(L10n.text("Недопустимый материал для ревью.", "Invalid review material."))
                    }
                    let summaryArg = try Self.validatedOption(payload["summary"], maxBytes: 600)
                    let feedbackSummaryArg = try Self.validatedOption(payload["feedback_summary"], maxBytes: 600)
                    let reviewerArg = try Self.validatedOption(payload["reviewer"], maxBytes: 128)
                    let effortArg = try Self.validatedOption(payload["effort"], maxBytes: 32)
                    if let artifactsDirectory {
                        try? data.write(to: artifactsDirectory.appendingPathComponent("\(round).request"), options: .atomic)
                    }
                    let cleanMaterial = String(decoding: try JSONEncoder().encode(["material": material]), as: UTF8.self)
                    let response = try await review(RoundRequest(round: round, input: cleanMaterial,
                                                                 rawMaterial: material,
                                                                 summary: summaryArg,
                                                                 feedbackSummary: feedbackSummaryArg,
                                                                 reviewer: reviewerArg, effort: effortArg))
                    try Task.checkCancellation()
                    let resultPayload: [String: String] = [
                        "status": "completed",
                        "reviewer": response.reviewer,
                        "effort": response.effort,
                        "findings": response.findings
                    ]
                    if let artifactsDirectory {
                        try? Self.write(resultPayload, round: round, directory: artifactsDirectory)
                    }
                    try Self.write(resultPayload, round: round, directory: directory)
                    self?.activeRound = nil
                    onRoundFinished?(round, .completed(response))
                } catch {
                    self?.activeRound = nil
                    guard !Task.isCancelled else { return }
                    let message = error.localizedDescription
                    do {
                        try Self.write(["status": "failed", "error": message], round: round, directory: directory)
                    } catch {
                        // A missing directory also gives a status poll a terminal result.
                        try? FileManager.default.removeItem(at: directory)
                    }
                    onRoundFinished?(round, .failed(message))
                    return
                }
            }
        }
    }

    /// Stops the active worker and revokes channel-3 `review_plan` access by deleting the ephemeral
    /// per-turn folder. Durable artifacts in `artifactsDirectory` are intentionally preserved.
    func stop() {
        activeRound = nil
        worker?.cancel()
        try? FileManager.default.removeItem(at: directory)
    }

    private static func seedCompletedRounds(from durable: URL, into ephemeral: URL, state: CrossReviewState) {
        let fm = FileManager.default
        for round in state.rounds where round.review.status == .completed {
            for suffix in ["request", "result"] {
                let name = "\(round.number).\(suffix)"
                let source = durable.appendingPathComponent(name)
                let dest = ephemeral.appendingPathComponent(name)
                if fm.fileExists(atPath: source.path), !fm.fileExists(atPath: dest.path) {
                    try? fm.copyItem(at: source, to: dest)
                }
            }
        }
    }

    private static func resumePromptBlock(state: CrossReviewState, artifacts: URL?, language: AppLanguage) -> String {
        var lines: [String] = []
        lines.append(L10n.text(
            "## Возобновление прерванного кросс-ревью",
            "## Resuming an interrupted cross-review",
            language: language
        ))
        lines.append(L10n.text(
            "Не начинай пройденные раунды заново. Ниже — сохранённое состояние и артефакты предыдущего прогона:",
            "Do not redo completed rounds. Below is the saved state and artifacts from the earlier run:",
            language: language
        ))
        for round in state.rounds {
            if round.review.status == .completed {
                let modelLabel = [round.reviewerModel, round.reviewerEffort].compactMap { $0 }.joined(separator: " ")
                lines.append(L10n.text(
                    "- Раунд \(round.number): ревью завершено (\(modelLabel)).",
                    "- Round \(round.number): review completed (\(modelLabel)).",
                    language: language
                ))
                if let findings = loadJSONField("findings", file: "\(round.number).result", in: artifacts, maxChars: 6_000) ?? round.review.summary {
                    lines.append(L10n.text("  Находки ревьюера:\n  \(findings)", "  Reviewer findings:\n  \(findings)", language: language))
                }
            }
        }
        if let nextRound = state.nextIncompleteReviewRound {
            if let round = state.rounds.first(where: { $0.number == nextRound }), round.draft.status == .completed {
                lines.append(L10n.text(
                    "Следующий шаг: раунд \(nextRound) уже имел сохранённый черновик плана, но изолированное ревью не завершилось. Отправь сохранённый (или уточнённый) материал в review_plan с round=\(nextRound) и продолжи стандартный цикл.",
                    "Next step: round \(nextRound) already had a saved plan draft, but the isolated review did not complete. Submit the saved (or updated) material to review_plan with round=\(nextRound) and continue the standard loop.",
                    language: language
                ))
                if let savedDraft = loadJSONField("material", file: "\(nextRound).request", in: artifacts, maxChars: 12_000) {
                    lines.append(L10n.text("Сохранённый материал раунда \(nextRound):\n\(savedDraft)",
                                           "Saved material for round \(nextRound):\n\(savedDraft)", language: language))
                }
            } else {
                lines.append(L10n.text(
                    "Следующий шаг: подготовь и отправь материал для раунда \(nextRound) через review_plan(round=\(nextRound), ...).",
                    "Next step: prepare and submit material for round \(nextRound) via review_plan(round=\(nextRound), ...).",
                    language: language
                ))
            }
        } else {
            lines.append(L10n.text(
                "Все раунды изолированного ревью уже завершены. Не вызывай review_plan повторно: разбери находки последнего раунда, обнови итоговый план и заверши ответ пользователю.",
                "All isolated review rounds are already complete. Do not call review_plan again: triage the final round's findings, update the final plan, and reply to the user.",
                language: language
            ))
        }
        return lines.joined(separator: "\n")
    }

    private static func loadJSONField(_ key: String, file: String, in directory: URL?, maxChars: Int) -> String? {
        guard let directory else { return nil }
        let url = directory.appendingPathComponent(file)
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data),
              let value = dict[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value.count <= maxChars { return value }
        return String(value.prefix(maxChars)) + "\n…"
    }

    private static func validatedOption(_ value: String?, maxBytes: Int) throws -> String? {
        guard let value else { return nil }
        guard !value.unicodeScalars.contains(where: { $0.value < 32 }) else {
            throw ClientFailure(L10n.text("Недопустимый параметр ревьюера.", "Invalid reviewer option."))
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else {
            throw ClientFailure(L10n.text("Недопустимый параметр ревьюера.", "Invalid reviewer option."))
        }
        return trimmed
    }

    private static func write(_ value: [String: String], round: Int, directory: URL) throws {
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent("\(round).result"), options: .atomic)
    }
}

extension WorkspaceModel {
    func updateCrossReviewState(for chatID: String, _ mutate: (inout CrossReviewState) -> Void) {
        guard let index = chatIndex(chatID),
              var current = state.chats[index].crossReview else { return }
        mutate(&current)
        guard state.chats[index].crossReview != current else { return }
        state.chats[index].crossReview = current
        persist()
    }

    func normalizeInterruptedCrossReviewsOnLaunch() {
        CrossReviewRequestInbox.removeAll(directory: crossReviewRequestDirectory)
        var changed = false
        for index in state.chats.indices where state.chats[index].crossReview?.status == .running {
            state.chats[index].crossReview?.markInterruptedForRestart()
            changed = true
        }
        if changed { persist() }
    }

    func hasQueuedCrossReviewRequest(chatID: String) -> Bool {
        queuedMessages.contains { $0.threadID == chatID && $0.id.hasPrefix(CrossReviewRequest.queueLocalIDPrefix) }
    }

    func removeQueuedCrossReviewRequests(chatID: String) {
        let filtered = queuedMessages.filter { !($0.threadID == chatID && $0.id.hasPrefix(CrossReviewRequest.queueLocalIDPrefix)) }
        guard filtered.count != queuedMessages.count else { return }
        state.queuedMessages = filtered
        persist()
    }

    func discardCrossReviewRequests(for chatID: String) {
        CrossReviewRequestInbox.removeAll(for: chatID, directory: crossReviewRequestDirectory)
        removeQueuedCrossReviewRequests(chatID: chatID)
    }

    func processCrossReviewRequestsAsync() async {
        let snapshot = state
        let directory = crossReviewRequestDirectory
        let requests = await Task.detached(priority: .utility) {
            CrossReviewRequestInbox.load(state: snapshot, directory: directory)
        }.value
        applyCrossReviewRequests(requests)
    }

    func processCrossReviewRequests(for chatID: String? = nil) {
        let requests = CrossReviewRequestInbox.load(state: state, chatID: chatID, directory: crossReviewRequestDirectory)
        applyCrossReviewRequests(requests)
    }

    private func applyCrossReviewRequests(_ requests: [CrossReviewRequest]) {
        guard !shuttingDown, !requests.isEmpty else { return }
        var handledChats: Set<String> = []
        for request in requests {
            let chatID = request.sourceChatID
            // The turn that asked may still be stopped, which discards its request; the file waits for a clean end.
            guard !isBusy(threadID: chatID) else { continue }
            // Consume every valid/duplicate request once before queueing so an uncertain delivery never replays (Invariant 13).
            guard CrossReviewRequestInbox.remove(request.id, directory: crossReviewRequestDirectory) else { continue }
            guard handledChats.insert(chatID).inserted else { continue }
            guard let chat = state.chats.first(where: { $0.id == chatID && !$0.isArchived && !$0.isScheduledRecord && !$0.isWakeupAudit && !$0.isBatchIntegrator && $0.chatSearch != true }),
                  let connection = chat.nativeSession?.connection,
                  AgentIntegrationFactory.planReview.defaultReviewer(for: connection) != nil,
                  runs[chatID]?.stopRequested != true,
                  crossReviews[chatID] == nil,
                  !hasQueuedCrossReviewRequest(chatID: chatID),
                  let commandText = request.commandText(),
                  let invocation = PlanReview.Invocation(commandText),
                  invocation.invalidOption == nil else { continue }
            let queued = queueContinuation(
                chatID,
                text: commandText,
                localID: request.queueLocalID
            )
            if queued {
                AppLog.lifecycle.notice("Agent-initiated cross-review queued for chat \(chatID, privacy: .public) (rounds: \(request.rounds), resume: \(request.wantsResume))")
                ChatEventLog.append(chat: chatID, kind: "plan-review", text: "Agent requested cross-review; queued \(commandText)")
            }
        }
    }

    func isCrossReviewActive(chatID: String) -> Bool {
        crossReviews[chatID] != nil
    }

    var hasInFlightCrossReview: Bool {
        crossReviews.contains { chatID, review in
            if review.activeRound != nil { return true }
            if let next = chat(chatID)?.crossReview?.nextIncompleteReviewRound {
                return review.hasPendingSubmittedRound(nextRound: next)
            }
            return false
        }
    }

    func hasQueuedCrossReviewWakeup(chatID: String, reviewID: String) -> Bool {
        let prefix = "\(CrossReviewState.wakeLocalIDPrefix)\(reviewID):"
        return queuedMessages.contains { $0.threadID == chatID && $0.id.hasPrefix(prefix) }
    }

    func removeQueuedCrossReviewWakeups(chatID: String, reviewID: String? = nil, beforeRound: Int? = nil) {
        let prefix = reviewID.map { "\(CrossReviewState.wakeLocalIDPrefix)\($0):" } ?? CrossReviewState.wakeLocalIDPrefix
        let filtered = queuedMessages.filter { msg in
            guard msg.threadID == chatID, msg.id.hasPrefix(prefix) else { return true }
            if let beforeRound {
                guard let marker = msg.id.range(of: ":r", options: .backwards),
                      let round = Int(msg.id[marker.upperBound...]) else { return true }
                return round >= beforeRound
            }
            return false
        }
        guard filtered.count != queuedMessages.count else { return }
        state.queuedMessages = filtered
        persist()
    }

    /// Keeps the active `CrossReview` worker and channel-3 folder alive across turn completion when the
    /// author cleanly ended its turn after submitting a round and is waiting for Switchboard's async wakeup.
    func shouldKeepCrossReviewAliveAfterTurnEnd(chatID: String, outcome: AgentExecutionOutcome, hasError: Bool) -> Bool {
        guard outcome == .completed, !hasError,
              let review = crossReviews[chatID],
              let current = chat(chatID)?.crossReview,
              current.id == review.reviewID,
              current.status == .running else { return false }
        if review.activeRound != nil { return true }
        if let next = current.nextIncompleteReviewRound, review.hasPendingSubmittedRound(nextRound: next) {
            return true
        }
        return hasQueuedCrossReviewWakeup(chatID: chatID, reviewID: review.reviewID)
    }

    /// Wakes the author chat with a fixed app-owned message once an isolated review round completes or fails.
    /// Enforces persist-before-send idempotency (Invariant 13) so each round can wake the chat at most once per attempt.
    func handleCrossReviewRoundFinished(chatID: String, review: CrossReview, round: Int, outcome: CrossReview.RoundOutcome) {
        guard !shuttingDown,
              crossReviews[chatID] === review,
              let index = chatIndex(chatID),
              !state.chats[index].isArchived,
              var current = state.chats[index].crossReview,
              current.id == review.reviewID else { return }

        if case .failed(let errorMessage) = outcome {
            if current.rounds.first(where: { $0.number == round })?.review.status != .failed {
                current.markReviewFailed(round: round, error: errorMessage)
            }
        }

        // Idempotency (Invariant 13): each round wakes the chat at most once per attempt.
        guard review.claimWakeDelivery(for: round), current.markWakeDelivered(for: round) else { return }
        let localID = current.wakeLocalID(for: round)
        guard !queuedMessages.contains(where: { $0.id == localID }) else { return }

        // Persist-before-send: commit wake delivery token before queuing the continuation message.
        state.chats[index].crossReview = current
        persist()

        let message: String
        let outcomeLabel: String
        switch outcome {
        case .completed(let response):
            message = PlanReview.Wake.completedMessage(
                round: round,
                totalRounds: current.totalRounds,
                reviewer: response.reviewer,
                effort: response.effort,
                findings: response.findings
            )
            outcomeLabel = "completed"
        case .failed(let errorMessage):
            // Revoke `review_plan` immediately on failure so the author cannot resubmit (Invariant 13).
            stopCrossReview(chatID)
            message = PlanReview.Wake.failedMessage(
                round: round,
                totalRounds: current.totalRounds,
                error: errorMessage
            )
            outcomeLabel = "failed"
        }

        if let chat = chat(chatID),
           !chatConnected(chatID),
           let connection = chat.nativeSession?.connection {
            Task { [weak self] in await self?.connectForContinuation(connection) }
        }

        let queued = queueContinuation(
            chatID,
            text: message,
            localID: localID,
            model: review.authorModel,
            effort: review.authorEffort
        )
        if queued {
            AppLog.lifecycle.notice("Cross-review wake queued for chat \(chatID, privacy: .public) round \(round) (\(outcomeLabel, privacy: .public))")
            ChatEventLog.append(chat: chatID, kind: "plan-review", text: "Round \(round) \(outcomeLabel); wakeup queued")
        }
    }

    func stopActiveCrossReview(chatID: String) {
        guard crossReviews[chatID] != nil else { return }
        updateCrossReviewState(for: chatID) {
            $0.markInterrupted(reason: L10n.text("Кросс-ревью остановлено пользователем. Прогресс и артефакты сохранены.",
                                                 "Cross-review stopped by user. Progress and artifacts are preserved."))
        }
        stopCrossReview(chatID)
        removeQueuedCrossReviewWakeups(chatID: chatID)
    }

    func dismissCrossReview(chatID: String) {
        guard crossReviews[chatID] == nil else { return }
        guard let index = chatIndex(chatID),
              let existing = state.chats[index].crossReview else { return }
        CrossReview.removeArtifacts(chatID: chatID, reviewID: existing.id)
        state.chats[index].crossReview = nil
        persist()
    }

    func resumeCrossReview(chatID: String) async {
        guard !shuttingDown, !isBusy(threadID: chatID),
              let chat = chat(chatID), !chat.isArchived, !chat.isScheduledRecord, !chat.isWakeupAudit, !chat.isBatchIntegrator,
              chat.crossReview?.isResumable == true,
              let project = project(chat.projectID) else { return }
        let localID = "local-user:" + UUID().uuidString
        _ = await deliver(text: "/cross-review --resume", project: project, threadID: chatID, localID: localID,
                      selectedModel: dispatchModel(chat), selectedEffort: dispatchEffort(chat))
    }

    func crossReviewModelTitle(_ modelID: String) -> String {
        for connection in agentIDs {
            if let found = agentState(connection).models.first(where: { $0.id == modelID }), !found.displayName.isEmpty {
                return found.displayName
            }
        }
        return AgentIntegrationFactory.planReview.title(of: modelID) ?? modelID
    }

    /// What a reviewer may inspect: the author chat's folder, read-only, and `list_backlog` for it. The server gets no chat,
    /// snapshot, index, root, diagnostics, control or write flags. The adapter grants this only inside the external boundary.
    func planReviewProjectAccess(chatID: String,
                                 script: URL? = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/server.py")) -> AgentReadOnlyProjectAccess? {
        guard let chat = chat(chatID), let project = project(chat.projectID),
              let directory = workingDirectory(forChat: chatID) else { return nil }
        let backlog = script.flatMap { script -> [String]? in
            guard FileManager.default.fileExists(atPath: script.path) else { return nil }
            return ChatDirectory.serverArguments(script: script.path, snapshot: nil, chat: "",
                                                 backlog: .init(projectPath: directory, projectName: project.name, hub: backlogHub, allowWrites: false))
        }
        return .init(projectDirectory: URL(fileURLWithPath: directory, isDirectory: true), backlogServerArguments: backlog,
                     maxTurns: PlanReview.maxReadOnlyTurns)
    }

    /// Whether the reviewer's agent offers the model and effort.
    private func offersPlanReviewer(_ reviewer: PlanReviewer) -> Bool {
        if let catalog = modelCatalog(reviewer.connection) {
            return catalog.runnable.contains { $0.id == reviewer.model } && catalog.efforts.contains { $0.id == reviewer.effort }
        }
        let models = agentState(reviewer.connection).models
        // No session has listed the models yet; the adapter checks the exact model and effort before it sends anything.
        if traits(reviewer.connection).contains(.sessionModels), models.isEmpty { return true }
        return models.contains { $0.id == reviewer.model && $0.efforts.contains(reviewer.effort) }
    }

    /// The next default reviewer of another provider that is ready and has quota; nil when none can take over. Only for an
    /// unlocked reviewer. An effort that the user or the author named stays.
    private func nextPlanReviewer(after current: PlanReviewer, author: AgentConnectionID, tried: Set<AgentConnectionID>,
                                  keepsEffort: Bool) async -> PlanReviewer? {
        let directory = AgentIntegrationFactory.planReview
        let spec = keepsEffort ? PlanReview.ModelSpec(effort: current.effort) : nil
        for fallback in directory.defaultReviewers(for: author)
        where fallback.connection != author && !tried.contains(fallback.connection) && isRegistered(fallback.connection) {
            if !agentState(fallback.connection).connected { await connect(fallback.connection) }
            let status = agentState(fallback.connection)
            guard status.connected, status.authenticated,
                  let candidate = try? directory.resolveReviewer(for: author, spec: spec, base: fallback, models: { self.agentState($0).models }),
                  offersPlanReviewer(candidate) else { continue }
            if case .low = await freshCoordinatorQuota(candidate.connection, model: candidate.model, now: coordinatorAutomation.clock()) { continue }
            return candidate
        }
        return nil
    }

    private func logPlanReviewFallback(chatID: String, from current: PlanReviewer, to next: PlanReviewer) {
        AppLog.lifecycle.notice("Cross-review in chat \(chatID, privacy: .public) falls back from \(current.model, privacy: .public) to \(next.model, privacy: .public): low quota")
        ChatEventLog.append(chat: chatID, kind: "plan-review", text: "Reviewer fallback: \(current.model) has low quota; using \(next.model), effort \(next.effort)")
    }

    /// `current`, or its fallback when the account has little quota left. Only for an unlocked reviewer.
    func planReviewerWithQuota(_ current: PlanReviewer, author: AgentConnectionID, keepsEffort: Bool, chatID: String) async -> PlanReviewer {
        guard case .low = await freshCoordinatorQuota(current.connection, model: current.model, now: coordinatorAutomation.clock()),
              let next = await nextPlanReviewer(after: current, author: author, tried: [current.connection], keepsEffort: keepsEffort) else { return current }
        logPlanReviewFallback(chatID: chatID, from: current, to: next)
        return next
    }

    func runPlanReview(_ request: CrossReview.RoundRequest, author: AgentConnectionID, authorContext: AgentContext?,
                       chatID: String, review: CrossReview) async throws -> CrossReview.RoundResponse {
        do {
            var reviewer = try review.resolveRoundReviewer(overrideModel: request.reviewer, overrideEffort: request.effort,
                                                           author: author, models: { self.agentState($0).models })
            func markSubmitted() {
                updateCrossReviewState(for: chatID) { state in
                    guard state.id == review.reviewID else { return }
                    state.markDraftSubmitted(round: request.round, material: request.rawMaterial,
                                             explicitSummary: request.summary,
                                             explicitFeedbackSummary: request.feedbackSummary,
                                             reviewerModel: reviewer.model, reviewerEffort: reviewer.effort,
                                             requestArtifact: "\(request.round).request")
                }
            }
            markSubmitted()
            if request.round > 1 {
                removeQueuedCrossReviewWakeups(chatID: chatID, reviewID: review.reviewID, beforeRound: request.round)
            }
            if !agentState(reviewer.connection).connected {
                await connect(reviewer.connection)
            }
            // A reviewer named by the command or for this round never changes.
            let mayFallBack = !review.reviewerModelLocked && request.reviewer == nil
            let keepsEffort = review.reviewerEffortLocked || request.effort != nil
            var tried: Set = [reviewer.connection]
            func use(_ next: PlanReviewer) {
                reviewer = next
                tried.insert(next.connection)
                review.fallBack(to: next)
                markSubmitted()
            }
            if mayFallBack {
                let ready = await planReviewerWithQuota(reviewer, author: author, keepsEffort: keepsEffort, chatID: chatID)
                if ready != reviewer { use(ready) }
            }
            while true {
                do {
                    return try await requestPlanReview(request, reviewer: reviewer, author: author, authorContext: authorContext, chatID: chatID, review: review)
                } catch let failure as AgentOperationFailure where mayFallBack && failure.isQuotaExhausted && failure.allowsNextProvider {
                    // The limit refused the request before any tool ran.
                    guard let next = await nextPlanReviewer(after: reviewer, author: author, tried: tried, keepsEffort: keepsEffort) else { throw failure }
                    logPlanReviewFallback(chatID: chatID, from: reviewer, to: next)
                    use(next)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            updateCrossReviewState(for: chatID) { state in
                guard state.id == review.reviewID else { return }
                state.markReviewFailed(round: request.round, error: error.localizedDescription)
            }
            throw error
        }
    }

    /// One request to one reviewer.
    private func requestPlanReview(_ request: CrossReview.RoundRequest, reviewer: PlanReviewer, author: AgentConnectionID,
                                   authorContext: AgentContext?, chatID: String, review: CrossReview) async throws -> CrossReview.RoundResponse {
        let target = reviewer.connection, model = reviewer.model, effort = reviewer.effort
        let status = agentState(target)
        guard offersPlanReviewer(reviewer), status.connected, status.authenticated, let client = client(target),
              let context = status.descriptor?.context else {
            throw ClientFailure(L10n.text("Ревьюер \(model) (\(effort)) недоступен. Проверь модель, уровень усилий и вход в аккаунт.",
                                          "Reviewer \(model) (\(effort)) is unavailable. Check model, effort availability, and sign-in."))
        }
        if let established = review.targetContexts[target], established != context {
            throw ClientFailure(L10n.text("Подключение для кросс-ревью изменилось. Раунд остановлен.",
                                          "The cross-review connection changed. The round stopped."))
        }
        review.targetContexts[target] = context
        let generationRequest = AgentGenerationRequest(source: nil, recipe: .planReviewV1, historicalInput: request.input,
            model: .init(context: context, model: model, effort: effort), route: .direct, language: L10n.language.rawValue)
        let environment = generationEnvironment(connection: target, workspace: ".plan-review-workspace",
                                                readOnlyProject: planReviewProjectAccess(chatID: chatID))
        let validate: @MainActor @Sendable () throws -> Void = { [self] in
            try Task.checkCancellation()
            guard !shuttingDown, crossReviews[chatID] === review, authorContext != nil,
                  agentState(author).descriptor?.context == authorContext,
                  chat(chatID)?.nativeSession?.connection == author, chat(chatID)?.isArchived == false,
                  agentState(target).connected, agentState(target).authenticated,
                  agentState(target).descriptor?.context == context else {
                throw ClientFailure(L10n.text("Подключение для кросс-ревью изменилось. Раунд остановлен.",
                                              "The cross-review connection changed. The round stopped."))
            }
        }
        try validate()
        let result = await client.integration.generate(generationRequest, environment: environment, willStart: {
            try await validate()
        })
        try validate()
        guard case .planReview(let findings) = try result.value() else {
            throw ClientFailure(L10n.text("Ревьюер вернул неожиданный ответ.", "The reviewer returned an unexpected response."))
        }
        updateCrossReviewState(for: chatID) { state in
            guard state.id == review.reviewID else { return }
            state.markReviewCompleted(round: request.round, reviewerModel: model, reviewerEffort: effort,
                                      findings: findings, resultArtifact: "\(request.round).result")
        }
        ChatEventLog.append(chat: chatID, kind: "plan-review", text: "Round \(request.round) completed with \(model), effort \(effort)")
        return CrossReview.RoundResponse(findings: findings, reviewer: model, effort: effort)
    }
}
