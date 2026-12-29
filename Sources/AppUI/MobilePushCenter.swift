import AppKit
import Combine
import AppCore
import Foundation

/// App-owned Web Push sender. VAPID keys and subscription endpoints never enter logs or project access settings.
@MainActor final class MobilePushCenter: ObservableObject {
    @Published private(set) var status = ""
    @Published private(set) var webPushReady = false
    static let webPushKeyService = AppIdentity.keychainWebPushService
    // App operations are injectable so tests never touch the real Keychain or cloud.
    var readWebPushKey: @MainActor () async throws -> Data? = {
        try await RemoteVault.readCheckedAsync("vapid-key", service: webPushKeyService)
    }
    var saveWebPushKey: @MainActor (Data) async throws -> Void = {
        try await RemoteVault.saveAsync($0, account: "vapid-key", service: webPushKeyService)
    }
    var supportsWebPush: @MainActor (RemoteAPI) async throws -> Bool = { try await $0.supportsWebPush() }
    var publishWebPushKey: @MainActor (RemoteAPI, String) async throws -> Void = { try await $0.publishWebPushConfig(publicKey: $1) }
    var fetchWebSubscriptions: @MainActor (RemoteAPI) async throws -> [RemoteWebPushSubscription] = { try await $0.webPushSubscriptions() }
    var deleteWebSubscription: @MainActor (RemoteAPI, RemoteWebPushSubscription, Date) async throws -> Void = { try await $0.removeWebPushSubscription($1, invalidSince: $2) }
    var makeWebPushSender: (WebPushCredentials) -> WebPushClient = { WebPushClient(credentials: $0) }
    private var api: RemoteAPI?
    private var webClient: WebPushClient?
    private var mac = ""
    private var generation = UUID()
    private var outbox = PushOutbox()
    private var webCache: [RemoteWebPushSubscription] = []
    private var webCachedAt = Date.distantPast
    private var drain: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    var detail = false
    var onlyAway = true { didSet { outbox.onlyWhileAway = onlyAway } }
    var valid: (PushEvent) -> Bool = { _ in false }
    var badge: () -> Int = { 0 }
    var away: () -> Bool = {
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        return locked || CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!) >= 120
    }
    private var isActive: Bool { webClient != nil }

    func enable(api: RemoteAPI, mac: String) async {
        guard !Task.isCancelled else { return }
        reset()
        let epoch = generation
        var webSchemaMissing = false
        var setupError: Error?

        // Web Push (VAPID): zero-config, auto-generates P-256 keypair in Keychain and publishes public key.
        do {
            if try await supportsWebPush(api) {
                guard epoch == generation else { return }
                let credentials = try await loadOrCreateWebPushCredentials()
                guard epoch == generation else { return }
                try await publishWebPushKey(api, credentials.publicKeyBase64URL)
                guard epoch == generation else { return }
                webClient = makeWebPushSender(credentials)
                webPushReady = true
            } else {
                webSchemaMissing = true
            }
        } catch {
            if epoch != generation { return }
            setupError = error
        }

        guard epoch == generation else { return }
        if isActive {
            self.api = api
            self.mac = mac
            status = L10n.text("Web Push готов к отправке.", "Web Push is ready to send.")
        } else if webSchemaMissing {
            status = L10n.text("Обновите схему Supabase для Web Push.", "Update the Supabase schema for Web Push.")
        } else if setupError != nil {
            status = L10n.text("Не удалось настроить Web Push. Проверьте подключение.", "Could not configure Web Push. Check your connection.")
        }
    }

    private func loadOrCreateWebPushCredentials() async throws -> WebPushCredentials {
        if let raw = try await readWebPushKey(), let existing = try? WebPushCredentials(rawRepresentation: raw) {
            return existing
        }
        let created = WebPushCredentials.generate()
        try await saveWebPushKey(created.rawRepresentation)
        return created
    }

    func reset() {
        generation = UUID(); drain?.cancel(); drain = nil; timer?.cancel(); timer = nil
        outbox.reset(); webCache = []; webCachedAt = .distantPast
        api = nil; webClient = nil; webPushReady = false
    }

    func post(_ event: PushEvent) {
        guard isActive, event.kind == .test || event.kind == .hostHealth || valid(event) else { return }
        outbox.post(event, now: Date()); pump()
    }

    func test() {
        guard isActive else { return }
        post(PushEvent(id: UUID().uuidString, subject: .test, chat: nil, project: "Switchboard", created: Date()))
    }

    private func webSubscriptions(_ api: RemoteAPI) async -> [RemoteWebPushSubscription] {
        if Date().timeIntervalSince(webCachedAt) < 30 { return webCache }
        let epoch = generation
        if let rows = try? await fetchWebSubscriptions(api), epoch == generation {
            webCache = rows.filter { (try? $0.validate()) != nil }; webCachedAt = Date()
        }
        guard epoch == generation else { return [] }
        return webCache
    }

    private func pump() {
        guard drain == nil, let api, let webClient else { return }
        let epoch = generation
        drain = Task { [weak self] in
            guard let self else { return }
            let events = outbox.due(now: Date(), away: away())
            for event in events {
                guard epoch == generation, !Task.isCancelled else { return }
                guard event.kind == .test || event.kind == .hostHealth || valid(event) else { outbox.drop(event.id); continue }
                let webRows = await webSubscriptions(api)
                guard epoch == generation else { return }
                if webRows.isEmpty {
                    outbox.drop(event.id)
                    status = L10n.text("Нет зарегистрированных устройств для уведомлений.", "No registered devices for notifications."); continue
                }
                var accepted = false, retry: TimeInterval?, transient = false
                for sub in webRows {
                    let request = WebPushRequest.alert(event: event, subscription: sub, mac: mac, badge: badge(), detail: detail)
                    let outcome = await webClient.send(request, subscription: sub)
                    guard epoch == generation, !Task.isCancelled else { return }
                    switch outcome {
                    case .delivered: accepted = true
                    case .subscriptionGone:
                        try? await deleteWebSubscription(api, sub, Date())
                        guard epoch == generation else { return }
                        webCache.removeAll { $0.id == sub.id }
                    case .credentials(let reason):
                        AppLog.remote.error("Web Push auth error: \(reason, privacy: .public)")
                    case .retry(let delay): transient = true; retry = max(retry ?? 0, delay)
                    case .unreachable: transient = true
                    case .rejected(let reason):
                        AppLog.remote.error("Web Push rejected: \(reason, privacy: .public)")
                    }
                }
                guard epoch == generation else { return }
                if accepted {
                    outbox.delivered(event.id)
                    status = L10n.text("Уведомление отправлено.", "Notification sent.")
                    AppLog.remote.notice("Push accepted: \(event.id, privacy: .public), \(event.kind.rawValue, privacy: .public)")
                } else if transient {
                    outbox.failed(event.id, retryAfter: retry, now: Date())
                    status = L10n.text("Отправка отложена после ошибки связи.", "Send deferred after a connection error.")
                } else {
                    outbox.drop(event.id)
                    status = L10n.text("Сервис уведомлений отклонил отправку.", "Push service rejected the notification.")
                }
            }
            drain = nil
            if outbox.isHolding { schedule() }
        }
    }

    func waitForCurrentDelivery() async { await drain?.value }

    private func schedule() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self else { return }
            timer = nil; pump()
        }
    }

    func withdraw(events: Set<String> = [], chats: Set<String> = []) {
        _ = outbox.withdraw(events: events, chats: chats)
    }
}
