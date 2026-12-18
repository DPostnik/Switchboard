import Foundation
import AgentContract
import ContextCore

/// One explicitly requested review loop. The app-owned chat MCP server exchanges bounded data
/// through this owner-only folder. The project and the reviewer never receive the folder as a grant.
@MainActor final class CrossReview {
    struct RoundRequest: Equatable, Sendable {
        let round: Int
        let input: String
        let reviewer: String?
        let effort: String?
    }

    struct RoundResponse: Equatable, Sendable {
        let findings: String
        let reviewer: String
        let effort: String
    }

    let directory: URL
    let invocation: PlanReview.Invocation
    let prompt: String
    let reviewer: AgentIntegrationFactory.PlanReviewer
    let reviewerModelLocked: Bool
    let reviewerEffortLocked: Bool
    private(set) var activeReviewer: AgentIntegrationFactory.PlanReviewer
    var targetContexts: [AgentConnectionID: AgentContext] = [:]
    private var worker: Task<Void, Never>?

    var arguments: [String] {
        ["--plan-review", directory.path, "--plan-review-rounds", String(invocation.rounds)]
    }

    init(_ invocation: PlanReview.Invocation, reviewer: AgentIntegrationFactory.PlanReviewer, resources: URL,
         reviewerModelLocked: Bool = false, reviewerEffortLocked: Bool = false) throws {
        self.reviewer = reviewer
        self.activeReviewer = reviewer
        self.reviewerModelLocked = reviewerModelLocked
        self.reviewerEffortLocked = reviewerEffortLocked
        self.invocation = invocation
        let skill = resources.appendingPathComponent("Skills/cross-review")
        let instructions = try String(contentsOf: skill.appendingPathComponent("SKILL.md"), encoding: .utf8)
        let planning = try String(contentsOf: skill.appendingPathComponent("references/write-plan.md"), encoding: .utf8)
        let language = L10n.language
        let task = invocation.task.isEmpty
            ? L10n.text("Используй текущую задачу из чата.", "Use the current task from this chat.", language: language)
            : invocation.task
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
        prompt = workflow + "\n\n" + planning + "\n\n"
            + L10n.text("Раундов ревью: \(invocation.rounds). ", "Review rounds: \(invocation.rounds). ", language: language)
            + reviewerNote + "\n"
            + L10n.text("Задача:\n", "Task:\n", language: language)
            + task
        directory = Locations.root.appendingPathComponent("plan-review-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
    }

    func resolveRoundReviewer(overrideModel: String?, overrideEffort: String?, author: AgentConnectionID,
                              models: (AgentConnectionID) -> [AgentModelInfo]) throws -> AgentIntegrationFactory.PlanReviewer {
        if overrideModel == nil && overrideEffort == nil { return activeReviewer }
        guard let spec = PlanReview.ModelSpec.combine(model: overrideModel, effort: overrideEffort) else {
            throw ClientFailure(L10n.text("Недопустимые параметры ревьюера в review_plan.",
                                          "Invalid reviewer arguments in review_plan."))
        }
        let candidate = try AgentIntegrationFactory.resolvePlanReviewer(for: author, spec: spec, base: activeReviewer, models: models)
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

    func start(review: @escaping @MainActor (RoundRequest) async throws -> RoundResponse) {
        worker = Task { [directory, invocation] in
            for round in 1...invocation.rounds {
                do {
                    let request = directory.appendingPathComponent("\(round).request")
                    while !FileManager.default.fileExists(atPath: request.path) {
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    try Task.checkCancellation()
                    let handle = try FileHandle(forReadingFrom: request)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: AgentGenerationRequest.maximumInputBytes + 1) ?? Data()
                    // Validate shape in the app as well as in the MCP server.
                    let allowedKeys: Set<String> = ["material", "reviewer", "effort"]
                    guard data.count <= AgentGenerationRequest.maximumInputBytes,
                          let payload = try? JSONDecoder().decode([String: String].self, from: data),
                          Set(payload.keys).isSubset(of: allowedKeys),
                          let material = payload["material"],
                          !material.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ClientFailure(L10n.text("Недопустимый материал для ревью.", "Invalid review material."))
                    }
                    let reviewerArg = try Self.validatedOption(payload["reviewer"], maxBytes: 128)
                    let effortArg = try Self.validatedOption(payload["effort"], maxBytes: 32)
                    let cleanMaterial = String(decoding: try JSONEncoder().encode(["material": material]), as: UTF8.self)
                    let response = try await review(RoundRequest(round: round, input: cleanMaterial,
                                                                 reviewer: reviewerArg, effort: effortArg))
                    try Task.checkCancellation()
                    try Self.write([
                        "status": "completed",
                        "reviewer": response.reviewer,
                        "effort": response.effort,
                        "findings": response.findings
                    ], round: round, directory: directory)
                } catch {
                    guard !Task.isCancelled else { return }
                    do {
                        try Self.write(["status": "failed", "error": error.localizedDescription], round: round, directory: directory)
                    } catch {
                        // A missing directory also gives a status poll a terminal result.
                        try? FileManager.default.removeItem(at: directory)
                    }
                    return
                }
            }
        }
    }

    func stop() {
        worker?.cancel()
        try? FileManager.default.removeItem(at: directory)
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

extension DeskModel {
    func runPlanReview(_ request: CrossReview.RoundRequest, author: AgentConnectionID, authorContext: AgentContext?,
                       chatID: String, review: CrossReview) async throws -> CrossReview.RoundResponse {
        let resolved = try review.resolveRoundReviewer(overrideModel: request.reviewer, overrideEffort: request.effort,
                                                       author: author, models: { self.agentState($0).models })
        let target = resolved.connection
        let model = resolved.model
        let effort = resolved.effort
        if !agentState(target).connected {
            await connect(target)
        }
        let available: Bool
        if let catalog = modelCatalog(target) {
            available = catalog.runnable.contains { $0.id == model } && catalog.efforts.contains { $0.id == effort }
        } else {
            available = agentState(target).models.contains { $0.id == model && $0.efforts.contains(effort) }
        }
        let reviewer = agentState(target)
        guard available, reviewer.connected, reviewer.authenticated, let client = client(target),
              let context = reviewer.descriptor?.context else {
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
        let environment = generationEnvironment(connection: target, workspace: ".plan-review-workspace")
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
        ChatEventLog.append(chat: chatID, kind: "plan-review", text: "Round \(request.round) completed with \(model), effort \(effort)")
        return CrossReview.RoundResponse(findings: findings, reviewer: model, effort: effort)
    }
}
