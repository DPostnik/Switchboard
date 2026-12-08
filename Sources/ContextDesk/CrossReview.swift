import Foundation
import AgentContract
import ContextCore

/// One explicitly requested review loop. The app-owned chat MCP server exchanges bounded data
/// through this owner-only folder. The project and the reviewer never receive the folder as a grant.
@MainActor final class CrossReview {
    let directory: URL
    let invocation: PlanReview.Invocation
    let prompt: String
    let reviewer: AgentIntegrationFactory.PlanReviewer
    private var worker: Task<Void, Never>?

    var arguments: [String] {
        ["--plan-review", directory.path, "--plan-review-rounds", String(invocation.rounds)]
    }

    init(_ invocation: PlanReview.Invocation, reviewer: AgentIntegrationFactory.PlanReviewer, resources: URL) throws {
        self.reviewer = reviewer
        self.invocation = invocation
        let skill = resources.appendingPathComponent("Skills/cross-review")
        let instructions = try String(contentsOf: skill.appendingPathComponent("SKILL.md"), encoding: .utf8)
        let planning = try String(contentsOf: skill.appendingPathComponent("references/write-plan.md"), encoding: .utf8)
        let language = L10n.language
        let task = invocation.task.isEmpty
            ? L10n.text("Используй текущую задачу из чата.", "Use the current task from this chat.", language: language)
            : invocation.task
        let workflow = instructions.components(separatedBy: "\n---\n").last ?? instructions
        prompt = workflow + "\n\n" + planning + "\n\n"
            + L10n.text("Раундов ревью: \(invocation.rounds). Задача:\n", "Review rounds: \(invocation.rounds). Task:\n", language: language)
            + task
        directory = Locations.root.appendingPathComponent("plan-review-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
    }

    func start(review: @escaping @MainActor (Int, String) async throws -> String) {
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
                    guard data.count <= AgentGenerationRequest.maximumInputBytes,
                          let payload = try? JSONDecoder().decode([String: String].self, from: data),
                          payload.count == 1, let material = payload["material"],
                          !material.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ClientFailure(L10n.text("Недопустимый материал для ревью.", "Invalid review material."))
                    }
                    let findings = try await review(round, String(decoding: data, as: UTF8.self))
                    try Task.checkCancellation()
                    try Self.write(["status": "completed", "findings": findings], round: round, directory: directory)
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

    private static func write(_ value: [String: String], round: Int, directory: URL) throws {
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent("\(round).result"), options: .atomic)
    }
}

extension DeskModel {
    func runPlanReview(_ input: String, author: AgentConnectionID, authorContext: AgentContext?,
                       targetContext: AgentContext?, chatID: String, round: Int,
                       review: CrossReview) async throws -> String {
        let target = review.reviewer.connection
        let model = review.reviewer.model
        let effort = review.reviewer.effort
        let available: Bool
        if let catalog = modelCatalog(target) {
            available = catalog.runnable.contains { $0.id == model }
        } else {
            available = agentState(target).models.contains { $0.id == model && $0.efforts.contains(effort) }
        }
        let reviewer = agentState(target)
        guard available, reviewer.connected, reviewer.authenticated, let client = client(target),
              let context = targetContext, reviewer.descriptor?.context == context else {
            throw ClientFailure(L10n.text("Ревьюер \(model) недоступен. Проверь модель и вход в аккаунт.",
                                          "Reviewer \(model) is unavailable. Check model availability and sign-in."))
        }
        let request = AgentGenerationRequest(source: nil, recipe: .planReviewV1, historicalInput: input,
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
        let result = await client.integration.generate(request, environment: environment, willStart: {
            try await validate()
        })
        try validate()
        guard case .planReview(let findings) = try result.value() else {
            throw ClientFailure(L10n.text("Ревьюер вернул неожиданный ответ.", "The reviewer returned an unexpected response."))
        }
        ChatEventLog.append(chat: chatID, kind: "plan-review", text: "Round \(round) completed with \(model), effort \(effort)")
        return findings
    }
}
