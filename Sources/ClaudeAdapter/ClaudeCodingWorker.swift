import Foundation
import os
import AgentContract
import AppCore

/// Runs a non-interactive, sandboxed Claude CLI coding worker on behalf of an Antigravity (Gemini) chat.
///
/// Enforces exact permission parity with the parent chat (`AgentPermissionProfile`, `nono` external boundary
/// or fail-closed unattended CLI Seatbelt fallback), `--max-turns`, Switchboard wall-clock timeout,
/// cancellation via `ProcessGroupTerminator`, and structured rate-limit / auth / plan-mismatch reporting.
public actor ClaudeCodingWorkerRunner: CodingWorkerExecuting {
    private let boundaryRuntimeOverride: ClaudeBoundaryRuntime?
    private var wire: ClaudeWire?
    private var cancelled = false
    private var timedOut = false
    /// The CLI asked for a new OAuth token and got a refusal, so an error exit after it is an expired sign-in.
    private var sawOAuthRefreshRefusal = false
    private var seenRequests: Set<String> = []
    private var subagents = ClaudeSubagentTracker()
    private var boundaryTemporary: String?

    public init(boundaryRuntime: ClaudeBoundaryRuntime? = nil) {
        self.boundaryRuntimeOverride = boundaryRuntime
    }

    /// Cancels an in-flight worker immediately (sends interrupt and terminates its process tree).
    public func cancel() async {
        cancelled = true
        if let active = wire {
            await active.closeAndWait()
        }
    }

    /// Bash limits that leave the worker time to react: one command gets at most a quarter of the run by default and half on request.
    public static func bashTimeoutEnvironment(timeoutSeconds: Int) -> [String: String] {
        ["BASH_DEFAULT_TIMEOUT_MS": String(min(300_000, max(30_000, timeoutSeconds * 250))),
         "BASH_MAX_TIMEOUT_MS": String(min(600_000, max(60_000, timeoutSeconds * 500)))]
    }

    /// Pure CLI argument builder for the coding worker (exposed for unit tests).
    public static func arguments(
        profile: AgentPermissionProfile,
        model: String,
        effort: String?,
        maxTurns: Int,
        cwd: String,
        diagnosticsServerArguments: [String]? = nil,
        projectServers: [String: JSONValue] = [:],
        projectInstructions: String? = nil,
        home: URL? = nil,
        boundary: Bool = false
    ) throws -> [String] {
        // Always run as unattended (`scheduled: true` in ClaudeLaunchPolicy) so restricted roles fail closed
        // without hanging on interactive prompts, and connectors / user Chrome stay off.
        let policy = ClaudeLaunchPolicy(profile, scheduled: true, userChromeEnabled: false, boundary: boundary)
        var args = [
            "--print",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--permission-prompt-tool", "stdio",
            "--setting-sources", "",
            "--no-session-persistence",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--no-chrome",
            "--max-turns", String(Swift.min(Swift.max(maxTurns, CodingWorkerSettings.minMaxTurns), CodingWorkerSettings.maxMaxTurns)),
        ]
        if diagnosticsServerArguments != nil || !projectServers.isEmpty {
            args += try SwitchboardMCPServers.claudeMCPArguments(
                browser: nil,
                project: projectServers,
                chats: diagnosticsServerArguments,
                userChrome: nil,
                mail: nil
            )
        } else {
            args += ["--safe-mode", "--mcp-config", "{\"mcpServers\":{}}"]
        }

        var settings = policy.settings?.object ?? [:]
        if let home, let attribution = ClaudeProfile.attribution(home: home) {
            settings["attribution"] = attribution
        }
        settings["crossSessionInbound"] = .string("refuse")
        // The cleanup covers the whole Claude home, so a worker with the default of 30 days would delete the chats' transcripts.
        settings["cleanupPeriodDays"] = .number(90)
        if let sandbox = policy.sandboxSettings(
            cwd: cwd,
            extraReads: ClaudeIntegration.sandboxReads(home: home, skills: nil),
            extraWrites: ClaudeIntegration.userTemporaryFolders
        ) {
            settings["sandbox"] = sandbox
        }
        if !settings.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
            args += ["--settings", String(decoding: try encoder.encode(JSONValue.object(settings)), as: UTF8.self)]
        }
        if policy.restricted { args.append("--restricted") }
        if let tools = policy.tools { args += ["--tools", tools.joined(separator: ",")] }
        args += ["--disallowedTools", "AskUserQuestion"]
        args += ["--permission-mode", policy.permissionMode]
        for directory in policy.additionalDirectories { args += ["--add-dir", directory] }
        if !model.isEmpty { args += ["--model", model] }
        if let level = ClaudeEffort.accepted(effort) { args += ["--effort", level.rawValue] }

        let shellEnabled = policy.profile.shell == .on
        let chatCaps = diagnosticsServerArguments.map { ChatDirectory.Capabilities.from(serverArguments: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        let sandboxRules = !policy.boundary && policy.sandbox != nil
            ? ClaudeIntegration.sandboxCommandInstructions(trusted: AgentCommandPolicy(policy.profile).trustedPrefixes.map(\.command),
                                                           hostLog: chatCaps?.hostLog ?? false, hostRestart: chatCaps?.hostRestart ?? false)
            : nil
        let autonomy = AgentAutonomy.instructions(.init(
            shellEnabled: shellEnabled,
            externalBoundary: policy.boundary,
            scheduled: true,
            browserAttached: false,
            userChromeAttached: false,
            chatDirectory: chatCaps,
            compactToolGuidance: false,
            hostLog: chatCaps?.hostLog ?? false,
            hostRestart: chatCaps?.hostRestart ?? false,
            hasSettingsProposalInbox: false,
            claudeBoundary: policy.boundary
        ))
        let systemPrompt = [
            CodingWorkerPrompt.systemInstructions(maxTurns: maxTurns),
            autonomy,
            sandboxRules,
            home.flatMap { ClaudeProfile.instructions(home: $0) },
            projectInstructions,
        ].compactMap { $0 }.joined(separator: "\n\n")
        args += ["--append-system-prompt", systemPrompt]
        return args
    }

    public func run(
        _ input: CodingWorkerExecutionInput,
        onProgress: @escaping @Sendable (CodingWorkerProgress) -> Void = { _ in },
        onCapability: @escaping @Sendable (AgentCapabilityRecord) -> Void = { _ in }
    ) async -> CodingWorkerResult {
        let startedAt = Date()
        timedOut = false
        sawOAuthRefreshRefusal = false
        seenRequests.removeAll()
        subagents = ClaudeSubagentTracker()
        boundaryTemporary = nil

        let workerID = input.request.id
        let maxTurns = input.maxTurns
        let timeoutSeconds = input.timeoutSeconds
        var usageMeter = ClaudeUsageMeter(base: nil, window: nil, last: nil)
        usageMeter.model = input.model
        var background = ClaudeBackgroundTaskTracker()
        var verification = CodingWorkerVerificationTracker(command: input.request.verificationCommand, cwd: input.cwd)
        var touched = CodingWorkerTouchedPaths()
        var gitBefore: CodingWorkerGit.Snapshot?
        // Set once the frames ended.
        var rawTurnsUsed: Int?
        var hitTurnCap: Bool?

        func elapsed() -> Int {
            max(0, Int(Date().timeIntervalSince(startedAt)))
        }

        func usedTokens() -> TokenCounters? { usageMeter.total == .zero ? nil : usageMeter.total }

        func makeFailure(status: CodingWorkerStatus, error: String, turns: Int = 0, summary: String = "",
                         lastActivity: String? = nil, resetsAt: Date? = nil, captureGit: Bool = false) async -> CodingWorkerResult {
            let git: (files: [String], stat: String) = captureGit ? await Self.captureGitSummary(cwd: input.cwd) : ([], "")
            let attribution = captureGit
                ? await CodingWorkerGit.attribution(before: gitBefore, touched: touched.paths, requestedFiles: input.request.files, cwd: input.cwd)
                : nil
            return CodingWorkerResult(
                workerID: workerID,
                status: status,
                model: input.model,
                effort: input.effort,
                effortClampedFrom: input.effortClampedFrom,
                turnsUsed: turns,
                maxTurns: maxTurns,
                elapsedSeconds: elapsed(),
                summary: summary,
                changedFiles: git.files,
                diffStat: git.stat,
                lastActivity: lastActivity,
                error: error,
                rateLimitResetsAt: resetsAt,
                tokens: usedTokens(),
                attribution: attribution,
                verificationStatus: captureGit ? verification.status : nil,
                lastCommandTail: captureGit && [.timedOut, .failed, .maxTurns].contains(status) ? verification.lastCommandTail : nil,
                rawTurnsUsed: rawTurnsUsed,
                hitTurnCap: hitTurnCap,
                requestedFiles: input.request.files
            )
        }

        // A stop at any point of the startup reports `.cancelled`, whatever error it caused on the way.
        func stopped() -> Bool { cancelled || Task.isCancelled }
        func makeCancelled() async -> CodingWorkerResult {
            await makeFailure(status: .cancelled, error: CodingWorkerStopReason.userStopped.message)
        }
        if stopped() { return await makeCancelled() }

        // 1. Resolve and verify Claude CLI binary (`AgentVersionPolicy`).
        let binary: URL
        do {
            binary = try input.executableOverride ?? ClaudeIntegration.executable()
            try FileManager.default.createDirectory(at: input.home, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let (code, versionData) = try await ClaudeProfile.command(executable: binary, home: input.home, arguments: ["--version"])
            if stopped() { return await makeCancelled() }
            guard code == 0, let engine = ClaudeRuntime.engine(versionOutput: String(decoding: versionData, as: UTF8.self)) else {
                return await makeFailure(
                    status: .failed,
                    error: L10n.text("Установленный Claude CLI несовместим с политикой версий Switchboard.",
                                     "Installed Claude CLI is incompatible with Switchboard's version policy.")
                )
            }
            if !engine.verified {
                CompatibilityDrift.shared.noteUnverified(.claudeCode, version: engine.version)
            }
        } catch {
            if stopped() || error is CancellationError { return await makeCancelled() }
            return await makeFailure(
                status: .failed,
                error: L10n.text("Claude CLI недоступен: \(error.localizedDescription)",
                                 "Claude CLI unavailable: \(error.localizedDescription)")
            )
        }

        // 2. Plan external boundary (`nono`) with exact parent `AgentPermissionProfile`.
        let effectiveBoundaryRuntime: ClaudeBoundaryRuntime? = {
            if let explicit = boundaryRuntimeOverride { return explicit }
            return UserDefaults.standard.bool(forKey: "ClaudeExternalBoundaryOff") ? nil : .live
        }()
        var boundaryLaunch: (launch: ClaudeBoundaryLaunch, token: ClaudeAccessToken)?
        if let runtime = effectiveBoundaryRuntime,
           ExternalSandboxPlanner.eligibility(input.profile, modelDomains: ClaudeIntegration.modelDomains) == nil {
            let helper = runtime.helper()
            if case .success(let verified) = helper {
                var planInput = ExternalSandboxPlanner.Input(
                    project: input.cwd,
                    profile: input.profile,
                    providerHome: input.home,
                    providerExecutable: binary,
                    resources: input.resources,
                    home: runtime.home
                )
                planInput.extraReads = ClaudeIntegration.sandboxReads(home: nil, skills: nil)
                    .filter { !$0.hasPrefix(input.home.path + "/") }
                planInput.settingsFile = true
                planInput.mediateProcessList = true
                planInput.commandInventory = true
                planInput.modelDomains = ClaudeIntegration.modelDomains
                if case .success(let plan) = ExternalSandboxPlanner.plan(planInput, helper: helper) {
                    let requiredLifetime = ClaudeBoundaryToken.requiredWorkerLifetime(timeoutSeconds: timeoutSeconds)
                    switch await runtime.tokens.ensureToken(home: input.home, minimumLifetime: requiredLifetime) {
                    case .valid(let token), .refreshed(let token):
                        boundaryLaunch = (ClaudeBoundaryLaunch(launch: ExternalSandboxLaunch(plan: plan, helper: verified)), token)
                    case .missing:
                        // No OAuth item in ClaudeHome Keychain (e.g. API key or signed out): fall back to CLI Seatbelt.
                        boundaryLaunch = nil
                    case .refreshFailed(let refreshError):
                        return await makeFailure(
                            status: .authError,
                            error: L10n.text(
                                "Срок действия токена Claude истекает раньше лимита воркера, а обновить его не удалось (\(refreshError.safeReason)). Проверь вход в Настройках → Аккаунты.",
                                "Claude OAuth token expires before the worker timeout and host refresh failed (\(refreshError.safeReason)). Check sign-in in Settings → Accounts."
                            )
                        )
                    }
                }
            }
        }

        let usingBoundary = boundaryLaunch != nil
        let policy = ClaudeLaunchPolicy(input.profile, scheduled: true, userChromeEnabled: false, boundary: usingBoundary)
        let projectServers = ProjectMCPServers.approved(projectPath: input.cwd, approvals: input.profile.mcpServers)
        let cliArgs: [String]
        do {
            cliArgs = try Self.arguments(
                profile: input.profile,
                model: input.model,
                effort: input.effort,
                maxTurns: maxTurns,
                cwd: input.cwd,
                diagnosticsServerArguments: input.diagnosticsServerArguments,
                projectServers: projectServers,
                projectInstructions: ProjectInstructions.prompt(projectPath: input.cwd),
                home: input.home,
                boundary: usingBoundary
            )
        } catch {
            return await makeFailure(status: .failed, error: "Failed to build Claude worker arguments: \(error.localizedDescription)")
        }

        var environment = ClaudeProfile.environment(home: input.home)
        environment["CLAUDE_CODE_EMIT_TOOL_USE_SUMMARIES"] = "1"
        if input.diagnosticsServerArguments != nil || !projectServers.isEmpty {
            environment["MCP_TIMEOUT"] = "30000"
            environment["MCP_TOOL_TIMEOUT"] = "90000"
            environment["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] = "1"
        }
        environment.merge(Self.bashTimeoutEnvironment(timeoutSeconds: timeoutSeconds)) { _, new in new }
        environment.merge(ProcessLabels.environment(chat: "cw:\(input.chatID):\(workerID)")) { _, new in new }

        gitBefore = await CodingWorkerGit.snapshot(cwd: input.cwd)

        // A stop during the preparation above found no process to end.
        if stopped() { return await makeCancelled() }

        // 3. Launch ClaudeWire (under `nono` or fail-closed CLI Seatbelt fallback).
        let activeWire = ClaudeWire()
        wire = activeWire
        defer {
            wire = nil
            boundaryTemporary = nil
        }

        do {
            if let bound = boundaryLaunch, let resources = input.resources {
                let plan = bound.launch.plan
                try SandboxSharedFiles.write { try plan.materialize() }
                let host = ExternalSandboxHost(plan: plan, resources: resources)
                do {
                    if stopped() { throw CancellationError() }
                    try await host.start()
                } catch {
                    plan.removeWorkerFolder()
                    throw error
                }
                do {
                    // The host start suspends; the catch below stops the host and removes the worker folder.
                    if stopped() { throw CancellationError() }
                    let rewritten = try bound.launch.rewrite(cliArgs, appServers: SwitchboardMCPServers.allAppServers)
                    let realBinary = effectiveBoundaryRuntime?.binary(binary) ?? binary.resolvingSymlinksInPath()
                    let command = bound.launch.command(claude: realBinary, arguments: rewritten)
                    boundaryTemporary = plan.temporary.path
                    try await activeWire.start(
                        executable: command.executable,
                        arguments: command.arguments,
                        environment: bound.launch.environment(base: environment, scopes: bound.token.scopes),
                        cwd: URL(fileURLWithPath: input.cwd),
                        firstLine: Data(bound.token.value.utf8),
                        processGroup: true,
                        cleanup: {
                            await host.stop()
                            plan.removeWorkerFolder()
                        }
                    )
                    try await activeWire.waitForBoundaryStartup()
                } catch {
                    await activeWire.closeAndWait()
                    await host.stop()
                    plan.removeWorkerFolder()
                    throw error
                }
            } else {
                try await activeWire.start(
                    executable: binary,
                    arguments: cliArgs,
                    environment: environment,
                    cwd: URL(fileURLWithPath: input.cwd)
                )
            }
        } catch {
            await activeWire.closeAndWait()
            if stopped() || error is CancellationError { return await makeCancelled() }
            return await makeFailure(
                status: .failed,
                error: L10n.text("Не удалось запустить воркер Claude: \(error.localizedDescription)",
                                 "Failed to launch Claude worker: \(error.localizedDescription)")
            )
        }

        if cancelled || Task.isCancelled {
            await activeWire.closeAndWait()
            return await makeFailure(status: .cancelled, error: L10n.text("Остановлено пользователем.", "Stopped by user."))
        }

        // 4. Arm wall-clock timeout watchdog (Corner Case 2).
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled else { return }
            await self?.triggerTimeout()
        }
        defer {
            watchdog.cancel()
        }

        // 5. Initialize control channel with role policy hooks (Bash + SendMessage) + submit coding prompt.
        do {
            _ = try await activeWire.control(.object(["subtype": .string("initialize"), "hooks": policy.hooks]))
            let promptText = CodingWorkerPrompt.userPrompt(for: input.request)
            try await activeWire.send(.object([
                "type": .string("user"),
                "message": .object([
                    "role": .string("user"),
                    "content": .array([.object(["type": .string("text"), "text": .string(promptText)])]),
                ]),
            ]))
        } catch {
            await activeWire.closeAndWait()
            if cancelled || Task.isCancelled {
                return await makeFailure(status: .cancelled, error: L10n.text("Остановлено пользователем.", "Stopped by user."))
            }
            if timedOut {
                return await makeFailure(status: .timedOut, error: L10n.text("Превышен лимит времени воркера.", "Coding worker timed out."))
            }
            return await makeFailure(status: .failed, error: error.localizedDescription)
        }

        // 6. Stream frames until result, timeout, cancel, or transport close.
        var turnsUsed = 0
        // `turnsUsed` without the cut to `maxTurns`: the worker's own messages, and the CLI's count, which may include sub-agents.
        var topLevelTurns = 0
        var cliTurns = 0
        var sawSubagentFrame = false
        // The CLI sends one frame per content block; the blocks of one turn share the message ID.
        var seenAssistantMessageIDs: Set<String> = []
        var exceededMaxTurns = false
        var lastActivity: String?
        var latestAssistantText = ""
        var resultText = ""
        var resultSubtype: String?
        var resultIsError = false
        var resultErrors: [String] = []
        var limitStop = ClaudeLimitStop()
        var sawResult = false
        var steps = CodingWorkerSteps()
        func report(_ activity: String?) {
            onProgress(CodingWorkerProgress(turn: turnsUsed, activity: activity, steps: steps.steps, droppedSteps: steps.dropped,
                                            pendingTools: steps.pending))
        }

        frames: for await frame in activeWire.frames {
            _ = subagents.observe(frame)
            _ = background.observe(frame)
            verification.observe(frame, background: background)
            touched.observe(frame)
            if frame["parent_tool_use_id"].string != nil { sawSubagentFrame = true }
            let type = frame["type"].string ?? ""
            switch type {
            case "control_request":
                await handleControlRequest(
                    frame,
                    wire: activeWire,
                    policy: policy,
                    cwd: input.cwd,
                    onCapability: onCapability
                )
            case "rate_limit_event":
                limitStop.observe(frame)
            case "tool_use_summary":
                if let summary = frame["summary"].string {
                    let clean = CrossReviewSummary.clip(CodingWorkerRedaction.redact(summary), limit: CodingWorkerState.maxActivityChars)
                    if !clean.isEmpty {
                        lastActivity = clean
                        report(clean)
                    }
                }
            case "stream_event":
                guard frame["parent_tool_use_id"].string == nil else { break }
                let event = frame["event"]
                if event["type"].string == "message_start", let message = event["message"]["id"].string {
                    usageMeter.current = message
                    _ = usageMeter.observe(message: message, usage: event["message"]["usage"])
                } else if event["type"].string == "message_delta", let message = usageMeter.current {
                    _ = usageMeter.observe(message: message, usage: event["usage"])
                }
            case "assistant":
                limitStop.observe(frame)
                if frame["parent_tool_use_id"].string == nil {
                    let messageID = frame["message"]["id"].string ?? frame["uuid"].string ?? UUID().uuidString
                    // Before the turn limit below: a call over the limit has still spent its tokens.
                    _ = usageMeter.observe(message: messageID, usage: frame["message"]["usage"])
                    // The CLI's own notices (limits, API errors) are not model turns.
                    if frame["message"]["model"].string != "<synthetic>", seenAssistantMessageIDs.insert(messageID).inserted {
                        topLevelTurns += 1
                        guard topLevelTurns <= maxTurns else {
                            exceededMaxTurns = true
                            break frames
                        }
                        turnsUsed = topLevelTurns
                    }
                    let content = frame["message"]["content"].array
                    steps.observeAssistant(content)
                    let textParts = content.compactMap { block -> String? in
                        guard block["type"].string == "text" else { return nil }
                        return block["text"].string
                    }
                    let joined = textParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !joined.isEmpty { latestAssistantText = joined }
                    if let toolName = content.last(where: { $0["type"].string == "tool_use" })?["name"].string {
                        let label = L10n.text("Выполняет \(toolName)…", "Running \(toolName)…")
                        lastActivity = label
                        report(label)
                    } else {
                        report(lastActivity)
                    }
                }
            case "user":
                if frame["parent_tool_use_id"].string == nil, steps.observeResults(frame["message"]["content"].array) {
                    report(lastActivity)
                }
            case "result":
                sawResult = true
                usageMeter.complete(result: frame)
                resultSubtype = frame["subtype"].string
                resultIsError = frame["is_error"].bool == true
                if case .number(let n) = frame["num_turns"], n > 0 {
                    cliTurns = Int(n)
                    turnsUsed = Swift.min(cliTurns, maxTurns)
                }
                if let text = frame["result"].string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    resultText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                resultErrors = frame["errors"].array.compactMap(\.string)
                break
            case "transport_closed":
                break
            default:
                break
            }
            if sawResult { break }
        }

        watchdog.cancel()
        await activeWire.closeAndWait()

        let rawTurns = sawSubagentFrame ? topLevelTurns : max(topLevelTurns, cliTurns)
        rawTurnsUsed = rawTurns
        hitTurnCap = exceededMaxTurns || resultSubtype == "error_max_turns" || rawTurns > maxTurns
        let finalText = resultText.isEmpty ? latestAssistantText : resultText
        let errorText = resultErrors.joined(separator: "; ")

        if cancelled || Task.isCancelled {
            return await makeFailure(
                status: .cancelled,
                error: L10n.text("Остановлено пользователем.", "Stopped by user."),
                turns: turnsUsed,
                summary: finalText,
                lastActivity: lastActivity,
                captureGit: true
            )
        }
        if timedOut {
            return await makeFailure(
                status: .timedOut,
                error: L10n.text("Превышен лимит времени воркера (\(timeoutSeconds) с).",
                                 "Coding worker exceeded wall-clock timeout (\(timeoutSeconds)s)."),
                turns: turnsUsed,
                summary: finalText,
                lastActivity: lastActivity,
                captureGit: true
            )
        }

        if exceededMaxTurns || resultSubtype == "error_max_turns" {
            return await makeFailure(
                status: .maxTurns,
                error: L10n.text("Воркер достиг лимита шагов (\(maxTurns)).",
                                 "Coding worker reached the max turns limit (\(maxTurns))."),
                turns: turnsUsed,
                summary: finalText,
                lastActivity: lastActivity,
                captureGit: true
            )
        }

        let combinedDiagnostics = (errorText + "\n" + finalText).lowercased()
        if let usageLimit = limitStop.stop(outcome: (resultIsError || !sawResult) ? .failed : .completed) {
            return await makeFailure(
                status: .rateLimited,
                error: errorText.isEmpty
                    ? L10n.text("Достигнут лимит подписки Claude.", "Claude subscription usage limit reached.")
                    : errorText,
                turns: turnsUsed,
                summary: finalText,
                lastActivity: lastActivity,
                resetsAt: usageLimit.resetsAt,
                captureGit: true
            )
        }
        if (resultIsError || !sawResult) && (sawOAuthRefreshRefusal || Self.looksLikeAuthError(combinedDiagnostics)) {
            return await makeFailure(
                status: .authError,
                error: errorText.isEmpty
                    ? L10n.text("Ошибка авторизации Claude CLI. Проверь вход в Настройках → Аккаунты.",
                                "Claude CLI authentication error. Check sign-in in Settings → Accounts.")
                    : errorText,
                turns: turnsUsed,
                summary: finalText,
                lastActivity: lastActivity,
                captureGit: true
            )
        }
        if !sawResult || resultIsError || (resultSubtype != nil && resultSubtype != "success") {
            let reason = !errorText.isEmpty
                ? errorText
                : L10n.text("Воркер Claude завершился с ошибкой (\(resultSubtype ?? "transport_closed")).",
                            "Claude worker exited with an error (\(resultSubtype ?? "transport_closed")).")
            return await makeFailure(
                status: .failed,
                error: reason,
                turns: turnsUsed,
                summary: finalText,
                lastActivity: lastActivity,
                captureGit: true
            )
        }

        let git = await Self.captureGitSummary(cwd: input.cwd)
        let attribution = await CodingWorkerGit.attribution(before: gitBefore, touched: touched.paths, requestedFiles: input.request.files, cwd: input.cwd)
        let finalStatus: CodingWorkerStatus = CodingWorkerResult.detectsPlanMismatch(finalText) ? .blocked : .completed
        return CodingWorkerResult(
            workerID: workerID,
            status: finalStatus,
            model: input.model,
            effort: input.effort,
            effortClampedFrom: input.effortClampedFrom,
            turnsUsed: turnsUsed,
            maxTurns: maxTurns,
            elapsedSeconds: elapsed(),
            summary: finalText,
            changedFiles: git.files,
            diffStat: git.stat,
            lastActivity: lastActivity,
            error: finalStatus == .blocked
                ? L10n.text("Воркер сообщил о несоответствии плана или блокере.", "Worker reported a plan mismatch or blocker.")
                : nil,
            tokens: usedTokens(),
            attribution: attribution,
            verificationStatus: verification.status,
            rawTurnsUsed: rawTurnsUsed,
            hitTurnCap: hitTurnCap,
            requestedFiles: input.request.files
        )
    }

    private func triggerTimeout() async {
        timedOut = true
        if let active = wire {
            await active.closeAndWait()
        }
    }

    private func handleControlRequest(
        _ value: JSONValue,
        wire: ClaudeWire,
        policy: ClaudeLaunchPolicy,
        cwd: String,
        onCapability: @Sendable (AgentCapabilityRecord) -> Void
    ) async {
        guard let requestID = value["request_id"].string else { await wire.close(); return }
        guard seenRequests.insert(requestID).inserted else { await wire.close(); return }
        let request = value["request"]
        let subtype = request["subtype"].string ?? ""

        func sendControlResponse(_ response: JSONValue) async {
            try? await wire.send(.object([
                "type": .string("control_response"),
                "response": .object([
                    "subtype": .string("success"),
                    "request_id": .string(requestID),
                    "response": response,
                ]),
            ]))
        }

        if subtype == "oauth_token_refresh" {
            sawOAuthRefreshRefusal = true
            try? await wire.send(.object([
                "type": .string("control_response"),
                "response": .object([
                    "subtype": .string("error"),
                    "request_id": .string(requestID),
                    "error": .string("Switchboard coding worker cannot refresh OAuth tokens in-process."),
                ]),
            ]))
            return
        }

        if subtype == "hook_callback" {
            let callback = request["callback_id"].string
            guard callback == ClaudeLaunchPolicy.hookCallback || callback == ClaudeLaunchPolicy.sendCallback,
                  request["input"]["hook_event_name"].string == "PreToolUse" else {
                await sendControlResponse(.object([:]))
                return
            }
            if callback == ClaudeLaunchPolicy.sendCallback {
                let target = request["input"]["tool_input"]["to"].string ?? ""
                if ClaudeIntegration.ownSubagent(target, started: subagents.startedIDs) {
                    await sendControlResponse(.object([
                        "hookSpecificOutput": .object([
                            "hookEventName": .string("PreToolUse"),
                            "permissionDecision": .string("allow"),
                        ])
                    ]))
                    return
                }
                onCapability(.init(tool: "SendMessage", capability: .subagent, target: target, decision: .hookDenied, reason: "notOwnSubagent"))
                await sendControlResponse(.object([
                    "hookSpecificOutput": .object([
                        "hookEventName": .string("PreToolUse"),
                        "permissionDecision": .string("deny"),
                        "permissionDecisionReason": .string(ClaudeIntegration.sendRefusal()),
                    ])
                ]))
                return
            }
            let command = request["input"]["tool_input"]["command"].string ?? ""
            let inspection = policy.inspection(command: command, cwd: cwd, temporaryRoot: boundaryTemporary, allowSettingsProposal: false)
            switch inspection.decision {
            case .allow:
                await sendControlResponse(.object([:]))
            case .ask:
                onCapability(.init(tool: "Bash", capability: .shell, target: command, decision: .hookDenied, reason: inspection.reason))
                let reason = policy.boundary ? ClaudeIntegration.unattendedAskListRefusal() : ClaudeIntegration.unattendedRefusal(allowSettingsProposal: false)
                await sendControlResponse(.object([
                    "hookSpecificOutput": .object([
                        "hookEventName": .string("PreToolUse"),
                        "permissionDecision": .string("deny"),
                        "permissionDecisionReason": .string(reason),
                    ])
                ]))
            case .deny(let reason):
                onCapability(.init(tool: "Bash", capability: .shell, target: command, decision: .hookDenied, reason: inspection.reason))
                await sendControlResponse(.object([
                    "hookSpecificOutput": .object([
                        "hookEventName": .string("PreToolUse"),
                        "permissionDecision": .string("deny"),
                        "permissionDecisionReason": .string(reason),
                    ])
                ]))
            }
            return
        }

        guard subtype == "can_use_tool" else {
            await wire.close()
            return
        }

        let name = request["tool_name"].string ?? ""
        let input = request["input"]
        let capability = ClaudeIntegration.capability(tool: name, input: input, cwd: cwd)
        let target = ClaudeIntegration.target(tool: name, input: input)
        let profile = policy.profile

        func allow(_ reason: String) async {
            onCapability(.init(tool: name, capability: capability, target: target, decision: .allowed, source: "can_use_tool", stage: .responded, reason: reason))
            await sendControlResponse(.object(["behavior": .string("allow"), "updatedInput": input]))
        }

        func deny(_ message: String, _ decision: AgentCapabilityRecord.Decision = .denied, reason: String) async {
            onCapability(.init(tool: name, capability: capability, target: target, decision: decision, source: "can_use_tool", stage: .responded, reason: reason))
            await sendControlResponse(.object(["behavior": .string("deny"), "message": .string(message)]))
        }

        if name == "AskUserQuestion" {
            await deny(L10n.text("Воркер не может задавать интерактивные вопросы пользователю.",
                                 "The coding worker cannot ask interactive user questions."),
                       .unsupportedTool, reason: "unsupportedTool")
            return
        }

        guard policy.permits(tool: name) else {
            await deny(L10n.text("Неподдерживаемый запрос", "Unsupported request"), .unsupportedTool, reason: "unsupportedTool")
            return
        }

        switch name {
        case "Read", "Glob", "Grep", "Write", "Edit":
            let writing = ["Write", "Edit"].contains(name)
            if profile.filesystem != .unrestricted, let path = input["file_path"].string ?? input["path"].string {
                let roots = writing ? policy.writableRoots : policy.readableRoots
                let inProject = ClaudeIntegration.isWithinProject(path, cwd: cwd)
                let temporaryRoots = policy.boundary ? [boundaryTemporary].compactMap { $0 } : ClaudeLaunchPolicy.temporaryRoots
                let temporary = (policy.sandbox != nil || policy.boundary) && profile.filesystem != .readOnly
                    && temporaryRoots.contains { ClaudeIntegration.isWithinProject(path, cwd: $0) }
                let inside = inProject || roots.contains { ClaudeIntegration.isWithinProject(path, cwd: $0) } || (!writing && (ClaudeLaunchPolicy.isAttachment(path) || ClaudeLaunchPolicy.isSharedSkill(path))) || temporary
                guard inside else {
                    if policy.boundary {
                        await deny(ClaudeIntegration.outsideBoundaryRefusal(
                            path, writing: writing, temporaryDirectory: boundaryTemporary, writableRoots: policy.writableRoots,
                            allowSettingsProposal: false), reason: "outsideBoundary")
                    } else {
                        await deny(ClaudeIntegration.unattendedRefusal(allowSettingsProposal: false), reason: "outsideRoots")
                    }
                    return
                }
                if policy.closesEnvFile(path, writing: writing, cwd: cwd) {
                    await deny(ClaudeIntegration.envFileRefusal(path, writing: writing), reason: "secretEnvFile")
                    return
                }
                if profile.projectWrites == .silent || !writing {
                    await allow(policy.boundary ? "boundary" : temporary ? "sandboxed" : "roleAllows")
                    return
                }
                await deny(ClaudeIntegration.unattendedRefusal(allowSettingsProposal: false), reason: "unattended")
            } else if profile.filesystem == .unrestricted {
                await allow("unrestricted")
            } else {
                await deny(ClaudeIntegration.unattendedRefusal(allowSettingsProposal: false), reason: "unattended")
            }
        case "Bash":
            guard profile.shell == .on || profile.filesystem == .unrestricted else {
                await deny(ClaudeIntegration.shellOffRefusal(), reason: "shellOff")
                return
            }
            if profile.filesystem == .unrestricted && !policy.boundary && policy.sandbox == nil {
                await allow("unrestricted")
                return
            }
            if policy.boundary {
                let command = input["command"].string ?? ""
                let inspection = policy.inspection(command: command, cwd: cwd, temporaryRoot: boundaryTemporary, allowSettingsProposal: false)
                switch inspection.decision {
                case .allow: await allow("boundary")
                case .deny(let message): await deny(message, reason: inspection.reason ?? "denyList")
                case .ask: await deny(ClaudeIntegration.unattendedAskListRefusal(), reason: "roleAsk")
                }
                return
            }
            if policy.sandbox != nil {
                let command = input["command"].string ?? ""
                guard input["dangerouslyDisableSandbox"].bool == true else {
                    await allow("sandboxed")
                    return
                }
                if policy.trusts(command, cwd: cwd) {
                    await allow("trusted")
                    return
                }
                let reason = "disableSandboxRequested:" + (policy.trustRejection(command, cwd: cwd) ?? "untrusted")
                await deny(ClaudeIntegration.unattendedRefusal(outsideSandbox: true, allowSettingsProposal: false), reason: reason)
                return
            }
            await deny(ClaudeIntegration.unattendedRefusal(allowSettingsProposal: false), reason: "unattended")
        case "WebFetch", "WebSearch":
            if profile.network || (name == "WebSearch" && profile.webSearch) {
                await allow("roleAllows")
            } else {
                await deny(ClaudeIntegration.unattendedRefusal(allowSettingsProposal: false), reason: "network")
            }
        case "SendMessage":
            if profile.filesystem == .unrestricted {
                await allow("unrestricted")
            } else if ClaudeIntegration.ownSubagent(input["to"].string ?? "", started: subagents.startedIDs) {
                await allow("roleAllows")
            } else {
                await deny(ClaudeIntegration.sendRefusal(), reason: "notOwnSubagent")
            }
        default:
            if name.hasPrefix("mcp__switchboard_chats__") || policy.projectServer(of: name) != nil {
                await allow("roleAllows")
            } else if profile.filesystem == .unrestricted {
                await allow("unrestricted")
            } else {
                await deny(ClaudeIntegration.unattendedRefusal(allowSettingsProposal: false), reason: "unattended")
            }
        }
    }

    public static func looksLikeAuthError(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("authentication_failed")
            || lower.contains("invalid api key")
            || lower.contains("not logged in")
            || lower.contains("please run /login")
            || lower.contains("oauth token has expired")
            || lower.contains("401 unauthorized")
    }

    /// `git status --short` and `git diff --stat` of the workspace, each bounded to 5 seconds.
    public static func captureGitSummary(cwd: String) async -> (files: [String], stat: String) {
        await Task.detached(priority: .utility) {
            func runGit(_ args: [String]) -> String {
                let process = Process()
                let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                process.arguments = ["--no-optional-locks", "-C", cwd] + args
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch { return "" }
                let deadline = DispatchTime.now() + 5
                // Drained while git runs: a full pipe (64 KB) would block git until the deadline.
                let output = OSAllocatedUnfairLock(initialState: Data())
                let drained = DispatchSemaphore(value: 0)
                let reader = pipe.fileHandleForReading
                DispatchQueue.global(qos: .utility).async {
                    let data = reader.readDataToEndOfFile()
                    output.withLock { $0 = data }
                    drained.signal()
                }
                guard drained.wait(timeout: deadline) == .success else {
                    process.terminate()
                    return ""
                }
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { return "" }
                return String(decoding: output.withLock { $0 }, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let statusRaw = runGit(["status", "--short"])
            let files = statusRaw
                .split(whereSeparator: \.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let stat = runGit(["diff", "--stat"])
            return (files, stat)
        }.value
    }
}

/// The worker's own messages, tool calls and results as bounded, redacted steps. Frames of its sub-agents stay out.
private struct CodingWorkerSteps {
    /// Longest input or output text that is scanned for secrets; what is shown is much shorter.
    static let scanLimit = 32_000, diffLimit = 6000
    private(set) var steps: [AgentSubagent.Step] = []
    private(set) var dropped = 0
    private(set) var pending: [AgentSubagent.PendingTool] = []
    private var messages = 0

    mutating func observeAssistant(_ content: [JSONValue]) {
        for part in content {
            switch part["type"].string {
            case "text":
                guard let text = part["text"].string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                messages += 1
                append(.init(id: "text:\(messages)", kind: .text, text: Self.clean(text, limit: ClaudeSubagentTracker.textLimit)))
            case "tool_use":
                let name = part["name"].string ?? "", id = part["id"].string ?? UUID().uuidString
                // Redacted first: titles and summaries made from the input are already shortened.
                let input = Self.redacted(part["input"])
                var call = ClaudeToolCalls.toolCall(id: id, name: name, input: input)
                call.title = ClaudeSubagentTracker.clip(call.title, ClaudeSubagentTracker.textLimit)
                call.content = call.content.map(Self.bounded)
                append(.init(id: id, kind: .tool, text: ClaudeSubagentTracker.toolLine(name, input: input), toolCall: call))
                if !pending.contains(where: { $0.id == id }) {
                    pending.append(.init(id: id, name: name, timeout: ClaudeSubagentTracker.timeout(input)))
                }
            default: break
            }
        }
    }

    /// Returns true when `content` held a tool result.
    mutating func observeResults(_ content: [JSONValue]) -> Bool {
        var changed = false
        for part in content where part["type"].string == "tool_result" {
            let id = part["tool_use_id"].string ?? UUID().uuidString, isError = part["is_error"].bool == true
            if let index = steps.firstIndex(where: { $0.id == id }) {
                steps[index].toolCall?.status = isError ? .failed : .completed
            }
            append(.init(id: id + ":result", kind: .result,
                         text: Self.clean(ClaudeIntegration.toolResultText(part["content"]), limit: ClaudeSubagentTracker.resultLimit),
                         isError: isError))
            pending.removeAll { $0.id == id }
            changed = true
        }
        return changed
    }

    private mutating func append(_ step: AgentSubagent.Step) {
        if let existing = steps.firstIndex(where: { $0.id == step.id }) { steps[existing] = step; return }
        steps.append(step)
        let overflow = steps.count - ClaudeSubagentTracker.stepLimit
        if overflow > 0 { steps.removeFirst(overflow); dropped += overflow }
    }

    private static func clean(_ text: String, limit: Int) -> String {
        ClaudeSubagentTracker.clip(CodingWorkerRedaction.redact(String(text.prefix(scanLimit))), limit)
    }
    private static func redacted(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let text): .string(CodingWorkerRedaction.redact(String(text.prefix(scanLimit))))
        case .array(let values): .array(values.map(redacted))
        case .object(let fields): .object(Dictionary(uniqueKeysWithValues: fields.map { key, value in
            if case .string = value, CodingWorkerRedaction.isSensitiveKey(key) { return (key, .string(CodingWorkerRedaction.placeholder)) }
            return (key, redacted(value))
        }))
        case .number, .bool, .null: value
        }
    }
    private static func bounded(_ content: AgentToolCall.Content) -> AgentToolCall.Content {
        func clip(_ text: String) -> String { ClaudeSubagentTracker.clip(text, diffLimit) }
        return switch content {
        case .text(let text): .text(clip(text))
        case .diff(let diff): .diff(.init(path: diff.path, oldText: diff.oldText.map(clip), newText: clip(diff.newText), line: diff.line))
        case .terminal(let terminal): .terminal(.init(command: terminal.command.map(clip), output: clip(terminal.output), exitCode: terminal.exitCode))
        }
    }
}
