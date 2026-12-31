import CryptoKit
import Foundation
import os
import AgentContract

/// SSH destinations a project offers to its chats (PERMISSIONS.md, channel 2). Only a chat where the user turned on
/// `RoleAddOn.ssh` gets them: mediated `ssh` then reads exactly one key file per target, while `~/.ssh` stays closed to the
/// session. A target is a channel for remote commands and data outside `commandInspection` and `allowedDomains`.
public enum SSHTargetRule {
    public typealias Target = AgentPermissionProfile.SSHTarget
    public static let maximumPerProject = 16
    public static let maximumPerChange = 8
    static let maximumKeyNameLength = 128
    /// Files of `~/.ssh` that are never a private key; compared in lower case because APFS ignores case.
    static let reservedKeyNames: Set<String> = ["config", "known_hosts", "known_hosts.old", "authorized_keys", "authorized_keys2", "environment", "rc"]

    public enum Rejection: Error, Equatable, Sendable {
        case host, user, port, keyName, reservedKeyName, duplicate, limit
        public func message(language: AppLanguage = L10n.language) -> String {
            switch self {
            case .host: L10n.text("Хост: имя или адрес IPv4 без порта, пробелов и `@`, например build.example.com.",
                                  "Host: a name or an IPv4 address without a port, spaces or `@`, e.g. build.example.com.", language: language)
            case .user: L10n.text("Пользователь: до 64 латинских букв, цифр и знаков `.`, `_`, `-`; первый знак не `-`.",
                                  "User: up to 64 ASCII letters, digits and `.`, `_`, `-`; the first character is not `-`.", language: language)
            case .port: L10n.text("Порт: число от 1 до 65535.", "Port: a number from 1 to 65535.", language: language)
            case .keyName: L10n.text("Ключ: имя одного файла в ~/.ssh без пути и пробелов, например id_ed25519.",
                                     "Key: the name of one file in ~/.ssh without a path or spaces, e.g. id_ed25519.", language: language)
            case .reservedKeyName: L10n.text("Этот файл из ~/.ssh не является закрытым ключом. Укажи файл закрытого ключа.",
                                             "This file in ~/.ssh is not a private key. Choose a private key file.", language: language)
            case .duplicate: L10n.text("Этот пользователь и хост уже есть в проекте. Чтобы сменить ключ или порт, сначала убери прежнюю цель.",
                                       "The project already has this user and host. To change the key or port, remove the existing target first.", language: language)
            case .limit: L10n.text("В проекте уже \(maximumPerProject) SSH-целей.", "The project already has \(maximumPerProject) SSH targets.", language: language)
            }
        }
    }

    /// The stored form (trimmed, lowercase host, port 22 as nil), or why the target is refused.
    public static func checked(_ raw: Target) -> Result<Target, Rejection> {
        let host = raw.host.trimmingCharacters(in: .whitespaces).lowercased()
        let user = raw.user.trimmingCharacters(in: .whitespaces)
        let key = raw.keyName.trimmingCharacters(in: .whitespaces)
        guard isHost(host) else { return .failure(.host) }
        guard !user.isEmpty, user.count <= 64, !user.hasPrefix("-"), consists(user, of: "._-") else { return .failure(.user) }
        if let port = raw.port, !(1...65535).contains(port) { return .failure(.port) }
        guard !key.isEmpty, key.count <= maximumKeyNameLength, !key.hasPrefix("."), !key.hasPrefix("-"), !key.contains(".."),
              consists(key, of: "._-@+=,") else { return .failure(.keyName) }
        guard !reservedKeyNames.contains(key.lowercased()), !key.lowercased().hasSuffix(".pub") else { return .failure(.reservedKeyName) }
        return .success(Target(host: host, user: user, keyName: key, port: raw.port == 22 ? nil : raw.port))
    }
    private static func consists(_ text: String, of extra: String) -> Bool {
        text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
    }
    private static func isHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-") && consists(String($0), of: "-") }) else { return false }
        // A name that ends in a number is an address: only the plain four-part form, not `127.1`.
        guard labels.last?.allSatisfy(\.isNumber) == true else { return true }
        return labels.count == 4 && labels.allSatisfy { label in Int(label).map { $0 <= 255 && String($0) == label } == true }
    }

    /// `targets` with one more, or why it cannot be added. The user and the host identify a target.
    public static func adding(_ raw: Target, to targets: [Target]) -> Result<[Target], Rejection> {
        checked(raw).flatMap { target in
            let current = usable(targets)
            if current.contains(where: { destination($0) == destination(target) }) { return .failure(.duplicate) }
            return current.count >= maximumPerProject ? .failure(.limit) : .success(current + [target])
        }
    }
    /// The targets that may be applied: valid ones, the first per user and host, at most `maximumPerProject`.
    public static func usable(_ targets: [Target]) -> [Target] {
        var result: [Target] = []
        for raw in targets {
            guard case .success(let target) = checked(raw), !result.contains(where: { destination($0) == destination(target) }) else { continue }
            result.append(target)
            if result.count == maximumPerProject { break }
        }
        return result
    }

    /// The exact argument that names a target on the command line.
    public static func destination(_ target: Target) -> String { "\(target.user)@\(target.host)" }
    /// `user@host[:port]`, without the key.
    public static func label(_ target: Target) -> String { destination(target) + (target.port.map { ":\($0)" } ?? "") }

    // MARK: - Settings proposal lines

    /// Names the key file, so only for the Mac; the web client gets `label`.
    public static func addLine(_ target: Target, language: AppLanguage = L10n.language) -> String {
        L10n.text("SSH-цель: \(label(target)), ключ \(target.keyName)", "SSH target: \(label(target)), key \(target.keyName)", language: language)
    }
    public static func removeLine(_ target: Target, language: AppLanguage = L10n.language) -> String {
        L10n.text("Убрать SSH-цель (доступ сужается): ", "Remove SSH target (access gets narrower): ", language: language) + label(target)
    }
    public static func remoteExecutionWarning(language: AppLanguage = L10n.language) -> String {
        L10n.text("Чаты с включённым SSH смогут выполнять команды на этом хосте и передавать туда данные. Проверка команд и список разрешённых доменов на это не действуют.",
                  "Chats with SSH turned on will be able to run commands on this host and send data to it. Command inspection and the allowed domains list do not apply to this.", language: language)
    }
    /// nil when no chat of the project has SSH on.
    public static func activeChatsLine(_ count: Int, language: AppLanguage = L10n.language) -> String? {
        guard count > 0 else { return nil }
        return L10n.text("Активных чатов проекта с включённым SSH: \(count). Они получат новые цели со следующего сообщения.",
                         "Active project chats with SSH turned on: \(count). They get the new targets from the next message.", language: language)
    }
    public static func macOnlyApprovalNotice(language: AppLanguage = L10n.language) -> String {
        L10n.text("Добавление SSH-целей подтверждается только на Mac.", "Adding SSH targets is confirmed only on the Mac.", language: language)
    }

    // MARK: - Rules for the outer layers

    /// Whether the user may turn on `RoleAddOn.ssh` in a chat with this role. Turning it off is always possible.
    public static func isAddOnEligible(role: AgentRole, usesExternalBoundary: Bool, targets: [Target]) -> Bool {
        usesExternalBoundary && !role.id.hasPrefix(AgentRoleID.internalPrefix) && role.profile.filesystem != .unrestricted
            && role.profile.shell == .on && role.profile.network && !usable(targets).isEmpty
    }
    /// Interactive chat add-ons (`mail`, `userChrome`, `ssh`) may be toggled from Web when their prerequisites hold.
    public static func canEnableFromRemote(_ addOn: RoleAddOn) -> Bool { true }
    /// Project default add-ons that may be turned on from Web settings; `.ssh` stays chat-only.
    public static func canEnableProjectDefaultFromRemote(_ addOn: RoleAddOn) -> Bool { RoleAddOn.projectDefaultCases.contains(addOn) }
    /// Settings proposals that add SSH targets may be approved on Mac or Web (the remote card omits `keyName` and shows the warning).
    public static func allowsRemoteProposalApproval(adding targets: [Target]) -> Bool { true }
    /// What the web client may show: never the key file name.
    public static func remoteSummary(_ targets: [Target]) -> [String] { usable(targets).map(label) }

    /// For the agent, only when the compiled plan holds `targets`.
    public static func agentInstructions(targets: [Target]) -> String? {
        guard !targets.isEmpty else { return nil }
        return """
        SSH access in this chat:
        - Allowed targets: \(targets.map { "`\(destination($0))`" }.joined(separator: ", ")). Switchboard supplies the key, port and host key. Every other target is refused.
        - Run `ssh <user>@<host> <command>`. Put no options before the target and always pass a command: `ssh <user>@<host>` alone is refused.
        - Copy files with `/usr/bin/rsync`, for example `/usr/bin/rsync -a <file> <user>@<host>:<path>`. `scp`, `sftp` and GNU rsync do not work here.
        - Do not run ssh in the background (`&`) or start remote commands that never end (`tail -f`).
        - Do not pipe `ssh`, `git` or `gh` into each other: write the data to a file in `$TMPDIR` first, then read that file.
        - `~/.ssh` stays closed. If a connection fails, report the error; do not look for other keys or options.
        """
    }

    // MARK: - Host state

    /// Everything mediated `ssh` needs for one target, or the first reason it cannot work.
    public static func resolve(_ target: Target, home: URL, manager: FileManager = .default) -> Result<ResolvedSSHTarget, SSHTargetSkipReason> {
        resolvedKeyFile(target, home: home, manager: manager).flatMap { key in
            knownHosts(target, home: home, manager: manager).map { ResolvedSSHTarget(target: target, keyFile: key, knownHosts: $0) }
        }
    }

    /// The key's canonical path: a regular private key file inside the real `~/.ssh`, without a passphrase (nobody could enter
    /// it). Only the start of the file is read, for its public header.
    public static func resolvedKeyFile(_ target: Target, home: URL, manager: FileManager = .default) -> Result<String, SSHTargetSkipReason> {
        let folder = ExternalSandboxPlanner.canonical(home.appendingPathComponent(".ssh").path)
        let path = ExternalSandboxPlanner.canonical(folder + "/" + target.keyName)
        guard path.hasPrefix(folder + "/") else { return .failure(.keyOutsideSSH) }
        guard let type = (try? manager.attributesOfItem(atPath: path))?[.type] as? FileAttributeType else { return .failure(.keyMissing) }
        guard type == .typeRegular, let handle = FileHandle(forReadingAtPath: path) else { return .failure(.keyNotRegular) }
        defer { try? handle.close() }
        switch isEncrypted(header: (try? handle.read(upToCount: 1024)) ?? Data()) {
        case nil: return .failure(.keyNotRegular)
        case true?: return .failure(.keyEncrypted)
        case false?: return .success(path)
        }
    }
    /// Whether a private key has a passphrase, from its header; nil when the data is not a private key.
    static func isEncrypted(header: Data) -> Bool? {
        let lines = String(decoding: header, as: UTF8.self).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first, first.hasPrefix("-----BEGIN "), first.hasSuffix("PRIVATE KEY-----") else { return nil }
        if first == "-----BEGIN ENCRYPTED PRIVATE KEY-----" { return true }
        guard first == "-----BEGIN OPENSSH PRIVATE KEY-----" else {
            return lines.contains { $0.hasPrefix("Proc-Type:") && $0.contains("ENCRYPTED") }
        }
        // openssh-key-v1: the magic with its zero byte, then the cipher name as a length-prefixed string.
        let body = lines.dropFirst().prefix { !$0.hasPrefix("-----") }.joined().prefix(64)
        guard let data = Data(base64Encoded: String(body.prefix(body.count / 4 * 4))) else { return nil }
        let magic = Data("openssh-key-v1\0".utf8), unencrypted = Data([0, 0, 0, 4]) + Data("none".utf8)
        guard data.starts(with: magic), data.count >= magic.count + unencrypted.count else { return nil }
        return !data.dropFirst(magic.count).starts(with: unencrypted)
    }

    private struct KnownHostsEntry: Sendable {
        let modified: Date?, size: Int?, inode: Int?
        var results: [Target: Result<String, SSHTargetSkipReason>] = [:]
    }
    private static let knownHostsCache = OSAllocatedUnfairLock<[String: KnownHostsEntry]>(initialState: [:])

    /// The lines of `~/.ssh/known_hosts` for one target, also hashed names, patterns and `@revoked` keys. The lookup runs for
    /// every planned process, so its results stay until the file changes.
    public static func knownHosts(_ target: Target, home: URL, manager: FileManager = .default) -> Result<String, SSHTargetSkipReason> {
        let path = ExternalSandboxPlanner.canonical(home.appendingPathComponent(".ssh/known_hosts").path)
        guard let attributes = try? manager.attributesOfItem(atPath: path) else { return .failure(.knownHostsFileMissing) }
        let modified = attributes[.modificationDate] as? Date, size = attributes[.size] as? Int, inode = attributes[.systemFileNumber] as? Int
        let cached = knownHostsCache.withLock { cache -> Result<String, SSHTargetSkipReason>? in
            guard let entry = cache[path], entry.modified == modified, entry.size == size, entry.inode == inode else {
                cache[path] = KnownHostsEntry(modified: modified, size: size, inode: inode)
                return nil
            }
            return entry.results[target]
        }
        if let cached { return cached }
        guard attributes[.type] as? FileAttributeType == .typeRegular, let data = manager.contents(atPath: path) else { return .failure(.knownHostsFileMissing) }
        let result = knownHosts(target, in: String(decoding: data, as: UTF8.self))
        knownHostsCache.withLock { cache in
            // Another caller may have seen a newer file meanwhile.
            guard let entry = cache[path], entry.modified == modified, entry.size == size, entry.inode == inode else { return }
            cache[path]?.results[target] = result
        }
        return result
    }
    static func knownHosts(_ target: Target, in text: String) -> Result<String, SSHTargetSkipReason> {
        // For another port ssh looks for `[host]:port`, then for the plain host.
        let names = (target.port.map { ["[\(target.host)]:\($0)"] } ?? []) + [target.host]
        var lines: [String] = [], trusted = false
        for line in text.split(whereSeparator: \.isNewline) {
            var fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = fields.first, !first.hasPrefix("#") else { continue }
            let marker = first.hasPrefix("@") ? String(fields.removeFirst()) : nil
            guard marker == nil || marker == "@cert-authority" || marker == "@revoked", fields.count >= 3,
                  names.contains(where: { matches($0, hosts: String(fields[0])) }) else { continue }
            lines.append(String(line))
            if marker != "@revoked" { trusted = true }
        }
        return trusted ? .success(lines.joined(separator: "\n") + "\n") : .failure(.knownHostsHostMissing)
    }
    /// One host field: a hashed name (`|1|salt|hash`), or a list of patterns where `!pattern` excludes the line.
    private static func matches(_ name: String, hosts: String) -> Bool {
        if hosts.hasPrefix("|") {
            let parts = hosts.split(separator: "|")
            guard parts.count == 3, parts[0] == "1", let salt = Data(base64Encoded: String(parts[1])), let hash = Data(base64Encoded: String(parts[2])) else { return false }
            return HMAC<Insecure.SHA1>.isValidAuthenticationCode(hash, authenticating: Data(name.utf8), using: SymmetricKey(data: salt))
        }
        func matches(_ pattern: some StringProtocol) -> Bool {
            let pattern = pattern.lowercased()
            guard pattern.contains("*") || pattern.contains("?") else { return pattern == name }
            let regex = NSRegularExpression.escapedPattern(for: pattern).replacingOccurrences(of: "\\*", with: ".*").replacingOccurrences(of: "\\?", with: ".")
            return name.range(of: "^" + regex + "$", options: .regularExpression) != nil
        }
        let patterns = hosts.split(separator: ",")
        return !patterns.contains { $0.hasPrefix("!") && matches($0.dropFirst()) } && patterns.contains { !$0.hasPrefix("!") && matches($0) }
    }
}

/// Why a saved target does not work in a chat.
public enum SSHTargetSkipReason: String, Error, CaseIterable, Hashable, Sendable {
    case keyMissing, keyNotRegular, keyOutsideSSH, keyEncrypted, knownHostsFileMissing, knownHostsHostMissing
    public func message(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .keyMissing: L10n.text("файла ключа нет в ~/.ssh.", "the key file is not in ~/.ssh.", language: language)
        case .keyNotRegular: L10n.text("выбранный файл не читается как закрытый ключ.", "the chosen file does not read as a private key.", language: language)
        case .keyOutsideSSH: L10n.text("ключ является ссылкой на файл вне ~/.ssh. Положи сам файл в ~/.ssh.",
                                       "the key is a link to a file outside ~/.ssh. Put the file itself in ~/.ssh.", language: language)
        case .keyEncrypted: L10n.text("ключ защищён паролем, а ввести его в чате нельзя. Выбери отдельный ключ без пароля.",
                                      "the key has a passphrase, which cannot be entered in a chat. Choose a separate key without one.", language: language)
        case .knownHostsFileMissing: L10n.text("файла ~/.ssh/known_hosts нет. Подключись к хосту один раз в Терминале и подтверди его ключ.",
                                               "the file ~/.ssh/known_hosts is missing. Connect to the host once in Terminal and confirm its key.", language: language)
        case .knownHostsHostMissing: L10n.text("хоста нет в ~/.ssh/known_hosts. Подключись к нему один раз в Терминале и подтверди его ключ.",
                                               "the host is not in ~/.ssh/known_hosts. Connect to it once in Terminal and confirm its key.", language: language)
        }
    }
}

public struct SkippedSSHTarget: Hashable, Sendable {
    public let target: AgentPermissionProfile.SSHTarget
    public let reason: SSHTargetSkipReason
    public init(target: AgentPermissionProfile.SSHTarget, reason: SSHTargetSkipReason) { self.target = target; self.reason = reason }
}

/// A target that works on this Mac: its key file and the host keys ssh may trust for it.
public struct ResolvedSSHTarget: Hashable, Sendable {
    public let target: AgentPermissionProfile.SSHTarget
    public let keyFile: String
    public let knownHosts: String
    /// Named by its content, so changed host keys change the plan's authority and replace the process.
    func knownHostsFile(worker: URL) -> URL {
        let digest = SHA256.hash(data: Data((SSHTargetRule.label(target) + "\n" + knownHosts).utf8))
        return worker.appendingPathComponent("ssh-known-hosts/" + digest.prefix(16).map { String(format: "%02x", $0) }.joined())
    }
}

/// The state of a target's key and host key on this Mac, for the project settings.
public struct SSHTargetHostStatus: Hashable, Sendable {
    /// nil: the key works.
    public let keyIssue: SSHTargetSkipReason?
    /// nil: the host is in `known_hosts`.
    public let hostIssue: SSHTargetSkipReason?
    public var isReady: Bool { keyIssue == nil && hostIssue == nil }
    public init(_ target: AgentPermissionProfile.SSHTarget, home: URL = FileManager.default.homeDirectoryForCurrentUser, manager: FileManager = .default) {
        func issue(_ result: Result<String, SSHTargetSkipReason>) -> SSHTargetSkipReason? { if case .failure(let reason) = result { reason } else { nil } }
        keyIssue = issue(SSHTargetRule.resolvedKeyFile(target, home: home, manager: manager))
        hostIssue = issue(SSHTargetRule.knownHosts(target, home: home, manager: manager))
    }
}
