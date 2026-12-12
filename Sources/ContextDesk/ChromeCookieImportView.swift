import AppKit
import ContextTranscript
import SwiftUI
import ContextCore

struct ChromeCookieImportView: View {
    let session: AgentSessionReference
    let onImported: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var profiles: [ChromeCookieProfile] = []
    @State private var selection = ""
    @State private var loading = true
    @State private var importing = false
    @State private var error: String?
    @State private var result: ChromeCookieImportResult?
    @State private var receipt: ChromeCookieImportReceipt?
    @State private var automaticSite = "linkedin.com"
    @State private var automaticPolicy: ChromeSessionImportPolicy?
    @State private var sharedPolicy: ChromeSessionImportPolicy?
    @State private var automaticAnySite = false
    @State private var automaticAllChats = false
    @State private var indexedDBSite = "linkedin.com"
    @State private var indexedDBPolicy: ChromeIndexedDBConsent?
    @State private var indexedDBShared: ChromeIndexedDBConsent?
    @State private var indexedDBAllChats = false
    @AppStorage("chromeCookieSourceProfile") private var lastProfile = "Default"
    @AppStorage("parallelBrowserLimit") private var maxBrowsers = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("Импортировать только cookies", "Import cookies only")).font(.ui(.title2).bold())
            Text(L10n.text("Cookies сайтов станут доступны выбранному браузеру и агенту этого чата. Если профиль сохранён, они будут доступны и следующим чатам, которым ты передашь этот профиль.",
                           "Website cookies will be available to this chat’s selected browser and agent. If you save the profile, later chats you assign to it will also have access."))
            Text(L10n.text("Обычный Google Chrome можно не закрывать; если он не даст прочитать cookies, заверши его через Cmd+Q и повтори. Если браузер чата открыт, сначала закрой его через меню «Браузер». macOS может запросить доступ к Chrome Safe Storage в Связке ключей.",
                           "Regular Google Chrome can stay open; if it blocks reading cookies, quit it with Cmd+Q and try again. If this chat’s browser is open, close it from the Browser menu first. macOS may request access to Chrome Safe Storage in Keychain."))
                .font(.ui(.callout))
            if loading {
                ProgressView(L10n.text("Поиск профилей…", "Finding profiles…"))
            } else if !profiles.isEmpty {
                DeskLabeledSelect(
                    title: L10n.text("Профиль Chrome", "Chrome profile"),
                    selection: $selection,
                    options: profiles.map { DeskSelectOption(value: $0.id, title: "\($0.name) (\($0.id))") }
                )
                .disabled(importing)
            }
            Text(L10n.text("Импорт заменит совпадающие cookies. Некоторые сайты потребуют входа заново. Пароли и файлы авторизации Codex / Claude Code не переносятся.",
                           "Import replaces matching cookies. Some sites will require signing in again. Passwords and Codex / Claude Code authentication files are not transferred."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            Text(L10n.text("Эта кнопка переносит только cookies; IndexedDB, аккаунт Chrome и значок профиля не переносятся. Импорт сессии агентом ниже дополнительно переносит localStorage сайта. Проверка cookies не подтверждает вход на сайте.",
                           "This button transfers cookies only; IndexedDB, the Chrome account and profile avatar are not transferred. The agent session import below also transfers the site’s local storage. Cookie verification does not confirm website sign-in."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            Divider()
            Text(L10n.text("Импорт сессии агентом", "Agent session import")).font(.ui(.headline))
            Toggle(L10n.text("Любой сайт", "Any site"), isOn: $automaticAnySite).disabled(importing)
            if !automaticAnySite {
                TextField(L10n.text("Домен сайта, например linkedin.com", "Site domain, for example linkedin.com"), text: $automaticSite)
                    .disabled(importing)
            }
            Toggle(L10n.text("Во всех чатах", "In every chat"), isOn: $automaticAllChats).disabled(importing)
            Text(L10n.text("Разреши агенту переносить сессию сайта из выбранного профиля Chrome при отсутствии входа: cookies и localStorage открытой страницы (там некоторые сайты держат токен входа). Для одного сайта переносятся cookies сайта и его поддоменов; для любого сайта — только cookies, которые Chrome отправил бы открытой странице. localStorage переносится только для origin открытой вкладки. Разрешение для чата действует для этого браузерного профиля, включая чаты, которым он будет передан; разрешение для всех чатов — для каждого браузера чата. Обычный Chrome можно не закрывать.",
                           "Allow the agent to import the site session from the selected Chrome profile when sign-in is missing: cookies and the open page’s local storage (where some sites keep the login token). For one site, cookies of the site and its subdomains are imported; for any site, only the cookies Chrome would send to the open page. Local storage is transferred only for the open tab’s origin. Chat permission applies to this browser profile, including chats it is handed to; every-chat permission applies to each chat browser. Regular Chrome can stay open."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            if let automaticPolicy {
                HStack {
                    Text(L10n.text("Разрешено в этом чате: ", "Enabled in this chat: ") + siteLabel(automaticPolicy) + " · " + automaticPolicy.profile).font(.ui(.callout))
                    Button(L10n.text("Отключить", "Disable")) { saveAutomaticPolicy(enabled: false, shared: false) }
                        .buttonStyle(DeskButtonStyle(compact: true))
                        .disabled(importing)
                }
            }
            if let sharedPolicy {
                HStack {
                    Text(L10n.text("Разрешено во всех чатах: ", "Enabled in every chat: ") + siteLabel(sharedPolicy) + " · " + sharedPolicy.profile).font(.ui(.callout))
                    Button(L10n.text("Отключить", "Disable")) { saveAutomaticPolicy(enabled: false, shared: true) }
                        .buttonStyle(DeskButtonStyle(compact: true))
                        .disabled(importing)
                }
            }
            Button(L10n.text("Разрешить импорт агенту", "Enable agent import")) { saveAutomaticPolicy(enabled: true, shared: automaticAllChats) }
                .buttonStyle(DeskButtonStyle(compact: true))
                .disabled(importing || loading || selection.isEmpty)
            Divider()
            Text(L10n.text("Перенос IndexedDB (для одного сайта)", "IndexedDB transfer (one site)")).font(.ui(.headline))
            TextField(L10n.text("Домен сайта, например linkedin.com", "Site domain, for example linkedin.com"), text: $indexedDBSite)
                .disabled(importing)
            Toggle(L10n.text("Во всех чатах", "In every chat"), isOn: $indexedDBAllChats).disabled(importing)
            Text(L10n.text("Отдельное разрешение: агент может запросить перенос IndexedDB этого сайта из выбранного профиля Chrome, когда вход хранится там, а не в cookies. Это копия всей базы origin; она переносится при закрытом браузере чата, перед его следующим запуском. «Любой сайт» здесь недоступен — нужен точный домен. Проверка не подтверждает вход; открой сайт и проверь.",
                           "A separate permission: the agent may request this site’s IndexedDB from the selected Chrome profile when sign-in lives there instead of in cookies. It is a whole-origin database copy, carried in while the chat browser is closed, before its next launch. There is no “any site” here — an exact domain is required. The transfer does not confirm sign-in; open the site and check."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            if let indexedDBPolicy {
                HStack {
                    Text(L10n.text("Разрешено в этом чате: ", "Enabled in this chat: ") + indexedDBPolicy.site + " · " + indexedDBPolicy.profile).font(.ui(.callout))
                    Button(L10n.text("Отключить", "Disable")) { saveIndexedDBConsent(enabled: false, shared: false) }
                        .buttonStyle(DeskButtonStyle(compact: true))
                        .disabled(importing)
                }
            }
            if let indexedDBShared {
                HStack {
                    Text(L10n.text("Разрешено во всех чатах: ", "Enabled in every chat: ") + indexedDBShared.site + " · " + indexedDBShared.profile).font(.ui(.callout))
                    Button(L10n.text("Отключить", "Disable")) { saveIndexedDBConsent(enabled: false, shared: true) }
                        .buttonStyle(DeskButtonStyle(compact: true))
                        .disabled(importing)
                }
            }
            Button(L10n.text("Разрешить перенос IndexedDB", "Enable IndexedDB transfer")) { saveIndexedDBConsent(enabled: true, shared: indexedDBAllChats) }
                .buttonStyle(DeskButtonStyle(compact: true))
                .disabled(importing || loading || selection.isEmpty)
            if let receipt, result == nil {
                Text(L10n.text("Последний импорт: ", "Last import: ") + receipt.date.formatted(date: .abbreviated, time: .shortened) + " · " +
                     L10n.text("Проверено cookies: \(receipt.result.verified). Вход на сайте не проверен.",
                               "Cookies verified: \(receipt.result.verified). Website sign-in has not been checked."))
                    .font(.ui(.callout))
            }
            if let result {
                Text(L10n.text("Проверено cookies: \(result.verified). Пропущено: \(result.skipped). Не подтверждено: \(result.unverified). Открой нужный сайт в браузере чата и проверь вход.",
                               "Cookies verified: \(result.verified). Skipped: \(result.skipped). Unverified: \(result.unverified). Open the site in this chat’s browser to check your sign-in."))
                    .textSelection(.enabled)
            }
            if let error { Text(error).foregroundStyle(DeskPalette.problem).textSelection(.enabled) }
            HStack(spacing: .ui(8)) {
                Button(L10n.text("Обновить профили", "Refresh profiles")) { loadProfiles() }
                    .buttonStyle(DeskButtonStyle(compact: true))
                    .disabled(loading || importing)
                Spacer()
                if importing { ProgressView().uiSmallSpinner() }
                Button(L10n.text("Закрыть", "Close")) { dismiss() }
                    .buttonStyle(DeskButtonStyle(kind: .secondary))
                    .disabled(importing)
                    .keyboardShortcut(.cancelAction)
                Button(L10n.text("Импортировать", "Import")) { start() }
                    .buttonStyle(DeskButtonStyle(kind: .primary))
                    .disabled(importing || loading || selection.isEmpty || result != nil)
            }
        }
        .padding(24).frame(width: 560)
        .deskSheetSurface()
        .interactiveDismissDisabled(importing)
        .onAppear { loadProfiles() }
    }

    private func loadProfiles() {
        loading = true; error = nil; result = nil
        Task {
            defer { loading = false }
            do {
                profiles = try await Task.detached { try ChromeCookieSource.profiles() }.value
                sharedPolicy = try ChromeSessionImportPolicy.loadShared()
                indexedDBShared = try ChromeIndexedDBConsent.loadShared()
                if let environment = try BrowserEnvironmentStore.existingEnvironment(session: session) {
                    receipt = try ChromeCookieImportReceipt.last(environment: environment)
                    automaticPolicy = try ChromeSessionImportPolicy.load(environment: environment)
                    indexedDBPolicy = try ChromeIndexedDBConsent.load(environment: environment)
                }
                if let current = automaticPolicy ?? sharedPolicy {
                    automaticAnySite = current.coversAnySite
                    automaticAllChats = automaticPolicy == nil
                    if !current.coversAnySite { automaticSite = current.site }
                }
                if let current = indexedDBPolicy ?? indexedDBShared {
                    indexedDBSite = current.site
                    indexedDBAllChats = indexedDBPolicy == nil
                }
                let preferred = automaticPolicy?.profile ?? sharedPolicy?.profile ?? lastProfile
                selection = profiles.contains(where: { $0.id == preferred }) ? preferred : profiles.first?.id ?? ""
                if profiles.isEmpty { error = L10n.text("Профили обычного Google Chrome не найдены.", "No regular Google Chrome profiles were found.") }
            } catch {
                profiles = []; selection = ""
                self.error = (error as? ChromeCookieError ?? .unavailable).localizedDescription
            }
        }
    }

    private func siteLabel(_ policy: ChromeSessionImportPolicy) -> String {
        policy.coversAnySite ? L10n.text("любой сайт", "any site") : policy.site
    }

    private func saveAutomaticPolicy(enabled: Bool, shared: Bool) {
        error = nil
        do {
            let site = automaticAnySite ? ChromeSessionImportPolicy.anySite : automaticSite
            if shared {
                let policy = enabled ? try ChromeSessionImportPolicy(profile: selection, site: site) : nil
                try ChromeSessionImportPolicy.saveShared(policy)
                sharedPolicy = policy
                return
            }
            guard let root = try BrowserEnvironmentStore.existingEnvironment(session: session) else { throw ChromeCookieError.missingEnvironment }
            let store = BrowserProfileStore(), reference = session
            let grant = try store.current(session: reference) == nil ? nil : store.ownedGrant(session: reference, allowHuman: true)
            let policy = enabled ? try ChromeSessionImportPolicy(profile: selection, site: site) : nil
            try ChromeSessionImportPolicy.save(policy, environment: root, grant: grant)
            automaticPolicy = policy
        } catch {
            self.error = (error as? BrowserProfileError)?.localizedDescription ??
                L10n.text("Не удалось сохранить разрешение. Проверь домен и профиль Chrome; дождись завершения операции браузера.",
                          "Could not save permission. Check the domain and Chrome profile; wait for the browser operation to finish.")
        }
    }

    private func saveIndexedDBConsent(enabled: Bool, shared: Bool) {
        error = nil
        do {
            if shared {
                let consent = enabled ? try ChromeIndexedDBConsent(profile: selection, site: indexedDBSite) : nil
                try ChromeIndexedDBConsent.saveShared(consent)
                indexedDBShared = consent
                return
            }
            guard let root = try BrowserEnvironmentStore.existingEnvironment(session: session) else { throw ChromeCookieError.missingEnvironment }
            let store = BrowserProfileStore(), reference = session
            let grant = try store.current(session: reference) == nil ? nil : store.ownedGrant(session: reference, allowHuman: true)
            let consent = enabled ? try ChromeIndexedDBConsent(profile: selection, site: indexedDBSite) : nil
            try ChromeIndexedDBConsent.save(consent, environment: root, grant: grant)
            indexedDBPolicy = consent
        } catch {
            self.error = (error as? BrowserProfileError)?.localizedDescription ??
                L10n.text("Не удалось сохранить разрешение IndexedDB. Проверь домен и профиль Chrome; дождись завершения операции браузера.",
                          "Could not save the IndexedDB permission. Check the domain and Chrome profile; wait for the browser operation to finish.")
        }
    }

    private func start() {
        guard !importing, !selection.isEmpty else { return }
        importing = true; error = nil; result = nil
        let profile = selection, reference = session, limit = maxBrowsers
        let resources = Bundle.main.resourceURL
        Task {
            defer { importing = false }
            do {
                guard let root = try BrowserEnvironmentStore.existingEnvironment(session: reference), let resources else {
                    throw ChromeCookieError.missingEnvironment
                }
                result = try await Task.detached {
                    let store = BrowserProfileStore()
                    let grant = try store.current(session: reference) == nil ? nil : store.ownedGrant(session: reference, allowHuman: true)
                    return try await ChromeCookieImporter.run(profile: profile, environment: root,
                        runtime: resources.appendingPathComponent("BrowserRuntime"), maxBrowsers: limit, grant: grant,
                        sourceIsRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty })
                }.value
                lastProfile = profile
                onImported()
            } catch {
                self.error = (error as? BrowserProfileError)?.localizedDescription ?? (error as? ChromeCookieError ?? .unavailable).localizedDescription
            }
        }
    }
}
