import AgentContract
import AppCore
import Foundation

/// One read-only look of a model at one episode of a project, inside the external boundary, and its log.
/// It never starts without the boundary, the project's access and a connected agent with quota: there is no weaker way.
@MainActor
final class AssistantInvestigator {
    enum Outcome: Equatable, Sendable {
        case verdict(AssistantEpisodeVerdict)
        /// Nothing was sent.
        case unavailable(String)
        case failed(String)
        case timedOut, cancelled
    }
    private struct Unavailable: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private unowned let model: WorkspaceModel
    var clock: () -> Date
    /// For the limits and every model together.
    var timeout = AssistantPolicy.investigationTimeout
    /// Tests answer themselves; the answer is checked like the one of a model.
    var investigateOverride: (@MainActor (_ input: String, _ projectID: UUID) async throws -> String)?
    private static let mailboxInterval: Duration = .milliseconds(200)

    init(model: WorkspaceModel) {
        self.model = model
        clock = { [unowned model] in model.coordinatorAutomation.clock() }
    }

    /// Beside the job store, so a model with its own test folder never writes to the app's data. No agent's sandbox includes it.
    private var mailboxes: URL { model.jobStore.file.deletingLastPathComponent().appendingPathComponent("assistant-investigations", isDirectory: true) }
    /// Folders of a start of the app that was cut off.
    func removeLeftovers() { try? FileManager.default.removeItem(at: mailboxes) }

    func investigate(_ input: String, project: Project) async -> Outcome {
        let answer = WorkspaceModel.FirstAnswer(), limit = timeout
        let work = Task {
            defer { answer.finish() }
            return try await ask(input, project)
        }
        let timer = Task {
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            answer.finish(timedOut: true)
        }
        defer { work.cancel(); timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { answer.continuation = $0 }
        } onCancel: { Task { @MainActor in answer.finish() } }
        // A model that ignores the cancellation must not hold the slot.
        if Task.isCancelled { return .cancelled }
        if answer.timedOut { return .timedOut }
        do { return .verdict(try AssistantEpisodeVerdict.validate(try await work.value)) } catch is CancellationError { return .cancelled } catch {
            AppLog.lifecycle.warning("Assistant investigation failed: \(error.localizedDescription, privacy: .private)")
            let refusal = error as? AgentOperationFailure
            let isUnsent = error is Unavailable || refusal?.failure?.delivery == .notSent || refusal.map { $0.failure == nil && $0.rejection != .invalidResponse } == true
            return isUnsent ? .unavailable(error.localizedDescription) : .failed(error.localizedDescription)
        }
    }

    private func ask(_ input: String, _ project: Project) async throws -> String {
        guard model.state.resolvedAssistantEnabledProjects.contains(project.id) else {
            throw Unavailable(L10n.text("Ассистент не включён в этом проекте.", "The assistant is not on in this project."))
        }
        if let investigateOverride { return try await investigateOverride(input, project.id) }
        let targets = await model.wakeups.connectedTargets(project: project.id)
        try Task.checkCancellation()
        guard !targets.isEmpty else {
            throw Unavailable(L10n.text("Нет доступного агента с лимитом, которому разрешён этот проект.", "No available agent with quota is allowed to see this project."))
        }
        let directory = mailboxes.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try HostGitReadOnlyMailbox.writeScope(.init(projectID: project.id, projectName: project.name), to: directory)
        guard let access = model.assistantInvestigatorAccess(for: project.id, investigatorDir: directory, instructions: AssistantPolicy.instructions(),
                                                             outputSchemaJSON: AssistantEpisodeVerdict.outputSchemaJSON),
              let scope = HostGitReadOnlyHandler.scope(for: project, enabledProjects: model.state.resolvedAssistantEnabledProjects) else {
            throw Unavailable(L10n.text("Доступ только для чтения к проекту не подготовлен.", "Read-only access to the project could not be prepared."))
        }
        let mailbox = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                _ = await HostGitReadOnlyMailbox.processPendingRequests(in: directory, scope: scope)
                do { try await Task.sleep(for: Self.mailboxInterval) } catch { return }
            }
        }
        defer { mailbox.cancel() }
        return try await model.runCoordinatorGeneration(targets) { target in
            try Task.checkCancellation()
            guard let client = model.client(target.connection) else { return nil }
            return try await AgentGenerationRunner(integration: client.integration).assistantInvestigate(
                input: input, model: target.model, route: target.route,
                environment: model.generationEnvironment(connection: target.connection, workspace: ".assistant-investigator-workspace", assistantInvestigation: access)).text
        }
    }

    // MARK: - Log

    /// An archived chat of a strict Reader without an engine session, one for each run. Nil when it could not be saved.
    func saveAudit(_ run: AssistantRunRecord, title: String, detail: String?, evidence: String?, verdict: AssistantEpisodeVerdict?) async -> String? {
        let id = run.id.uuidString, now = clock()
        guard model.project(run.projectID) != nil, let connection = model.agentIDs.first else { return nil }
        let session = AgentSessionReference(connection: connection, nativeID: "assistant-" + id.lowercased())
        if model.chat(id) == nil {
            var chat = Chat(session: session, projectID: run.projectID, title: CodingWorkerRedaction.redact(title),
                            model: model.resolvedDefaultModel(connection, project: run.projectID))
            chat.id = id; chat.autonomyRoleKind = .assistantAudit
            chat.roleID = AgentRoleID.reader; chat.accessMode = .standard; chat.inheritsProjectAccess = false
            chat.updated = now; chat.archived = true; chat.autoArchivedAt = now
            model.state.chats.append(chat)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        let proposal = verdict.flatMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
        let result = [title, detail, proposal].compactMap(\.self).joined(separator: "\n\n")
        var items = evidence.map { [TranscriptItem(id: "evidence:" + id, kind: "user", text: CodingWorkerRedaction.redact($0), origin: .system, createdAt: now)] } ?? []
        items.append(TranscriptItem(id: "result:" + id, kind: "assistant", text: CodingWorkerRedaction.redact(result), createdAt: now))
        for index in items.indices { items[index].turnID = id }
        do {
            try await model.store.save(model.state)
            try await model.store.saveTranscript(LocalHistory.snapshot(conversation: ConversationID(id), source: session, items: items, completeness: .complete))
            return id
        } catch {
            AppLog.lifecycle.error("The log of an assistant investigation was not saved: \(error.localizedDescription, privacy: .public)")
            return model.chat(id)?.id
        }
    }
}
