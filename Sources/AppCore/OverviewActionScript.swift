import AgentContract
import Darwin
import Foundation

/// One run of a project's Overview action script (PERMISSIONS.md section 4): a fixed file from the project settings, started
/// without a shell inside the project's external boundary with the role of its background jobs. It never runs outside the
/// boundary, and a run is never repeated.
public struct OverviewActionScript: Sendable {
    public static let timeout: TimeInterval = 30
    static let errorLimit = 600

    /// The JSON object the script reads from standard input. `input` is the approved text or the chosen option's ID.
    public struct Request: Encodable, Equatable, Sendable {
        public let requestID: String, cardID: String, actionID: String, input: String?
        public init(requestID: String, cardID: String, actionID: String, input: String?) {
            self.requestID = requestID; self.cardID = cardID; self.actionID = actionID; self.input = input
        }
        enum CodingKeys: String, CodingKey { case requestID = "request_id", cardID = "card_id", actionID = "action_id", input }
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(requestID, forKey: .requestID); try container.encode(cardID, forKey: .cardID)
            try container.encode(actionID, forKey: .actionID)
            // The contract always has the key; a missing value is null.
            try container.encode(input, forKey: .input)
        }
    }

    /// Why nothing was started.
    public enum Refusal: Error, Equatable, Sendable {
        case noScript, badPath(String), notFound(String), noShell, boundary(ExternalSandboxPlanner.Ineligible)

        public var message: String {
            switch self {
            case .noScript: L10n.text("В настройках проекта не указан скрипт действий.", "The project settings name no action script.")
            case .badPath(let path): L10n.text("Путь к скрипту действий должен вести внутрь проекта: \(path).", "The action script path must stay inside the project: \(path).")
            case .notFound(let path): L10n.text("Скрипт действий не найден или это не обычный файл: \(path).", "The action script was not found or is not a regular file: \(path).")
            case .noShell: L10n.text("Роль фоновых задач проекта не разрешает команды. Её можно сменить: Настройки проекта → Что можно агентам.",
                                             "The project's role for background jobs does not allow commands. You can change it in Project settings → What agents may do.")
            case .boundary(let reason): L10n.text("Скрипт работает только внутри внешней границы, а она недоступна: \(reason.description()).",
                                                  "The script runs only inside the external boundary, which is unavailable: \(reason.description()).")
            }
        }
    }

    public enum Outcome: Equatable, Sendable {
        case succeeded
        /// The script or its launch reported an error; by the contract nothing was applied.
        case failed(String)
        /// The process never started.
        case notStarted(String)
        /// Stopped by the time limit or a signal: nobody knows what it applied.
        case unknown(String)
    }

    let launch: ExternalSandboxLaunch
    let script: String
    let project: String

    /// `profile` is the job role's profile. An audit role runs as written here: this path has no unrestricted fallback.
    public static func prepare(project: Project, profile: AgentPermissionProfile, helper: Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>,
                               resources: URL?) -> Result<OverviewActionScript, Refusal> {
        let path = (project.overview?.actionScript ?? OverviewModule.defaultActionScript)
        guard !path.isEmpty else { return .failure(.noScript) }
        guard let parts = OverviewModule.components(path) else { return .failure(.badPath(path)) }
        let root = URL(fileURLWithPath: project.path).standardizedFileURL.resolvingSymlinksInPath().path
        let script = root + "/" + parts.joined(separator: "/")
        var info = stat()
        // A link in any part of the path would make the settings name another file than the one that runs.
        guard URL(fileURLWithPath: script).resolvingSymlinksInPath().path == script, lstat(script, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return .failure(.notFound(path)) }
        var profile = profile
        profile.audit = false
        guard profile.shell == .on else { return .failure(.noShell) }
        let id = "action-" + UUID().uuidString.lowercased().prefix(8)
        // The planner grants the "provider home" writable; for a script that is its own temporary folder, nothing more.
        var input = ExternalSandboxPlanner.Input(
            project: root, profile: profile,
            providerHome: ExternalSandboxLocations.workers.appendingPathComponent(id + "/tmp", isDirectory: true),
            providerExecutable: URL(fileURLWithPath: "/usr/bin/env"), resources: resources, workerID: id)
        input.attachmentDirectories = []
        input.appServers = false; input.mediateProcessList = true; input.commandInventory = true
        switch ExternalSandboxPlanner.plan(input, helper: helper) {
        case .failure(let reason): return .failure(.boundary(reason))
        case .success(let plan):
            guard case .success(let verified) = helper else { return .failure(.noScript) }
            return .success(.init(launch: .init(plan: plan, helper: verified), script: script, project: root))
        }
    }

    /// Runs once and never throws the result away: whatever is not a clear success or a clear error is `unknown`.
    public func run(_ request: Request, timeout: TimeInterval = Self.timeout) async -> Outcome {
        let plan = launch.plan, label = "overview:" + request.requestID
        let child = Process()
        let errors = plan.worker.appendingPathComponent("stderr")
        do {
            try SandboxSharedFiles.write { try plan.materialize() }
            // Files instead of pipes: a script that does not read or a child that keeps running cannot block the app.
            let input = plan.worker.appendingPathComponent("request.json")
            try JSONEncoder().encode(request).write(to: input)
            try Data().write(to: errors)
            child.standardInput = try FileHandle(forReadingFrom: input)
            child.standardError = try FileHandle(forWritingTo: errors)
        } catch {
            plan.removeWorkerFolder()
            return .notStarted(error.localizedDescription)
        }
        defer { plan.removeWorkerFolder() }
        // A Python file runs with the project's Python, so it needs no executable bit; anything else starts by itself.
        let python = script.hasSuffix(".py")
        let command = launch.command(provider: URL(fileURLWithPath: python ? "/usr/bin/env" : script), arguments: python ? ["python3", script] : [])
        child.executableURL = command.executable
        child.arguments = command.arguments
        child.currentDirectoryURL = URL(fileURLWithPath: project)
        child.standardOutput = FileHandle.nullDevice
        child.environment = environment(label: label)
        ProcessSweeper.shared.begin(chat: label)
        defer { ProcessSweeper.shared.end(chat: label) }
        do { try child.run() } catch { return .notStarted(error.localizedDescription) }
        let deadline = Date().addingTimeInterval(timeout)
        while child.isRunning {
            if Date() > deadline || Task.isCancelled {
                ProcessGroupTerminator.terminate(group: child.processIdentifier)
                return .unknown(L10n.text("Скрипт не завершился за \(Int(timeout)) с и был остановлен.", "The script did not finish within \(Int(timeout)) s and was stopped."))
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard child.terminationReason == .exit else {
            return .unknown(L10n.text("Скрипт остановлен сигналом \(child.terminationStatus).", "The script was stopped by signal \(child.terminationStatus)."))
        }
        guard child.terminationStatus != 0 else { return .succeeded }
        let text = Self.tail(errors)
        return .failed(text.isEmpty ? L10n.text("Скрипт завершился с кодом \(child.terminationStatus).", "The script exited with code \(child.terminationStatus).") : text)
    }

    /// Only what a command-line tool needs: the app's own environment may hold more than the project should see.
    private func environment(label: String) -> [String: String] {
        let own = ProcessInfo.processInfo.environment
        var result = own.filter { ["HOME", "USER", "LOGNAME", "LANG", "SHELL"].contains($0.key) }
        result["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        result.merge(launch.plan.environment) { _, new in new }
        result.merge(ProcessLabels.environment(chat: label)) { _, new in new }
        return result
    }

    private static func tail(_ file: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 4096 ? size - 4096 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > errorLimit ? "…" + text.suffix(errorLimit) : text
    }
}
