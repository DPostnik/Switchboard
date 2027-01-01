import Foundation
import CryptoKit
import Security
import os
import AgentContract

// External execution boundary for agent processes: the pinned nono helper (`NonoRuntime/runtime.lock.json`)
// wraps a provider process so the OS, not the provider's prompts, enforces the project's roots. The policy
// is compiled from the role profile and the project settings only; the agent's cwd adds nothing, and the
// policy file lives outside every granted root. App-owned MCP servers stay outside the boundary behind
// `SandboxRuntime/mcp_host.py`; the sandboxed process reaches them through `mcp_relay.py` over one socket.

/// Project secret env files (invariant 12; user decision 2026-11-21): `.env` and `.env.<suffix>` at any depth of every granted
/// folder stay closed to the whole provider process tree under the external boundary, both providers. Templates hold no
/// secrets and agents edit them, so they stay readable (and writable where the folder is).
/// Exception (user decision 2026-11-30): the Developer session reads, never writes, the `development` files of its own project,
/// because an app the agent starts runs inside the same boundary. Mediated commands and the other granted folders stay closed.
///
/// nono 0.81.0 (`crates/nono-cli/src/policy.rs` `add_glob_deny_rules`) walks every root on disk once per `filesystem.deny`
/// glob at every launch without pruning (`walk_and_match`, ~2.5 s on a 180k-entry checkout). Emitting the equivalent Seatbelt
/// regex denies directly in `unsafe_macos_seatbelt_rules` (honoured for profiles loaded by path, emitted after folder grants)
/// gives the same runtime enforcement for existing, nested and newly created files with zero filesystem walk, and matches
/// the rules already emitted for every mediated command sandbox (which inherits no agent deny except Keychain).
/// Templates and development env exceptions follow the denies in the same rule list (Seatbelt: last matching rule wins).
public enum ProjectSecretFiles {
    /// Globs under each granted folder; `**/` also matches at the folder's own level.
    public static let deniedGlobs = ["**/.env", "**/.env.*"]
    /// File names that stay open although `.env.*` matches them.
    public static let templates = [".env.example", ".env.sample", ".env.template"]

    /// Env files local development loads; other suffixes (`.env.production`, `.env.staging`, ...) stay closed.
    public static let development = [".env", ".env.local", ".env.development*", ".env.test*"]

    /// Raw Seatbelt rules that let the session read the project's development env files; they follow the deny they override.
    public static func developmentRules(project: String) -> [String] {
        development.compactMap { regex(project, "**/" + $0) }.map { "(allow file-read-data (regex #\"\($0)\"))" }
    }

    /// Whether a file name is one of the `development` files.
    public static func isDevelopment(_ name: String) -> Bool {
        development.contains { $0.hasSuffix("*") ? name.hasPrefix(String($0.dropLast())) : name == $0 }
    }

    /// Whether a file name is a secret env file under this rule (templates are not).
    public static func isSecret(_ name: String) -> Bool {
        (name == ".env" || name.hasPrefix(".env.")) && !templates.contains(name)
    }

    /// nono's `filesystem.deny` entries for the folders (a folder inside another listed one adds nothing).
    public static func denyEntries(roots: [String]) -> [String] {
        outermost(roots).flatMap { root in deniedGlobs.map { root + "/" + $0 } }
    }

    /// Raw Seatbelt rules that reopen templates: read in every folder, write only in `writable` ones. Each follows the deny
    /// it overrides (Seatbelt: the last matching rule wins).
    public static func templateRules(roots: [String], writable: [String]) -> [String] {
        let read = outermost(roots).flatMap { root in templates.compactMap { regex(root, "**/" + $0) }.map { "(allow file-read-data (regex #\"\($0)\"))" } }
        let write = outermost(writable).flatMap { root in templates.compactMap { regex(root, "**/" + $0) }.map { "(allow file-write* (regex #\"\($0)\"))" } }
        return read + write
    }

    /// The deny for a command sandbox, which does not inherit the session's `filesystem.deny`, followed by the template rules.
    public static func commandRules(roots: [String], writable: [String]) -> [String] {
        let denied = outermost(roots).flatMap { root in deniedGlobs.compactMap { regex(root, $0) } }
        return denied.flatMap { ["(deny file-read-data (regex #\"\($0)\"))", "(deny file-write* (regex #\"\($0)\"))"] }
            + templateRules(roots: roots, writable: writable)
    }

    /// Folders that no other listed folder contains, in their order.
    public static func outermost(_ roots: [String]) -> [String] {
        var result: [String] = []
        for root in roots where !result.contains(root) && !roots.contains(where: { $0 != root && root.hasPrefix($0 + "/") }) {
            result.append(root)
        }
        return result
    }

    /// The anchored regex nono builds for `<root>/<glob>` (`glob_to_seatbelt_regex_with_literal_prefix`): the folder escaped
    /// literally, `**/` as `(.*/)?` (Seatbelt ignores non-capturing groups), `*` as `[^/]*`. nil for a path nono cannot
    /// express (control characters).
    public static func regex(_ root: String, _ glob: String) -> String? {
        guard !root.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        func escaped(_ text: Substring) -> String {
            text.map { character -> String in
                if character == "\"" { return "\\\"" }
                return ".+*?()[]{}|^$\\".contains(character) ? "\\" + String(character) : String(character)
            }.joined()
        }
        var result = "^" + escaped(Substring(root + "/"))
        var rest = Substring(glob)
        while !rest.isEmpty {
            if rest.hasPrefix("**/") { result += "(.*/)?"; rest = rest.dropFirst(3) }
            else if rest.hasPrefix("*") { result += "[^/]*"; rest = rest.dropFirst() }
            else { result += escaped(rest.prefix(1)); rest = rest.dropFirst() }
        }
        return result + "$"
    }
}

/// The helper shipped in `Contents/Helpers/Nono`, verified against the lock before every use.
public struct ExternalSandboxHelper: Hashable, Sendable {
    public let executable: URL
    public let version: String

    public struct Lock: Decodable, Sendable {
        public let version: String
        public let platform: String
        public let binary_sha256: String
        public let identifier: String
        public let team_identifier: String
    }
    public enum Failure: LocalizedError, Equatable, Sendable {
        case missing(String)
        case lock(String)
        case checksum
        case architecture
        case signature(String)
        public var errorDescription: String? {
            switch self {
            case .missing(let path): L10n.text("Helper nono отсутствует: \(path)", "The nono helper is missing: \(path)")
            case .lock(let detail): L10n.text("Файл закрепления nono не читается: \(detail)", "The nono lock file is unreadable: \(detail)")
            case .checksum: L10n.text("Контрольная сумма helper nono не совпадает с закреплённой", "The nono helper checksum does not match the pinned value")
            case .architecture: L10n.text("Helper nono собран не для arm64", "The nono helper is not an arm64 binary")
            case .signature(let detail): L10n.text("Подпись helper nono не прошла проверку: \(detail)", "The nono helper signature failed verification: \(detail)")
            }
        }
    }

    /// `Contents/Helpers/nono` with its lock in `Contents/Resources/NonoRuntime` (non-code files cannot sit in Helpers).
    /// Results are cached per executable for the process lifetime.
    public static func bundled(_ bundle: Bundle = .main) -> Result<Self, Failure> {
        verifiedCached(executable: bundle.bundleURL.appendingPathComponent("Contents/Helpers/nono"),
                       lock: bundle.bundleURL.appendingPathComponent("Contents/Resources/NonoRuntime/runtime.lock.json"))
    }
    private static let cache = OSAllocatedUnfairLock<[String: Result<Self, Failure>]>(initialState: [:])
    public static func verifiedCached(executable: URL, lock: URL) -> Result<Self, Failure> {
        let key = executable.standardizedFileURL.path
        if let cached = cache.withLock({ $0[key] }) { return cached }
        let result: Result<Self, Failure>
        do { result = .success(try verified(executable: executable, lock: lock)) } catch let failure as Failure { result = .failure(failure) } catch { result = .failure(.lock(error.localizedDescription)) }
        cache.withLock { $0[key] = result }
        return result
    }

    /// Checksum, Mach-O architecture and (unless disabled for fixtures) the vendor's code signature.
    public static func verified(executable: URL, lock lockURL: URL, checkSignature: Bool = true) throws -> Self {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.missing(executable.path) }
        let lock: Lock
        do { lock = try JSONDecoder().decode(Lock.self, from: Data(contentsOf: lockURL)) } catch { throw Failure.lock(error.localizedDescription) }
        let data = try Data(contentsOf: executable)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == lock.binary_sha256.lowercased() else { throw Failure.checksum }
        guard isARM64(data) else { throw Failure.architecture }
        if checkSignature { try verifySignature(executable, lock: lock) }
        return Self(executable: executable, version: lock.version)
    }

    private static func isARM64(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        func word(_ offset: Int, bigEndian: Bool) -> UInt32 {
            let bytes = data[data.startIndex + offset ..< data.startIndex + offset + 4]
            let value = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return bigEndian ? value : value.byteSwapped
        }
        let arm64: UInt32 = 0x0100_000C
        switch word(0, bigEndian: true) {
        case 0xCFFA_EDFE: return word(4, bigEndian: false) == arm64          // MH_MAGIC_64, little endian
        case 0xCAFE_BABE:                                                      // fat: any arm64 slice
            let count = Int(word(4, bigEndian: true))
            guard count > 0, count < 16, data.count >= 8 + count * 20 else { return false }
            return (0..<count).contains { word(8 + $0 * 20, bigEndian: true) == arm64 }
        default: return false
        }
    }

    private static func verifySignature(_ executable: URL, lock: Lock) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess, let code else { throw Failure.signature("static code") }
        let text = "anchor apple generic and identifier \"\(lock.identifier)\" and certificate leaf[subject.OU] = \"\(lock.team_identifier)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { throw Failure.signature("requirement") }
        var error: Unmanaged<CFError>?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error)
        guard status == errSecSuccess else {
            let detail = error?.takeRetainedValue().localizedDescription ?? "status \(status)"
            throw Failure.signature(detail)
        }
    }
}

/// Where the app keeps boundary state: nono's own config/state, and one folder per sandboxed worker holding its
/// policy, MCP spec and socket. It is a sibling of the data root (`Switchboard-sandbox`), because projects may grant
/// the data root itself to agents and nono refuses a grant that contains its state. Only a worker's `tmp` and socket
/// are granted.
public enum ExternalSandboxLocations {
    public static var root: URL { resolvedRoot() }
    public static let isRunningUnderTests: Bool = {
        let process = ProcessInfo.processInfo
        return process.environment["XCTestConfigurationFilePath"] != nil || process.environment["XCTestBundlePath"] != nil
            || process.processName == "swiftpm-testing-helper" || NSClassFromString("XCTestCase") != nil
            || Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
    }()
    /// One folder for the whole life of a test process; the token keeps a reused process ID apart.
    private static let testFolderName = "switchboard-test-sandbox-\(getpid())-\(UUID().uuidString.prefix(8).lowercased())"
    /// A test process without `SWITCHBOARD_DATA_ROOT` gets a temporary folder, so it never writes beside the user's data.
    public static func resolvedRoot(environment: [String: String] = ProcessInfo.processInfo.environment,
                                    isTestProcess: Bool = isRunningUnderTests,
                                    temporaryDirectory: URL = FileManager.default.temporaryDirectory) -> URL {
        let parent = if let path = environment["SWITCHBOARD_DATA_ROOT"], !path.isEmpty {
            URL(fileURLWithPath: path, isDirectory: true).deletingLastPathComponent()
        } else if isTestProcess {
            temporaryDirectory.appendingPathComponent(testFolderName, isDirectory: true)
        } else {
            Locations.root.deletingLastPathComponent()
        }
        return parent.appendingPathComponent(AppIdentity.sandboxDirName, isDirectory: true)
    }
    public static var state: URL { root.appendingPathComponent("state", isDirectory: true) }
    public static var config: URL { root.appendingPathComponent("config", isDirectory: true) }
    public static var workers: URL { root.appendingPathComponent("workers", isDirectory: true) }
    public static var agentZdot: URL { root.appendingPathComponent("agent-zdot", isDirectory: true) }
    /// AF_UNIX paths are limited to 104 bytes; a long data root falls back to a private folder under /tmp.
    public static func socket(worker: URL, id: String) -> URL {
        let preferred = worker.appendingPathComponent("mcp.sock")
        if preferred.path.utf8.count <= 100 { return preferred }
        return URL(fileURLWithPath: "/tmp/switchboard-\(getuid())", isDirectory: true).appendingPathComponent("\(id).sock")
    }

    /// Removes stale sandbox worker folders older than `olderThan` (default 24 hours) whose MCP socket is absent
    /// or no longer accepting connections. Active workers and symlinks are never touched.
    @discardableResult
    public static func sweepOrphanedWorkers(in directory: URL = ExternalSandboxLocations.workers,
                                            olderThan: TimeInterval = 24 * 3600,
                                            now: Date = Date(),
                                            fileManager: FileManager = .default) -> Int {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var removed = 0
        for entry in entries {
            let name = entry.lastPathComponent
            guard !name.isEmpty,
                  let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isSymbolicLink != true, values.isDirectory == true else { continue }
            var newest = values.contentModificationDate ?? .distantPast
            if let children = try? fileManager.contentsOfDirectory(at: entry, includingPropertiesForKeys: [.contentModificationDateKey]) {
                for child in children {
                    if let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                       modified > newest {
                        newest = modified
                    }
                }
            }
            guard now.timeIntervalSince(newest) >= olderThan else { continue }
            let sock = socket(worker: entry, id: name)
            if fileManager.fileExists(atPath: sock.path) {
                if isSocketListening(at: sock.path) { continue }
                try? fileManager.removeItem(at: sock)
            }
            if (try? fileManager.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }

    /// Non-blocking AF_UNIX probe: returns true if a listener accepts connections (or status is uncertain/fail-closed).
    private static func isSocketListening(at path: String) -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < maxLen else { return true }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        if rc == 0 { return true }
        // Only treat explicit refused / missing socket as dead; anything else fails closed.
        return errno != ECONNREFUSED && errno != ENOENT
    }
}

/// One mediated command: runs through nono's broker shim with its own grants (the session union plus the Keychain
/// or network it needs). Commands the role does not list run inside the session sandbox like everything else.
public struct ExternalSandboxCommand: Hashable, Sendable, Encodable {
    /// One argument list matcher, compared by nono with the arguments after the command name (`invocation_policy`, and the
    /// `match.argv` of an intercept rule). Whole tokens, no wildcards: `prefix` from the first argument, `contains` a
    /// contiguous run anywhere (nono 0.81.0, checked with `nono why`).
    public enum ArgumentRule: Hashable, Sendable, Encodable {
        case exact([String])
        case prefix([String])
        case contains([String])
        var matcher: [String: [String]] {
            switch self {
            case .exact(let argv): ["exact": argv]
            case .prefix(let argv): ["prefix": argv]
            case .contains(let argv): ["contains": argv]
            }
        }
        var policy: [String: Any] { ["argv": matcher] }
        var label: String {
            switch self {
            case .exact(let argv): "exact " + argv.map { $0.debugDescription }.joined(separator: " ")
            case .prefix(let argv): "prefix " + argv.map { $0.debugDescription }.joined(separator: " ")
            case .contains(let argv): "contains " + argv.map { $0.debugDescription }.joined(separator: " ")
            }
        }
    }
    /// An argument form nono refuses before the command starts, with the text the agent reads (`invocation_policy.deny`).
    public struct Refusal: Hashable, Sendable, Encodable {
        public let rule: ArgumentRule
        public let reason: String
        public init(_ rule: ArgumentRule, reason: String) { self.rule = rule; self.reason = reason }
    }
    /// The rights one invocation runs with: the command's own sandbox, or the one an argument route selects.
    public struct Sandbox: Hashable, Sendable, Encodable {
        public var keychain: Bool
        public var network: Bool
        /// Optional domain allowlist for mediated command network access (used when the session proxy is active).
        public var allowDomains: [String]?
        /// Directories whose executables the command may run by absolute path (git's own helpers).
        public var executableTrees: [String]
        /// Single executables the command may run (`/usr/bin/true` as a git editor).
        public var executableFiles: [String]
        /// Variables the caller may pass (nono `allow_vars`); nil: `ExternalSandboxCommand.defaultEnvironment`.
        public var environment: [String]?
        /// Variables nono sets after filtering; the caller cannot override them (`set_vars`).
        public var setEnvironment: [String: String]
        /// Arguments nono inserts after the command name, before the caller's (`argv_prepend`).
        public var prependArguments: [String]
        /// Folders only this sandbox may read on top of the session's (gh's login record `~/.config/gh`); the session
        /// never gets them.
        public var reads: [String]
        /// Single files only this sandbox may read on top of the session's (one SSH key); the session never gets them.
        public var readFiles: [String]
        public init(keychain: Bool, network: Bool, allowDomains: [String]? = nil, executableTrees: [String] = [], executableFiles: [String] = [], environment: [String]? = nil,
                    setEnvironment: [String: String] = [:], prependArguments: [String] = [], reads: [String] = [], readFiles: [String] = []) {
            self.keychain = keychain; self.network = network; self.allowDomains = allowDomains; self.executableTrees = executableTrees; self.executableFiles = executableFiles
            self.environment = environment; self.setEnvironment = setEnvironment; self.prependArguments = prependArguments; self.reads = reads; self.readFiles = readFiles
        }
        var label: String {
            let net = allowDomains.map { "domains=\($0.joined(separator: ","))" } ?? "network=\(network)"
            var text = "keychain=\(keychain) \(net) trees=\(executableTrees.joined(separator: ","))"
            if !reads.isEmpty { text += " reads=" + reads.joined(separator: ",") }
            if !readFiles.isEmpty { text += " readFiles=" + readFiles.joined(separator: ",") }
            if !executableFiles.isEmpty { text += " files=" + executableFiles.joined(separator: ",") }
            if let environment { text += " env=" + environment.joined(separator: ",") }
            if !setEnvironment.isEmpty { text += " set=" + setEnvironment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",") }
            if !prependArguments.isEmpty { text += " prepend=" + prependArguments.map { $0.debugDescription }.joined(separator: " ") }
            return text
        }
    }
    /// Invocations whose arguments match one of `rules` run under `sandbox` instead of the command's own (nono `intercept`
    /// with its own `sandbox`, first match wins, evaluated after the invocation policy).
    public struct Route: Hashable, Sendable, Encodable {
        public let rules: [ArgumentRule]
        public let sandbox: Sandbox
        public init(rules: [ArgumentRule], sandbox: Sandbox) { self.rules = rules; self.sandbox = sandbox }
    }
    /// The environment of a mediated command without its own list (unchanged since the first boundary).
    public static let defaultEnvironment = ["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_*", "TERM", "TMPDIR", "GIT_*", "SSL_CERT_FILE"]
    public let name: String
    public let executable: String
    /// The command's own sandbox (no route matched).
    public let sandbox: Sandbox
    public var keychain: Bool { sandbox.keychain }
    public var network: Bool { sandbox.network }
    public var executableTrees: [String] { sandbox.executableTrees }
    /// The only argument lists nono lets through (default deny); nil leaves the arguments unfiltered.
    public let arguments: [ArgumentRule]?
    /// Argument forms nono refuses with a reason, before `arguments` (evaluated first by nono).
    public let refusals: [Refusal]
    public let routes: [Route]
    /// Mediated commands this one may start through their shims (nono `can_use`); each of them lists this one in `callers`.
    public var canUse: [String] = []
    /// Mediated commands that may start this one. Each gets the session's edge (same sandbox, argument policy and routes):
    /// a chained call never gains a right the agent's direct call would not have.
    public var callers: [String] = []
    public init(name: String, executable: String, keychain: Bool, network: Bool, executableTrees: [String] = [], arguments: [ArgumentRule]? = nil) {
        self.init(name: name, executable: executable, sandbox: .init(keychain: keychain, network: network, executableTrees: executableTrees), arguments: arguments)
    }
    public init(name: String, executable: String, sandbox: Sandbox, arguments: [ArgumentRule]? = nil, refusals: [Refusal] = [], routes: [Route] = []) {
        self.name = name; self.executable = executable; self.sandbox = sandbox
        self.arguments = arguments; self.refusals = refusals; self.routes = routes
    }
}

/// The compiled boundary for one worker process. Equal plans mean the same authority: a changed plan replaces the process.
public struct ExternalSandboxPlan: Hashable, Sendable {
    public enum Mode: String, Sendable {
        case allow = "--allow", read = "--read", allowFile = "--allow-file", readFile = "--read-file", unixSocket = "--allow-unix-socket"
        /// Lifts nono's built-in deny rule (`deny_credentials`) for exactly this path; paired with a `unixSocket` grant of the
        /// same path, never with a folder.
        case bypassProtection = "--bypass-protection"
    }
    public struct Grant: Hashable, Sendable {
        public let mode: Mode
        public let path: String
        public init(_ mode: Mode, _ path: String) { self.mode = mode; self.path = path }
    }
    public let workerID: String
    public let project: String
    public let grants: [Grant]
    /// Explicit saved folder grants omitted because the resource does not exist. Optional preset paths are excluded.
    public let missingFolders: [String]
    /// Explicit saved folder grants inside a path nono denies by its required groups (`ExternalSandboxPlanner.protectedPaths`):
    /// passed to nono, but the deny rule wins, so the folder stays closed.
    public var protectedFolders: [String] = []
    /// Sign-in files inside a granted folder that stay closed to the session and to every mediated command.
    public var deniedSecretFiles: [String] = []
    var deniedSecretFileRules: [String] {
        deniedSecretFiles.map { $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
            .flatMap { ["(deny file-read-data (literal \"\($0)\"))", "(deny file-write* (literal \"\($0)\"))"] }
    }
    /// An access set opened a daemon socket (Docker): `DOCKER_CONFIG` points to an empty folder in the worker's temp folder,
    /// because `~/.docker/config.json` stays denied and Testcontainers fails on a config file it sees but cannot read.
    public var dockerConfig = false
    public var dockerConfigFolder: URL { temporary.appendingPathComponent("docker-config", isDirectory: true) }
    /// Granted folders (the project, its folders and shared roots, folder grants inside them) whose secret env files stay
    /// closed (`ProjectSecretFiles`); a folder granted read+write keeps its templates writable.
    public var secretFileRoots: [String] = []
    /// The session reads the project's own development env files (`ProjectSecretFiles.development`); mediated commands never do.
    public var readsDevelopmentEnv = false
    /// Allows Chromium-based browser engines (`browsers` access set) to register their per-PID `MachPortRendezvousServer`
    /// Mach service via `bootstrap_check_in`; system Mach services and user browser data stay closed.
    public var allowBrowserMachRendezvous = false
    /// Scoped Seatbelt rule for Chromium `MachPortRendezvousServer.<pid>` registration (`mach-lookup` is already open in nono
    /// except for Keychain daemons).
    public static let browserMachRendezvousRules = [
        "(allow mach-register (global-name-regex #\"^[A-Za-z0-9._-]+\\.MachPortRendezvousServer\\.[0-9]+$\"))"
    ]
    /// The role has no shell and its provider needs none to start: the session cannot execute a shell (`shellDenyRules`).
    public var denyShellExecution = false
    /// Seatbelt matches the resolved file, so Homebrew's `bin` links also need their Cellar targets. Other interpreters
    /// (`python3` runs the MCP relay) stay executable: the adapter's own refusal of commands is the first layer.
    public static let shellDenyRules = [
        "/bin/sh", "/bin/bash", "/bin/zsh", "/bin/dash", "/bin/csh", "/bin/tcsh", "/bin/ksh",
        "/opt/homebrew/bin/bash", "/opt/homebrew/bin/zsh", "/opt/homebrew/bin/fish",
        "/usr/local/bin/bash", "/usr/local/bin/zsh", "/usr/local/bin/fish",
    ].map { "(deny process-exec* (literal \"\($0)\"))" }
        + ["(deny process-exec* (regex #\"^/(opt/homebrew|usr/local)/Cellar/(bash|zsh|fish)/[^/]+/bin/[^/]+$\"))"]
    /// When non-nil, outbound network is filtered through nono's HTTP CONNECT proxy to only these hostnames.
    /// Set for roles without network (provider model API hosts only) or when the project specifies `allowedDomains`.
    public var allowedDomains: [String]? = nil
    /// Network-layer proxy credentials injected by `nono` outside the sandbox (`custom_credentials`).
    public var proxyCredentials: [AgentPermissionProfile.ProxyCredential] = []
    /// The SSH targets of the chat's add-on that mediated `ssh` reaches in this plan.
    public var sshAccess: [ResolvedSSHTarget] = []
    public var activeSSHTargets: [AgentPermissionProfile.SSHTarget] { sshAccess.map(\.target) }
    /// The other targets, each with the first reason it cannot work.
    public var skippedSSHTargets: [SkippedSSHTarget] = []
    var secretFileWritableRoots: [String] { secretFileRoots.filter { grants.contains(.init(.allow, $0)) } }
    public let commands: [ExternalSandboxCommand]
    public let executableDirectories: [String]
    public let worker: URL
    public let socket: URL
    public let relay: URL
    public let temporary: URL
    public var sandboxRoot: URL = ExternalSandboxLocations.root
    public func missingFoldersNotice(language: AppLanguage = L10n.language) -> String? {
        guard !missingFolders.isEmpty else { return nil }
        let paths = missingFolders.joined(separator: ", ")
        return L10n.text(
            "Доступ к папкам сохранён, но эти пути отсутствуют и не вошли во внешнюю границу: \(paths). Приложение не создаёт их и не даёт доступ к родительским папкам. После создания папки приложение заново скомпилирует сохранённые права со следующего сообщения. Повторный запрос доступа не нужен. Если папка больше не нужна, удали этот путь из папок проекта или из «Настройки → Дополнительно → Папки для всех проектов».",
            "Folder access is saved, but these paths do not exist and were omitted from the external boundary: \(paths). The app does not create them or grant their parent folders. After a folder is created, the app recompiles saved grants on the next message. No repeated access request is needed. If the folder is no longer needed, remove this path from the project's folders or from Settings → Advanced → Folders for every project.", language: language)
    }
    /// The chat diagnostic for saved folder grants the boundary does not open (missing or protected), shared by both providers.
    /// The banner is app-wide, so the text names the project whose settings hold the grants.
    public func foldersNotice(language: AppLanguage = L10n.language) -> String? {
        let parts = [missingFoldersNotice(language: language), protectedFoldersNotice(language: language)].compactMap { $0 }
        guard !parts.isEmpty else { return nil }
        let name = URL(fileURLWithPath: project).lastPathComponent
        return L10n.text("Проект «\(name)». ", "Project “\(name)”. ", language: language) + parts.joined(separator: "\n\n")
    }
    public func protectedFoldersNotice(language: AppLanguage = L10n.language) -> String? {
        guard !protectedFolders.isEmpty else { return nil }
        let paths = protectedFolders.joined(separator: ", ")
        let docker = protectedFolders.contains { $0.hasSuffix("/.docker") || $0.contains("/.docker/") }
        return L10n.text(
            "Доступ к папкам сохранён, но внешняя граница всё равно закрывает их: в них хранятся учётные данные (\(paths)). Повторный запрос папки не поможет."
                + (docker ? " Для демона Docker нужен набор доступа «Docker» (`addPresets: [\"docker\"]`): он открывает только сокет." : ""),
            "Folder access is saved, but the external boundary still closes these folders because they hold credentials: \(paths). Requesting the folder again will not help."
                + (docker ? " For the Docker daemon use the “Docker” access set (`addPresets: [\"docker\"]`): it opens only the socket." : ""),
            language: language)
    }
    /// The chat diagnostic for SSH targets the plan skipped, one line per reason. No key file name: chat text reaches the web client.
    public func sshNotice(language: AppLanguage = L10n.language) -> String? {
        let lines = SSHTargetSkipReason.allCases.compactMap { reason -> String? in
            var names: [String] = []
            for item in skippedSSHTargets where item.reason == reason && !names.contains(SSHTargetRule.label(item.target)) {
                names.append(SSHTargetRule.label(item.target))
            }
            return names.isEmpty ? nil : names.joined(separator: ", ") + ": " + reason.message(language: language)
        }
        guard !lines.isEmpty else { return nil }
        let name = URL(fileURLWithPath: project).lastPathComponent
        return L10n.text("Проект «\(name)». Часть SSH-целей недоступна в этом чате.\n", "Project “\(name)”. Some SSH targets are not available in this chat.\n", language: language)
            + lines.joined(separator: "\n")
    }
    public var policyFile: URL { worker.appendingPathComponent("policy.json") }
    /// Provider settings the app writes before launch (Claude `--settings`); granted read-only when the plan asks for it.
    public var settingsFile: URL { worker.appendingPathComponent("settings.json") }
    public var serversFile: URL { worker.appendingPathComponent("servers.json") }
    public var hostLog: URL { worker.appendingPathComponent("mcp-host.log") }
    public var readOnlyProject: Bool { !grants.contains { $0.mode == .allow && $0.path == project } }
    /// What the plan grants, without the per-worker paths (folder, tmp, socket, settings): two plans with equal authority
    /// give a process the same rights, so a live process is kept; a different authority replaces it.
    public var authority: [String] {
        let own = worker.path
        let paths = grants.filter { !$0.path.hasPrefix(own + "/") && $0.path != socket.path }.map { $0.mode.rawValue + " " + $0.path }
        // Everything that decides a mediated command's rights, without the refusal texts (they change no right).
        let mediated = commands.map { command in
            let rules = command.arguments.map { " argv=" + $0.map(\.label).joined(separator: "; ") } ?? ""
            let refused = command.refusals.isEmpty ? "" : " deny=" + command.refusals.map(\.rule.label).joined(separator: "; ")
            let routes = command.routes.map { " route[\($0.sandbox.label)] when " + $0.rules.map(\.label).joined(separator: "; ") }.joined()
            let chain = (command.canUse.isEmpty ? "" : " uses=" + command.canUse.joined(separator: ","))
                + (command.callers.isEmpty ? "" : " callers=" + command.callers.joined(separator: ","))
            return ("command \(command.name) \(command.executable) \(command.sandbox.label)" + rules + refused + routes + chain)
                .replacingOccurrences(of: own + "/", with: "<worker>/")
        }
        let secrets = secretFileRoots.isEmpty ? [] : ["secret files " + ProjectSecretFiles.deniedGlobs.joined(separator: ",")
            + " except " + ProjectSecretFiles.templates.joined(separator: ",") + " in " + secretFileRoots.joined(separator: ",")]
        let development = readsDevelopmentEnv ? ["session reads " + ProjectSecretFiles.development.joined(separator: ",") + " in " + project] : []
        let browserMach = allowBrowserMachRendezvous ? ["browser mach-register"] : []
        let shellDeny = denyShellExecution ? ["deny shell exec"] : []
        let network = allowedDomains.map { ["network allow " + $0.joined(separator: ",")] } ?? []
        let proxyCreds = proxyCredentials.map {
            "proxy cred \($0.name) \($0.upstream) \(ProxyCredentialRule.keyringURI($0)) \($0.envVar) \($0.injectHeader ?? "Authorization") \($0.credentialFormat ?? "Bearer {}")"
        }
        return ["project " + project] + paths + mediated + executableDirectories.map { "exec " + $0 } + secrets + development
            + deniedSecretFiles.map { "closed file " + $0 } + browserMach + shellDeny + network + proxyCreds
            // No right, but the notice goes out when a process starts: turning SSH on with only broken targets must start one.
            + skippedSSHTargets.map { "ssh skipped \(SSHTargetRule.label($0.target)) \($0.reason.rawValue)" }
    }

    /// Environment the wrapped process receives on top of the provider's: a private temp folder inside the grants,
    /// Switchboard's read-only agent `ZDOTDIR`, and nono's own state away from the user's `~/.config`.
    public var environment: [String: String] {
        // The boundary keeps the Keychain (and so the system trust store) closed to the session; a provider that
        // validates TLS through it gets macOS's own CA bundle file instead of a Keychain grant.
        ["TMPDIR": temporary.path, "XDG_STATE_HOME": ExternalSandboxLocations.state.path, "XDG_CONFIG_HOME": ExternalSandboxLocations.config.path,
         "SWITCHBOARD_EXTERNAL_SANDBOX": "1", "SSL_CERT_FILE": "/etc/ssl/cert.pem"]
            .merging(AgentZshEnvironment.environment()) { _, new in new }
            .merging(dockerConfig ? ["DOCKER_CONFIG": dockerConfigFolder.path] : [:]) { _, new in new }
    }

    /// `nono run` arguments; the caller appends `--` and the provider command.
    public func arguments(helper: ExternalSandboxHelper) -> [String] {
        var result = [helper.executable.path, "run", "--silent", "--no-audit", "--no-diagnostics", "--no-rollback", "--profile", policyFile.path]
        if !proxyCredentials.isEmpty { result.append("--trust-proxy-ca") }
        for grant in grants { result += [grant.mode.rawValue, grant.path] }
        return result
    }

    /// The nono profile document (command policies only; filesystem grants travel as arguments).
    public func policyDocument() -> [String: Any] {
        let reads = grants.filter { $0.mode == .read || $0.mode == .allow }.map(\.path)
        let readFiles = grants.filter { $0.mode == .readFile || $0.mode == .allowFile }.map(\.path)
        let writes = grants.filter { $0.mode == .allow }.map(\.path)
        let writeFiles = grants.filter { $0.mode == .allowFile }.map(\.path)
        // Secret env files: a command sandbox reads the session's folders but not its `filesystem.deny` (ProjectSecretFiles).
        let secretRules = secretFileRoots.isEmpty ? [] : ProjectSecretFiles.commandRules(roots: secretFileRoots, writable: secretFileWritableRoots)
        let closedFiles = deniedSecretFileRules
        var commands: [String: Any] = [:]
        func compile(_ variant: ExternalSandboxCommand.Sandbox) -> [String: Any] {
            var environment: [String: Any] = ["allow_vars": variant.environment ?? ExternalSandboxCommand.defaultEnvironment]
            if !variant.setEnvironment.isEmpty { environment["set_vars"] = variant.setEnvironment }
            let networkConfig: [String: Any] = if let domains = variant.allowDomains, !domains.isEmpty {
                ["allow_domain": domains]
            } else {
                ["allow_all": variant.network]
            }
            var sandbox: [String: Any] = ["fs_read": reads + variant.reads, "fs_read_file": readFiles + variant.readFiles, "fs_write": writes, "fs_write_file": writeFiles,
                                          "network": networkConfig, "environment": environment]
            if variant.keychain { sandbox["keychain_access"] = "read" }
            if !variant.prependArguments.isEmpty { sandbox["argv_prepend"] = variant.prependArguments }
            // macOS has no exec_paths: helpers a tool runs by absolute path need explicit Seatbelt rules.
            let rules = variant.executableTrees.flatMap { tree in
                ["(allow process-exec* (subpath \"\(tree)\"))", "(allow file-read* (subpath \"\(tree)\"))", "(allow file-map-executable (subpath \"\(tree)\"))"]
            } + variant.executableFiles.flatMap { file in
                ["(allow process-exec* (literal \"\(file)\"))", "(allow file-read* (literal \"\(file)\"))", "(allow file-map-executable (literal \"\(file)\"))"]
            } + closedFiles + secretRules
            if !rules.isEmpty { sandbox["unsafe_macos_seatbelt_rules"] = rules }
            return sandbox
        }
        for command in self.commands {
            let sandbox = compile(command.sandbox)
            var policy: [String: Any] = ["executable": command.executable]
            if command.arguments != nil || !command.refusals.isEmpty || !command.callers.isEmpty {
                // `sandbox` is shorthand for `from.session.sandbox`; an argument policy needs the edge form (nono 0.81.0
                // schema: deny, approve, allow, then default; one argv matcher per rule, compared after the command name).
                // A chained call selects `from.<caller>` and never falls back to the session edge, so each caller gets a copy.
                var edge: [String: Any] = ["sandbox": sandbox]
                if command.arguments != nil || !command.refusals.isEmpty {
                    var invocation: [String: Any] = ["default": command.arguments == nil ? "allow" : "deny"]
                    if let rules = command.arguments { invocation["allow"] = rules.map(\.policy) }
                    if !command.refusals.isEmpty {
                        invocation["deny"] = command.refusals.map { ["argv": $0.rule.matcher, "reason": $0.reason] as [String: Any] }
                    }
                    edge["invocation_policy"] = invocation
                }
                var from: [String: Any] = ["session": edge]
                for caller in command.callers { from[caller] = edge }
                policy["from"] = from
            } else {
                policy["sandbox"] = sandbox
            }
            if !command.canUse.isEmpty { policy["can_use"] = command.canUse }
            if !command.routes.isEmpty {
                // An intercept rule with its own `sandbox` replaces the selected one for that invocation only (nono guide,
                // "Per-intercept sandbox override"); `match.argv` takes one matcher, so each rule is its own entry.
                policy["intercept"] = command.routes.flatMap { route in
                    let sandbox = compile(route.sandbox)
                    return route.rules.map { ["match": ["argv": $0.matcher], "action": ["type": "passthrough"], "sandbox": sandbox] as [String: Any] }
                }
            }
            // Swift Build invokes codesign by absolute path for ad-hoc signatures.
            // Direct execution retains the session sandbox (no Keychain); named execution uses the broker.
            if command.name == "codesign" && command.executable == "/usr/bin/codesign" {
                policy["allow_direct_exec_bypass"] = [command.executable]
            }
            commands[command.name] = policy
        }
        var document: [String: Any] = ["meta": ["name": "switchboard-\(workerID)", "version": "1"], "workdir": ["access": "none"]]
        var networkDoc: [String: Any] = [:]
        if let allowedDomains, !allowedDomains.isEmpty {
            networkDoc["allow_domain"] = allowedDomains
        }
        if !proxyCredentials.isEmpty {
            networkDoc["credentials"] = proxyCredentials.map(\.name)
            var custom: [String: Any] = [:]
            for cred in proxyCredentials {
                custom[cred.name] = [
                    "upstream": cred.upstream,
                    "credential_key": ProxyCredentialRule.keyringURI(cred),
                    "env_var": cred.envVar,
                    "inject_header": cred.injectHeader ?? "Authorization",
                    "credential_format": cred.credentialFormat ?? "Bearer {}"
                ] as [String: Any]
            }
            networkDoc["custom_credentials"] = custom
        }
        if !networkDoc.isEmpty { document["network"] = networkDoc }
        var sessionSeatbeltRules = closedFiles
        if !secretFileRoots.isEmpty {
            // Emit session secret denies as Seatbelt regexes instead of `filesystem.deny` globs to avoid nono 0.81.0's
            // unpruned `walk_and_match` directory traversal on every cold worker launch (~2.5 s on large checkouts).
            sessionSeatbeltRules += ProjectSecretFiles.commandRules(roots: secretFileRoots, writable: secretFileWritableRoots)
                + (readsDevelopmentEnv ? ProjectSecretFiles.developmentRules(project: project) : [])
        }
        if allowBrowserMachRendezvous {
            sessionSeatbeltRules += ExternalSandboxPlan.browserMachRendezvousRules
        }
        if denyShellExecution { sessionSeatbeltRules += Self.shellDenyRules }
        if !sessionSeatbeltRules.isEmpty {
            document["unsafe_macos_seatbelt_rules"] = sessionSeatbeltRules
        }
        // nono 0.81.0 refuses `command_policies` fields when no command is mediated (`inactive_non_empty`, B1 probe).
        if !commands.isEmpty { document["command_policies"] = ["executable_dirs": executableDirectories, "commands": commands] }
        return document
    }

    /// Writes the worker folder, policy and an empty server spec. The folder is private to the app (0700).
    public func materialize() throws {
        let manager = FileManager.default
        let stateDirectory = sandboxRoot.appendingPathComponent("state", isDirectory: true)
        let configDirectory = sandboxRoot.appendingPathComponent("config", isDirectory: true)
        let zdotDirectory = sandboxRoot.appendingPathComponent("agent-zdot", isDirectory: true)
        for directory in [stateDirectory, configDirectory, worker, temporary, socket.deletingLastPathComponent()]
                + (dockerConfig ? [dockerConfigFolder] : []) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try AgentZshEnvironment.materialize(in: zdotDirectory, fileManager: manager)
        for access in sshAccess {
            let file = access.knownHostsFile(worker: worker)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(access.knownHosts.utf8).write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let data = try JSONSerialization.data(withJSONObject: policyDocument(), options: [.sortedKeys, .prettyPrinted])
        try data.write(to: policyFile, options: .atomic)
        if !manager.fileExists(atPath: serversFile.path) { try writeServers([:]) }
    }
    /// Replaces the MCP spec the host reads on every connection: `name -> command, args, env`.
    public func writeServers(_ servers: [String: ExternalSandboxServer]) throws {
        var document: [String: Any] = [:]
        // Each server starts in the project folder, as it does when the provider launches it itself: the browser server
        // takes its workspace from its working directory, and the host's own is the app's.
        for (name, server) in servers {
            document[name] = ["command": server.command, "args": server.arguments, "env": server.environment, "cwd": project]
        }
        let data = try JSONSerialization.data(withJSONObject: ["servers": document], options: [.sortedKeys])
        try data.write(to: serversFile, options: .atomic)
    }
    public func removeWorkerFolder() {
        try? FileManager.default.removeItem(at: worker)
        if socket.deletingLastPathComponent() != worker { try? FileManager.default.removeItem(at: socket) }
    }
    /// The MCP server entry the sandboxed provider launches instead of `server`: the relay that reaches the host.
    public func relayCommand(for name: String) -> ExternalSandboxServer {
        ExternalSandboxServer(command: "/usr/bin/python3", arguments: ["-I", relay.path, socket.path, name], environment: [:])
    }
}

/// An app-owned stdio MCP server launched outside the boundary by the host.
public struct ExternalSandboxServer: Hashable, Sendable {
    public let command: String
    public let arguments: [String]
    public let environment: [String: String]
    public init(command: String, arguments: [String], environment: [String: String] = [:]) {
        self.command = command; self.arguments = arguments; self.environment = environment
    }
}

public enum ExternalSandboxPlanner {
    public struct Input: Sendable {
        public var project: String
        public var profile: AgentPermissionProfile
        public var providerHome: URL
        public var providerExecutable: URL
        public var resources: URL?
        public var workflowDirectories: [URL]
        public var workerID: String
        public var home: URL
        /// Shared app-owned attachment stores, read-only for both providers. Create before launch so the first
        /// attachment added to an already-running worker is readable too.
        public var attachmentDirectories: [URL] = DroppedFiles.attachmentDirectories
        /// Grant the user's shared skill folders read-only (`SkillCatalog.sharedSkillReadRoots`).
        public var includeSharedSkills = true
        /// Provider-specific app folders the session reads or writes (the settings proposal inbox).
        public var extraReads: [String] = []
        public var extraWrites: [String] = []
        /// Grant the worker's own `settings.json` read-only (Claude reads its launch settings from that file).
        public var settingsFile = false
        /// The process reaches app-owned MCP servers through the relay; a bare script gets neither the relay nor its socket.
        public var appServers = true
        /// Mediate `pgrep`: inside the session it sees only sandboxed processes (B1 probe, check 4).
        public var mediateProcessList = false
        /// Refuse the boundary when a trusted project command cannot run inside it (`trustedCommandOutside`).
        public var commandInventory = false
        /// Mediated git and gh with the narrowed policy (`ExternalSandboxPlanner.git`, `.gh`). Off only through the rollback
        /// switch `ExternalBoundaryGitNarrowingOff`, read when a chat's process is planned; both providers take this default.
        public var narrowGit = !UserDefaults.standard.bool(forKey: ExternalSandboxPlanner.gitNarrowingOffKey)
        /// Provider model API hostnames required for the CLI to talk to its model when network filtering (`nono` proxy
        /// `allow_domain`) is active: roles without network (`Editor`) get only these; projects with `allowedDomains` get
        /// these unioned with the project's list. Empty keeps roles without network on the native fallback.
        public var modelDomains: [String] = []
        /// Deny shell executables to a role with the shell off. Only for providers that start without a shell (ACP): Claude's
        /// launcher is a zsh script.
        public var denyShellExecution = false
        /// Overrides `ExternalSandboxLocations.root` for isolated unit tests that materialize plans without touching the app's sandbox folder.
        public var sandboxRoot: URL? = nil
        public init(project: String, profile: AgentPermissionProfile, providerHome: URL, providerExecutable: URL, resources: URL?,
                    workflowDirectories: [URL] = [], workerID: String = String(UUID().uuidString.lowercased().prefix(8)),
                    home: URL = FileManager.default.homeDirectoryForCurrentUser) {
            self.project = project; self.profile = profile; self.providerHome = providerHome; self.providerExecutable = providerExecutable
            self.resources = resources; self.workflowDirectories = workflowDirectories; self.workerID = workerID; self.home = home
        }
    }
    /// Why a worker runs under the provider's native sandbox instead. Every case keeps the native prompts; none runs unrestricted.
    public enum Ineligible: Error, Equatable, Sendable {
        case helper(ExternalSandboxHelper.Failure)
        case unrestricted
        case networkOff
        case commandSandboxOff
        case resourcesMissing
        /// A trusted project command that is neither mediated nor able to run inside the boundary.
        case trustedCommandOutside(String)
        /// A non-empty project domain allowlist for a standalone script contained no valid hostnames.
        case invalidAllowedDomains
        public func description(language: AppLanguage = L10n.language) -> String {
            switch self {
            case .helper(let failure): failure.errorDescription ?? ""
            case .unrestricted: L10n.text("роль без ограничений", "unrestricted role", language: language)
            case .networkOff: L10n.text("роль без сети пока не поддерживается внешней границей", "a role without network is not yet supported by the external boundary", language: language)
            case .commandSandboxOff: L10n.text("песочница команд выключена в настройках проекта", "the command sandbox is off in the project settings", language: language)
            case .resourcesMissing: L10n.text("компонент SandboxRuntime отсутствует в сборке", "the SandboxRuntime component is missing from this build", language: language)
            case .trustedCommandOutside(let command): L10n.text(
                "доверенная команда проекта `\(command)` не может работать внутри границы; убери её из настроек проекта или замени инструментом приложения",
                "the project's trusted command `\(command)` cannot run inside the boundary; remove it from the project settings or replace it with an app tool",
                language: language)
            case .invalidAllowedDomains: L10n.text(
                "список разрешённых доменов проекта не содержит ни одного допустимого имени",
                "the project's allowed domains list contains no valid hostnames",
                language: language)
            }
        }
    }

    /// The chat notice for a native fallback, shared by both providers: the reason (with its route when the user can act)
    /// and the sandbox the chat runs with instead. RU/EN (invariant 16).
    public static func fallbackNotice(_ reason: String, sandbox: (ru: String, en: String), language: AppLanguage = L10n.language) -> String {
        L10n.text("Внешняя граница недоступна: \(reason). Чат работает с \(sandbox.ru) и запросами подтверждения.",
                  "External boundary unavailable: \(reason). This chat runs with \(sandbox.en) and approval prompts.",
                  language: language)
    }

    /// Fixed read-only trees every sandboxed worker needs for its toolchain: Xcode, Command Line Tools, Homebrew.
    static let toolchainTrees = ["/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools", "/opt/homebrew"]
    static let executableSubdirectories = ["Toolchains/XcodeDefault.xctoolchain/usr/bin", "usr/bin"]

    public static func eligibility(_ profile: AgentPermissionProfile, modelDomains: [String] = []) -> Ineligible? {
        let effective = profile.effective
        if effective.filesystem == .unrestricted { return .unrestricted }
        if !effective.network && AllowedDomainRule.usable(modelDomains).isEmpty { return .networkOff }
        if effective.shell == .on && effective.commandSandbox == nil { return .commandSandboxOff }
        return nil
    }

    public static func plan(_ input: Input, helper: Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>,
                            manager: FileManager = .default) -> Result<ExternalSandboxPlan, Ineligible> {
        if case .failure(let failure) = helper { return .failure(.helper(failure)) }
        if let reason = eligibility(input.profile, modelDomains: input.modelDomains) { return .failure(reason) }
        guard let resources = input.resources, manager.fileExists(atPath: resources.appendingPathComponent("SandboxRuntime/mcp_relay.py").path) else {
            return .failure(.resourcesMissing)
        }
        let effective = input.profile.effective
        let project = canonical(input.project)
        let sandboxRoot = input.sandboxRoot ?? ExternalSandboxLocations.root
        let worker = sandboxRoot.appendingPathComponent("workers", isDirectory: true).appendingPathComponent(input.workerID, isDirectory: true)
        let socket = ExternalSandboxLocations.socket(worker: worker, id: input.workerID)
        var grants: [ExternalSandboxPlan.Grant] = []
        let protected = canonical(sandboxRoot.path)
        func add(_ requested: ExternalSandboxPlan.Mode, _ path: String, mustExist: Bool = true) {
            let resolved = canonical(expand(path, home: input.home))
            guard !resolved.isEmpty, resolved.hasPrefix("/") else { return }
            // nono refuses any grant that contains its own state root (the app's nono folder); such a grant is dropped,
            // never widened. The data root is not an agent root in any role.
            if protected == resolved || protected.hasPrefix(resolved + "/") {
                ExternalSandboxLog.logger.notice("Grant dropped: \(resolved, privacy: .public) contains the boundary state")
                return
            }
            var isDirectory: ObjCBool = false
            let exists = manager.fileExists(atPath: resolved, isDirectory: &isDirectory)
            if mustExist && !exists { return }
            // Presets may list single files (`~/.gitconfig`, `~/.npmrc`); nono grants files and folders with different flags.
            var mode = requested
            if exists && !isDirectory.boolValue {
                if mode == .read { mode = .readFile } else if mode == .allow { mode = .allowFile }
            }
            if let index = grants.firstIndex(where: { $0.path == resolved }) {
                let widened = (grants[index].mode == .read && mode == .allow) || (grants[index].mode == .readFile && mode == .allowFile)
                if widened { grants[index] = .init(mode, resolved) }
                return
            }
            grants.append(.init(mode, resolved))
        }
        let readOnly = effective.filesystem == .readOnly
        add(readOnly ? .read : .allow, project)
        if readOnly, let scratch = effective.scratch, !scratch.isEmpty, !scratch.hasPrefix("/"), !scratch.split(separator: "/").contains("..") {
            let folder = project + "/" + scratch
            try? manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
            add(.allow, folder)
        }
        let missingFolders = effective.extraRoots.map { canonical(expand($0.path, home: input.home)) }
            .filter { !manager.fileExists(atPath: $0) && $0 != protected && !$0.hasPrefix(protected + "/") && !protected.hasPrefix($0 + "/") }
        for root in effective.extraRoots { add(root.writable && !readOnly ? .allow : .read, root.path) }
        if let sandbox = effective.commandSandbox, effective.shell == .on {
            for path in sandbox.write { add(.allow, path) }
            for path in sandbox.read { add(.read, path) }
            // Access-set sockets: the socket file only (a link resolves to its target), with nono's deny rule lifted for that
            // file alone. Missing sockets (daemon not installed) are skipped; the next planned process picks them up.
            for path in sandbox.unixSockets ?? [] {
                let resolved = canonical(expand(path, home: input.home))
                guard resolved.hasPrefix("/"), resolved != protected, !resolved.hasPrefix(protected + "/"),
                      manager.fileExists(atPath: resolved), !grants.contains(.init(.unixSocket, resolved)) else { continue }
                grants.append(.init(.unixSocket, resolved))
                if protectedPaths(home: input.home).contains(where: { resolved == $0 || resolved.hasPrefix($0 + "/") }) {
                    grants.append(.init(.bypassProtection, resolved))
                }
            }
            // The app's own cache folder holds the shared build lock every project script takes.
            let caches = input.home.appendingPathComponent("Library/Caches/Switchboard").path
            try? manager.createDirectory(atPath: caches, withIntermediateDirectories: true)
            add(.allow, caches)
        }
        add(.allow, input.providerHome.path, mustExist: false)
        add(.read, input.providerExecutable.resolvingSymlinksInPath().deletingLastPathComponent().path)
        for tree in toolchainTrees { add(.read, tree) }
        add(.read, resources.path)
        for directory in input.workflowDirectories { add(.read, directory.path) }
        for directory in input.attachmentDirectories {
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                add(.read, directory.path)
            } catch {
                ExternalSandboxLog.logger.error("Cannot prepare attachment store: \(directory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        let sharedSkills = input.includeSharedSkills ? SkillCatalog.sharedSkillReadRoots(home: input.home, manager: manager) : []
        for path in sharedSkills { add(.read, path) }
        for path in input.extraReads { add(.read, path) }
        for path in input.extraWrites { add(.allow, path) }
        add(.readFile, input.home.appendingPathComponent(".gitconfig").path)
        add(.read, input.home.appendingPathComponent(".config/git").path)
        let temporary = worker.appendingPathComponent("tmp", isDirectory: true)
        grants.append(.init(.allow, temporary.path))
        grants.append(.init(.read, AgentZshEnvironment.directory.path))
        if input.appServers {
            grants.append(.init(.readFile, resources.appendingPathComponent("SandboxRuntime/mcp_relay.py").path))
            grants.append(.init(.unixSocket, socket.path))
        }
        if input.settingsFile { grants.append(.init(.readFile, worker.appendingPathComponent("settings.json").path)) }
        var executableDirectories: [String] = []
        for tree in toolchainTrees.prefix(2) {
            // nono refuses a policy executable directory that its group or everyone may write (Command Line Tools' usr/bin is).
            for sub in executableSubdirectories where manager.fileExists(atPath: tree + "/" + sub) && !isGroupOrWorldWritable(tree + "/" + sub, manager: manager) {
                executableDirectories.append(tree + "/" + sub)
            }
        }
        let usableModelDomains = AllowedDomainRule.usable(input.modelDomains)
        let resolvedAllowedDomains: [String]?
        if !effective.network {
            resolvedAllowedDomains = usableModelDomains
        } else if let projectDomains = effective.allowedDomains, !projectDomains.isEmpty {
            if !input.appServers {
                let usable = AllowedDomainRule.usable(projectDomains)
                guard !usable.isEmpty else { return .failure(.invalidAllowedDomains) }
                resolvedAllowedDomains = usable
            } else if !usableModelDomains.isEmpty {
                resolvedAllowedDomains = AllowedDomainRule.usable(usableModelDomains + projectDomains)
            } else {
                resolvedAllowedDomains = nil
            }
        } else {
            resolvedAllowedDomains = nil
        }
        var commands: [ExternalSandboxCommand] = []
        var sshAccess: [ResolvedSSHTarget] = [], skippedSSHTargets: [SkippedSSHTarget] = []
        if effective.shell == .on, let sandbox = effective.commandSandbox {
            let trusted = sandbox.unsandboxed
            let signing = trusted.contains("codesign")
            if signing { commands.append(.init(name: "codesign", executable: "/usr/bin/codesign", keychain: true, network: false)) }
            // One `security`, one allow-list: identity listing for signing, the exact secret reads of the project's named
            // items. The rest of the Keychain stays closed (nono refuses any other argv).
            var securityRules: [ExternalSandboxCommand.ArgumentRule] = signing ? [.prefix(["find-identity"])] : []
            for item in KeychainItemRule.usable(sandbox.keychainItems ?? []) {
                securityRules += KeychainItemRule.argumentForms(item).map(ExternalSandboxCommand.ArgumentRule.exact)
            }
            if !securityRules.isEmpty {
                commands.append(.init(name: "security", executable: "/usr/bin/security", keychain: true, network: false, arguments: securityRules))
            }
            if trusted.contains("gh"), let gh = resolveExecutable("gh") {
                commands.append(input.narrowGit ? Self.ghCommand(gh, home: canonical(input.home.path), reads: Self.ghLoginReads(home: input.home))
                                                : .init(name: "gh", executable: gh, sandbox: .init(keychain: true, network: true, reads: Self.ghLoginReads(home: input.home))))
            }
            if trusted.contains(where: { $0.hasPrefix("git ") }), let git = resolveGit() {
                // git's own helpers (remote-https, credential-osxkeychain) by absolute path, and /bin/sh for hooks and helpers.
                var trees = ["/bin"]
                if let execPath = gitExecPath(git) { trees += [execPath, canonical(execPath)] }
                let sorted = Array(Set(trees)).sorted()
                if input.narrowGit {
                    // `git -C <root> push` is accepted for the project and its folders: nono matches whole tokens only.
                    var roots = [project]
                    for root in effective.extraRoots { let path = canonical(expand(root.path, home: input.home)); if !roots.contains(path) { roots.append(path) } }
                    commands.append(Self.gitCommand(git, trees: sorted, home: canonical(input.home.path), roots: roots, proxyActive: resolvedAllowedDomains != nil,
                                                    credentialHelper: Self.gitCredentialHelper()))
                } else {
                    commands.append(.init(name: "git", executable: git,
                                          sandbox: .init(keychain: true, network: true, executableTrees: sorted,
                                                         setEnvironment: ["GIT_PAGER": "cat", "PAGER": "cat"])))
                }
            }
            if input.narrowGit { Self.chainGitHub(&commands) }
            if input.mediateProcessList { commands.append(.init(name: "pgrep", executable: "/usr/bin/pgrep", keychain: false, network: false)) }
            if effective.network {
                for target in SSHTargetRule.usable(sandbox.sshTargets ?? []) {
                    switch SSHTargetRule.resolve(target, home: input.home, manager: manager) {
                    case .success(let access): sshAccess.append(access)
                    case .failure(let reason): skippedSSHTargets.append(.init(target: target, reason: reason))
                    }
                }
                if !sshAccess.isEmpty { commands.append(Self.sshCommand(targets: sshAccess, home: canonical(input.home.path), worker: worker)) }
            }
            assert(commands.allSatisfy { mediatedCommandNames.contains($0.name) }, "A mediated command is missing from mediatedCommandNames")
            if input.commandInventory,
               let command = unrunnableTrustedCommand(trusted, mediated: Set(commands.map(\.name)), grants: grants, home: input.home) {
                return .failure(.trustedCommandOutside(command))
            }
        }
        var result = ExternalSandboxPlan(workerID: input.workerID, project: project, grants: grants, missingFolders: missingFolders, commands: commands,
                                         executableDirectories: executableDirectories, worker: worker, socket: socket,
                                         relay: resources.appendingPathComponent("SandboxRuntime/mcp_relay.py"), temporary: temporary,
                                         sandboxRoot: sandboxRoot)
        result.sshAccess = sshAccess; result.skippedSSHTargets = skippedSSHTargets
        let denied = protectedPaths(home: input.home)
        result.dockerConfig = grants.contains { $0.mode == .bypassProtection }
        result.deniedSecretFiles = huggingFaceTokenPaths.map { canonical(input.home.appendingPathComponent($0).path) }.filter { path in
            grants.contains { path == $0.path || path.hasPrefix($0.path + "/") }
        }
        // Secret env files close in the folders the user granted (project, its folders, shared roots), shared skills and every folder grant
        // inside them (the scratch folder, access-set paths in the project). A path with `*` would read as a glob to nono.
        let userRoots = [project] + effective.extraRoots.map { canonical(expand($0.path, home: input.home)) } + sharedSkills.map(canonical)
        result.secretFileRoots = grants.filter { grant in
            (grant.mode == .allow || grant.mode == .read) && !grant.path.contains("*")
                && userRoots.contains { grant.path == $0 || grant.path.hasPrefix($0 + "/") }
        }.map(\.path)
        result.readsDevelopmentEnv = effective.developmentEnvFiles == true && effective.shell == .on && result.secretFileRoots.contains(project)
        result.allowBrowserMachRendezvous = effective.shell == .on && effective.commandSandbox?.browserMachRendezvous == true
        result.denyShellExecution = input.denyShellExecution && effective.shell == .off
        result.allowedDomains = resolvedAllowedDomains
        if effective.shell == .on && effective.network, let creds = effective.commandSandbox?.proxyCredentials {
            result.proxyCredentials = ProxyCredentialRule.usable(creds)
        }
        result.protectedFolders = effective.extraRoots.map { canonical(expand($0.path, home: input.home)) }
            .filter { root in denied.contains { root == $0 || root.hasPrefix($0 + "/") } }
        return .success(result)
    }

    /// Paths nono 0.81.0 denies through its required groups `deny_credentials` and `deny_keychains_macos` (built-in policy,
    /// checked with `nono run -v --dry-run`). A plain `--allow` does not open them; only `--bypass-protection` does.
    static let protectedHomePaths = [".ssh", ".gnupg", ".aws", ".azure", ".config/gcloud", ".gcloud", ".kube", ".docker", ".git-credentials",
                                     ".netrc", ".npmrc", ".bunfig.toml", ".config/bun/bunfig.toml", ".vault-token", ".credentials", ".secrets",
                                     ".keys", ".pki", ".terraform.d", ".config/op", "Library/Keychains", ".password-store", ".1password",
                                     "Library/Group Containers/2BUA8C4S2C.com.1password", "Library/Application Support/1Password",
                                     "Library/Containers/com.1password.1password"] + huggingFaceTokenPaths
    /// Hugging Face sign-in files. nono has no rule for them and the `python` access set opens the cache folder around the
    /// first two, so the plan denies them itself (`ExternalSandboxPlan.deniedSecretFiles`). `HF_HOME` and `HF_TOKEN` are not covered.
    static let huggingFaceTokenPaths = [".cache/huggingface/token", ".cache/huggingface/stored_tokens", ".huggingface/token"]
    /// Every command the planner may run outside the session's sandbox (channel 2, PERMISSIONS.md section 5).
    public static let mediatedCommandNames = ["codesign", "security", "git", "gh", "pgrep", "ssh"]
    static func protectedPaths(home: URL) -> [String] {
        protectedHomePaths.map { canonical(home.appendingPathComponent($0).path) } + ["/Library/Keychains"]
    }

    /// Rollback switch: `defaults write local.daniil.switchboard ExternalBoundaryGitNarrowingOff -bool YES` gives mediated git
    /// and gh their earlier policy (one sandbox with Keychain and network, `GIT_*` passed, no argument policy) from the next
    /// planned process of a chat.
    public static let gitNarrowingOffKey = "ExternalBoundaryGitNarrowingOff"

    /// Variables every narrowed git or gh sandbox passes from the caller: locale, terminal, temp folder, the boundary's CA file.
    /// `HOME` is listed and also forced (`set_vars`), so the user's `~/.gitconfig` stays the global config.
    public static let plainEnvironment = ["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_*", "TERM", "TMPDIR", "SSL_CERT_FILE"]
    /// What local git work needs from the caller, in the sandbox without Keychain and network: the commit identity and dates a
    /// script sets on purpose (`verification_snapshot.py` commit-tree), a temporary index (`GIT_INDEX_FILE`), the repository
    /// (`GIT_DIR`, `GIT_WORK_TREE`, as `-C` does), an editor for commit and rebase, no editor on merge, no optional index lock.
    /// Never passed: `GIT_CONFIG_*` (config injection, a replaced global or system file), `GIT_SSH*`, `GIT_ASKPASS`,
    /// `SSH_ASKPASS`, `GIT_PROXY_COMMAND`, `GIT_EXTERNAL_DIFF`, `GIT_PAGER`, `GIT_EXEC_PATH`, `GIT_TEMPLATE_DIR`.
    public static let gitLocalEnvironment = plainEnvironment + [
        "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_COMMITTER_DATE",
        "GIT_INDEX_FILE", "GIT_DIR", "GIT_WORK_TREE", "GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_MERGE_AUTOEDIT", "GIT_OPTIONAL_LOCKS"]
    /// The git subcommands that get the Keychain (with network): they talk to the remote and may need its password.
    public static let gitKeychainSubcommands = ["push", "fetch", "ls-remote"]
    /// The one host git's credential helper answers for (user decision 2026-11-13). The remote URL, `url.*.insteadOf` and
    /// `http.*.proxy` are repository config an agent can edit; with a helper for every host it could ask for the stored
    /// password of any site. A URL-scoped helper is asked only when the credential's protocol and host match.
    public static let gitCredentialHost = "github.com"
    /// Prepended to every Keychain invocation, before the caller's arguments, so the repository's own config cannot run code
    /// there: no pager, no hooks, no fsmonitor, no askpass program, a fixed alternate-refs command, only the osxkeychain
    /// credential helper (an empty value resets the helper list, also URL-scoped ones: git's `select_all`), and that helper
    /// only for `gitCredentialHost`, signing only through `gpg`, which the sandbox cannot run. Command-line config is read
    /// last, so it overrides every config file.
    public static func gitKeychainPrepend(helper: String) -> [String] {
        ["--no-pager", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.askPass=",
         "-c", "core.alternateRefsCommand=exit 0", "-c", "credential.helper=", "-c", "credential.https://\(gitCredentialHost).helper=\(helper)",
         "-c", "gpg.format=openpgp", "-c", "gpg.program=gpg"]
    }
    /// Apple's signed copies of the credential helper, in root-owned folders.
    public static let appleGitCredentialHelpers = ["/Library/Developer/CommandLineTools", "/Applications/Xcode.app/Contents/Developer"]
        .map { $0 + "/usr/libexec/git-core/git-credential-osxkeychain" }
    /// The credential helper mediated git runs. macOS checks the caller's code signature against the Keychain item's partition
    /// list, also for an item every app may read. Apple's helper is always `apple:`; Homebrew's is ad-hoc signed, so its
    /// partition is its own hash: every Homebrew update asks again, and "Always Allow" cannot save the answer because the
    /// sandbox only reads the Keychain. Without Apple's tools: git's own helper by name.
    public static func gitCredentialHelper(candidates: [String] = appleGitCredentialHelpers) -> String {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "osxkeychain"
    }
    public static let gitPullRefusal = "git pull does not run with the Keychain under the external boundary: it would run the repository's merge drivers and filters with it. Run `git fetch`, then `git merge --ff-only` or `git rebase`. / git pull под внешней границей не получает Связку ключей: он запустил бы с ней драйверы слияния и фильтры репозитория. Выполни `git fetch`, затем `git merge --ff-only` или `git rebase`."
    public static let gitCredentialRefusal = "git credential is not available under the external boundary: credentials stay in the Keychain. `git push`, `git fetch` and `git ls-remote` use them themselves. / git credential под внешней границей недоступен: учётные данные остаются в Связке ключей, их сами берут `git push`, `git fetch` и `git ls-remote`."
    /// nono does not mark the stdio descriptors it receives from a shim close-on-exec, so every mediated child started
    /// meanwhile inherits them: a mediated reader fed by a mediated writer keeps its own pipe's write end and never sees EOF
    /// (PERMISSIONS.md, known gaps). Only these argv shapes can be matched; the file route covers them.
    public static var gitHashStdinRefusal: String {
        L10n.text(
            "git hash-object --stdin под внешней границей отклонён: если вход идёт от другой посредничаемой команды (`git show … | git hash-object --stdin`), nono оставляет канал открытым и команда зависает. Команда не запущена. Запиши содержимое в файл и выполни `git hash-object -w --path <путь> <файл>`.",
            "git hash-object --stdin is refused under the external boundary: when its input comes from another mediated command (`git show … | git hash-object --stdin`), nono keeps the pipe open and the command hangs. The command did not start. Write the content to a file and run `git hash-object -w --path <path> <file>`."
        )
    }
    public static var gitPathspecStdinRefusal: String {
        L10n.text(
            "git --pathspec-from-file=- под внешней границей отклонён: если вход идёт от другой посредничаемой команды (`git … | git … --pathspec-from-file=-`), nono оставляет канал открытым и команда зависает. Команда не запущена. Запиши пути в файл (например, в `$TMPDIR`) и передай `--pathspec-from-file=<файл>`.",
            "git --pathspec-from-file=- is refused under the external boundary: when its input comes from another mediated command (`git … | git … --pathspec-from-file=-`), nono keeps the pipe open and the command hangs. The command did not start. Write the paths to a file (for example in `$TMPDIR`) and pass `--pathspec-from-file=<file>`."
        )
    }

    /// Mediated git (user decision 2026-11-13). Its own sandbox has neither Keychain nor network: local work keeps the agent's
    /// rights. `push`, `fetch`, `ls-remote` as the first argument (or after `-C <root>`, the project or one of its folders) run
    /// with Keychain read and network, https only, the caller's `GIT_*` dropped and `gitKeychainPrepend` in front; any other
    /// shape (`-c`, `--git-dir`, `--exec-path`, an alias, another `-C` path) stays in the local sandbox. `clone` gets network
    /// without the Keychain (its own options can install filters); `pull` and `credential` are refused with the route.
    public static func gitCommand(_ executable: String, trees: [String], home: String, roots: [String], proxyActive: Bool = false,
                                  credentialHelper: String = "osxkeychain") -> ExternalSandboxCommand {
        let leads: [[String]] = [[]] + roots.map { ["-C", $0] }
        // `/usr/bin/true` and `false` as editors: git runs them by name, outside the helper trees.
        let local = ExternalSandboxCommand.Sandbox(keychain: false, network: false, executableTrees: trees, executableFiles: ["/usr/bin/false", "/usr/bin/true"],
                                                   environment: gitLocalEnvironment,
                                                   setEnvironment: ["GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "file", "HOME": home,
                                                                    "GIT_PAGER": "cat", "PAGER": "cat"])
        var clone = local
        clone.network = true
        clone.setEnvironment["GIT_ALLOW_PROTOCOL"] = "https:file"
        let keychain = ExternalSandboxCommand.Sandbox(keychain: true, network: true,
                                                      allowDomains: proxyActive ? [gitCredentialHost] : nil,
                                                      executableTrees: trees, executableFiles: credentialHelper.hasPrefix("/") ? [credentialHelper] : [],
                                                      environment: plainEnvironment,
                                                      setEnvironment: ["GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "https", "HOME": home,
                                                                       "GIT_EDITOR": ":", "GIT_SEQUENCE_EDITOR": ":",
                                                                       "GIT_PAGER": "cat", "PAGER": "cat"],
                                                      prependArguments: gitKeychainPrepend(helper: credentialHelper))
        let refusals = leads.map { ExternalSandboxCommand.Refusal(.prefix($0 + ["pull"]), reason: gitPullRefusal) }
            + leads.map { ExternalSandboxCommand.Refusal(.prefix($0 + ["credential"]), reason: gitCredentialRefusal) }
            + leads.flatMap { lead in
                [["hash-object", "--stdin"], ["hash-object", "-w", "--stdin"],
                 ["hash-object", "--stdin-paths"], ["hash-object", "-w", "--stdin-paths"]].map {
                    ExternalSandboxCommand.Refusal(.prefix(lead + $0), reason: gitHashStdinRefusal)
                }
            }
            + [ExternalSandboxCommand.Refusal(.contains(["--pathspec-from-file=-"]), reason: gitPathspecStdinRefusal),
               ExternalSandboxCommand.Refusal(.contains(["--pathspec-from-file", "-"]), reason: gitPathspecStdinRefusal)]
        return .init(name: "git", executable: executable, sandbox: local, refusals: refusals,
                     routes: [.init(rules: leads.flatMap { lead in gitKeychainSubcommands.map { .prefix(lead + [$0]) } }, sandbox: keychain),
                              .init(rules: leads.map { .prefix($0 + ["clone"]) }, sandbox: clone)])
    }

    /// The gh subcommands agents run (`gh <name> …`); anything else, extensions and aliases included, is refused by default.
    public static let ghSubcommands = ["pr", "issue", "repo", "api", "run", "workflow", "release", "search", "label", "status", "cache",
                                       "help", "--help", "-h", "version", "--version"]
    public static let ghRefusal = "This gh form is not available under the external boundary (token, extension, alias, config). / Эта форма gh недоступна под внешней границей (токен, расширения, алиасы, настройки)."
    /// Mediated gh (user decision 2026-11-13): Keychain and network as before, an argument allow-list, no `GH_*` or `GIT_*` from
    /// the caller (`GH_HOST`, `GH_CONFIG_DIR`, `GH_TOKEN`, `GH_ENTERPRISE_TOKEN` would redirect the host, config or token), no
    /// pager or prompt.
    public static func ghCommand(_ executable: String, home: String, reads: [String] = []) -> ExternalSandboxCommand {
        // go-keyring reads gh's token with `/usr/bin/security` by absolute path. nono's child exec gate allows only gh and the
        // shims in gh's sandbox; this Seatbelt rule lets that one file run there, with gh's Keychain grant and no argument
        // filter (PERMISSIONS.md, gh gap).
        let sandbox = ExternalSandboxCommand.Sandbox(keychain: true, network: true, executableFiles: ["/usr/bin/security"], environment: plainEnvironment,
                                                     setEnvironment: ["HOME": home, "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1",
                                                                      "GH_PAGER": "cat", "GIT_TERMINAL_PROMPT": "0"], reads: reads)
        let refused: [ExternalSandboxCommand.ArgumentRule] = [.prefix(["auth", "token"]), .contains(["--show-token"]), .prefix(["auth", "git-credential"]),
                                                              .prefix(["extension"]), .prefix(["extensions"]), .prefix(["ext"]), .prefix(["alias"]),
                                                              .prefix(["config", "set"])]
        let allowed: [ExternalSandboxCommand.ArgumentRule] = ghSubcommands.map { .prefix([$0]) }
            + [.exact(["auth", "status"]), .exact(["auth", "status", "--active"]), .exact(["auth", "status", "--hostname", "github.com"])]
        return .init(name: "gh", executable: executable, sandbox: sandbox, arguments: allowed, refusals: refused.map { .init($0, reason: ghRefusal) })
    }

    /// gh's login record for gh's own sandbox (user decision 2026-11-13, an exception to invariant 12 for this one sandbox):
    /// `~/.config/gh` read-only, where `hosts.yml` names the account whose token gh then reads from the Keychain. Nothing
    /// when the folder is missing, a link, or `hosts.yml` holds a plain-text token (`gh auth login --insecure-storage`):
    /// `gh api` can upload any file gh reads, so a readable token file would hand the token to the agent. The app reads the
    /// file only to look for the key; its content goes nowhere.
    public static func ghLoginReads(home: URL, manager: FileManager = .default) -> [String] {
        let folder = home.appendingPathComponent(".config/gh", isDirectory: true)
        guard let type = (try? manager.attributesOfItem(atPath: folder.path))?[.type] as? FileAttributeType, type == .typeDirectory else { return [] }
        let hosts = folder.appendingPathComponent("hosts.yml")
        if let attributes = try? manager.attributesOfItem(atPath: hosts.path) {
            guard attributes[.type] as? FileAttributeType == .typeRegular, (attributes[.size] as? Int ?? .max) <= 1 << 20,
                  let text = try? String(contentsOf: hosts, encoding: .utf8), !holdsPlainToken(text) else { return [] }
        }
        return [canonical(folder.path)]
    }
    /// A `hosts.yml` line that stores a token value (`oauth_token: gho_…`), at any indentation.
    static func holdsPlainToken(_ hostsFile: String) -> Bool {
        hostsFile.split(whereSeparator: \.isNewline).contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("oauth_token:") else { return false }
            let value = trimmed.dropFirst("oauth_token:".count).trimmingCharacters(in: .whitespaces)
            return !value.isEmpty && value != "\"\"" && value != "''"
        }
    }
    public static let sshOptionRefusal = "ssh options before the target are not available under the external boundary: the app sets the key, port and host key. Run `ssh <user>@<host> <command>`."
    public static let sshSessionRefusal = "ssh without a command is refused under the external boundary: there is no interactive session. Run `ssh <user>@<host> <command>`."
    /// Single-letter options refused by name for a readable reason; every other form (`-oKey=value`) meets the default deny.
    static let sshRefusedOptions = ["-o", "-F", "-i", "-I", "-J", "-L", "-R", "-D", "-W", "-A", "-S", "-M", "-p", "-v", "-t", "-T", "-n", "-l"]
    /// Mediated ssh for the chat's targets. The command's own sandbox has neither network nor a key; each target has a route that
    /// reads only its key file and its own host keys, so one target never opens another. The caller's arguments start with
    /// `<user>@<host>` and follow the final `--`: OpenSSH reads nothing after it as an option. `SSH_AUTH_SOCK` never passes.
    public static func sshCommand(targets: [ResolvedSSHTarget], home: String, worker: URL) -> ExternalSandboxCommand {
        let base = ExternalSandboxCommand.Sandbox(keychain: false, network: false, environment: plainEnvironment, setEnvironment: ["HOME": home])
        let routes = targets.map { access -> ExternalSandboxCommand.Route in
            let knownHosts = access.knownHostsFile(worker: worker).path
            var sandbox = base
            sandbox.network = true
            sandbox.readFiles = [access.keyFile, knownHosts]
            sandbox.prependArguments = sshPrepend(access, knownHosts: knownHosts)
            return .init(rules: [.prefix([SSHTargetRule.destination(access.target)])], sandbox: sandbox)
        }
        let destinations = targets.map { SSHTargetRule.destination($0.target) }
        return .init(name: "ssh", executable: "/usr/bin/ssh", sandbox: base, arguments: destinations.map { .prefix([$0]) },
                     refusals: sshRefusedOptions.map { .init(.prefix([$0]), reason: sshOptionRefusal) }
                        + destinations.map { .init(.exact([$0]), reason: sshSessionRefusal) },
                     routes: routes)
    }
    static func sshPrepend(_ access: ResolvedSSHTarget, knownHosts: String) -> [String] {
        let options = [
            "BatchMode=yes", "ConnectTimeout=15", "ConnectionAttempts=1", "ServerAliveInterval=15", "ServerAliveCountMax=3",
            "ProxyCommand=none", "ProxyJump=none", "LocalCommand=none", "PermitLocalCommand=no", "ForwardAgent=no", "ForwardX11=no",
            "ClearAllForwardings=yes", "Tunnel=no", "ControlMaster=no", "ControlPath=none", "ControlPersist=no",
            "ForkAfterAuthentication=no", "UpdateHostKeys=no", "StrictHostKeyChecking=yes", "VerifyHostKeyDNS=no",
            // Quoted: ssh splits this list at spaces, and the worker folder lies in `Application Support`.
            "GlobalKnownHostsFile=/dev/null", "UserKnownHostsFile=\"\(knownHosts)\"", "KnownHostsCommand=none",
            "IdentitiesOnly=yes", "IdentityAgent=none", "PKCS11Provider=none", "SecurityKeyProvider=internal",
            "PreferredAuthentications=publickey", "RequestTTY=no", "EscapeChar=none",
            "User=\(access.target.user)", "HostName=\(access.target.host)", "Port=\(access.target.port ?? 22)",
        ]
        return ["-F", "/dev/null"] + options.flatMap { ["-o", $0] } + ["-i", access.keyFile, "--"]
    }

    /// gh starts git through its shim (`gh pr checks` reads the branch and remote). The git it starts gets exactly the edge
    /// the agent's own git call gets: the local sandbox, the same refusals, push/fetch/ls-remote through the same routes.
    /// (gh's keyring lookup by absolute path is a Seatbelt rule in `ghCommand`, not a chain.)
    static func chainGitHub(_ commands: inout [ExternalSandboxCommand]) {
        guard let gh = commands.firstIndex(where: { $0.name == "gh" }) else { return }
        if let git = commands.firstIndex(where: { $0.name == "git" }) {
            commands[gh].canUse.append("git")
            commands[git].callers.append("gh")
        }
    }

    /// Heads nono can neither run in the session nor mediates here: setuid tools, the unified log, launchd, Apple Events,
    /// process killers, screen capture, Launch Services, system settings (B1 probe, check 4).
    static let unrunnableHeads: Set<String> = ["log", "ps", "launchctl", "sudo", "su", "osascript", "pkill", "killall", "screencapture",
                                               "open", "defaults", "diskutil", "security", "shutdown", "reboot"]
    /// System trees a command may name as an argument without a grant (executables, devices, configuration).
    static let systemPrefixes = ["/usr/", "/bin/", "/sbin/", "/System/", "/Library/Developer/", "/Applications/", "/opt/homebrew/",
                                 "/dev/", "/etc/", "/private/etc/"]
    /// The project command inventory: the first trusted command that can neither be mediated nor run inside the plan's
    /// grants, or nil. The app's base entries (`AccessPresetCatalog.baseUnsandboxed`) are exempt. Both providers apply it
    /// through `Input.commandInventory`.
    public static func unrunnableTrustedCommand(_ trusted: [String], mediated: Set<String>, grants: [ExternalSandboxPlan.Grant], home: URL) -> String? {
        let base = Set(AccessPresetCatalog.baseUnsandboxed)
        func inside(_ raw: String) -> Bool {
            let path = canonical(expand(raw, home: home))
            if systemPrefixes.contains(where: { (path + "/").hasPrefix($0) }) { return true }
            return grants.contains { $0.mode != .unixSocket && $0.mode != .bypassProtection && (path == $0.path || path.hasPrefix($0.path + "/")) }
        }
        for command in trusted where !base.contains(command) {
            let tokens = commandTokens(command)
            guard let head = commandHead(command) else { continue }
            if mediated.contains(head) { continue }
            if unrunnableHeads.contains(head) { return command }
            for token in tokens where token.hasPrefix("/") || token.hasPrefix("~/") || token == "~" {
                if !inside(token) { return command }
            }
        }
        return nil
    }
    static func commandTokens(_ command: String) -> [String] {
        command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }.filter { !$0.isEmpty }
    }
    /// The executable name of a trusted command (`/usr/bin/security find-identity` -> `security`), the name a mediated
    /// command matches.
    public static func commandHead(_ command: String) -> String? { commandTokens(command).first.map { ($0 as NSString).lastPathComponent } }

    static func isGroupOrWorldWritable(_ path: String, manager: FileManager) -> Bool {
        guard let permissions = (try? manager.attributesOfItem(atPath: path))?[.posixPermissions] as? Int else { return true }
        return permissions & 0o022 != 0
    }
    static func expand(_ path: String, home: URL) -> String {
        if path == "~" { return home.path }
        if path.hasPrefix("~/") { return home.path + path.dropFirst(1) }
        return path
    }
    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
    public static func resolveExecutable(_ name: String) -> String? {
        let directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        for directory in directories {
            let candidate = directory + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
    private struct GitExecCacheEntry: Sendable { let modified: Date?; let value: String? }
    private static let gitExecCache = OSAllocatedUnfairLock<[String: GitExecCacheEntry]>(initialState: [:])

    static func gitExecPath(_ git: String) -> String? {
        let modified = (try? FileManager.default.attributesOfItem(atPath: git)[.modificationDate]) as? Date
        if let cached = gitExecCache.withLock({ $0[git] }), cached.modified == modified {
            return cached.value
        }
        let resolved = absolutePathOutput(git, ["--exec-path"])
        gitExecCache.withLock { $0[git] = GitExecCacheEntry(modified: modified, value: resolved) }
        return resolved
    }
    private struct GitBinaryStamp: Equatable, Sendable {
        let exists: Bool
        let executable: Bool
        let resolvedPath: String
        let symlinkDev: Int32
        let symlinkIno: UInt64
        let symlinkMtimeSec: Int64
        let symlinkMtimeNsec: Int64
        let targetDev: Int32
        let targetIno: UInt64
        let targetMtimeSec: Int64
        let targetMtimeNsec: Int64

        static func capture(_ path: String?) -> Self {
            guard let path else {
                return Self(exists: false, executable: false, resolvedPath: "",
                            symlinkDev: 0, symlinkIno: 0, symlinkMtimeSec: 0, symlinkMtimeNsec: 0,
                            targetDev: 0, targetIno: 0, targetMtimeSec: 0, targetMtimeNsec: 0)
            }
            var linkStat = stat()
            guard lstat(path, &linkStat) == 0 else {
                return Self(exists: false, executable: false, resolvedPath: "",
                            symlinkDev: 0, symlinkIno: 0, symlinkMtimeSec: 0, symlinkMtimeNsec: 0,
                            targetDev: 0, targetIno: 0, targetMtimeSec: 0, targetMtimeNsec: 0)
            }
            var targetStat = stat()
            guard stat(path, &targetStat) == 0 else {
                return Self(exists: true, executable: false, resolvedPath: "",
                            symlinkDev: linkStat.st_dev, symlinkIno: linkStat.st_ino,
                            symlinkMtimeSec: Int64(linkStat.st_mtimespec.tv_sec), symlinkMtimeNsec: Int64(linkStat.st_mtimespec.tv_nsec),
                            targetDev: 0, targetIno: 0, targetMtimeSec: 0, targetMtimeNsec: 0)
            }
            let resolved = ExternalSandboxPlanner.canonical(path)
            let exec = access(path, X_OK) == 0
            return Self(exists: true, executable: exec, resolvedPath: resolved,
                        symlinkDev: linkStat.st_dev, symlinkIno: linkStat.st_ino,
                        symlinkMtimeSec: Int64(linkStat.st_mtimespec.tv_sec), symlinkMtimeNsec: Int64(linkStat.st_mtimespec.tv_nsec),
                        targetDev: targetStat.st_dev, targetIno: targetStat.st_ino,
                        targetMtimeSec: Int64(targetStat.st_mtimespec.tv_sec), targetMtimeNsec: Int64(targetStat.st_mtimespec.tv_nsec))
        }
    }
    private struct GitResolveCacheKey: Hashable, Sendable {
        let found: String
        let homebrew: String
    }
    private struct GitResolveCacheEntry: Sendable {
        let homebrewStamp: GitBinaryStamp
        let result: String
        let resultStamp: GitBinaryStamp
    }
    private static let gitResolveCache = OSAllocatedUnfairLock<[GitResolveCacheKey: GitResolveCacheEntry]>(initialState: [:])

    static func resetGitResolveCacheForTesting() {
        gitResolveCache.withLock { $0.removeAll() }
    }

    static func resolveGitCached(found: String? = resolveExecutable("git"), homebrew: String? = "/opt/homebrew/bin/git",
                                 locate: (String) -> String? = { absolutePathOutput("/usr/bin/xcrun", ["--find", $0]) }) -> String? {
        guard found == "/usr/bin/git", let found else { return found }
        let key = GitResolveCacheKey(found: found, homebrew: homebrew ?? "")
        let currentHomebrewStamp = GitBinaryStamp.capture(homebrew)
        if let cached = gitResolveCache.withLock({ $0[key] }),
           cached.homebrewStamp == currentHomebrewStamp,
           GitBinaryStamp.capture(cached.result) == cached.resultStamp {
            return cached.result
        }
        // Lazy: Homebrew git is checked first without spawning `xcrun --find git` when Homebrew git is executable.
        let resolved: String
        if let hb = homebrew, hb != found, currentHomebrewStamp.executable {
            resolved = hb
        } else if let located = locate("git"), located != found, FileManager.default.isExecutableFile(atPath: located) {
            resolved = located
        } else {
            resolved = found
        }
        let resultStamp = GitBinaryStamp.capture(resolved)
        gitResolveCache.withLock {
            $0[key] = GitResolveCacheEntry(homebrewStamp: currentHomebrewStamp, result: resolved, resultStamp: resultStamp)
        }
        return resolved
    }

    /// The git binary a mediated command runs. `/usr/bin/git` is Apple's `xcrun` shim: inside the mediated sandbox it cannot
    /// read Xcode's `Info.plist` or write its cache, so git never starts (seen live 2026-11-12). The app resolves the real
    /// binary once, outside the boundary; it lies in a toolchain tree the worker already reads.
    public static func resolveGit(found: String? = resolveExecutable("git"), homebrew: String? = "/opt/homebrew/bin/git", locate: ((String) -> String?)? = nil) -> String? {
        guard found == "/usr/bin/git" else { return found }
        if let locate {
            // Lazy evaluation: never call `locate("git")` if `homebrew` is already executable.
            if let hb = homebrew, hb != found, FileManager.default.isExecutableFile(atPath: hb) { return hb }
            if let located = locate("git"), located != found, FileManager.default.isExecutableFile(atPath: located) { return located }
            return found
        }
        return resolveGitCached(found: found, homebrew: homebrew)
    }
    /// stdout of a fixed argv when it exits 0 and prints one absolute path.
    public static func absolutePathOutput(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return process.terminationStatus == 0 && path.hasPrefix("/") && !path.contains("\n") ? path : nil
    }
}

/// Launch recipe for a provider process under the boundary: a `setsid` launcher so the whole tree forms one process
/// group that revocation can signal, then `nono run …`, then the provider command.
public struct ExternalSandboxLaunch: Hashable, Sendable {
    public let plan: ExternalSandboxPlan
    public let helper: ExternalSandboxHelper
    /// The chat's own settings proposal folder (`SettingsProposalInbox.chatFolder`), granted writable in the plan; the
    /// provider's environment points there. Nil: no inbox.
    public var settingsInbox: URL?
    public init(plan: ExternalSandboxPlan, helper: ExternalSandboxHelper, settingsInbox: URL? = nil) {
        self.plan = plan; self.helper = helper; self.settingsInbox = settingsInbox
    }
    public static let launcher = "/usr/bin/python3"
    // Foundation's Process already makes the child a process-group leader; setsid then fails with EPERM and is not needed.
    public static let launcherArguments = ["-I", "-c", "import os,sys\ntry:\n    os.setsid()\nexcept PermissionError:\n    pass\nos.execv(sys.argv[1], sys.argv[1:])"]
    /// Strip nono's own XDG overrides before execing the provider so tools inside the boundary resolve `~/.config`
    /// and `~/.local/state` normally (against the session's actual filesystem grants) instead of `Switchboard-sandbox/`.
    public static let providerEnvironmentReset = ["/usr/bin/env", "-u", "XDG_CONFIG_HOME", "-u", "XDG_STATE_HOME"]
    public func command(provider executable: URL, arguments: [String]) -> (executable: URL, arguments: [String]) {
        (URL(fileURLWithPath: Self.launcher),
         Self.launcherArguments + plan.arguments(helper: helper) + ["--"] + Self.providerEnvironmentReset + [executable.path] + arguments)
    }
}

public enum ExternalSandboxLog {
    public static let logger = Logger(subsystem: AppIdentity.logSubsystem, category: "externalSandbox")
}

/// Switchboard-managed read-only `ZDOTDIR` for agent-invoked zsh shells.
/// Enables `NULL_GLOB` (unmatched globs expand to empty instead of aborting), `PIPE_FAIL` (failing pipeline stages
/// are never masked by `| tail`/`| head`), and `NO_BG_NICE` (suppresses `nice(5) failed: operation not permitted`
/// warnings in sandboxed background jobs) without modifying the user's `~/.zshenv` or `~/.zshrc`.
/// Under the external boundary a `git` function also refuses `am`/`apply` that read the patch from a pipe (`gitPipeGuard`).
public enum AgentZshEnvironment {
    public static var directory: URL { ExternalSandboxLocations.agentZdot }
    public static let optionsLine = "setopt NULL_GLOB PIPE_FAIL NO_BG_NICE"
    public static let userZdotdirKey = "SWITCHBOARD_USER_ZDOTDIR"

    public static var files: [String: String] {
        [
            ".zshenv": relay(".zshenv", applyOptions: true) + gitPipeGuard,
            ".zprofile": relay(".zprofile", applyOptions: true),
            ".zshrc": relay(".zshrc", applyOptions: true),
            ".zlogin": relay(".zlogin", applyOptions: false),
        ]
    }

    public static var gitPatchPipeRefusal: String {
        L10n.text(
            "git am и git apply с патчем из канала под внешней границей отклонены: если вход идёт от другой посредничаемой команды (`git format-patch --stdout … | git am`), nono оставляет канал открытым и команда зависает. Команда не запущена. Сохрани патч в файл (например, `git format-patch -o \"$TMPDIR/patches\" …` или `git diff … > \"$TMPDIR/x.patch\"`) и передай путь к файлу.",
            "git am and git apply with a patch from a pipe are refused under the external boundary: when the input comes from another mediated command (`git format-patch --stdout … | git am`), nono keeps the pipe open and the command hangs. The command did not start. Save the patch to a file (for example `git format-patch -o \"$TMPDIR/patches\" …` or `git diff … > \"$TMPDIR/x.patch\"`) and pass the file path."
        )
    }

    /// nono's argv rules cannot express "no patch file" behind an arbitrary `-C <path>`, and they cannot see stdin: a rule there
    /// would also refuse `git am <file>` or the verification queue's `git apply … -`. A usability guard, not a permission:
    /// `command git`, other shells and subprocesses pass it by.
    static var gitPipeGuard: String {
        #"""
        if [[ "${SWITCHBOARD_EXTERNAL_SANDBOX:-}" == 1 ]]; then
          function git {
            emulate -L zsh
            if [[ -p /dev/stdin ]]; then
              local -a rest=("$@")
              while [[ "${rest[1]:-}" == -* ]]; do
                case "${rest[1]}" in
                  -C|-c|--git-dir|--work-tree|--namespace|--config-env) shift rest ;;
                esac
                (( $#rest )) && shift rest
              done
              if [[ "${rest[1]:-}" == (am|apply) ]]; then
                shift rest
                local reads_stdin=1
                while (( $#rest )); do
                  case "${rest[1]}" in
                    --continue|--resolved|-r|--skip|--abort|--quit|--retry|--allow-empty|--show-current-patch*|-h|--help) reads_stdin=0 ;;
                    -p|-C|--directory|--exclude|--include|--whitespace) (( $#rest > 1 )) && shift rest ;;
                    -) reads_stdin=1; break ;;
                    --) (( $#rest > 1 )) && [[ "${rest[2]}" != - ]] && reads_stdin=0; break ;;
                    -*) ;;
                    *) reads_stdin=0 ;;
                  esac
                  shift rest
                done
                if (( reads_stdin )); then
                  print -ru2 -- '\#(gitPatchPipeRefusal)'
                  return 126
                fi
              fi
            fi
            command git "$@"
          }
        fi

        """#
    }

    private static func relay(_ name: String, applyOptions: Bool) -> String {
        var lines = [
            "# Switchboard-managed agent zsh startup (read-only).",
            "if [[ -n \"${\(userZdotdirKey):-}\" && \"${\(userZdotdirKey)}\" != \"${ZDOTDIR:-}\" && -r \"${\(userZdotdirKey)}/\(name)\" ]]; then",
            "  builtin source \"${\(userZdotdirKey)}/\(name)\"",
            "elif [[ -z \"${\(userZdotdirKey)+x}\" && -n \"${HOME:-}\" && \"${HOME}\" != \"${ZDOTDIR:-}\" && -r \"${HOME}/\(name)\" ]]; then",
            "  builtin source \"${HOME}/\(name)\"",
            "fi",
        ]
        if applyOptions { lines.append(optionsLine) }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func materialize(in directory: URL = AgentZshEnvironment.directory,
                                   fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        for (name, contents) in files {
            let target = directory.appendingPathComponent(name)
            let data = Data(contents.utf8)
            if (try? Data(contentsOf: target)) != data {
                try data.write(to: target, options: .atomic)
                try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            }
        }
    }

    public static func environment(inherited: [String: String] = ProcessInfo.processInfo.environment,
                                   directory: URL = AgentZshEnvironment.directory) -> [String: String] {
        var result = ["ZDOTDIR": directory.path]
        if let existing = inherited["ZDOTDIR"], !existing.isEmpty, existing != directory.path {
            result[userZdotdirKey] = existing
        }
        return result
    }
}

/// Signals a worker's process group and any descendants that moved into their own process group (e.g. background Bash
/// tasks): SIGTERM immediately, then SIGKILL after a grace period for any process that still has the same start time.
public enum ProcessGroupTerminator {
    public static func terminate(group pid: Int32, grace: Duration = .seconds(3)) {
        guard pid > 1 else { return }
        let descendants = snapshotDescendants(root: pid)
        let groupAlive = killpg(pid, SIGTERM) == 0
        for child in descendants { kill(child.pid, SIGTERM) }
        guard groupAlive || !descendants.isEmpty else { return }
        Task.detached {
            try? await Task.sleep(for: grace)
            if groupAlive { killpg(pid, SIGKILL) }
            for child in descendants {
                guard let current = ProcessTable.info(child.pid), !current.zombie,
                      abs(current.started.timeIntervalSince(child.started)) < 0.001 else { continue }
                kill(child.pid, SIGKILL)
            }
        }
    }

    private struct TrackedProcess: Sendable { let pid: pid_t; let started: Date }

    /// Captures every live descendant of `root` (and any member of `root`'s process group) before signalling so children
    /// spawned in a separate process group cannot outlive worker revocation.
    private static func snapshotDescendants(root: pid_t) -> [TrackedProcess] {
        let uid = getuid()
        var count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) / MemoryLayout<pid_t>.size + 64)
        count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        let live = Array(pids.prefix(Int(count) / MemoryLayout<pid_t>.size)).filter { $0 > 1 }
        var byParent: [pid_t: [TrackedProcess]] = [:]
        var inGroup: [TrackedProcess] = []
        for pid in live {
            guard let info = ProcessTable.info(pid), info.uid == uid, !info.zombie else { continue }
            let entry = TrackedProcess(pid: pid, started: info.started)
            byParent[info.parent, default: []].append(entry)
            if getpgid(pid) == root { inGroup.append(entry) }
        }
        var seen: Set<pid_t> = [root]
        var queue: [pid_t] = [root]
        var result: [TrackedProcess] = []
        for entry in inGroup where seen.insert(entry.pid).inserted {
            result.append(entry)
            queue.append(entry.pid)
        }
        var head = 0
        while head < queue.count {
            let parent = queue[head]; head += 1
            for child in byParent[parent] ?? [] where seen.insert(child.pid).inserted {
                result.append(child)
                queue.append(child.pid)
            }
        }
        return result
    }
}

/// The MCP host process that serves app-owned servers outside the boundary for one worker.
public actor ExternalSandboxHost {
    static let maxStderrCaptureBytes = 4096
    static let maxStderrSnippetChars = 500
    private var process: Process?
    private let plan: ExternalSandboxPlan
    private let script: URL
    private let startupTimeout: TimeInterval
    public init(plan: ExternalSandboxPlan, resources: URL, startupTimeout: TimeInterval = 10) {
        self.plan = plan
        self.script = resources.appendingPathComponent("SandboxRuntime/mcp_host.py")
        self.startupTimeout = startupTimeout
    }
    public var isRunning: Bool { process?.isRunning == true }
    public func start() throws {
        guard process == nil else { return }
        let child = Process(), output = Pipe(), errors = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-I", script.path, "--socket", plan.socket.path, "--spec", plan.serversFile.path,
                           "--owner-pid", String(ProcessInfo.processInfo.processIdentifier), "--log", plan.hostLog.path]
        child.standardOutput = output; child.standardError = errors
        var environment = ProcessInfo.processInfo.environment
        environment.merge(ProcessLabels.environment()) { _, new in new }
        child.environment = environment
        let startedAt = ProcessInfo.processInfo.systemUptime
        try child.run()
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
        let stderrDrain = BoundedPipeDrain(handle: errors.fileHandleForReading, limit: Self.maxStderrCaptureBytes)
        process = child
        defer { try? output.fileHandleForReading.close() }
        // The host prints `ready` once it listens; a provider started before that would fail its MCP startup.
        let readResult = output.fileHandleForReading.readStartupLine(timeout: startupTimeout)
        guard case .line("ready") = readResult else {
            let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            let exitedBeforeTerminate = Self.awaitNaturalExitIfNotTimeout(child: child, readResult: readResult)
            if child.isRunning { child.terminate() }
            process = nil
            let stderr = stderrDrain.snapshot(waitMilliseconds: 200)
            let snippet = Self.formatStderrSnippet(stderr.text, truncatedByBytes: stderr.truncated)
            let (logCause, localizedCause) = Self.describeCause(readResult)
            let (logStatus, localizedStatus) = Self.describeStatus(child: child, exitedBeforeTerminate: exitedBeforeTerminate)
            ExternalSandboxLog.logger.error(
                "MCP server host failed to start: worker=\(self.plan.workerID, privacy: .public) cause=\(logCause, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) status=\(logStatus, privacy: .public) stderr=\(snippet.isEmpty ? "<empty>" : snippet, privacy: .public)"
            )
            var details = [localizedCause]
            if let localizedStatus { details.append(localizedStatus) }
            if !snippet.isEmpty { details.append("stderr: \(snippet)") }
            let detail = details.joined(separator: ", ")
            throw ClientFailure(L10n.text(
                "Хост MCP-серверов не запустился (\(detail))",
                "The MCP server host did not start (\(detail))"
            ))
        }
    }
    public func stop() {
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    /// Waits briefly for an already-exiting child on EOF/unexpected output so its real exit status is observed before `terminate()`.
    private static func awaitNaturalExitIfNotTimeout(child: Process, readResult: StartupLineRead) -> Bool {
        if case .timeout = readResult { return !child.isRunning }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.2
        while child.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
            usleep(10_000)
        }
        return !child.isRunning
    }

    private static func describeCause(_ result: StartupLineRead) -> (log: String, localized: String) {
        switch result {
        case .timeout:
            return ("timeout", L10n.text("тайм-аут", "timeout"))
        case .eof:
            return ("eof", L10n.text("ранний выход (EOF)", "early exit (EOF)"))
        case .line:
            return ("unexpected_output", L10n.text("неожиданный вывод", "unexpected output"))
        case .error(let code, _):
            return ("read_error(\(code))", L10n.text("ошибка чтения (errno \(code))", "read error (errno \(code))"))
        }
    }

    private static func describeStatus(child: Process, exitedBeforeTerminate: Bool) -> (log: String, localized: String?) {
        guard exitedBeforeTerminate, !child.isRunning else {
            return ("running (terminated)", nil)
        }
        let code = child.terminationStatus
        switch child.terminationReason {
        case .exit:
            return ("exit \(code)", L10n.text("код \(code)", "exit \(code)"))
        case .uncaughtSignal:
            return ("signal \(code)", L10n.text("сигнал \(code)", "signal \(code)"))
        @unknown default:
            return ("status \(code)", L10n.text("код \(code)", "exit \(code)"))
        }
    }

    static func formatStderrSnippet(_ raw: String, truncatedByBytes: Bool, maxChars: Int = maxStderrSnippetChars) -> String {
        let redacted = CodingWorkerRedaction.redact(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !redacted.isEmpty else { return "" }
        if redacted.count > maxChars {
            return String(redacted.prefix(maxChars)) + "…"
        }
        return truncatedByBytes ? redacted + "…" : redacted
    }
}

private enum StartupLineRead: Equatable {
    case line(String)
    case eof(partial: String)
    case timeout(partial: String)
    case error(errno: Int32, partial: String)
}

/// Continuously drains a child pipe off the cooperative pool so a noisy process can never deadlock on a full pipe buffer,
/// while retaining at most `limit` bytes for startup diagnostics.
private final class BoundedPipeDrain: Sendable {
    private struct State {
        var data = Data()
        var truncated = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let group = DispatchGroup()

    init(handle: FileHandle, limit: Int) {
        group.enter()
        DispatchQueue.global(qos: .utility).async { [state, group] in
            defer {
                try? handle.close()
                group.leave()
            }
            let fd = handle.fileDescriptor
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if count == 0 { break }
                let bytes = Array(chunk[0..<count])
                state.withLock { box in
                    let remaining = limit - box.data.count
                    if remaining > 0 {
                        let take = min(remaining, bytes.count)
                        box.data.append(contentsOf: bytes[0..<take])
                        if bytes.count > take { box.truncated = true }
                    } else {
                        box.truncated = true
                    }
                }
            }
        }
    }

    func snapshot(waitMilliseconds: Int) -> (text: String, truncated: Bool) {
        _ = group.wait(timeout: .now() + .milliseconds(waitMilliseconds))
        return state.withLock { box in
            (String(decoding: box.data, as: UTF8.self), box.truncated)
        }
    }
}

private extension FileHandle {
    /// Reads one line with a monotonic deadline, distinguishing timeout, EOF, read error, and a complete line.
    func readStartupLine(timeout seconds: TimeInterval, maxLineBytes: Int = 4096) -> StartupLineRead {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, seconds)
        var buffer = Data()
        let descriptor = fileDescriptor
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return .timeout(partial: String(decoding: buffer, as: UTF8.self)) }
            let remainingMs = Int32(min(Double(Int32.max), ceil(remaining * 1000)))
            var set = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let polled = poll(&set, 1, max(1, remainingMs))
            if polled < 0 {
                if errno == EINTR { continue }
                return .error(errno: errno, partial: String(decoding: buffer, as: UTF8.self))
            }
            if polled == 0 {
                return .timeout(partial: String(decoding: buffer, as: UTF8.self))
            }
            var byte: UInt8 = 0
            let read = Darwin.read(descriptor, &byte, 1)
            if read < 0 {
                if errno == EINTR { continue }
                return .error(errno: errno, partial: String(decoding: buffer, as: UTF8.self))
            }
            if read == 0 {
                return .eof(partial: String(decoding: buffer, as: UTF8.self))
            }
            if byte == 10 {
                return .line(String(decoding: buffer, as: UTF8.self))
            }
            if buffer.count < maxLineBytes {
                buffer.append(byte)
            }
        }
    }
}
