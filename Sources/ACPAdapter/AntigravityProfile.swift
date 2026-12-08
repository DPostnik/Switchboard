import Foundation
import AgentContract
import ContextCore

/// Google Antigravity CLI over ACP: `antigravity acp` (the `agy acp` of Google's docs), which serves a Google AI Pro or
/// Ultra subscription. Gemini CLI no longer gets the newest models (geminicli.com, 2026-12-08).
///
/// Checked on the 1.5.26 binary without sign-in (2026-12-08): `--version` prints `1.5.26`; `initialize` answers
/// protocolVersion 1, `agentInfo.version` 1.5.26, the agent-type auth methods `oauth-personal`, `oauth-business`,
/// `gemini-api-key` and `agent-platform`, `auth.logout`, `loadSession` and session resume; `session/new` answers
/// -32000 "Authentication required".
///
/// Shared profile (user decision 2026-12-08, PERMISSIONS.md): the CLI keeps its state in `~/.gemini/` and its sign-in in
/// the login Keychain, and documents no other location, so Switchboard uses that profile as it is and writes nothing
/// into it. A sign-in or sign-out here is the one `agy` in a terminal sees. The app's own records (sessions, the model
/// cache) stay in `home`.
public enum AntigravityProfile {
    public static let agent = AgentID(rawValue: "antigravity")
    public static let connection = AgentConnectionID(agent: agent, id: UUID(uuidString: "F0362513-6DDA-4E2A-9F74-807F29BCE004")!)
    /// `agentInfo.version` builds verified live (initialize without sign-in or inference, 2026-12-08).
    public static let verifiedVersions = ["1.5.26"]
    /// Sign-in with a personal Google account in the browser, the account a Google AI subscription belongs to.
    public static let signInMethod = "oauth-personal"

    /// `~/Library/Application Support/Switchboard/antigravity/`: the app's session records only.
    public static var home: URL { Locations.root.appendingPathComponent("antigravity", isDirectory: true) }
    /// The app's install id. Not a registry id: the registry's `antigravity-acp` is another product (the IDE extensions'
    /// server), so the install always comes from `pinnedArchive`.
    public static let catalogID = "antigravity-cli"

    /// The verified build for this Mac, from Google's release manifest (the one `antigravity.google/cli/install.sh`
    /// reads); nil on an architecture nobody verified. The archive holds the single executable `antigravity`.
    public static var pinnedArchive: AgentCatalogBinary? {
        #if arch(arm64)
        return AgentCatalogBinary(
            archive: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.26-5842117080252416/darwin-arm/cli_mac_arm64.tar.gz")!,
            sha256: "20149228cba6b4a08fd78251c64ab60db17265495a2fb3d03d1596bc29ac5ab5", cmd: "./antigravity", args: arguments)
        #else
        return nil
        #endif
    }

    static let arguments = ["acp", "--disable-telemetry"]
    /// The CLI replaces its own binary otherwise; the adapter is verified on exact builds.
    public static let installCheckEnvironment = ["AGY_CLI_DISABLE_AUTO_UPDATE": "true"]

    /// Variables removed from the inherited environment: anything that selects another account, key, endpoint or provider.
    static let removedPrefixes = ["AGY_", "GEMINI_", "GOOGLE_", "CODE_ASSIST_", "OTEL_", "OTLP_"]
    static let removedKeys: Set<String> = [
        "GCLOUD_PROJECT", "CLOUD_SHELL", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN",
        // Either one makes the Google sign-in non-interactive, which fails under ACP instead of opening the browser.
        "NO_BROWSER", "CI"
    ]

    static func environment(executable: URL, inherited: [String: String]) -> [String: String] {
        var result = ACPLaunchProfile.environment(inherited: inherited, executable: executable, removedPrefixes: removedPrefixes, removedKeys: removedKeys)
        result.merge(installCheckEnvironment) { _, new in new }
        return result
    }

    /// Only the Developer shape: project files, shell and network on, prompts answered by the user. The agent runs
    /// outside the external boundary, so "no network" or a confined shell (Editor) could not be kept; roles without
    /// prompts are refused by the integration itself.
    static func supports(_ role: AgentPermissionProfile) -> Bool {
        guard case .project = role.filesystem else { return false }
        return role.shell == .on && role.network
    }

    /// The app's own install only: a failed or missing install never falls back to another `agy` on this Mac.
    static func candidates(home: URL) -> [String] {
        [AgentCatalogInstaller.installedCommand(id: catalogID, directory: GeminiProfile.catalogDirectory(home: home))?.path].compactMap { $0 }
    }

    public static let profile = ACPLaunchProfile(
        agent: agent, connection: connection, productName: "Antigravity", arguments: arguments,
        candidates: { home, _ in candidates(home: home) },
        environment: { _, executable, inherited in environment(executable: executable, inherited: inherited) },
        verifiedVersions: verifiedVersions, signInMethod: signInMethod, supportsPermissions: supports)
}
