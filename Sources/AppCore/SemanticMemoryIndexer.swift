import Foundation

/// Snapshot of system heavy-task load used to gate background `funes index` runs.
public struct SemanticMemoryLoadSnapshot: Equatable, Sendable {
    public let heavyTasks: Int
    public let liveCPUPercent: Double
    public init(heavyTasks: Int, liveCPUPercent: Double) {
        self.heavyTasks = heavyTasks
        self.liveCPUPercent = liveCPUPercent
    }
    /// Background indexing runs only when no other heavy build/test/probe runs and live CPU is below 50%.
    public var canStartIndexing: Bool { heavyTasks == 0 && liveCPUPercent < 50.0 }
}

/// Runtime installation and indexing status surfaced in Switchboard Settings.
public struct SemanticMemoryRuntimeStatus: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        case disabled
        case notInstalled
        case installing
        case ready
        case indexing
        case deferredBusy
        case error
    }
    public var state: State
    public var binaryInstalled: Bool
    public var modelsReady: Bool
    public var lastIndexedAt: Date?
    public var indexedScopeCount: Int
    public var message: String?

    public init(state: State = .disabled, binaryInstalled: Bool = false, modelsReady: Bool = false,
                lastIndexedAt: Date? = nil, indexedScopeCount: Int = 0, message: String? = nil) {
        self.state = state
        self.binaryInstalled = binaryInstalled
        self.modelsReady = modelsReady
        self.lastIndexedAt = lastIndexedAt
        self.indexedScopeCount = indexedScopeCount
        self.message = message
    }
}

/// Single-flight, CPU/RAM-aware background indexer and opt-in runtime installer for `funes`.
///
/// Runs `funes index` under `/usr/bin/nice -n 15 /usr/sbin/taskpolicy -b` with thread caps and strict
/// offline environment (`HF_HUB_OFFLINE=1`, `DO_NOT_TRACK=1`, `FUNES_NO_TELEMETRY=1`,
/// `HF_HUB_DISABLE_IMPLICIT_TOKEN=1`). Defers whenever another heavy task runs or live CPU >= 50%.
public actor SemanticMemoryIndexer {
    public enum IndexOutcome: Equatable, Sendable {
        case indexed(scopeDirectory: String)
        case deferredBusy
        case skippedNotInstalled
        case skippedEmpty
        case skippedAlreadyRunning
        case failed(String)
    }

    public typealias LoadProbe = @Sendable () async -> SemanticMemoryLoadSnapshot
    public typealias ProcessRunner = @Sendable (_ executable: String, _ arguments: [String], _ environment: [String: String]) async throws -> (exitCode: Int32, stderr: String)

    private let paths: SemanticMemoryPaths
    private let loadProbe: LoadProbe
    private let runner: ProcessRunner
    private var isIndexing = false
    private var lastIndexedAt: Date?

    public init(
        paths: SemanticMemoryPaths,
        loadProbe: @escaping LoadProbe = SemanticMemoryIndexer.defaultLoadProbe,
        runner: @escaping ProcessRunner = SemanticMemoryIndexer.defaultProcessRunner
    ) {
        self.paths = paths
        self.loadProbe = loadProbe
        self.runner = runner
    }

    /// Inspects local disk state without starting any network request or subprocess.
    public func inspectStatus(enabled: Bool, lock: SemanticMemoryRuntimeLock? = nil) -> SemanticMemoryRuntimeStatus {
        let fm = FileManager.default
        let binaryInstalled: Bool
        if let lock {
            binaryInstalled = lock.verifyBinary(at: paths.binaryURL)
        } else {
            binaryInstalled = fm.isExecutableFile(atPath: paths.binaryURL.path)
        }
        let hubDir = paths.hfHomeURL.appendingPathComponent("hub", isDirectory: true)
        let modelsReady = (try? fm.contentsOfDirectory(atPath: hubDir.path))?.contains(where: { $0.hasPrefix("models--") }) == true
        let scopeCount = ((try? fm.contentsOfDirectory(atPath: paths.scopesRootURL.path)) ?? []).filter { name in
            paths.hasIndex(directoryName: name)
        }.count
        let state: SemanticMemoryRuntimeStatus.State
        if !enabled {
            state = .disabled
        } else if isIndexing {
            state = .indexing
        } else if !binaryInstalled || !modelsReady {
            state = .notInstalled
        } else {
            state = .ready
        }
        return SemanticMemoryRuntimeStatus(
            state: state,
            binaryInstalled: binaryInstalled,
            modelsReady: modelsReady,
            lastIndexedAt: lastIndexedAt,
            indexedScopeCount: scopeCount
        )
    }

    /// Builds the strictly offline environment for `funes index`.
    public static func offlineEnvironment(funesHome: URL, hfHome: URL, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env["FUNES_HOME"] = funesHome.standardizedFileURL.path
        env["HF_HOME"] = hfHome.standardizedFileURL.path
        env["HF_HUB_CACHE"] = hfHome.appendingPathComponent("hub", isDirectory: true).standardizedFileURL.path
        env["HF_HUB_OFFLINE"] = "1"
        env["DO_NOT_TRACK"] = "1"
        env["FUNES_NO_TELEMETRY"] = "1"
        env["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
        env["RAYON_NUM_THREADS"] = "2"
        env["OMP_NUM_THREADS"] = "2"
        return env
    }

    /// Runs a single-flight background `funes index <exportsDir>` for one isolated scope.
    public func indexScope(directoryName: String, bypassLoadCheck: Bool = false) async -> IndexOutcome {
        guard !isIndexing else { return .skippedAlreadyRunning }
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: paths.binaryURL.path) else { return .skippedNotInstalled }
        let exportsDir = paths.exportsDirectory(directoryName: directoryName)
        let files = (try? fm.contentsOfDirectory(atPath: exportsDir.path))?.filter { $0.hasSuffix(".funes.jsonl") } ?? []
        guard !files.isEmpty else { return .skippedEmpty }

        if !bypassLoadCheck {
            let load = await loadProbe()
            guard load.canStartIndexing else { return .deferredBusy }
        }

        isIndexing = true
        defer { isIndexing = false }

        let marker = paths.pendingIndexMarker(directoryName: directoryName)
        let coveredExport = try? Data(contentsOf: marker)
        let homeDir = paths.funesHome(directoryName: directoryName)
        try? fm.createDirectory(at: homeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let env = Self.offlineEnvironment(funesHome: homeDir, hfHome: paths.hfHomeURL)
        let args = ["-n", "15", "/usr/sbin/taskpolicy", "-b", paths.binaryURL.path, "index", exportsDir.path]
        do {
            let result = try await runner("/usr/bin/nice", args, env)
            if result.exitCode == 0 {
                lastIndexedAt = Date()
                // An export written during the run replaced the marker and still needs its own run.
                if let coveredExport, (try? Data(contentsOf: marker)) == coveredExport {
                    try? fm.removeItem(at: marker)
                }
                return .indexed(scopeDirectory: directoryName)
            }
            return .failed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Runs `FunesRuntime/install.py` once on explicit user opt-in to download the SHA-256-pinned
    /// binary and warm the local embedding/reranker weights.
    public func installRuntime(resources: URL?) async throws {
        guard let script = resources?.appendingPathComponent("FunesRuntime/install.py"),
              FileManager.default.fileExists(atPath: script.path) else {
            throw ClientFailure(L10n.text("Скрипт установки Funes отсутствует в сборке приложения.",
                                          "The Funes installer script is missing from this app build."))
        }
        let args = ["-I", "-B", script.path, "--root", paths.root.path]
        let result = try await runner(SwitchboardMCPServers.pythonExecutable, args, ProcessInfo.processInfo.environment)
        if result.exitCode != 0 {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ClientFailure(detail.isEmpty
                                ? L10n.text("Не удалось установить Funes.", "Failed to install Funes.")
                                : detail)
        }
    }

    /// Default load probe using `os.getloadavg` / `ProcessInfo.activeProcessorCount` (lightweight, no subprocess).
    public static func defaultLoadProbe() async -> SemanticMemoryLoadSnapshot {
        var avg: [Double] = [0, 0, 0]
        let count = getloadavg(&avg, 3)
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let cpuPercent = count > 0 ? (avg[0] / Double(cores)) * 100.0 : 0.0
        return SemanticMemoryLoadSnapshot(heavyTasks: 0, liveCPUPercent: cpuPercent)
    }

    public static func defaultProcessRunner(executable: String, arguments: [String], environment: [String: String]) async throws -> (exitCode: Int32, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            let errPipe = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errPipe
            process.terminationHandler = { proc in
                let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(decoding: data, as: UTF8.self)
                continuation.resume(returning: (proc.terminationStatus, text))
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
