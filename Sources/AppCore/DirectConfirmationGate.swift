import Foundation
import Security

/// Where a request for a `DirectDangerousAction` comes from.
public enum DangerousActionOrigin: Equatable, Sendable {
    /// A paired browser on the Direct Tailscale connection, by its Web session.
    case direct(sessionID: UUID)
    /// The cloud command queue, which can never confirm such an action.
    case supabase
}

public enum DirectConfirmationRefusal: String, Error, Equatable, Sendable, CaseIterable {
    case supabaseOrigin = "direct_only"
    case missingToken = "confirmation_missing"
    case expiredToken = "confirmation_expired"
    case reusedToken = "confirmation_reused"
    case mismatched = "confirmation_mismatch"

    public func localizedMessage(language: AppLanguage? = nil) -> String {
        let language = language ?? L10n.language
        return switch self {
        case .supabaseOrigin: L10n.text("Это действие доступно только через прямое подключение Tailscale.", "This action is available only over the Direct Tailscale connection.", language: language)
        case .missingToken: L10n.text("Действие не подтверждено. Подтверди его и повтори.", "The action is not confirmed. Confirm it and try again.", language: language)
        case .expiredToken: L10n.text("Подтверждение устарело. Подтверди действие ещё раз.", "The confirmation expired. Confirm the action again.", language: language)
        case .reusedToken: L10n.text("Это подтверждение уже использовано. Подтверди действие ещё раз.", "This confirmation was already used. Confirm the action again.", language: language)
        case .mismatched: L10n.text("Подтверждение не подходит к этому действию. Подтверди действие ещё раз.", "The confirmation does not match this action. Confirm the action again.", language: language)
        }
    }
    public var directError: DirectActionError { DirectActionError(status: 403, errorCode: rawValue, message: localizedMessage()) }
}

/// One-time confirmations of dangerous Web actions. Tokens exist only in memory and in the answer to the browser that asked:
/// never write them to disk, logs or snapshots, and never offer them to an agent tool.
public final class DirectConfirmationGate: @unchecked Sendable {
    private struct Record {
        let sessionID: UUID, action: String, target: String, expiresAt: Date
        var isUsed = false
    }
    /// Used and expired tokens stay known for a while, so their refusal names the reason.
    private static let recordLimit = 256

    private let now: @Sendable () -> Date
    private let ttl: TimeInterval
    private let lock = NSLock()
    private var records: [String: Record] = [:]
    /// Oldest first.
    private var order: [String] = []

    public init(now: @escaping @Sendable () -> Date = { Date() }, ttl: TimeInterval = 60) {
        self.now = now; self.ttl = ttl
    }

    public func issue(sessionID: UUID, action: String, target: String) -> (token: String, expiresAt: Date) {
        var bytes = [UInt8](repeating: 0, count: 32)
        // Without random bytes a token could be guessed; there is no safe way to go on.
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { preconditionFailure("No random bytes") }
        let token = WebPushCrypto.base64URL(Data(bytes)), expiresAt = now().addingTimeInterval(ttl)
        lock.withLock {
            records[token] = Record(sessionID: sessionID, action: action, target: target, expiresAt: expiresAt)
            order.append(token)
            if order.count > Self.recordLimit { records[order.removeFirst()] = nil }
        }
        return (token, expiresAt)
    }

    public func consume(token: String?, origin: DangerousActionOrigin, action: String, target: String) -> Result<Void, DirectConfirmationRefusal> {
        guard case .direct(let sessionID) = origin else { return .failure(.supabaseOrigin) }
        guard let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.missingToken) }
        return lock.withLock {
            guard let record = records[token] else { return .failure(.mismatched) }
            guard !record.isUsed else { return .failure(.reusedToken) }
            guard now() <= record.expiresAt else { return .failure(.expiredToken) }
            guard record.sessionID == sessionID, record.action == action, record.target == target else { return .failure(.mismatched) }
            records[token]?.isUsed = true
            return .success(())
        }
    }
}

/// Which changes of a project's access only take rights away, so they need no confirmation and work over every channel.
public enum ProjectAccessChangePolicy {
    /// True only for a built-in role of a lower rank that adds no right in any dimension. The rank alone is not enough:
    /// Reader ranks below Editor, but has the network and connectors that Editor lacks.
    public static func isStrictlyNarrowerRole(from: AgentRole, to: AgentRole) -> Bool {
        guard from.builtin, to.builtin, to.id != from.id, to.rank < from.rank else { return false }
        let old = from.profile, new = to.profile
        // It already has every right, also those that its profile does not name (.env files, the research folder, audit runs).
        if old.isUnrestricted { return true }
        // An audit role runs without restrictions.
        guard !new.audit || old.audit, !to.acceptsExtraRoots || from.acceptsExtraRoots,
              rank(new.filesystem) <= rank(old.filesystem), !new.network || old.network, !new.webSearch || old.webSearch,
              rank(new.shell) <= rank(old.shell), rank(new.projectWrites) <= rank(old.projectWrites), rank(new.browser) <= rank(old.browser),
              rank(new.connectors) <= rank(old.connectors), rank(new.approvals) <= rank(old.approvals),
              includes(old.cookieImport, new.cookieImport), new.developmentEnvFiles != true || old.developmentEnvFiles == true,
              new.scratch == nil || new.scratch == old.scratch, new.subagentRole == nil || new.subagentRole == old.subagentRole else { return false }
        // Only commands are inspected.
        return new.shell != .on || (Set(new.commandInspection.deny).isSuperset(of: old.commandInspection.deny)
            && Set(new.commandInspection.deny + new.commandInspection.ask).isSuperset(of: old.commandInspection.ask)
            && (new.commandInspection.denyRootRemoval || !old.commandInspection.denyRootRemoval))
    }

    private static func rank(_ value: AgentPermissionProfile.Filesystem) -> Int {
        switch value { case .readOnly: 0; case .project: 1; case .unrestricted: 2 }
    }
    private static func rank(_ value: AgentPermissionProfile.Shell) -> Int {
        switch value { case .off: 0; case .sandboxed: 1; case .on: 2 }
    }
    private static func rank(_ value: AgentPermissionProfile.ProjectWrites) -> Int {
        switch value { case .ask: 0; case .silent: 1 }
    }
    private static func rank(_ value: AgentPermissionProfile.Browser) -> Int {
        switch value { case .off: 0; case .app: 1; case .appAndUserChrome: 2 }
    }
    private static func rank(_ value: AgentPermissionProfile.Connectors) -> Int {
        switch value { case .off: 0; case .read: 1; case .askWrites: 2; case .all: 3 }
    }
    private static func rank(_ value: AgentPermissionProfile.Approvals) -> Int {
        switch value { case .blocked: 0; case .ask: 1; case .never: 2 }
    }
    private static func includes(_ old: AgentPermissionProfile.CookieImport, _ new: AgentPermissionProfile.CookieImport) -> Bool {
        switch (old, new) {
        case (.any, _), (_, .none): true
        case (.sites(let old), .sites(let new)): Set(old).isSuperset(of: new)
        default: false
        }
    }
}

public enum FolderRefusal: Error, Equatable, Sendable, CaseIterable {
    case invalidPath, notFound, notDirectory, unreadable
    /// The home folder or a folder around it: it can be browsed, but not become a project.
    case home
    /// A protected folder, a folder inside one, or a folder that contains one.
    case protected

    public var errorCode: String {
        switch self {
        case .invalidPath: "invalid_path"
        case .notFound: "folder_not_found"
        case .notDirectory: "not_a_folder"
        case .unreadable: "folder_unreadable"
        case .home, .protected: "protected_folder"
        }
    }
    public func localizedMessage(language: AppLanguage? = nil) -> String {
        let language = language ?? L10n.language
        return switch self {
        case .invalidPath: L10n.text("Нужен полный путь к папке.", "A full folder path is required.", language: language)
        case .notFound: L10n.text("Такой папки нет на Mac.", "This folder does not exist on the Mac.", language: language)
        case .notDirectory: L10n.text("Это файл, а не папка.", "This is a file, not a folder.", language: language)
        case .unreadable: L10n.text("Mac не разрешает прочитать эту папку.", "The Mac does not allow reading this folder.", language: language)
        case .home: L10n.text("Домашнюю папку целиком нельзя выбрать. Выбери папку внутри неё.",
                              "The whole home folder cannot be chosen. Choose a folder inside it.", language: language)
        case .protected: L10n.text("Эта папка защищена или содержит защищённые данные: системные файлы, ключи или данные приложений.",
                                   "This folder is protected or contains protected data: system files, keys or app data.", language: language)
        }
    }
    public var directError: DirectActionError {
        let status = switch self {
        case .invalidPath, .notDirectory: 400
        case .notFound: 404
        case .unreadable, .home, .protected: 403
        }
        return DirectActionError(status: status, errorCode: errorCode, message: localizedMessage())
    }
}

/// Which folders of this Mac a paired browser may list and turn into projects.
public enum ProtectedFolderPolicy {
    /// Compared without case, like the file system does: `~/.SSH` opens `~/.ssh`.
    private struct Rules {
        /// Refused with everything inside.
        private static let systemRoots = ["/System", "/Library", "/etc", "/usr", "/bin", "/sbin", "/var", "/dev"]
        /// Refused themselves; folders inside follow the other rules.
        private static let containers: Set<String> = ["/", "/private", "/volumes"]
        private static let homeFolders = [".claude", ".codex", ".gemini", ".config/gh"]

        private let home: Set<String>, roots: Set<String>

        init(home: URL, dataRoots: [String]?, sandboxRoot: String) {
            let paths = Self.systemRoots + (dataRoots ?? SharedRoots.defaultDataRoots(home: home.path)) + [sandboxRoot]
                + ExternalSandboxPlanner.protectedPaths(home: home) + Self.homeFolders.map { home.appendingPathComponent($0).path }
            // Both forms: a protected folder may itself be a link to another place.
            roots = Set(paths.flatMap { [Self.key($0), Self.key(ProtectedFolderPolicy.resolved($0))] })
            self.home = [Self.key(home.path), Self.key(ProtectedFolderPolicy.resolved(home.path))]
        }

        static func key(_ path: String) -> String {
            let key = path.lowercased()
            // `/etc`, `/var` and `/tmp` are links into `/private`.
            return key.hasPrefix("/private/") ? String(key.dropFirst("/private".count)) : key
        }
        private static func contains(_ folder: String, _ path: String) -> Bool { folder == path || path.hasPrefix(folder + "/") }

        func canBrowse(_ resolved: String) -> Bool {
            let key = Self.key(resolved)
            return !Self.containers.contains(key) && !roots.contains { Self.contains($0, key) }
        }
        func selectionRefusal(_ resolved: String) -> FolderRefusal? {
            guard canBrowse(resolved) else { return .protected }
            let key = Self.key(resolved)
            if home.contains(where: { Self.contains(key, $0) }) { return .home }
            // A project opens everything inside it, so it must not contain a protected folder either.
            return roots.contains { Self.contains(key, $0) } ? .protected : nil
        }
    }

    /// The real location: links resolved, and the letter case the disk has.
    private static func resolved(_ path: String) -> String {
        func followed(_ path: String) -> URL { URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath() }
        let url = followed(path)
        guard let real = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else { return url.path }
        return followed(real).path
    }

    /// The form that a confirmation is bound to; nil when the text is not a full path.
    public static func canonicalPath(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let full = SharedRoots.canonical(path, home: home.path)
        guard full.hasPrefix("/"), !DirectRemoteProtocol.hasControlCharacters(path) else { return nil }
        return resolved(full)
    }

    private static func directoryRefusal(_ path: String) -> FolderRefusal? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return .notFound }
        return isDirectory.boolValue ? nil : .notDirectory
    }

    /// The canonical path of a folder that may become a project.
    public static func validateProjectFolder(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser, dataRoots: [String]? = nil,
                                             sandboxRoot: String = ExternalSandboxLocations.root.path,
                                             requireExistingDirectory: Bool = true) -> Result<String, FolderRefusal> {
        guard let folder = canonicalPath(path, home: home) else { return .failure(.invalidPath) }
        // Before the disk is asked, so the answer does not tell whether something exists in a protected folder.
        if let refusal = Rules(home: home, dataRoots: dataRoots, sandboxRoot: sandboxRoot).selectionRefusal(folder) { return .failure(refusal) }
        if requireExistingDirectory, let refusal = directoryRefusal(folder) { return .failure(refusal) }
        return .success(folder)
    }

    /// Whether the folder is outside the protected ones; it need not exist.
    public static func canBrowseDirectory(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser, dataRoots: [String]? = nil,
                                          sandboxRoot: String = ExternalSandboxLocations.root.path) -> Bool {
        canonicalPath(path, home: home).map(Rules(home: home, dataRoots: dataRoots, sandboxRoot: sandboxRoot).canBrowse) ?? false
    }

    /// The folders inside `path`, or inside the home folder. Files, hidden folders and protected folders are left out.
    /// `allowExistingProjects` lets the folder of a project be chosen too; the other rules stay.
    public static func listSubdirectories(at path: String?, existingProjectPaths: Set<String>, allowExistingProjects: Bool = false,
                                          home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                          dataRoots: [String]? = nil,
                                          sandboxRoot: String = ExternalSandboxLocations.root.path) -> Result<DirectFolderListResponse, FolderRefusal> {
        guard let folder = canonicalPath(path ?? home.path, home: home) else { return .failure(.invalidPath) }
        let rules = Rules(home: home, dataRoots: dataRoots, sandboxRoot: sandboxRoot)
        guard rules.canBrowse(folder) else { return .failure(.protected) }
        if let refusal = directoryRefusal(folder) { return .failure(refusal) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return .failure(.unreadable) }
        let projects = Set(existingProjectPaths.map { Rules.key(resolved($0)) })
        let entries = names.filter { !$0.hasPrefix(".") }.compactMap { name -> DirectFolderEntry? in
            let child = resolved(folder + "/" + name)
            guard rules.canBrowse(child), directoryRefusal(child) == nil else { return nil }
            let isProject = projects.contains(Rules.key(child))
            return DirectFolderEntry(name: name, path: child, canSelect: (allowExistingProjects || !isProject) && rules.selectionRefusal(child) == nil, isAlreadyProject: isProject)
        }.sorted {
            let order = $0.name.caseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.name < $1.name : order == .orderedAscending
        }
        let parent = URL(fileURLWithPath: folder).deletingLastPathComponent().path
        let refusal = rules.selectionRefusal(folder)?.localizedMessage() ?? (!allowExistingProjects && projects.contains(Rules.key(folder)) ? alreadyProjectMessage() : nil)
        return .success(DirectFolderListResponse(path: folder, parentPath: rules.canBrowse(parent) ? parent : nil, homePath: resolved(home.path),
                                                 canSelectCurrent: refusal == nil, currentRefusalReason: refusal, entries: entries))
    }

    public static func alreadyProjectMessage() -> String { L10n.text("Эта папка уже добавлена как проект.", "This folder is already a project.") }
}
