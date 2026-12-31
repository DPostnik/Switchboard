import Foundation
import AgentContract
import AppCore

/// Google Antigravity CLI over ACP: `antigravity acp` (the `agy acp` of Google's docs), which serves a Google AI Pro or
/// Ultra subscription.
///
/// Checked on the 1.6.2 binary without sign-in (2026-12-22): `--version` prints `1.6.2`; `initialize` answers
/// protocolVersion 1, `agentInfo.version` 1.6.2, the agent-type auth methods `oauth-personal`, `gemini-api-key` and
/// `agent-platform`, `auth.logout`, `loadSession`, session resume/fork and `_meta.antigravity.systemPrompt.append`;
/// `session/new` answers -32000 "Authentication required".
///
/// Dedicated Switchboard profile (updated 2026-12-08, verified on 1.6.2 2026-12-22, PERMISSIONS.md): `--gemini-dir <home>/.gemini` keeps all
/// Antigravity settings, sessions and state under `Switchboard/antigravity/.gemini/`, and
/// `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true` stores OAuth tokens in `<home>/.gemini/antigravity-cli/antigravity-oauth-token`
/// instead of the shared macOS login Keychain. That lets eligible restricted chats
/// run inside Switchboard's `nono` external boundary with the Keychain and `~/.gemini` closed, matching Codex's file-based
/// home isolation. Sign-in and sign-out stay local to Switchboard and never touch the user's `~/.gemini` or Keychain.
public enum AntigravityProfile {
    public static let agent = AgentID(rawValue: "antigravity")
    public static let connection = AgentConnectionID(agent: agent, id: UUID(uuidString: "F0362513-6DDA-4E2A-9F74-807F29BCE004")!)
    /// `agentInfo.version` builds verified live (1.6.2 verified 2026-12-22; 1.5.26 kept verified so existing installs
    /// stay connected until the user clicks Update to 1.6.2 in Settings → Accounts). The first entry is the pinned install version.
    public static let verifiedVersions = ["1.6.2", "1.5.26"]
    /// Sign-in with a personal Google account in the browser, the account a Google AI subscription belongs to.
    public static let signInMethod = "oauth-personal"

    /// `~/Library/Application Support/Switchboard/antigravity/`: the app's session records and isolated `.gemini` state.
    public static var home: URL { Locations.root.appendingPathComponent("antigravity", isDirectory: true) }
    /// Isolated `.gemini` directory passed via `--gemini-dir` (1.5.26 requires an absolute path).
    public static func geminiDirectory(home: URL) -> URL { home.appendingPathComponent(".gemini", isDirectory: true) }
    /// The app's install id. Not a registry id: the registry's `antigravity-acp` is another product (the IDE extensions'
    /// server), so the install always comes from `pinnedArchive`.
    public static let catalogID = "antigravity-cli"

    /// The verified build for this Mac, from Google's release manifest (the one `antigravity.google/cli/install.sh`
    /// reads); nil on an architecture nobody verified. The archive holds the single executable `antigravity`.
    ///
    /// To update for a new Antigravity CLI release:
    /// 1. Fetch `https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_arm64.json`
    ///    (also checked nightly by `scripts/compat-check.py`).
    /// 2. Download the new `cli_mac_arm64.tar.gz`, compute `shasum -a 256`, and verify `antigravity acp` live
    ///    (`initialize`, `session/new`, `session/set_config_option`, `session/resume`, and zero protocol drift).
    /// 3. Update `verifiedVersions` and `pinnedArchive` (`archive` URL + `sha256`) below, then run `scripts/test.sh`.
    public static var pinnedArchive: AgentCatalogBinary? {
        #if arch(arm64)
        return AgentCatalogBinary(
            archive: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.2-5702762789470208/darwin-arm/cli_mac_arm64.tar.gz")!,
            sha256: "4efcdc73c64d8b4021f0eab2b448da902fad8d7398c632fc32de66964e82e59a", cmd: "./antigravity", args: baseArguments)
        #else
        return nil
        #endif
    }

    /// What a new chat starts with (user decision 2026-12-08: Neon at Medium for documentation work). Values of the
    /// session's `model` and `thought_level` options as 1.5.26 reported them on a Google AI Pro account; the agent's own
    /// defaults there were this model at `high`.
    public static let defaultModel = "gemini-4-neon"
    public static let defaultEffort = "medium"
    /// Preferred lightweight models in the Antigravity family for isolated live progress digests (user decision 2026-12-18).
    public static let progressSummaryModels = ["gemini-helium", "gemini-4-hydrogen", "gemini-4-carbon"]
    public static let progressSummaryEffort = "low"

    static let baseArguments = ["acp", "--disable-telemetry"]
    static func arguments(home: URL) -> [String] {
        baseArguments + ["--gemini-dir", geminiDirectory(home: home).path]
    }
    /// The CLI replaces its own binary otherwise; the adapter is verified on exact builds.
    public static let installCheckEnvironment = ["AGY_CLI_DISABLE_AUTO_UPDATE": "true"]

    /// Variables removed from the inherited environment: anything that selects another account, key, endpoint or provider.
    static let removedPrefixes = ["AGY_", "GEMINI_", "GOOGLE_", "CODE_ASSIST_", "OTEL_", "OTLP_"]
    static let removedKeys: Set<String> = [
        "GCLOUD_PROJECT", "CLOUD_SHELL", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN",
        // Either one makes the Google sign-in non-interactive, which fails under ACP instead of opening the browser.
        "NO_BROWSER", "CI"
    ]

    static func prepare(home: URL) throws {
        try ACPLaunchProfile.createHome(home)
        try FileManager.default.createDirectory(at: geminiDirectory(home: home), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // A shared-profile sign-in can predate the switch to isolated file storage.
        let token = geminiDirectory(home: home).appendingPathComponent("antigravity-cli/antigravity-oauth-token")
        if ACPAccountState.load(home: home)?.authenticated == true, !FileManager.default.fileExists(atPath: token.path) {
            try ACPAccountState(authenticated: false).save(home: home)
        }
    }

    static func environment(executable: URL, inherited: [String: String]) -> [String: String] {
        var result = ACPLaunchProfile.environment(inherited: inherited, executable: executable, removedPrefixes: removedPrefixes, removedKeys: removedKeys)
        result.merge(installCheckEnvironment) { _, new in new }
        // Keeps OAuth tokens in `<gemini-dir>/antigravity-cli/antigravity-oauth-token` instead of the shared login Keychain,
        // so nono workers can run with the Keychain closed and without touching the user's own `agy` login.
        result["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "true"
        result[ProcessLabels.agentKindKey] = "antigravity"
        return result
    }

    /// The Developer shape (file writes, shell and network on, prompts answered by the user or by the external boundary)
    /// and Operator. `AgentPermissionSupport.acpPromptPolicy` drops file writes and shell under the external boundary, so
    /// Reader runs there only; a role without network (Editor) stays refused.
    static let roleRequirements: Set<AgentRoleRequirement> = [.fileWrites, .shell, .network]

    /// `antigravity usage --json`, checked signed in on 1.6.2 (2026-12-22): one JSON line with `status` and
    /// `command.data.groups[]` (`name`, `buckets[]` with `id`, `window` "weekly" or "5h", `remaining_fraction` 0...1 and
    /// `reset_time` in ISO 8601, the epoch for a group never used). The command makes no model call.
    /// `usage` has no `--gemini-dir` flag; setting `HOME` to `home` makes it read `<home>/.gemini/antigravity-cli/antigravity-oauth-token`.
    static func readLimits(executable: URL, environment: [String: String], home: URL) async throws -> AccountLimits {
        var usageEnvironment = environment
        usageEnvironment["HOME"] = home.path
        let result = try await AgentCatalogProcess.run(executable, ["usage", "--json"], environment: usageEnvironment, directory: home,
                                                       timeout: 30, scratch: home)
        return try limits(from: result.output, now: Date())
    }

    static func limits(from output: String, now: Date) throws -> AccountLimits {
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("{") }),
              let root = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
              root["status"].string == "SUCCESS", case .array(let groups) = root["command"]["data"]["groups"] else {
            throw ClientFailure(L10n.text("Antigravity не сообщил лимиты.", "Antigravity reported no limits."))
        }
        let dates = ISO8601DateFormatter()
        let buckets = groups.compactMap { group -> LimitBucket? in
            guard let name = group["name"].string, case .array(let entries) = group["buckets"] else { return nil }
            let windows = entries.compactMap { entry -> LimitWindow? in
                guard let id = entry["id"].string, case .number(let fraction) = entry["remaining_fraction"], fraction.isFinite else { return nil }
                let minutes: Int? = switch entry["window"].string { case "5h": 5 * 60; case "weekly": 7 * 24 * 60; default: nil }
                let reset = entry["reset_time"].string.flatMap { dates.date(from: $0) }.flatMap { $0 > now ? $0 : nil }
                return LimitWindow(id: id, remainingPercent: min(100, max(0, Int((fraction * 100).rounded()))), durationMinutes: minutes, resetsAt: reset)
            }
            return LimitBucket(id: name, name: name, windows: windows)
        }
        return AccountLimits(buckets: buckets, ordinaryUsageAllowed: nil, fetchedAt: now)
    }

    /// The app's install folder beside the home (`<root>/agents`, `Locations.agentsHome` for the app's home).
    public static func catalogDirectory(home: URL) -> URL {
        home.deletingLastPathComponent().appendingPathComponent("agents", isDirectory: true)
    }

    /// The app's own install only: a failed or missing install never falls back to another `agy` on this Mac.
    static func candidates(home: URL) -> [String] {
        [BinaryArchiveInstaller.installedCommand(id: catalogID, directory: catalogDirectory(home: home))?.path].compactMap { $0 }
    }

    /// Session brain directory under the isolated Switchboard home for a valid UUID session ID.
    /// Antigravity's `image-generator` subagent saves generated images directly inside this folder.
    public static func sessionDirectory(home: URL, sessionID: String) -> URL? {
        guard UUID(uuidString: sessionID) != nil else { return nil }
        let brain = geminiDirectory(home: home).appendingPathComponent("antigravity-cli/brain", isDirectory: true)
        let lower = brain.appendingPathComponent(sessionID.lowercased(), isDirectory: true)
        let exact = brain.appendingPathComponent(sessionID, isDirectory: true)
        let existing = FileManager.default.fileExists(atPath: lower.path) ? lower
            : (FileManager.default.fileExists(atPath: exact.path) ? exact : nil)
        if let existing, let canonical = (try? existing.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath {
            let actual = URL(fileURLWithPath: canonical).lastPathComponent
            if actual.caseInsensitiveCompare(sessionID) == .orderedSame {
                return brain.appendingPathComponent(actual, isDirectory: true)
            }
        }
        return existing ?? lower
    }

    /// Path to Antigravity's native session transcript under the isolated Switchboard home.
    static func nativeTranscript(home: URL, sessionID: String) -> URL? {
        guard !sessionID.isEmpty, !sessionID.contains("/"), !sessionID.contains("..") else { return nil }
        let brain = geminiDirectory(home: home).appendingPathComponent("antigravity-cli/brain", isDirectory: true)
        let lower = brain.appendingPathComponent(sessionID.lowercased(), isDirectory: true)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl")
        if FileManager.default.fileExists(atPath: lower.path) { return lower }
        let exact = brain.appendingPathComponent(sessionID, isDirectory: true)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl")
        return FileManager.default.fileExists(atPath: exact.path) ? exact : lower
    }

    /// Documented context windows for verified Antigravity models; nil for unknown models (never guessed).
    static func contextWindow(for model: String) -> Int? {
        let lower = model.lowercased()
        if lower == "gemini-4-neon" || lower.hasPrefix("gemini-4-neon-") || lower.contains("neon") { return 512_000 }
        return nil
    }

    public static let profile = ACPLaunchProfile(
        agent: agent, connection: connection, productName: "Antigravity",
        launchArguments: { arguments(home: $0) },
        candidates: { home, _ in candidates(home: home) },
        environment: { _, executable, inherited in environment(executable: executable, inherited: inherited) },
        prepareHome: { try prepare(home: $0) },
        verifiedVersions: verifiedVersions, signInMethod: signInMethod, roleRequirements: roleRequirements,
        enforcedRules: [.commandInspection], supportsExternalBoundary: true,
        limits: { try await readLimits(executable: $0, environment: $1, home: $2) },
        nativeTranscript: { nativeTranscript(home: $0, sessionID: $1) },
        generatedImagesDirectory: { sessionDirectory(home: $0, sessionID: $1) },
        contextWindow: { contextWindow(for: $0) })
}
