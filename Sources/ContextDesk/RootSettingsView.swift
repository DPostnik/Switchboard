import SwiftUI
import AppKit
import ContextCore
import ContextTranscript

struct SettingsView: View {
    enum Tab: String, CaseIterable, Identifiable, Hashable, Sendable {
        case general, notifications, accounts, browser, advanced
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: L10n.text("Основные", "General")
            case .notifications: L10n.text("Уведомления", "Notifications")
            case .accounts: L10n.text("Аккаунты", "Accounts")
            case .browser: L10n.text("Браузер", "Browser")
            case .advanced: L10n.text("Дополнительно", "Advanced")
            }
        }
        var icon: String {
            switch self {
            case .general: "gearshape"
            case .notifications: "bell.badge"
            case .accounts: "person.crop.circle"
            case .browser: "globe"
            case .advanced: "slider.horizontal.3"
            }
        }
    }

    @ObservedObject var model: DeskModel
    let keepAwake: KeepAwake
    var onClose: () -> Void = {}
    @ObservedObject private var browserApply = BrowserSettingApply.shared
    @AppStorage(AppLanguage.preferenceKey) private var selectedLanguage = L10n.language.rawValue
    @AppStorage("parallelBrowserLimit") private var parallelBrowserLimit = 2
    @State private var selectedTab: Tab = .general
    @State private var advancedPanel: AdvancedSettings.Panel = .folders
    @State private var search = ""
    @State private var scrollTarget: String?
    @State private var scrollTrigger = 0
    @State private var highlightedAnchor: String?
    @State private var highlightTask: Task<Void, Never>?
    @State private var dictationExpandTrigger = 0
    @State private var browserAdvancedExpanded = false

    private var trimmedSearch: String {
        search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchResult: SettingsSearch.Result<AppSettingsTarget> {
        SettingsSearch.match(AppSettingsCatalog.entries(), query: trimmedSearch)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: .ui(8)) {
                HStack(spacing: .ui(6)) {
                    ForEach(Tab.allCases) { tab in
                        SettingsTabButton(tab: tab, selected: trimmedSearch.isEmpty && selectedTab == tab) {
                            search = ""
                            scrollTarget = nil
                            highlightedAnchor = nil
                            selectedTab = tab
                        }
                    }
                    Spacer(minLength: .ui(4))
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.ui(size: 12, weight: .semibold))
                    }
                    .buttonStyle(SidebarIconButtonStyle(width: .ui(28), height: .ui(28)))
                    .help(L10n.text("Закрыть настройки (Esc)", "Close settings (Esc)"))
                    .accessibilityLabel(L10n.text("Закрыть настройки", "Close settings"))
                    .keyboardShortcut(.cancelAction)
                }
                DeskSearchField(
                    prompt: L10n.text("Найти настройку: звук, папки, cookie, телефон…", "Search settings: sound, folders, cookie, phone…"),
                    text: $search,
                    clearable: true
                )
                .onSubmit {
                    if let first = searchResult.local.first?.target { jump(to: first) }
                }
            }
            .padding(.horizontal, .ui(16)).padding(.vertical, .ui(10))
            .frame(maxWidth: .infinity)
            .background(DeskPalette.sidebar)
            DeskPalette.border.frame(height: 1)
            Group {
                if !trimmedSearch.isEmpty {
                    SettingsSearchResultsList(query: trimmedSearch, result: searchResult) { target in
                        jump(to: target)
                    }
                } else {
                    switch selectedTab {
                    case .general: generalSettings
                    case .notifications: notificationSettings
                    case .accounts: accountsSettings
                    case .browser: browserSettings
                    case .advanced:
                        AdvancedSettings(
                            model: model,
                            panel: $advancedPanel,
                            scrollTarget: scrollTarget,
                            scrollTrigger: scrollTrigger,
                            highlightedAnchor: highlightedAnchor
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DeskPalette.canvas)
        .disclosureGroupStyle(PointerDisclosureStyle())
        .onDisappear { highlightTask?.cancel() }
    }

    private func jump(to target: AppSettingsTarget) {
        search = ""
        selectedTab = target.tab
        if let panel = target.advancedPanel { advancedPanel = panel }
        if target.expandSection == "dictation.details" { dictationExpandTrigger += 1 }
        if target.expandSection == "browser.advanced" { browserAdvancedExpanded = true }
        scrollTarget = target.anchor
        scrollTrigger += 1
        highlightedAnchor = target.anchor
        highlightTask?.cancel()
        highlightTask = Task {
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled else { return }
            highlightedAnchor = nil
        }
    }

    private var generalSettings: some View {
        DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
            DeskSettingsCard("Язык / Language") {
                DeskLabeledSelect(
                    title: L10n.text("Язык интерфейса", "Interface language"),
                    selection: $selectedLanguage,
                    options: AppLanguage.allCases.map { DeskSelectOption(value: $0.rawValue, title: $0.nativeName) }
                )
                .onChange(of: selectedLanguage) { _, value in
                    (AppLanguage(rawValue: value) ?? .russian).save()
                }
                if selectedLanguage != L10n.language.rawValue {
                    Text("Чтобы применить язык, выйди через ⌘Q и открой приложение снова.\nTo apply the language, quit with ⌘Q and reopen the app.")
                        .font(.ui(.callout)).foregroundStyle(.secondary)
                } else {
                    Text(L10n.text("Новый язык применяется после перезапуска приложения.", "Language changes take effect after restarting the app."))
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                }
            }
            .settingsAnchor("general.language", highlighted: highlightedAnchor)

            DeskSettingsCard(L10n.text("Оформление и масштаб", "Appearance & scale")) {
                AppThemeSettings()
                    .settingsAnchor("general.theme", highlighted: highlightedAnchor, cornerRadius: 10)
                Divider()
                InterfaceZoomSettings()
                    .settingsAnchor("general.zoom", highlighted: highlightedAnchor, cornerRadius: 10)
            }

            EditorPreferenceSettings()
                .settingsAnchor("general.editor", highlighted: highlightedAnchor)

            DictationSettings(expandTrigger: dictationExpandTrigger)
                .settingsAnchor("general.dictation", highlighted: highlightedAnchor)

            TurnProgressSettings()
                .settingsAnchor("general.turnProgress", highlighted: highlightedAnchor)

            CodingWorkerSettingsCard(model: model)
                .settingsAnchor("general.codingWorker", highlighted: highlightedAnchor)

            DeskSettingsCard(L10n.text("Окно и Mac", "Window & Mac")) {
                MainWindowScreenSettings()
                    .settingsAnchor("general.window", highlighted: highlightedAnchor, cornerRadius: 8)
                Divider()
                KeepAwakeSettings(controller: keepAwake)
                    .settingsAnchor("general.sleep", highlighted: highlightedAnchor, cornerRadius: 8)
            }
        }
    }

    private var notificationSettings: some View {
        DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
            DeskSettingsCard(L10n.text("Уведомления macOS", "macOS notifications")) {
                Text(model.notificationStatus).font(.ui(.callout))
                Button(L10n.text("Разрешить уведомления", "Allow notifications")) { Task { await model.enableNotifications() } }
                    .buttonStyle(DeskButtonStyle(compact: true))
            }
            .settingsAnchor("notifications.macos", highlighted: highlightedAnchor)
        }
    }

    /// One registered agent's account. A shared engine signs in through a browser page (or a flow the agent runs itself)
    /// and reconnects as a whole; a per-chat engine signs in in a terminal and checks the result when asked. An agent whose
    /// CLI is missing shows how to install it and starts nothing.
    @ViewBuilder private func accountSection(_ id: AgentConnectionID) -> some View {
        if let profile = model.profile(id) {
            let agent = model.agentState(id), copy = profile.accountCopy
            DeskSettingsCard {
                if let installation = profile.installation, !agent.installed {
                    Label(installation.missing(), systemImage: "exclamationmark.circle").font(.ui(.callout))
                    Text(installation.hint()).font(.ui(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
                    Button(L10n.text("Проверить снова", "Check again")) { model.refreshInstallations() }
                        .buttonStyle(DeskButtonStyle(compact: true))
                } else if profile.traits.contains(.sharedEngine) {
                    if let issue = agent.versionIssue {
                        Label(issue, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                    } else {
                        LabeledContent(L10n.text("Аккаунт", "Account"), value: agent.signingIn
                            ? L10n.text("Ждёт входа в браузере…", "Waiting for sign-in in the browser…") : agent.accountLabel)
                        if let note = copy.note { Text(note()).font(.ui(.caption)).foregroundStyle(.secondary) }
                        HStack(spacing: .ui(8)) {
                            if agent.authenticated {
                                if agent.canSignOut {
                                    Button(copy.signOut()) { Task { await model.logout(id) } }
                                        .buttonStyle(DeskButtonStyle(compact: true))
                                        .disabled(model.anyBusy)
                                } else {
                                    Text(L10n.text("\(profile.productName) не предлагает выход из аккаунта.", "\(profile.productName) offers no sign-out."))
                                        .font(.ui(.caption)).foregroundStyle(.secondary)
                                }
                            } else {
                                // An agent that connects on first use connects on the way to signing in.
                                Button(copy.signIn()) { Task { await model.login(id) } }
                                    .buttonStyle(DeskButtonStyle(kind: .primary, compact: true))
                                    .disabled(agent.signingIn || agent.connecting || (!agent.connected && profile.traits.contains(.connectsAtLaunch)))
                            }
                            Button(L10n.text("Переподключить \(profile.name)", "Reconnect \(profile.name)")) { Task { await model.connect(id) } }
                                .buttonStyle(DeskButtonStyle(compact: true))
                                .disabled(agent.connecting || agent.signingIn || model.anyBusy)
                        }
                    }
                    if agent.versionIssue != nil {
                        Button(L10n.text("Переподключить \(profile.name)", "Reconnect \(profile.name)")) { Task { await model.connect(id) } }
                            .buttonStyle(DeskButtonStyle(compact: true))
                            .disabled(agent.connecting || agent.signingIn || model.anyBusy)
                    }
                } else {
                    Text(agent.authenticated ? L10n.text("Вход выполнен", "Signed in") : L10n.text("Вход не выполнен", "Not signed in"))
                    if let note = copy.note { Text(note()).font(.ui(.caption)).foregroundStyle(.secondary) }
                    HStack(spacing: .ui(8)) {
                        Button(copy.signIn()) { Task { await model.login(id) } }
                            .buttonStyle(DeskButtonStyle(kind: agent.authenticated ? .secondary : .primary, compact: true))
                            .disabled(model.anyBusy || agent.connecting)
                        Button(L10n.text("Проверить вход", "Check sign-in")) {
                            Task { if model.agentState(id).connected { await model.refreshAccount(id) } else { await model.connect(id) } }
                        }
                        .buttonStyle(DeskButtonStyle(compact: true))
                        .disabled(agent.connecting)
                        if agent.authenticated {
                            Button(copy.signOut()) { Task { await model.logout(id) } }
                                .buttonStyle(DeskButtonStyle(compact: true))
                                .disabled(model.anyBusy)
                        }
                    }
                }
                if let link = profile.installation?.catalog {
                    AgentCatalogInstallRows(model: model, catalog: model.agentCatalog, id: id, link: link, productName: profile.productName)
                }
                if agent.installed { EngineCompatibilityRows(agent: id.agent, name: profile.productName, engine: agent.descriptor?.engine) }
            } header: {
                if let symbol = profile.systemImage { Label(copy.section(), systemImage: symbol) } else { Text(copy.section()) }
            }
        }
    }

    private var accountsSettings: some View {
        DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
            ForEach(Array(model.accountAgentIDs.enumerated()), id: \.element) { index, id in
                if index == 0 {
                    accountSection(id)
                        .settingsAnchor("accounts.signin", highlighted: highlightedAnchor)
                } else {
                    accountSection(id)
                }
            }
            if let catalog = model.modelCatalog(model.firstAgent(with: .catalogModels)) {
                DeskSettingsCard(L10n.text("Советник Claude", "Claude advisor")) {
                    DeskLabeledSelect(
                        title: L10n.text("Советник", "Advisor"),
                        selection: Binding(get: { model.state.claudeAdvisor ?? "" }, set: { model.selectClaudeAdvisor($0) }),
                        options: catalog.advisors.map { DeskSelectOption(value: $0.id, title: $0.title) }
                    )
                    Text(L10n.text("Более сильная модель, с которой Claude советуется в сложных местах и при повторяющихся ошибках (для Sonnet/Haiku — Opus, для Opus — Fable). Расходует лимит подписки и действует со следующего сообщения.",
                                   "A stronger model Claude consults on difficult steps and recurring errors (Opus for Sonnet/Haiku, Fable for Opus). Counts toward subscription limits and applies from the next message."))
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                }
                .settingsAnchor("accounts.advisor", highlighted: highlightedAnchor)
            }
        }
        // A CLI installed or removed since launch shows up here; local records only (no network).
        .onAppear { model.refreshInstallations() }
        .task { await model.agentCatalog.load() }
    }

    private var browserSettings: some View {
        DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
            DeskSettingsCard(L10n.text("Мой Chrome", "My Chrome")) {
                Toggle(L10n.text("Разрешить подключение моего Chrome", "Allow my Chrome to connect"),
                       isOn: Binding(get: { model.state.userChromeEnabled != false }, set: { model.selectUserChromeEnabled($0) }))
                    .toggleStyle(.switch).pointingHandCursor()
                UserChromeSetupView(enabled: model.state.userChromeEnabled != false)
            }
            .settingsAnchor("browser.mychrome", highlighted: highlightedAnchor)

            DeskSettingsCard(L10n.text("Браузер агента", "Agent browser")) {
                Toggle(L10n.text("Включить отдельный браузер для агентов", "Enable a separate browser for agents"),
                       isOn: Binding(get: { model.state.browserEnabled == true }, set: {
                           model.selectBrowserEnabled($0); browserApply.schedule(model: model)
                       }))
                    .toggleStyle(.switch).pointingHandCursor()
                Text(L10n.text("Изолированный Chrome со своим профилем для каждого чата. Войти на сайты можно вручную или импортировать входы через меню браузера чата.",
                               "An isolated Chrome with its own profile for each chat. Sign in manually or import sign-ins from the chat’s browser menu."))
                    .font(.ui(.callout)).foregroundStyle(.secondary)
                if browserApply.pending {
                    Label(L10n.text("Применится, когда чаты освободятся", "Applies when chats are idle"), systemImage: "clock")
                        .font(.ui(.callout)).foregroundStyle(DeskPalette.attentionInk)
                } else if model.anyAgentConnecting {
                    Label(L10n.text("Подключение…", "Connecting…"), systemImage: "arrow.triangle.2.circlepath")
                        .font(.ui(.callout)).foregroundStyle(.secondary)
                }
                DisclosureGroup(L10n.text("Дополнительные настройки и совместимость", "Advanced settings & compatibility"), isExpanded: $browserAdvancedExpanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        DeskLabeledSelect(
                            title: L10n.text("Одновременно открытых браузеров", "Simultaneously open browsers"),
                            selection: Binding(get: { parallelBrowserLimit }, set: {
                                guard $0 != parallelBrowserLimit else { return }
                                parallelBrowserLimit = $0; browserApply.schedule(model: model)
                            }),
                            options: (1...8).map { DeskSelectOption(value: $0, title: String($0)) }
                        )
                        Text(L10n.text("По умолчанию — 2. При достижении лимита закрой неиспользуемый браузер вручную.",
                                       "Default: 2. When the limit is reached, close an unused browser manually."))
                            .font(.ui(.caption)).foregroundStyle(.secondary)
                        Text(L10n.text("Все агенты используют расширение Switchboard для Chrome. Изменения применяются, когда чаты свободны.",
                                       "All agents use the Switchboard extension for Chrome. Changes apply when chats are idle."))
                            .font(.ui(.caption)).foregroundStyle(.secondary)
                        Button(L10n.text("Техническая инструкция", "Technical instructions")) {
                            if let resources = Bundle.main.resourceURL {
                                NSWorkspace.shared.open(resources.appendingPathComponent("BrowserRuntime/README.md"))
                            }
                        }
                        .buttonStyle(DeskButtonStyle(compact: true))
                    }.padding(.top, 8)
                }
            }
            .settingsAnchor("browser.agent", highlighted: highlightedAnchor)
        }
    }
}

private struct CodingWorkerSettingsCard: View {
    @ObservedObject var model: DeskModel

    private var current: CodingWorkerSettings { model.codingWorkerSettings }

    private var modelOptions: [DeskSelectOption<String>] {
        var options: [DeskSelectOption<String>]
        if let catalog = model.modelCatalog(AgentIntegrationFactory.codingWorkerConnection) {
            options = catalog.runnable.map { DeskSelectOption(value: $0.id, title: $0.menuTitle) }
        } else {
            options = [DeskSelectOption(value: CodingWorkerSettings.defaultModel, title: "Opus 5.6")]
        }
        if !options.contains(where: { $0.value == current.model }) {
            options.append(DeskSelectOption(value: current.model, title: current.model))
        }
        return options
    }

    private var effortOptions: [DeskSelectOption<String>] {
        if let catalog = model.modelCatalog(AgentIntegrationFactory.codingWorkerConnection), !catalog.efforts.isEmpty {
            return catalog.efforts.map { DeskSelectOption(value: $0.id, title: $0.title) }
        }
        return [
            DeskSelectOption(value: "low", title: L10n.text("Низкое", "Low")),
            DeskSelectOption(value: "medium", title: L10n.text("Среднее", "Medium")),
            DeskSelectOption(value: "high", title: L10n.text("Высокое", "High")),
            DeskSelectOption(value: "xhigh", title: L10n.text("Повышенное", "Extra high")),
            DeskSelectOption(value: "max", title: L10n.text("Максимальное", "Maximum")),
        ]
    }

    private var maxTurnsOptions: [DeskSelectOption<Int>] {
        [10, 15, 25, 35, 45, 50, 60].map { DeskSelectOption(value: $0, title: "\($0)") }
    }

    private var timeoutOptions: [DeskSelectOption<Int>] {
        [300, 600, 900, 1200, 1800].map { sec in
            DeskSelectOption(value: sec, title: L10n.text("\(sec / 60) мин", "\(sec / 60) min"))
        }
    }

    var body: some View {
        DeskSettingsCard(L10n.text("Кодер Claude для Gemini", "Claude coding worker for Gemini")) {
            Toggle(
                L10n.text("Делегировать сложный код в Claude CLI", "Delegate complex coding to Claude CLI"),
                isOn: Binding(
                    get: { current.enabled },
                    set: { value in
                        var next = current
                        next.enabled = value
                        model.updateCodingWorkerSettings(next)
                    }
                )
            )
            .toggleStyle(.switch).pointingHandCursor()
            Text(L10n.text(
                "В чатах Antigravity (Gemini) простые правки выполняются напрямую, а многофайловый код и рефакторинг делегируются в Claude CLI в той же песочнице проекта. Переопределить для конкретного проекта можно в Настройках проекта → Модель.",
                "In Antigravity (Gemini) chats, simple edits run directly while multi-file coding and refactors delegate to Claude CLI under the same project sandbox. Override per project in Project Settings → Model."
            ))
            .font(.ui(.caption)).foregroundStyle(.secondary)

            if current.enabled {
                Divider()
                DeskLabeledSelect(
                    title: L10n.text("Модель Claude", "Claude model"),
                    selection: Binding(
                        get: { current.model },
                        set: { value in
                            var next = current
                            next.model = value
                            model.updateCodingWorkerSettings(next)
                        }
                    ),
                    options: modelOptions
                )
                DeskLabeledSelect(
                    title: L10n.text("Рассуждение", "Reasoning"),
                    selection: Binding(
                        get: { current.effort },
                        set: { value in
                            var next = current
                            next.effort = value
                            model.updateCodingWorkerSettings(next)
                        }
                    ),
                    options: effortOptions
                )
                DeskLabeledSelect(
                    title: L10n.text("Лимит шагов (--max-turns)", "Max turns (--max-turns)"),
                    selection: Binding(
                        get: { current.maxTurns },
                        set: { value in
                            var next = current
                            next.maxTurns = value
                            model.updateCodingWorkerSettings(next)
                        }
                    ),
                    options: maxTurnsOptions
                )
                DeskLabeledSelect(
                    title: L10n.text("Таймаут воркера", "Worker timeout"),
                    selection: Binding(
                        get: { current.timeoutSeconds },
                        set: { value in
                            var next = current
                            next.timeoutSeconds = value
                            model.updateCodingWorkerSettings(next)
                        }
                    ),
                    options: timeoutOptions
                )
            }
        }
    }
}

private struct SettingsTabButton: View {
    let tab: SettingsView.Tab
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: .ui(6)) {
                Image(systemName: tab.icon)
                    .font(.ui(size: 12, weight: .medium))
                    .foregroundStyle(selected ? DeskPalette.accentDeep : DeskPalette.muted)
                Text(tab.title)
                    .font(.ui(.callout).weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? DeskPalette.ink : DeskPalette.inkSoft)
                    .lineLimit(1)
            }
            .padding(.horizontal, .ui(11)).padding(.vertical, .ui(6))
            .background(
                selected ? DeskPalette.surface : hovered ? DeskPalette.rowHover : .clear,
                in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: .ui(8), style: .continuous)
                    .strokeBorder(selected ? DeskPalette.border : .clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
