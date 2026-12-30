import Foundation
import CryptoKit
import AgentContract

/// Physical isolation scope for a project's local `funes` semantic memory.
/// Every scope maps to its own `FUNES_HOME` directory outside agent-writable roots so client/agency
/// repositories never leak into personal or other client memories.
public enum SemanticMemoryScope: Hashable, Sendable {
    /// Dedicated per-project Lance dataset (`scopes/project-<uuid>/`). Default when Semantic Memory is enabled.
    case isolated
    /// Shared personal memory (`scopes/personal/`), also readable by the Overview coordinator.
    case personal
    /// Explicitly named shared scope (e.g. `acedia`, `client-acme`), stored at `scopes/shared-<slug>/`.
    case shared(String)
    /// Semantic memory disabled for this project even when the global toggle is on.
    case off

    /// Validates a shared scope slug: lowercase ASCII letters, digits, `-`, `_`, starting with alphanumeric, 1...48 chars.
    public static func normalizedSharedSlug(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 48,
              trimmed != "isolated", trimmed != "personal", trimmed != "off",
              !trimmed.hasPrefix("project-"), !trimmed.hasPrefix("shared-") else { return nil }
        guard let first = trimmed.first, first.isASCII, first.isLetter || first.isNumber else { return nil }
        guard trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return trimmed
    }

    public func displayName(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .isolated: return L10n.text("Изолированный (только этот проект)", "Isolated (this project only)", language: language)
        case .personal: return L10n.text("Личный (personal)", "Personal (personal)", language: language)
        case .shared(let slug): return L10n.text("Общий: \(slug)", "Shared: \(slug)", language: language)
        case .off: return L10n.text("Выключено", "Off", language: language)
        }
    }

    /// The scope a settings proposal names: `isolated`, `personal`, `off` or `shared:<slug>`. Unlike stored state, an
    /// unknown value is refused, never read as `isolated`.
    public static func proposed(_ raw: String) -> SemanticMemoryScope? {
        switch raw {
        case "isolated": return .isolated
        case "personal": return .personal
        case "off": return .off
        default: return raw.hasPrefix("shared:") ? normalizedSharedSlug(String(raw.dropFirst(7))).map(SemanticMemoryScope.shared) : nil
        }
    }

    /// Stable directory identifier under `funes/scopes/` for a given project ID. Nil when `.off`.
    public func directoryName(projectID: UUID) -> String? {
        switch self {
        case .isolated: return "project-\(projectID.uuidString.lowercased())"
        case .personal: return "personal"
        case .shared(let slug):
            guard let normalized = Self.normalizedSharedSlug(slug) else { return "project-\(projectID.uuidString.lowercased())" }
            return "shared-\(normalized)"
        case .off: return nil
        }
    }

    /// Human-readable scope label shown in MCP responses.
    public func label(projectID: UUID) -> String? {
        switch self {
        case .isolated: return "isolated:\(projectID.uuidString.lowercased().prefix(8))"
        case .personal: return "personal"
        case .shared(let slug):
            guard let normalized = Self.normalizedSharedSlug(slug) else { return "isolated:\(projectID.uuidString.lowercased().prefix(8))" }
            return "shared:\(normalized)"
        case .off: return nil
        }
    }
}

extension SemanticMemoryScope: Codable {
    private enum CodingKeys: String, CodingKey { case kind, slug }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let raw = try? single.decode(String.self) {
            switch raw {
            case "isolated": self = .isolated
            case "personal": self = .personal
            case "off": self = .off
            default:
                if raw.hasPrefix("shared:"), let slug = Self.normalizedSharedSlug(String(raw.dropFirst(7))) {
                    self = .shared(slug)
                } else {
                    // Fail closed: unknown stored scope falls back to isolated, never a shared scope.
                    self = .isolated
                }
            }
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "isolated"
        switch kind {
        case "personal": self = .personal
        case "off": self = .off
        case "shared":
            if let slug = try container.decodeIfPresent(String.self, forKey: .slug).flatMap(Self.normalizedSharedSlug) {
                self = .shared(slug)
            } else {
                self = .isolated
            }
        default: self = .isolated
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .isolated:
            try container.encode("isolated", forKey: .kind)
        case .personal:
            try container.encode("personal", forKey: .kind)
        case .shared(let slug):
            if let normalized = Self.normalizedSharedSlug(slug) {
                try container.encode("shared", forKey: .kind)
                try container.encode(normalized, forKey: .slug)
            } else {
                try container.encode("isolated", forKey: .kind)
            }
        case .off:
            try container.encode("off", forKey: .kind)
        }
    }
}

/// Canonical on-disk layout under `~/Library/Application Support/Switchboard/funes/`.
public struct SemanticMemoryPaths: Sendable, Equatable {
    public let root: URL

    public init(appDataRoot: URL) {
        self.root = appDataRoot.appendingPathComponent("funes", isDirectory: true).standardizedFileURL
    }

    public init(funesRoot: URL) {
        self.root = funesRoot.standardizedFileURL
    }

    public var binaryURL: URL { root.appendingPathComponent("bin/funes") }
    public var hfHomeURL: URL { root.appendingPathComponent("hf-cache", isDirectory: true) }
    public var scopesRootURL: URL { root.appendingPathComponent("scopes", isDirectory: true) }
    public var watermarksURL: URL { root.appendingPathComponent("watermarks.json") }

    public func scopeRoot(directoryName: String) -> URL {
        scopesRootURL.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// The models `funes index --multilingual` and `funes recall` load; `runtime.lock.json` lists the same ones.
    public static let requiredModels = ["intfloat/multilingual-e5-small", "Alibaba-NLP/gte-reranker-modernbert-base"]

    public var modelsReady: Bool {
        Self.requiredModels.allSatisfy { model in
            let snapshots = hfHomeURL.appendingPathComponent("hub/models--\(model.replacingOccurrences(of: "/", with: "--"))/snapshots")
            let revisions = (try? FileManager.default.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)) ?? []
            return revisions.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("model.safetensors").path) }
        }
    }

    /// An index keeps the embedding model it was created with, so another model needs another directory.
    public func funesHome(directoryName: String) -> URL {
        scopeRoot(directoryName: directoryName).appendingPathComponent("home-multilingual", isDirectory: true)
    }

    /// The index of the English-only model used until 2026-12-30.
    public func englishFunesHome(directoryName: String) -> URL {
        scopeRoot(directoryName: directoryName).appendingPathComponent("home", isDirectory: true)
    }

    public func exportsDirectory(directoryName: String) -> URL {
        scopeRoot(directoryName: directoryName).appendingPathComponent("exports", isDirectory: true)
    }

    /// Present while the scope has exports that no successful `funes index` run has covered yet.
    public func pendingIndexMarker(directoryName: String) -> URL {
        scopeRoot(directoryName: directoryName).appendingPathComponent(".index-pending")
    }

    public func hasIndex(directoryName: String) -> Bool {
        FileManager.default.fileExists(atPath: funesHome(directoryName: directoryName).appendingPathComponent("memory/chunks.lance").path)
    }

    public func exportFile(directoryName: String, chatID: String) -> URL {
        let safe = chatID.replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        return exportsDirectory(directoryName: directoryName).appendingPathComponent("\(safe).funes.jsonl")
    }
}

/// Parsed `FunesRuntime/runtime.lock.json` metadata and binary SHA-256 verification.
public struct SemanticMemoryRuntimeLock: Codable, Equatable, Sendable {
    public struct PlatformAsset: Codable, Equatable, Sendable {
        public let asset: String
        public let url: String
        public let sha256: String
    }
    public let version: String
    public let license: String
    public let platforms: [String: PlatformAsset]

    public static func load(resources: URL?) -> SemanticMemoryRuntimeLock? {
        guard let lockURL = resources?.appendingPathComponent("FunesRuntime/runtime.lock.json"),
              let data = try? Data(contentsOf: lockURL) else { return nil }
        return try? JSONDecoder().decode(SemanticMemoryRuntimeLock.self, from: data)
    }

    public var macOSArm64Asset: PlatformAsset? { platforms["arm64-apple-darwin"] }

    public func verifyBinary(at url: URL) -> Bool {
        guard let expected = macOSArm64Asset?.sha256, !expected.isEmpty else { return false }
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              fm.isExecutableFile(atPath: url.path),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return actual == expected
    }
}

/// Authoritative Channel 3 policy resolving a chat's `AgentMemoryGrant`.
public enum SemanticMemoryPolicy {
    public static let serverName = AppIdentity.mcpMemory

    /// Resolves the scoped `AgentMemoryGrant` for a chat, or `nil` when semantic memory is disabled,
    /// excluded for this chat type, or the binary is not installed.
    public static func grant(
        enabled: Bool,
        project: Project?,
        isCoordinator: Bool,
        scheduled: Bool,
        isAutonomousWorker: Bool,
        isAuditChat: Bool,
        isChatSearch: Bool,
        paths: SemanticMemoryPaths,
        requireExecutableBinary: Bool = true
    ) -> AgentMemoryGrant? {
        guard enabled, !scheduled, !isAutonomousWorker, !isAuditChat, !isChatSearch else { return nil }
        if requireExecutableBinary {
            let fm = FileManager.default
            guard let attrs = try? fm.attributesOfItem(atPath: paths.binaryURL.path),
                  (attrs[.type] as? FileAttributeType) == .typeRegular,
                  fm.isExecutableFile(atPath: paths.binaryURL.path) else { return nil }
        }
        // Locked decision #5: Overview coordinator gets read-only access strictly to `personal` scope;
        // client and isolated project scopes are never exposed to the coordinator.
        if isCoordinator {
            return AgentMemoryGrant(
                scopeID: "personal",
                binaryPath: paths.binaryURL,
                funesHome: paths.funesHome(directoryName: "personal"),
                hfHome: paths.hfHomeURL
            )
        }
        guard let project else { return nil }
        let scope = project.resolvedMemoryScope
        guard let dirName = scope.directoryName(projectID: project.id),
              let label = scope.label(projectID: project.id) else { return nil }
        return AgentMemoryGrant(
            scopeID: label,
            binaryPath: paths.binaryURL,
            funesHome: paths.funesHome(directoryName: dirName),
            hfHome: paths.hfHomeURL
        )
    }

    /// Validated command-line arguments (after `/usr/bin/python3`) for `FunesRuntime/server.py`.
    public static func serverArguments(
        resources: URL?,
        grant: AgentMemoryGrant?,
        maxObservationBytes: Int? = nil,
        idleTimeoutSeconds: Int = 300
    ) -> [String]? {
        guard let resources, let grant else { return nil }
        let script = resources.appendingPathComponent("FunesRuntime/server.py")
        guard FileManager.default.fileExists(atPath: script.path),
              !grant.scopeID.isEmpty,
              grant.binaryPath.isFileURL,
              grant.funesHome.isFileURL,
              grant.hfHome.isFileURL else { return nil }
        var args = [
            "-I", "-B", script.path,
            "--bin", grant.binaryPath.standardizedFileURL.path,
            "--funes-home", grant.funesHome.standardizedFileURL.path,
            "--hf-home", grant.hfHome.standardizedFileURL.path,
            "--scope", grant.scopeID,
            "--idle-timeout", String(max(10, idleTimeoutSeconds)),
        ]
        if let maxObservationBytes {
            args += ["--max-observation-bytes", String(maxObservationBytes)]
        }
        return args
    }
}
