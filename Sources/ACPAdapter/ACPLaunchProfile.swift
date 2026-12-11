import Foundation
import AgentContract
import ContextCore

/// How to start one ACP agent and which of its builds this adapter was verified on. The integration is generic; everything
/// agent-specific lives here (the executable, its arguments, the isolated home, the environment and the verified versions).
public struct ACPLaunchProfile: Sendable {
    /// Agent identity for drift records and the connection ID.
    public let agent: AgentID
    public let connection: AgentConnectionID
    /// Product name in diagnostics ("Gemini CLI").
    public let productName: String
    /// Arguments passed to the agent executable, given the app's home folder for this agent.
    public let launchArguments: @Sendable (_ home: URL) -> [String]
    /// Executable candidates for an app-owned home, in order; the first existing executable file wins.
    public let candidates: @Sendable (_ home: URL, _ environment: [String: String]) -> [String]
    /// The agent's environment: the inherited one with credentials and redirections removed, plus the isolated home.
    public let environment: @Sendable (_ home: URL, _ executable: URL, _ inherited: [String: String]) -> [String: String]
    /// Creates the isolated home and any app-owned defaults inside it. Never touches the user's own agent state.
    public let prepareHome: @Sendable (_ home: URL) throws -> Void
    /// `agentInfo.version` values from `initialize` the adapter was verified on (`AgentVersionPolicy`).
    public let verifiedVersions: [String]
    /// The agent-type auth method used for sign-in when the agent advertises several.
    public let signInMethod: String?
    /// Role properties the agent needs beyond prompts. A restriction the adapter can only hope the agent honours
    /// (no network, a confined shell) is refused instead of being promised; the descriptor carries it, so the app
    /// refuses the role before sending.
    public let roleRequirements: Set<AgentRoleRequirement>
    /// Role rules this adapter enforces itself (`AgentPermissionSupport.enforced`).
    public let enforcedRules: Set<AgentPermissionRule>
    /// Eligible restricted chats run in dedicated per-chat worker processes under the external boundary (`nono`).
    public let supportsExternalBoundary: Bool
    /// Reads the account's usage limits outside ACP (the protocol has none), with the agent's own executable, environment
    /// and home; nil for an agent that reports no limits. One run per request, never a model call.
    public let limits: (@Sendable (_ executable: URL, _ environment: [String: String], _ home: URL) async throws -> AccountLimits)?
    /// Optional path to the agent's native JSONL session transcript under `home`, read incrementally during active turns
    /// when the ACP wire omits usage, compaction or subagent/background-task updates.
    public let nativeTranscript: (@Sendable (_ home: URL, _ sessionID: String) -> URL?)?
    /// Optional session-scoped directory where the agent saves generated images (e.g. Antigravity's `brain/<session>`).
    public let generatedImagesDirectory: (@Sendable (_ home: URL, _ sessionID: String) -> URL?)?
    /// Known context window size in tokens for a model identifier, or nil when unknown.
    public let contextWindow: (@Sendable (_ model: String) -> Int?)?
    /// After `session/load`, updates for the session are dropped until it stays quiet this long (history replay).
    public let replaySettle: Duration
    /// How long a cancelled turn may take to answer before the process is stopped and the turn reported as uncertain.
    public let cancelGrace: Duration
    public let startupTimeout: Duration
    public let sessionTimeout: Duration
    public let signInTimeout: Duration

    /// Static arguments form (ignores `home`).
    public var arguments: [String] { launchArguments(URL(fileURLWithPath: "/")) }

    public init(agent: AgentID, connection: AgentConnectionID, productName: String,
                launchArguments: @escaping @Sendable (URL) -> [String],
                candidates: @escaping @Sendable (URL, [String: String]) -> [String],
                environment: @escaping @Sendable (URL, URL, [String: String]) -> [String: String],
                prepareHome: @escaping @Sendable (URL) throws -> Void = ACPLaunchProfile.createHome,
                verifiedVersions: [String], signInMethod: String? = nil,
                roleRequirements: Set<AgentRoleRequirement> = [],
                enforcedRules: Set<AgentPermissionRule> = [],
                supportsExternalBoundary: Bool = false,
                limits: (@Sendable (URL, [String: String], URL) async throws -> AccountLimits)? = nil,
                nativeTranscript: (@Sendable (URL, String) -> URL?)? = nil,
                generatedImagesDirectory: (@Sendable (URL, String) -> URL?)? = nil,
                contextWindow: (@Sendable (String) -> Int?)? = nil,
                replaySettle: Duration = .milliseconds(300), cancelGrace: Duration = .seconds(30),
                startupTimeout: Duration = .seconds(60), sessionTimeout: Duration = .seconds(120), signInTimeout: Duration = .seconds(600)) {
        self.agent = agent; self.connection = connection; self.productName = productName; self.launchArguments = launchArguments
        self.candidates = candidates; self.environment = environment; self.prepareHome = prepareHome
        self.verifiedVersions = verifiedVersions; self.signInMethod = signInMethod; self.roleRequirements = roleRequirements
        self.enforcedRules = enforcedRules; self.supportsExternalBoundary = supportsExternalBoundary
        self.limits = limits; self.nativeTranscript = nativeTranscript; self.generatedImagesDirectory = generatedImagesDirectory
        self.contextWindow = contextWindow
        self.replaySettle = replaySettle; self.cancelGrace = cancelGrace
        self.startupTimeout = startupTimeout; self.sessionTimeout = sessionTimeout; self.signInTimeout = signInTimeout
    }

    public init(agent: AgentID, connection: AgentConnectionID, productName: String, arguments: [String],
                candidates: @escaping @Sendable (URL, [String: String]) -> [String],
                environment: @escaping @Sendable (URL, URL, [String: String]) -> [String: String],
                prepareHome: @escaping @Sendable (URL) throws -> Void = ACPLaunchProfile.createHome,
                verifiedVersions: [String], signInMethod: String? = nil,
                roleRequirements: Set<AgentRoleRequirement> = [],
                enforcedRules: Set<AgentPermissionRule> = [],
                supportsExternalBoundary: Bool = false,
                limits: (@Sendable (URL, [String: String], URL) async throws -> AccountLimits)? = nil,
                nativeTranscript: (@Sendable (URL, String) -> URL?)? = nil,
                generatedImagesDirectory: (@Sendable (URL, String) -> URL?)? = nil,
                contextWindow: (@Sendable (String) -> Int?)? = nil,
                replaySettle: Duration = .milliseconds(300), cancelGrace: Duration = .seconds(30),
                startupTimeout: Duration = .seconds(60), sessionTimeout: Duration = .seconds(120), signInTimeout: Duration = .seconds(600)) {
        self.init(agent: agent, connection: connection, productName: productName, launchArguments: { _ in arguments },
                  candidates: candidates, environment: environment, prepareHome: prepareHome, verifiedVersions: verifiedVersions,
                  signInMethod: signInMethod, roleRequirements: roleRequirements, enforcedRules: enforcedRules,
                  supportsExternalBoundary: supportsExternalBoundary, limits: limits, nativeTranscript: nativeTranscript,
                  generatedImagesDirectory: generatedImagesDirectory, contextWindow: contextWindow, replaySettle: replaySettle,
                  cancelGrace: cancelGrace, startupTimeout: startupTimeout, sessionTimeout: sessionTimeout, signInTimeout: signInTimeout)
    }

    public static let createHome: @Sendable (URL) throws -> Void = { home in
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// The first candidate that is an executable regular file (or a link to one). Relative PATH entries are never used.
    public func executable(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        let found = candidates(home, environment).first { path in
            var directory: ObjCBool = false
            return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &directory)
                && !directory.boolValue && FileManager.default.isExecutableFile(atPath: path)
        }
        guard let found else {
            throw ClientFailure(L10n.text("\(productName) не найден. Установи его, затем подключись снова.",
                                          "\(productName) was not found. Install it, then connect again."))
        }
        return URL(fileURLWithPath: found)
    }

    /// The inherited environment without the variables that select another account, key, endpoint or state folder, with
    /// a PATH an app started from Finder lacks (the executable's folder and Homebrew first) and the instance label.
    static func environment(inherited: [String: String], executable: URL, removedPrefixes: [String], removedKeys: Set<String>) -> [String: String] {
        var result = inherited.filter { key, _ in
            !removedKeys.contains(key) && !removedPrefixes.contains { key.hasPrefix($0) }
        }
        let paths = [executable.resolvingSymlinksInPath().deletingLastPathComponent().path, executable.deletingLastPathComponent().path,
                     "/opt/homebrew/bin", "/usr/local/bin"] + (inherited["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        var seen = Set<String>()
        result["PATH"] = paths.filter { $0.hasPrefix("/") && seen.insert($0).inserted }.joined(separator: ":")
        // One engine serves every chat of the agent, so only the instance label applies (swept at quit and next launch).
        result.merge(ProcessLabels.environment()) { _, new in new }
        return result
    }

    /// PATH entries of an environment that are absolute, as executable candidates named `name`.
    public static func pathCandidates(_ name: String, environment: [String: String]) -> [String] {
        (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/\(name)" }
    }
}
