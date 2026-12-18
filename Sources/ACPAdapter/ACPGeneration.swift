import Foundation
import AgentContract
import ContextCore

struct ACPGenerationFailure: LocalizedError, Sendable {
    let delivery: AgentFailure.Delivery
    let message: String
    var errorDescription: String? { message }
}

struct ACPGenerationRejection: Error, Sendable {
    let reason: AgentRejection
}

/// Dedicated, read-only, tool-free ACP generation worker for lightweight Antigravity live progress digests.
/// Runs inside a minimal `nono` external boundary when available (empty `0o700` workspace, no project access,
/// no shell, no MCP servers, no Keychain) and fails closed on any tool call or permission prompt.
actor ACPGenerationRunner {
    static let defaultTimeout: Duration = .seconds(45)
    static let defaultIdleTimeout: Duration = .seconds(180)

    private struct ActivePrompt {
        let id: UUID
        let sessionID: String
        var requestID: JSONValue?
        var text = ""
        var continuation: CheckedContinuation<String, any Error>?
        var settled: Result<String, any Error>?
    }

    private let profile: ACPLaunchProfile
    private let clientInfo: ACPImplementation
    private let idleTimeout: Duration
    private var connection: ACPConnection?
    private var reader: Task<Void, Never>?
    private var capabilities = ACPAgentCapabilities()
    private var active: ActivePrompt?
    private var earlyResponses: [JSONValue: Result<JSONValue, ACPTransportError>] = [:]
    private var busy = false
    private var idleTask: Task<Void, Never>?
    private var cancelledIDs = Set<UUID>()

    init(profile: ACPLaunchProfile, clientInfo: ACPImplementation, idleTimeout: Duration = defaultIdleTimeout) {
        self.profile = profile
        self.clientInfo = clientInfo
        self.idleTimeout = idleTimeout
    }

    deinit {
        reader?.cancel()
        idleTask?.cancel()
    }

    static func isolationBoundaryInput(workspace: URL, home: URL, executable: URL, resources: URL?) -> ExternalSandboxPlanner.Input {
        let role = AgentPermissionProfile(
            filesystem: .readOnly, network: true, webSearch: false, shell: .off,
            browser: .off, connectors: .off, approvals: .blocked
        )
        var input = ExternalSandboxPlanner.Input(
            project: workspace.path, profile: role, providerHome: home,
            providerExecutable: executable, resources: resources, workflowDirectories: []
        )
        input.attachmentDirectories = []
        input.modelDomains = ["*.googleapis.com"]
        return input
    }

    /// Selects the requested model if offered, else the first offered Antigravity lightweight fallback.
    static func resolvedModel(_ requested: String, in option: ACPConfigOption,
                              fallbacks: [String] = AntigravityProfile.progressSummaryModels) -> String? {
        let offered = Set(option.options.map(\.value))
        if offered.contains(requested) { return requested }
        for candidate in fallbacks where offered.contains(candidate) { return candidate }
        return nil
    }

    /// Selects the requested effort if offered, else `"low"`, else nil (keeps model default).
    static func resolvedEffort(_ requested: String?, in option: ACPConfigOption) -> String? {
        let offered = Set(option.options.map(\.value))
        if let requested, !requested.isEmpty, offered.contains(requested) { return requested }
        if offered.contains("low") { return "low" }
        return nil
    }

    func generateTurnProgress(
        id: UUID, input: String, instructions: String, model: String, effort: String?,
        home: URL, executable: URL, workspace: URL, resources: URL?,
        boundaryHelper: (@Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>)?,
        timeout: Duration = defaultTimeout,
        willStart: @Sendable () async throws -> Void
    ) async throws -> String {
        guard !cancelledIDs.contains(id) else { throw CancellationError() }
        guard !busy else {
            throw ACPGenerationFailure(delivery: .notSent,
                                       message: L10n.text("Сводка хода уже обновляется.", "A turn progress summary is already running."))
        }
        busy = true
        idleTask?.cancel(); idleTask = nil
        defer {
            busy = false
            scheduleIdleStop()
        }

        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let worker = try await ensureWorker(home: home, executable: executable, workspace: workspace,
                                            resources: resources, boundaryHelper: boundaryHelper)
        try Task.checkCancellation()
        guard !cancelledIDs.contains(id) else { throw CancellationError() }

        let meta = capabilities.supportsAntigravitySystemPromptAppend
            ? ACPSessionRequest.antigravitySystemPromptMeta(instructions) : nil
        let sessionRaw = try await worker.request("session/new",
            params: ACPCodec.encode(ACPSessionRequest(cwd: workspace.path, mcpServers: [], meta: meta)),
            timeout: profile.sessionTimeout, closeOnTimeout: true)
        guard let sessionID = sessionRaw["sessionId"].string, !sessionID.isEmpty else {
            throw ACPGenerationFailure(delivery: .notSent,
                                       message: L10n.text("Агент не открыл сессию для сводки хода.", "The agent did not open a progress summary session."))
        }
        defer {
            if connection === worker {
                Task { [weak self] in await self?.cleanupSession(sessionID, on: worker) }
            }
        }

        if let options = ACPConfigOption.session(sessionRaw) {
            try await configure(sessionID: sessionID, options: options, model: model, effort: effort, on: worker)
        }

        try Task.checkCancellation()
        guard !cancelledIDs.contains(id) else { throw CancellationError() }
        try await willStart()
        try Task.checkCancellation()
        guard !cancelledIDs.contains(id) else { throw CancellationError() }

        let promptText = meta != nil
            ? "Summarize the following turn observation JSON into the required JSON object:\n" + input
            : instructions + "\n\nTurn observation JSON:\n" + input
        let params = try ACPCodec.encode(ACPPromptRequest(sessionId: sessionID, prompt: [.text(promptText)]))

        active = ActivePrompt(id: id, sessionID: sessionID)
        earlyResponses.removeAll()
        var dispatched = false
        let deadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.timeoutActive(id: id)
        }
        defer { deadlineTask.cancel() }

        do {
            let requestID = try await worker.dispatch("session/prompt", params: params, timeout: nil, ordered: true)
            dispatched = true
            if active?.id == id {
                active?.requestID = requestID
                if let early = earlyResponses.removeValue(forKey: requestID) {
                    applyPromptResponse(early)
                }
            }
            let rawText = try await withTaskCancellationHandler {
                try await waitForActive(id: id)
            } onCancel: {
                Task { await self.cancel(id: id) }
            }
            // Validate strictly at the adapter boundary before returning.
            _ = try TurnProgress.validate(rawText)
            return rawText
        } catch is CancellationError {
            await abortWorker(sessionID: dispatched ? sessionID : nil)
            throw CancellationError()
        } catch let failure as ACPGenerationFailure {
            if failure.delivery == .uncertain || active != nil {
                await abortWorker(sessionID: dispatched ? sessionID : nil)
            }
            throw failure
        } catch {
            await abortWorker(sessionID: dispatched ? sessionID : nil)
            throw ACPGenerationFailure(delivery: dispatched ? .uncertain : .notSent, message: error.localizedDescription)
        }
    }

    func cancel(id: UUID) async {
        cancelledIDs.insert(id)
        guard active?.id == id else { return }
        let sessionID = active?.sessionID
        settleActive(.failure(CancellationError()))
        await abortWorker(sessionID: sessionID)
    }

    func stop() async {
        idleTask?.cancel(); idleTask = nil
        if active != nil {
            settleActive(.failure(CancellationError()))
        }
        reader?.cancel(); reader = nil
        earlyResponses.removeAll()
        if let worker = connection {
            connection = nil
            await worker.stop()
        }
        capabilities = ACPAgentCapabilities()
    }

    func releaseIfIdle() async {
        guard !busy, active == nil else { return }
        await stop()
    }

    private func ensureWorker(home: URL, executable: URL, workspace: URL, resources: URL?,
                              boundaryHelper: (@Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>)?) async throws -> ACPConnection {
        if let existing = connection, await existing.isRunning { return existing }
        await stop()

        var launch: ExternalSandboxLaunch?
        if profile.supportsExternalBoundary, let boundaryHelper {
            let input = Self.isolationBoundaryInput(workspace: workspace, home: home, executable: executable, resources: resources)
            switch ACPIntegration.boundaryDecision(input, helper: boundaryHelper) {
            case .success(let planned): launch = planned
            case .failure(let reason):
                throw ACPGenerationFailure(delivery: .notSent,
                                           message: L10n.text("Не удалось изолировать процесс сводки хода: ", "Could not isolate the progress summary worker: ") + reason.description())
            }
        }

        let worker = ACPConnection()
        do {
            let environment = profile.environment(home, executable, ProcessInfo.processInfo.environment)
            try await worker.start(executable: executable, arguments: profile.launchArguments(home),
                                   environment: environment, directory: workspace, boundary: launch, resources: resources)
        } catch {
            await worker.stop()
            throw ACPGenerationFailure(delivery: .notSent, message: error.localizedDescription)
        }

        let task = Task { [weak self] in
            for await event in worker.events { await self?.receive(event, from: worker) }
        }

        do {
            let request = ACPInitializeRequest(protocolVersion: ACPProtocolSurface.protocolVersion,
                                               clientCapabilities: .honest, clientInfo: clientInfo)
            let raw = try await worker.request("initialize", params: ACPCodec.encode(request),
                                               timeout: profile.startupTimeout, closeOnTimeout: true)
            let response = try ACPCodec.decode(ACPInitializeResponse.self, from: raw)
            guard response.protocolVersion == ACPProtocolSurface.protocolVersion,
                  let version = response.agentInfo?.version,
                  ACPIntegration.engine(version, verified: profile.verifiedVersions) != nil else {
                task.cancel(); await worker.stop()
                throw ACPGenerationFailure(delivery: .notSent,
                                           message: L10n.text("Несовместимая версия \(profile.productName) для сводки хода.",
                                                              "Incompatible \(profile.productName) version for progress summary."))
            }
            connection = worker
            reader = task
            capabilities = response.agentCapabilities
            return worker
        } catch {
            let startup = await worker.startupError
            task.cancel(); await worker.stop()
            if let failure = error as? ACPGenerationFailure { throw failure }
            let detail = [error.localizedDescription, startup].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
            throw ACPGenerationFailure(delivery: .notSent, message: detail)
        }
    }

    private func configure(sessionID: String, options: [ACPConfigOption], model: String, effort: String?, on worker: ACPConnection) async throws {
        if let modelOption = options.first(where: { $0.category == "model" && $0.type == "select" }) {
            guard let target = Self.resolvedModel(model, in: modelOption) else {
                throw ACPGenerationRejection(reason: .invalidInput)
            }
            if modelOption.currentValue.string != target {
                if modelOption.setModel == true {
                    _ = try await worker.request("session/set_model",
                        params: .object(["sessionId": .string(sessionID), "modelId": .string(target)]),
                        timeout: profile.sessionTimeout)
                } else {
                    _ = try await worker.request("session/set_config_option",
                        params: .object(["sessionId": .string(sessionID), "configId": .string(modelOption.id), "value": .string(target)]),
                        timeout: profile.sessionTimeout)
                }
            }
        }
        if let effortOption = options.first(where: { $0.category == "thought_level" && $0.type == "select" }),
           let target = Self.resolvedEffort(effort, in: effortOption),
           effortOption.currentValue.string != target {
            _ = try await worker.request("session/set_config_option",
                params: .object(["sessionId": .string(sessionID), "configId": .string(effortOption.id), "value": .string(target)]),
                timeout: profile.sessionTimeout)
        }
    }

    private func waitForActive(id: UUID) async throws -> String {
        if let current = active, current.id == id, let settled = current.settled {
            active = nil
            return try settled.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            guard var current = active, current.id == id else {
                continuation.resume(throwing: CancellationError())
                return
            }
            if let settled = current.settled {
                active = nil
                continuation.resume(with: settled)
                return
            }
            current.continuation = continuation
            active = current
        }
    }

    private func settleActive(_ result: Result<String, any Error>) {
        guard var current = active else { return }
        if let continuation = current.continuation {
            active = nil
            continuation.resume(with: result)
        } else {
            current.settled = result
            active = current
        }
    }

    private func timeoutActive(id: UUID) async {
        guard active?.id == id else { return }
        let sessionID = active?.sessionID
        settleActive(.failure(ACPGenerationFailure(delivery: .uncertain,
            message: L10n.text("Истекло время ожидания сводки хода.", "Turn progress summary timed out."))))
        await abortWorker(sessionID: sessionID)
    }

    private func abortWorker(sessionID: String?) async {
        if let sessionID, let worker = connection {
            try? await worker.notify("session/cancel", params: .object(["sessionId": .string(sessionID)]))
        }
        await stop()
    }

    private func applyPromptResponse(_ result: Result<JSONValue, ACPTransportError>) {
        guard let current = active else { return }
        switch result {
        case .success(let value):
            let reason = value["stopReason"].string ?? ""
            guard reason == ACPStopReason.endTurn else {
                settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                    message: L10n.text("Сводка хода завершилась без результата.", "Turn progress summary ended without a result."))))
                return
            }
            settleActive(.success(current.text))
        case .failure(let error):
            settleActive(.failure(ACPGenerationFailure(delivery: error.delivery, message: error.localizedDescription)))
        }
    }

    private func cleanupSession(_ sessionID: String, on worker: ACPConnection) async {
        guard connection === worker, await worker.isRunning else { return }
        if capabilities.sessionCapabilities.delete != nil {
            _ = try? await worker.request("session/delete", params: .object(["sessionId": .string(sessionID)]), timeout: .seconds(5))
        } else if capabilities.sessionCapabilities.close != nil {
            _ = try? await worker.request("session/close", params: .object(["sessionId": .string(sessionID)]), timeout: .seconds(5))
        }
    }

    private func scheduleIdleStop() {
        idleTask?.cancel()
        guard connection != nil else { return }
        let delay = idleTimeout
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.releaseIfIdle()
        }
    }

    private func receive(_ event: ACPConnection.Event, from source: ACPConnection) async {
        guard connection === source else { return }
        switch event {
        case .closed(_, let reason):
            connection = nil
            reader?.cancel(); reader = nil
            if active != nil {
                settleActive(.failure(ACPGenerationFailure(delivery: .uncertain,
                    message: reason ?? L10n.text("Соединение для сводки хода закрылось.", "The progress summary connection closed."))))
            }
        case .malformed:
            break
        case .response(let id, let result):
            guard let current = active else { return }
            if current.requestID == nil {
                earlyResponses[id] = result
                return
            }
            guard current.requestID == id else { return }
            applyPromptResponse(result)
        case .message(let raw):
            let method = raw["method"].string ?? ""
            let requestID = raw["id"]
            if requestID != .null {
                // Fail closed on any agent request (including session/request_permission and elicitations).
                try? await source.respondError(id: requestID, code: -32601, message: "Prohibited in isolated progress summary")
                if active != nil {
                    let sessionID = active?.sessionID
                    settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                        message: L10n.text("Сводка хода запросила запрещённое действие; запрос остановлен.",
                                           "Progress summary requested a prohibited action; stopped."))))
                    await abortWorker(sessionID: sessionID)
                }
                return
            }
            guard method == "session/update",
                  let sessionID = raw["params"]["sessionId"].string,
                  var current = active, current.sessionID == sessionID else { return }
            let update = raw["params"]["update"]
            let kind = update["sessionUpdate"].string ?? ""
            switch kind {
            case "agent_message_chunk":
                let chunk = ACPTurn.chunkText(update)
                guard !chunk.isEmpty else { return }
                if current.text.utf8.count + chunk.utf8.count > TurnProgress.maxOutputBytes {
                    settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                        message: L10n.text("Ответ сводки хода превысил допустимый размер.", "Progress summary output exceeded the size limit."))))
                    await abortWorker(sessionID: sessionID)
                    return
                }
                current.text += chunk
                active = current
            case "tool_call", "tool_call_update":
                settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                    message: L10n.text("Сводка хода попыталась вызвать инструмент; запрос остановлен.",
                                       "Progress summary attempted a tool call; stopped."))))
                await abortWorker(sessionID: sessionID)
            default:
                break
            }
        }
    }
}
