import Foundation
import Darwin
import Security
import AgentContract

/// App-owned IMAP/SMTP mail connector settings. The password never lives here: it stays in
/// macOS Keychain (`MailKeychain`, service `Switchboard.Mail.v1`, reserved from project grants).
public struct MailAccountConfig: Codable, Equatable, Sendable {
    public enum Preset: String, Codable, CaseIterable, Sendable, UnknownTolerantEnum {
        case gmail, icloud, fastmail, custom

        /// Keeps the stored servers; every other preset stands for its own.
        public static var unknownFallback: Self { .custom }

        public var title: String {
            switch self {
            case .gmail: "Gmail"
            case .icloud: "iCloud Mail"
            case .fastmail: "Fastmail"
            case .custom: L10n.text("Другой IMAP", "Custom IMAP")
            }
        }

        public var defaultIMAPHost: String {
            switch self {
            case .gmail: "imap.gmail.com"
            case .icloud: "imap.mail.me.com"
            case .fastmail: "imap.fastmail.com"
            case .custom: ""
            }
        }

        public var defaultIMAPPort: Int { 993 }

        public var defaultSMTPHost: String {
            switch self {
            case .gmail: "smtp.gmail.com"
            case .icloud: "smtp.mail.me.com"
            case .fastmail: "smtp.fastmail.com"
            case .custom: ""
            }
        }

        public var defaultSMTPPort: Int {
            switch self {
            case .gmail, .fastmail: 465
            case .icloud, .custom: 587
            }
        }
    }

    public var enabled: Bool
    public var preset: Preset
    public var email: String
    public var imapHost: String
    public var imapPort: Int
    public var smtpHost: String
    public var smtpPort: Int

    public init(enabled: Bool = false, preset: Preset = .gmail, email: String = "",
                imapHost: String = Preset.gmail.defaultIMAPHost, imapPort: Int = Preset.gmail.defaultIMAPPort,
                smtpHost: String = Preset.gmail.defaultSMTPHost, smtpPort: Int = Preset.gmail.defaultSMTPPort) {
        self.enabled = enabled
        self.preset = preset
        self.email = email
        self.imapHost = imapHost
        self.imapPort = imapPort
        self.smtpHost = smtpHost
        self.smtpPort = smtpPort
    }

    public var normalizedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    public var isComplete: Bool {
        enabled
            && !normalizedEmail.isEmpty && normalizedEmail.contains("@")
            && !imapHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (1...65535).contains(imapPort)
    }

    public mutating func applyPreset(_ next: Preset) {
        preset = next
        if next != .custom {
            imapHost = next.defaultIMAPHost
            imapPort = next.defaultIMAPPort
            smtpHost = next.defaultSMTPHost
            smtpPort = next.defaultSMTPPort
        }
    }
}

/// Keychain storage for the app-owned mail connector's App Password.
public enum MailKeychain {
    public static let service = AppIdentity.keychainMailService + ".v1"

    /// Whether a password is saved, without reading it, so macOS has nothing to ask the user about.
    public static func isStored(account: String) -> Bool {
        let key = account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !key.isEmpty && KeychainPresence.status(service: service, account: key) == errSecSuccess
    }

    public static func load(account: String) -> String? {
        let key = account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8),
              !password.isEmpty else { return nil }
        return password
    }

    @discardableResult
    public static func save(password: String, account: String) -> Bool {
        let key = account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty, !password.isEmpty else { return false }
        delete(account: key)
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public static func delete(account: String) -> Bool {
        let key = account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    public static func isStoredAsync(account: String) async -> Bool {
        await KeychainOffMain.run { isStored(account: account) }
    }

    public static func loadAsync(account: String) async -> String? {
        await KeychainOffMain.run { load(account: account) }
    }

    @discardableResult
    public static func saveAsync(password: String, account: String) async -> Bool {
        await KeychainOffMain.run { save(password: password, account: account) }
    }

    @discardableResult
    public static func deleteAsync(account: String) async -> Bool {
        await KeychainOffMain.run { delete(account: account) }
    }
}

/// A pending mail write request (`mail_send` or `mail_draft`) waiting for user approval in Switchboard.
public struct MailWriteRequest: Sendable, Equatable {
    public let chatID: String
    public let action: String
    public let to: [String]
    public let cc: [String]
    public let bcc: [String]
    public let subject: String
    public let bodyPreview: String

    public init(chatID: String, action: String, to: [String], cc: [String], bcc: [String], subject: String, bodyPreview: String) {
        self.chatID = chatID; self.action = action; self.to = to; self.cc = cc; self.bcc = bcc
        self.subject = subject; self.bodyPreview = bodyPreview
    }
}

/// App-side authority for the `switchboard_mail` MCP server (channel 3).
/// Listens on an owner-only Unix domain socket (`mail/b.sock`), validates per-chat capability tokens,
/// serves credentials from Keychain in memory only, and gates every write operation through the app's
/// approval UI before `MailRuntime/server.py` touches IMAP/SMTP.
public actor MailBroker {
    public static let shared = MailBroker()
    public static let serverName = "switchboard_mail"
    public static var directory: URL { Locations.root.appendingPathComponent("mail", isDirectory: true) }

    public struct ActiveGrant: Sendable, Equatable {
        public let chatID: String
        public let allowWrites: Bool
        public let requireWriteApproval: Bool
    }

    private let root: URL
    private let passwordLoader: @Sendable (String) -> String?
    private let passwordStored: @Sendable (String) -> Bool
    private var account: MailAccountConfig?
    private var grantsByToken: [String: ActiveGrant] = [:]
    private var tokenByChat: [String: String] = [:]
    private var writeApprover: (@Sendable (MailWriteRequest) async -> Bool)?
    private var listenFD: Int32 = -1
    private var acceptTask: Task<Void, Never>?

    public init(root: URL = MailBroker.directory,
                passwordLoader: @escaping @Sendable (String) -> String? = { MailKeychain.load(account: $0) },
                passwordStored: @escaping @Sendable (String) -> Bool = { MailKeychain.isStored(account: $0) }) {
        self.root = root
        self.passwordStored = passwordStored
        self.passwordLoader = passwordLoader
    }

    public var socketURL: URL { root.appendingPathComponent("b.sock") }

    public func configure(account: MailAccountConfig?) {
        self.account = account
    }

    public func setWriteApprover(_ handler: (@Sendable (MailWriteRequest) async -> Bool)?) {
        self.writeApprover = handler
    }

    public func hasUsableAccount() async -> Bool {
        guard let account, account.isComplete else { return false }
        let email = account.normalizedEmail
        let stored = passwordStored
        return await KeychainOffMain.run { stored(email) }
    }

    /// Issues or updates a per-chat capability file for `MailRuntime/server.py`, or revokes it when
    /// mail is disabled, unconfigured, or the role's connectors are off.
    public func grant(chat: String, connectors: AgentPermissionProfile.Connectors, scheduled: Bool) async throws -> AgentMailGrant? {
        guard connectors != .off, await hasUsableAccount(), account?.isComplete == true else {
            revoke(chat: chat)
            return nil
        }
        try ensureListening()
        let grantsDir = root.appendingPathComponent("grants", isDirectory: true)
        try FileManager.default.createDirectory(at: grantsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let token = tokenByChat[chat] ?? (UUID().uuidString + UUID().uuidString)
        let allowWrites = !scheduled && (connectors == .askWrites || connectors == .all)
        grantsByToken[token] = ActiveGrant(chatID: chat, allowWrites: allowWrites, requireWriteApproval: true)
        tokenByChat[chat] = token

        let safeChat = chat.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let capFile = grantsDir.appendingPathComponent((safeChat.isEmpty ? UUID().uuidString : safeChat) + ".cap")
        try Data(token.utf8).write(to: capFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: capFile.path)
        return AgentMailGrant(chatID: chat, socketURL: socketURL, capabilityFile: capFile, allowWrites: allowWrites)
    }

    public func revoke(chat: String) {
        if let token = tokenByChat.removeValue(forKey: chat) {
            grantsByToken.removeValue(forKey: token)
        }
    }

    public func shutdown() {
        acceptTask?.cancel()
        acceptTask = nil
        if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
        try? FileManager.default.removeItem(at: socketURL)
    }

    /// Runs `MailRuntime/server.py --check` once against the configured account and Keychain password.
    public func testConnection(resources: URL?) async throws {
        guard let account, account.isComplete else {
            throw NSError(domain: AppIdentity.keychainMailService, code: 1, userInfo: [
                NSLocalizedDescriptionKey: L10n.text("Заполни адрес почты и IMAP-сервер.", "Fill in the email address and IMAP host.")
            ])
        }
        guard await hasUsableAccount() else {
            throw NSError(domain: AppIdentity.keychainMailService, code: 2, userInfo: [
                NSLocalizedDescriptionKey: L10n.text("Пароль приложения не сохранён в Связке ключей.", "App password is not saved in Keychain.")
            ])
        }
        guard let script = resources?.appendingPathComponent("MailRuntime/server.py"),
              FileManager.default.fileExists(atPath: script.path) else {
            throw NSError(domain: AppIdentity.keychainMailService, code: 3, userInfo: [
                NSLocalizedDescriptionKey: L10n.text("Компонент MailRuntime отсутствует в сборке.", "MailRuntime is missing from this build.")
            ])
        }
        let checkID = "check-\(UUID().uuidString)"
        guard let grant = try await grant(chat: checkID, connectors: .read, scheduled: false) else {
            throw NSError(domain: AppIdentity.keychainMailService, code: 4, userInfo: [
                NSLocalizedDescriptionKey: L10n.text("Не удалось выдать временный доступ для проверки.", "Could not issue a temporary check grant.")
            ])
        }
        defer {
            revoke(chat: checkID)
            try? FileManager.default.removeItem(at: grant.capabilityFile)
        }
        let result: (Int32, String) = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                proc.arguments = ["-I", script.path, "--socket", grant.socketURL.path, "--capability-file", grant.capabilityFile.path, "--check"]
                let errPipe = Pipe()
                proc.standardOutput = Pipe()
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(returning: (proc.terminationStatus, errText))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        if result.0 != 0 {
            let message = result.1.isEmpty
                ? L10n.text("Проверка подключения не удалась.", "Connection check failed.")
                : result.1
            throw NSError(domain: AppIdentity.keychainMailService, code: 5, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    /// Encodes the command line for `MailRuntime/server.py` (used by ACP, Claude, and Codex adapters).
    public static func serverArguments(resources: URL?, grant: AgentMailGrant?) -> [String]? {
        guard let resources, let grant, !grant.chatID.isEmpty,
              grant.socketURL.isFileURL, grant.capabilityFile.isFileURL else { return nil }
        let script = resources.appendingPathComponent("MailRuntime/server.py")
        guard FileManager.default.fileExists(atPath: script.path) else { return nil }
        var args = ["-I", script.path, "--socket", grant.socketURL.path, "--capability-file", grant.capabilityFile.path]
        if grant.allowWrites { args.append("--allow-writes") }
        return args
    }

    // MARK: Unix socket broker

    private func ensureListening() throws {
        if listenFD >= 0 { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = socketURL.path
        guard path.utf8.count < 104 else {
            throw NSError(domain: AppIdentity.keychainMailService, code: 10, userInfo: [NSLocalizedDescriptionKey: "Mail broker socket path exceeds AF_UNIX limit"])
        }
        _ = unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 104) { dest in
                _ = strlcpy(dest, path, 104)
            }
        }
        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + path.utf8.count + 1)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, addrLen) }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        _ = chmod(path, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        listenFD = fd
        acceptTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                var clientAddr = sockaddr_un()
                var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(fd, $0, &clientLen) }
                }
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                guard let self else { Darwin.close(clientFD); break }
                Task.detached(priority: .userInitiated) {
                    await self.serveConnection(clientFD)
                }
            }
        }
    }

    private func serveConnection(_ fd: Int32) async {
        defer { Darwin.close(fd) }
        guard let requestData = Self.readFrame(fd),
              let raw = try? JSONSerialization.jsonObject(with: requestData) as? [String: Any],
              let op = raw["op"] as? String,
              let token = raw["token"] as? String,
              let grant = grantsByToken[token] else {
            Self.writeFrame(fd, ["ok": false, "error": "Unauthorized mail broker request."])
            return
        }
        switch op {
        case "credentials":
            guard let account, account.isComplete else {
                Self.writeFrame(fd, ["ok": false, "error": "Mail account is not configured in Switchboard App Settings."])
                return
            }
            let email = account.normalizedEmail
            let loader = passwordLoader
            // Run Keychain read off the actor so a macOS password prompt never blocks `grant(...)` for other chats.
            guard let password = await KeychainOffMain.run({ loader(email) }) else {
                Self.writeFrame(fd, ["ok": false, "error": "Mail account is not configured in Switchboard App Settings."])
                return
            }
            Self.writeFrame(fd, [
                "ok": true,
                "account": [
                    "email": account.normalizedEmail,
                    "password": password,
                    "imapHost": account.imapHost.trimmingCharacters(in: .whitespacesAndNewlines),
                    "imapPort": account.imapPort,
                    "smtpHost": account.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines),
                    "smtpPort": account.smtpPort,
                ],
            ])
        case "approve-write":
            guard grant.allowWrites else {
                Self.writeFrame(fd, ["ok": true, "approved": false, "error": "Mail write actions are not permitted for this chat."])
                return
            }
            let request = MailWriteRequest(
                chatID: grant.chatID,
                action: (raw["action"] as? String) ?? "send",
                to: (raw["to"] as? [String]) ?? [],
                cc: (raw["cc"] as? [String]) ?? [],
                bcc: (raw["bcc"] as? [String]) ?? [],
                subject: (raw["subject"] as? String) ?? "",
                bodyPreview: (raw["bodyPreview"] as? String) ?? ""
            )
            let approved: Bool
            if grant.requireWriteApproval {
                if let approver = writeApprover {
                    approved = await approver(request)
                } else {
                    approved = false
                }
            } else {
                approved = true
            }
            Self.writeFrame(fd, [
                "ok": true,
                "approved": approved,
                "error": approved ? "" : "User declined the mail write action.",
            ])
        default:
            Self.writeFrame(fd, ["ok": false, "error": "Unknown mail broker operation."])
        }
    }

    private static func readFrame(_ fd: Int32) -> Data? {
        guard let header = readExact(fd, count: 4) else { return nil }
        let length = header.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        guard length > 0, length <= 1_048_576 else { return nil }
        return readExact(fd, count: Int(length))
    }

    private static func readExact(_ fd: Int32, count: Int) -> Data? {
        var buffer = Data(count: count)
        var offset = 0
        while offset < count {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress!.advanced(by: offset), count - offset)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            offset += n
        }
        return buffer
    }

    private static func writeFrame(_ fd: Int32, _ object: [String: Any]) {
        guard let body = try? JSONSerialization.data(withJSONObject: object) else { return }
        var len = UInt32(body.count).littleEndian
        var frame = Data(bytes: &len, count: 4)
        frame.append(body)
        var offset = 0
        while offset < frame.count {
            let n = frame.withUnsafeBytes { raw -> Int in
                Darwin.write(fd, raw.baseAddress!.advanced(by: offset), frame.count - offset)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            offset += n
        }
    }
}
