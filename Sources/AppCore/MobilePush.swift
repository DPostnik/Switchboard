import Foundation
import SwitchboardShared

// Shared push contract of the Mac and Switchboard Web.
// The cloud stores browser push subscriptions only; notification text is end-to-end encrypted via Web Push.

/// What a notification is about. Text is produced per subscriber language from the subject, never from Mac-localized titles.
public enum PushSubject: Sendable, Hashable {
    case approval, question, accessRequest
    case turnReady, turnStopped, turnFailed
    case blocker(job: String), taskProblem(job: String), quotaWait(job: String)
    case queueWaiting(reason: QueueWaitReasonCode)
    case hostHealth(crashes: Int, fixture: String?)
    case directRemoteAlert(code: DirectRemoteAlertCode)
    /// Installed changes of the release pool wait for the user's check.
    case manualLiveRequired(count: Int)
    case test
    public var kind: PushMarker.Kind {
        switch self {
        case .approval, .question, .accessRequest: .action
        case .turnReady, .turnStopped, .turnFailed: .turn
        case .blocker, .taskProblem, .quotaWait, .queueWaiting: .attention
        case .hostHealth, .directRemoteAlert, .manualLiveRequired: .hostHealth
        case .test: .test
        }
    }
    /// Notification title in `language`. A job name is cut to 60 characters and kept on one line.
    public func title(language: AppLanguage) -> String {
        func name(_ job: String) -> String {
            let line = job.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return line.count > 60 ? String(line.prefix(59)) + "…" : line
        }
        return switch self {
        case .approval: L10n.text("Нужно разрешение", "Approval needed", language: language)
        case .question: L10n.text("Нужен ваш ответ", "Your answer is needed", language: language)
        case .accessRequest: L10n.text("Запрос доступа к проекту", "Project access request", language: language)
        case .turnReady: L10n.text("Ответ готов", "Reply ready", language: language)
        case .turnStopped: L10n.text("Ход остановлен", "Turn stopped", language: language)
        case .turnFailed: L10n.text("Ход завершился ошибкой", "Turn failed", language: language)
        case .blocker(let job): L10n.text("Задача «\(name(job))» заблокирована", "Task “\(name(job))” is blocked", language: language)
        case .taskProblem(let job): L10n.text("Проблема в задаче «\(name(job))»", "Problem in task “\(name(job))”", language: language)
        case .quotaWait(let job): L10n.text("Задача «\(name(job))» ждёт лимита", "Task “\(name(job))” is waiting for usage limits", language: language)
        case .queueWaiting(let reason): reason.localizedTitle(language: language)
        case .hostHealth(let crashes, _): HostHealthAlert.localizedTitle(crashes: crashes, language: language)
        case .directRemoteAlert(let code): code.localizedTitle(language: language)
        case .manualLiveRequired: L10n.text("Проверь изменения в новой сборке", "Check the changes in the new build", language: language)
        case .test: L10n.text("Тестовое уведомление Switchboard", "Switchboard test notification", language: language)
        }
    }
}

extension DirectRemoteAlertCode {
    public func localizedTitle(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .tailscaleConflict: L10n.text("Прямой Tailscale: порт занят", "Direct Tailscale: port in use", language: language)
        case .bindFailed: L10n.text("Прямой Tailscale не запустился", "Direct Tailscale did not start", language: language)
        case .funnelEnabled: L10n.text("Прямой Tailscale остановлен: включён Funnel", "Direct Tailscale stopped: Funnel is on", language: language)
        }
    }
    public func localizedBody(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .tailscaleConflict:
            L10n.text("Другой сервис Tailscale использует этот порт HTTPS. Выбери другой порт в настройках Switchboard на Mac.",
                      "Another Tailscale service uses this HTTPS port. Choose another port in Switchboard settings on the Mac.", language: language)
        case .bindFailed:
            L10n.text("Локальный сервер не запустился после нескольких попыток. Нажми «Повторить» в настройках Switchboard на Mac.",
                      "The local server did not start after several attempts. Click Retry in Switchboard settings on the Mac.", language: language)
        case .funnelEnabled:
            L10n.text("Funnel открыл бы доступ из интернета. Выключи Funnel для этого порта и нажми «Повторить» в настройках Switchboard на Mac.",
                      "Funnel would open access from the internet. Turn Funnel off for this port and click Retry in Switchboard settings on the Mac.", language: language)
        }
    }
}

/// One notification-worthy event on the Mac. `chatTitle` and `text` are used only with the "include chat title and
/// text" setting; the default payload has title = subject and body = project name.
public struct PushEvent: Sendable, Equatable, Identifiable {
    public var id: String
    public var subject: PushSubject
    /// Chat ID; nil only for `test` and the `hostHealth` kind.
    public var chat: String?
    public var project: String
    public var chatTitle: String?
    public var text: String?
    public var created: Date
    public init(id: String, subject: PushSubject, chat: String?, project: String, chatTitle: String? = nil, text: String? = nil, created: Date) {
        self.id = id; self.subject = subject; self.chat = chat; self.project = project
        self.chatTitle = chatTitle; self.text = text; self.created = created
    }
    public var kind: PushMarker.Kind { subject.kind }
    /// Push TTL lifetime: actions and host health 1 hour, turns and attention 15 minutes, test 0 (one attempt, not stored).
    public var lifetime: TimeInterval {
        switch kind { case .action, .hostHealth: 3600; case .turn, .attention: 900; case .test, .withdraw: 0 }
    }
    public static func turnID(chat: String, turn: String) -> String { "turn:\(chat):\(turn)" }
    public static func attentionID(_ id: UUID) -> String { "attention:\(id.uuidString.lowercased())" }
}

/// The `sb` object of a push payload: identifiers only, never text. The single parser of these keys on both sides;
/// the phone treats the payload as untrusted data and `init?(userInfo:)` validates every field.
public struct PushMarker: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case action, turn, attention, hostHealth, test, withdraw
    }
    public static let key = "sb"
    /// Upper bound of `w` and `wc` entries in one withdrawal.
    public static let maximumWithdrawn = 64
    /// Upper bound of one identifier in UTF-8 bytes (chat IDs and event IDs).
    public static let maximumIdentifierBytes = 512
    public static let maximumBadge = 9999

    public var kind: Kind
    /// Sending Mac's device ID (lowercase UUID).
    public var device: String
    public var chat: String?
    /// Event ID: action UUID, proposal notice ID, `turn:<chat>:<turn>` or `attention:<UUID>`.
    public var event: String?
    /// `w`: withdrawn event IDs.
    public var withdrawn: [String]
    /// `wc`: chats whose turn notifications are withdrawn.
    public var withdrawnChats: [String]
    /// `n`: badge for a withdrawal (a background push cannot carry `aps.badge`).
    public var badge: Int?

    public init(kind: Kind, device: String, chat: String? = nil, event: String? = nil,
                withdrawn: [String] = [], withdrawnChats: [String] = [], badge: Int? = nil) {
        self.kind = kind; self.device = device.lowercased(); self.chat = chat; self.event = event
        self.withdrawn = withdrawn; self.withdrawnChats = withdrawnChats; self.badge = badge
    }

    /// The JSON object written under `sb` (keys `k d c i w wc n`; empty values are omitted).
    public var dictionary: [String: Any] {
        var value: [String: Any] = ["k": kind.rawValue, "d": device]
        if let chat { value["c"] = chat }
        if let event { value["i"] = event }
        if !withdrawn.isEmpty { value["w"] = withdrawn }
        if !withdrawnChats.isEmpty { value["wc"] = withdrawnChats }
        if let badge { value["n"] = badge }
        return value
    }

    /// Reads `userInfo["sb"]`. Nil for anything malformed: unknown kind, a device that is not a UUID, wrong types,
    /// empty or oversized identifiers, control characters, more than `maximumWithdrawn` entries, a badge out of range,
    /// a non-withdrawal without chat and event (except `test`), or a withdrawal that withdraws nothing.
    public init?(userInfo: [AnyHashable: Any]) {
        guard let value = userInfo[Self.key] as? [String: Any],
              let kindText = value["k"] as? String, let kind = Kind(rawValue: kindText),
              let deviceText = value["d"] as? String, deviceText.count == 36, let device = UUID(uuidString: deviceText) else { return nil }
        func identifier(_ key: String) -> String?? {
            guard let raw = value[key] else { return .some(nil) }
            guard let text = raw as? String, Self.validIdentifier(text) else { return nil }
            return .some(text)
        }
        func identifiers(_ key: String) -> [String]? {
            guard let raw = value[key] else { return [] }
            guard let items = raw as? [Any], items.count <= Self.maximumWithdrawn else { return nil }
            var result: [String] = []
            for item in items {
                guard let text = item as? String, Self.validIdentifier(text) else { return nil }
                result.append(text)
            }
            return result
        }
        guard let chat = identifier("c"), let event = identifier("i"),
              let withdrawn = identifiers("w"), let withdrawnChats = identifiers("wc") else { return nil }
        var badge: Int?
        if let raw = value["n"] {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.rounded() == number.doubleValue,
                  (0...Double(Self.maximumBadge)).contains(number.doubleValue) else { return nil }
            badge = number.intValue
        }
        switch kind {
        case .withdraw:
            guard !withdrawn.isEmpty || !withdrawnChats.isEmpty else { return nil }
        case .test:
            guard withdrawn.isEmpty, withdrawnChats.isEmpty else { return nil }
        case .hostHealth:
            guard event != nil, withdrawn.isEmpty, withdrawnChats.isEmpty else { return nil }
        case .action, .turn, .attention:
            guard chat != nil, event != nil, withdrawn.isEmpty, withdrawnChats.isEmpty else { return nil }
        }
        self.init(kind: kind, device: device.uuidString, chat: chat, event: event,
                  withdrawn: withdrawn, withdrawnChats: withdrawnChats, badge: badge)
    }

    static func validIdentifier(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maximumIdentifierBytes
            && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    /// True when `withdrawal` (kind `withdraw`, same Mac) names this notification's event, or this turn notification's chat.
    public func isWithdrawn(by withdrawal: PushMarker) -> Bool {
        guard withdrawal.kind == .withdraw, kind != .withdraw, withdrawal.device == device else { return false }
        if let event, withdrawal.withdrawn.contains(event) { return true }
        if kind == .turn, let chat, withdrawal.withdrawnChats.contains(chat) { return true }
        return false
    }
}

/// One registered browser Web Push subscription (`public.remote_web_push_subscriptions`).
public struct RemoteWebPushSubscription: Codable, Sendable, Equatable, Identifiable {
    /// Browser installation ID kept in `localStorage` (UUID, lowercase in the cloud).
    public var id: String
    /// Push service HTTPS endpoint URL.
    public var endpoint: String
    /// Subscriber P-256 public key (uncompressed X9.63, base64url).
    public var p256dh: String
    /// Subscriber 16-byte authentication secret (base64url).
    public var auth: String
    /// Notification language of this browser: `ru` or `en`.
    public var locale: String
    public init(id: String, endpoint: String, p256dh: String, auth: String, locale: String) {
        self.id = id; self.endpoint = endpoint; self.p256dh = p256dh; self.auth = auth; self.locale = locale
    }
    public var language: AppLanguage { AppLanguage(rawValue: locale) ?? .english }
    /// Throws `RemoteFailure.invalidCommand` unless every field passes the database and SSRF checks.
    public func validate() throws {
        let b64url = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard UUID(uuidString: id) != nil,
              (20...2048).contains(endpoint.count),
              let url = URL(string: endpoint), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              host != "localhost", !host.hasSuffix(".local"), !host.contains(":"),
              !Self.isIPv4Address(host),
              (80...100).contains(p256dh.count), p256dh.allSatisfy({ b64url.contains($0) }),
              (20...40).contains(auth.count), auth.allSatisfy({ b64url.contains($0) }),
              AppLanguage(rawValue: locale) != nil else { throw RemoteFailure.invalidCommand }
    }
    private static func isIPv4Address(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCII) && UInt8($0) != nil }
    }
}

extension RemoteAPI {
    /// False when the cloud schema predates Web Push (`remote_web_push_version` missing or not 1).
    public func supportsWebPush() async throws -> Bool {
        do {
            return try JSONDecoder().decode(Int.self, from: await request("rest/v1/rpc/remote_web_push_version", method: "POST", body: Data("{}".utf8))) == 1
        } catch RemoteFailure.request(404) { return false }
    }
    /// Mac side: publishes the VAPID public key so the owner's browsers can subscribe to Web Push.
    public func publishWebPushConfig(publicKey: String) async throws {
        let b64url = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard (80...100).contains(publicKey.count), publicKey.allSatisfy({ b64url.contains($0) }) else {
            throw RemoteFailure.invalidCommand
        }
        struct Body: Encodable { let public_key: String }
        _ = try await request("rest/v1/rpc/upsert_remote_web_push_config", method: "POST",
                              body: JSONEncoder().encode(Body(public_key: publicKey)))
    }
    /// Mac side: the owner's registered Web Push subscriptions, newest first. Invalid rows are skipped.
    public func webPushSubscriptions() async throws -> [RemoteWebPushSubscription] {
        try JSONDecoder().decode([RemoteWebPushSubscription].self, from: await request(
            "rest/v1/remote_web_push_subscriptions?select=id,endpoint,p256dh,auth,locale&order=updated.desc&limit=16"))
            .filter { (try? $0.validate()) != nil }
    }
    /// Mac side, after a push service returned 404/410: deletes the row only if it still has this endpoint
    /// and was last updated before `invalidSince`.
    public func removeWebPushSubscription(_ subscription: RemoteWebPushSubscription, invalidSince: Date) async throws {
        try subscription.validate()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        guard let encodedEndpoint = subscription.endpoint.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)?
            .replacingOccurrences(of: "&", with: "%26")
            .replacingOccurrences(of: "+", with: "%2B")
            .replacingOccurrences(of: "=", with: "%3D") else {
            throw RemoteFailure.invalidCommand
        }
        _ = try await request(
            "rest/v1/remote_web_push_subscriptions?id=eq.\(subscription.id.lowercased())&endpoint=eq.\(encodedEndpoint)&updated=lt.\(formatter.string(from: invalidSince))",
            method: "DELETE")
    }
}
