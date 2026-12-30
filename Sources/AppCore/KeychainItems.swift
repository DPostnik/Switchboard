import Foundation
import Security
import AgentContract

/// Named Keychain items a project grants to its agents (user decision 2026-11-12). Under the external boundary the mediated
/// `security` command gets one exact argument list per item (`argumentForms`); every other form is refused by nono. The
/// whole Keychain is never granted, and a few items are never granted at all (`reserved`). A granted item's secret becomes
/// readable by the project's agents: a deliberate per-item exception to "the session has no Keychain" (PERMISSIONS.md).
public enum KeychainItemRule {
    public typealias Item = AgentPermissionProfile.KeychainItem
    public static let maximumPerProject = 16
    public static let maximumPerChange = 8
    public static let maximumLength = 128
    /// Services (case-insensitive prefixes) that are never granted: provider sign-ins, browser cookie keys and the app's own items:
    /// Mail, APNs and Web Push keys, the remote session, the browser import policy, the backup keys and the Direct Tailscale keys of this Mac and of the bridge.
    public static let reserved = ["Claude Code-credentials", "Chrome Safe Storage", "Chromium Safe Storage", "Claude Safe Storage",
                                  AppIdentity.keychainAPNsService, AppIdentity.keychainMailService, AppIdentity.mobileRemoteKeychainService,
                                  AppIdentity.keychainWebPushService, AppIdentity.keychainBrowserImportPolicyService,
                                  AppIdentity.keychainBackupService,
                                  AppIdentity.keychainDirectRemoteService, AppIdentity.keychainBridgeService]

    public enum Rejection: Error, Equatable, Sendable {
        case empty, tooLong, characters, reserved
        /// Why `item` was not taken, RU/EN; the item is shown as data, cut and on one line.
        public func message(_ item: Item, language: AppLanguage = L10n.language) -> String {
            switch self {
            case .reserved:
                let service = String(item.service.trimmingCharacters(in: .whitespaces).prefix(60))
                return L10n.text("Эта запись Связки ключей не выдаётся проектам: \(service)", "This Keychain item is never granted to projects: \(service)", language: language)
            case .empty, .tooLong, .characters:
                let label = String(KeychainItemRule.label(item).filter { !$0.isNewline }.prefix(80))
                return L10n.text("Запись Связки ключей не принята (пустое, длинное имя или недопустимые символы): \(label)",
                                 "Keychain item refused (empty, too long or unsupported characters): \(label)", language: language)
            }
        }
    }
    public static func limitMessage(language: AppLanguage = L10n.language) -> String {
        L10n.text("В проекте уже \(maximumPerProject) записей Связки ключей", "The project already has \(maximumPerProject) Keychain items", language: language)
    }

    /// The stored form of an item (trimmed; an empty account means none), or why it cannot be granted.
    public static func checked(_ item: Item) -> Result<Item, Rejection> {
        let service = item.service.trimmingCharacters(in: .whitespaces)
        let account = item.account?.trimmingCharacters(in: .whitespaces)
        for value in [service] + [account].compactMap({ $0 }).filter({ !$0.isEmpty }) {
            if value.isEmpty { return .failure(.empty) }
            if value.count > maximumLength { return .failure(.tooLong) }
            if value.hasPrefix("-") || !value.allSatisfy(allowed) { return .failure(.characters) }
        }
        if reserved.contains(where: { service.lowercased().hasPrefix($0.lowercased()) }) { return .failure(.reserved) }
        return .success(Item(service: service, account: account.flatMap { $0.isEmpty ? nil : $0 }))
    }
    /// Letters, digits, an inner space and `. _ - @ : / + =`. No wildcard, quote, backslash, tab, newline or control character.
    static func allowed(_ character: Character) -> Bool {
        if character == " " { return true }
        if ".-_@:/+=".contains(character) { return true }
        return (character.isLetter || character.isNumber) && !character.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// The items that may be applied: valid ones only, one entry per service and account, at most `maximumPerProject`.
    public static func usable(_ items: [Item]) -> [Item] {
        var result: [Item] = []
        for item in items {
            guard case .success(let value) = checked(item), !result.contains(value) else { continue }
            result.append(value)
            if result.count == maximumPerProject { break }
        }
        return result
    }

    /// The exact `security` arguments that read one item's secret. Without an account: `find-generic-password -s S -w` in
    /// both orders; with one: every order of the groups `-a A`, `-s S`, `-w`. Nothing else.
    public static func argumentForms(_ item: Item) -> [[String]] {
        let command = "find-generic-password"
        var groups: [[String]] = [["-s", item.service], ["-w"]]
        if let account = item.account { groups.insert(["-a", account], at: 0) }
        return permutations(groups).map { [command] + $0.flatMap { $0 } }
    }
    /// Whether one command head (`AgentCommandPolicy.heads`) is exactly a mediated read of one of `items`: `security` by name
    /// (not a path, not quoted) followed by one of `argumentForms`, with only harmless redirections (`2>/dev/null`, a
    /// temporary file) after it. The role's command hook uses it so the `security ` deny entry does not refuse the form nono's
    /// argument allow-list already admits under the external boundary; nono stays the enforcement.
    public static func isItemRead(_ head: String, items: [Item]) -> Bool {
        guard !items.isEmpty, let parsed = AgentCommandPolicy.words(head),
              let words = AgentCommandPolicy.withoutSafeRedirections(parsed),
              let first = words.first, first.text == "security", !first.quoted else { return false }
        let arguments = words.dropFirst().map(\.text)
        return usable(items).contains { argumentForms($0).contains(arguments) }
    }
    static func permutations(_ groups: [[String]]) -> [[[String]]] {
        guard groups.count > 1 else { return [groups] }
        return groups.indices.flatMap { index -> [[[String]]] in
            var rest = groups; let first = rest.remove(at: index)
            return permutations(rest).map { [first] + $0 }
        }
    }

    /// The item as the user sees it: `service` or `service (account)`.
    public static func label(_ item: Item) -> String { item.account.map { "\(item.service) (\($0))" } ?? item.service }

    /// The request card line for an added item (shown with warning weight): the exact service and account are data.
    public static func addLine(_ item: Item, language: AppLanguage = L10n.language) -> String {
        let account = item.account.map { L10n.text(", учётная запись «\($0)»", ", account \"\($0)\"", language: language) }
            ?? L10n.text(" (любая учётная запись этого сервиса)", " (any account of this service)", language: language)
        return L10n.text("Связка ключей: агенты проекта смогут прочитать секрет записи «\(item.service)»",
                         "Keychain: this project's agents will be able to read the secret of the item \"\(item.service)\"", language: language) + account
    }
    public static func removeLine(_ item: Item, language: AppLanguage = L10n.language) -> String {
        L10n.text("Убрать запись Связки ключей (доступ сужается): ", "Remove Keychain item (access gets narrower): ", language: language) + label(item)
    }
}

/// Validates network-layer proxy credentials (`nono` `custom_credentials`, user decision 2026-12-10).
/// The sandbox receives a phantom token in `envVar`; the real Keychain secret stays in `nono`'s host-side proxy and is
/// injected only into HTTPS requests to `upstream`. Reuses `KeychainItemRule` so reserved Keychain items stay unreachable.
public enum ProxyCredentialRule {
    public typealias Credential = AgentPermissionProfile.ProxyCredential
    public static let maximumPerProject = KeychainItemRule.maximumPerProject
    private static let forbiddenEnvVars: Set<String> = ["PATH", "HOME", "USER", "SHELL", "TMPDIR", "SSL_CERT_FILE", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY"]
    private static let forbiddenEnvPrefixes = ["LD_", "DYLD_", "CLAUDE_", "CODEX_", "SWITCHBOARD_", "NONO_", "AGY_"]

    public enum Rejection: Error, Equatable, Sendable {
        case invalidName, invalidUpstream, invalidKeychain(KeychainItemRule.Rejection), invalidEnvVar, invalidHeader, invalidFormat
        public func message(language: AppLanguage = L10n.language) -> String {
            switch self {
            case .invalidName:
                L10n.text("Имя маршрута: 1–48 латинских букв, цифр, `-` или `_`.", "Route name: 1–48 ASCII letters, digits, `-` or `_`.", language: language)
            case .invalidUpstream:
                L10n.text("Upstream должен быть HTTPS-адресом без пути и параметров, например https://api.deepgram.com.",
                          "Upstream must be an HTTPS origin with no path or query, e.g. https://api.deepgram.com.", language: language)
            case .invalidKeychain(let reason):
                reason.message(.init(service: ""), language: language)
            case .invalidEnvVar:
                L10n.text("Переменная окружения: заглавные латинские буквы, цифры и `_` (не системная), например DEEPGRAM_API_KEY.",
                          "Environment variable: uppercase ASCII letters, digits and `_` (not reserved), e.g. DEEPGRAM_API_KEY.", language: language)
            case .invalidHeader:
                L10n.text("Недопустимое имя HTTP-заголовка.", "Invalid HTTP header name.", language: language)
            case .invalidFormat:
                L10n.text("Формат заголовка должен содержать `{}` и не содержать переносов строк.", "Header format must contain `{}` and no newlines.", language: language)
            }
        }
    }

    public static func checked(_ raw: Credential) -> Result<Credential, Rejection> {
        let name = raw.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty, name.count <= 48,
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
              let first = name.first, first.isLetter || first.isNumber else { return .failure(.invalidName) }
        let upstreamRaw = raw.upstream.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: upstreamRaw),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, AllowedDomainRule.normalize(host) != nil,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else { return .failure(.invalidUpstream) }
        let upstream = "https://" + host.lowercased() + (components.port.map { ":\($0)" } ?? "")
        let item: AgentPermissionProfile.KeychainItem
        switch KeychainItemRule.checked(.init(service: raw.keychainService, account: raw.keychainAccount)) {
        case .success(let valid): item = valid
        case .failure(let rejection): return .failure(.invalidKeychain(rejection))
        }
        let envVar = raw.envVar.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !envVar.isEmpty, envVar.count <= 64,
              let envFirst = envVar.first, envFirst.isASCII && envFirst.isUppercase,
              envVar.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_") }),
              !forbiddenEnvVars.contains(envVar),
              !forbiddenEnvPrefixes.contains(where: { envVar.hasPrefix($0) }) else { return .failure(.invalidEnvVar) }
        let headerTrimmed = raw.injectHeader?.trimmingCharacters(in: .whitespacesAndNewlines)
        let header: String?
        if let h = headerTrimmed, !h.isEmpty {
            guard h.count <= 64, h.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return .failure(.invalidHeader) }
            header = h
        } else { header = nil }
        let formatTrimmed = raw.credentialFormat?.trimmingCharacters(in: .whitespacesAndNewlines)
        let format: String?
        if let f = formatTrimmed, !f.isEmpty {
            guard f.count <= 128, f.contains("{}"), !f.contains(where: \.isNewline) else { return .failure(.invalidFormat) }
            format = f
        } else { format = nil }
        return .success(Credential(name: name, upstream: upstream, keychainService: item.service,
                                   keychainAccount: item.account, envVar: envVar, injectHeader: header, credentialFormat: format))
    }

    public static func usable(_ items: [Credential]) -> [Credential] {
        var result: [Credential] = []
        var seenNames = Set<String>()
        for item in items {
            guard case .success(let valid) = checked(item), seenNames.insert(valid.name).inserted else { continue }
            result.append(valid)
            if result.count == maximumPerProject { break }
        }
        return result
    }

    /// The `keyring://` URI `nono 0.83.0` resolves from macOS login Keychain outside the sandbox.
    public static func keyringURI(_ credential: Credential) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        let service = credential.keychainService.addingPercentEncoding(withAllowedCharacters: allowed) ?? credential.keychainService
        if let account = credential.keychainAccount, !account.isEmpty {
            let encoded = account.addingPercentEncoding(withAllowedCharacters: allowed) ?? account
            return "keyring://\(service)/\(encoded)"
        }
        return "keyring://\(service)"
    }
}

/// Looks an app-owned item up without its secret: macOS checks the item's access list only when the secret is read.
enum KeychainPresence {
    static func status(service: String, account: String) -> OSStatus {
        SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                             kSecAttrAccount as String: account, kSecMatchLimit as String: kSecMatchLimitOne] as CFDictionary, nil)
    }
}

/// Runs blocking Security framework (`SecItem*`) calls on a dedicated concurrent queue so a macOS
/// Keychain password or ACL prompt never blocks `@MainActor`, an actor executor, or Swift's
/// cooperative thread pool.
public enum KeychainOffMain {
    private static let queue = DispatchQueue(
        label: "switchboard.keychain",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    public static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
