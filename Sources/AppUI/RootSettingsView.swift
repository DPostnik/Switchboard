import SwiftUI
import AppKit
import AppCore
import AppTranscript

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

    @ObservedObject var model: WorkspaceModel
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
                AppSearchField(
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
            .background(AppPalette.sidebar)
            AppPalette.border.frame(height: 1)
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
        .background(AppPalette.canvas)
        .disclosureGroupStyle(PointerDisclosureStyle())
        .onAppear(perform: openPendingTarget)
        .onChange(of: model.pendingSettingsTarget) { openPendingTarget() }
        .onDisappear { highlightTask?.cancel() }
    }

    private func openPendingTarget() {
        guard let target = model.pendingSettingsTarget else { return }
        model.pendingSettingsTarget = nil
        jump(to: target)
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
        AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
            AppSettingsCard("Язык / Language") {
                AppLabeledSelect(
                    title: L10n.text("Язык интерфейса", "Interface language"),
                    selection: $selectedLanguage,
                    options: AppLanguage.allCases.map { AppSelectOption(value: $0.rawValue, title: $0.nativeName) }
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

            AppSettingsCard(L10n.text("Оформление и масштаб", "Appearance & scale")) {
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

            VisualTaskRoutingSettingsCard(model: model)
                .settingsAnchor("general.visualTaskRouting", highlighted: highlightedAnchor)

            CoordinatorAutonomySettings(model: model)
                .settingsAnchor("general.coordinatorAutonomy", highlighted: highlightedAnchor)

            AppSettingsCard(L10n.text("Окно и Mac", "Window & Mac")) {
                MainWindowScreenSettings()
                    .settingsAnchor("general.window", highlighted: highlightedAnchor, cornerRadius: 8)
                Divider()
                KeepAwakeSettings(controller: keepAwake)
                    .settingsAnchor("general.sleep", highlighted: highlightedAnchor, cornerRadius: 8)
            }
        }
    }

    private var notificationSettings: some View {
        AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
            AppSettingsCard(L10n.text("Уведомления macOS", "macOS notifications")) {
                Text(model.notificationStatus).font(.ui(.callout))
                Button(L10n.text("Разрешить уведомления", "Allow notifications")) { Task { await model.enableNotifications() } }
                    .buttonStyle(AppButtonStyle(compact: true))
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
            AppSettingsCard {
                if let installation = profile.installation, !agent.installed {
                    Label(installation.missing(), systemImage: "exclamationmark.circle").font(.ui(.callout))
                    Text(installation.hint()).font(.ui(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
                    Button(L10n.text("Проверить снова", "Check again")) { model.refreshInstallations() }
                        .buttonStyle(AppButtonStyle(compact: true))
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
                                        .buttonStyle(AppButtonStyle(compact: true))
                                        .disabled(model.anyBusy)
                                } else {
                                    Text(L10n.text("\(profile.productName) не предлагает выход из аккаунта.", "\(profile.productName) offers no sign-out."))
                                        .font(.ui(.caption)).foregroundStyle(.secondary)
                                }
                            } else {
                                // An agent that connects on first use connects on the way to signing in.
                                Button(copy.signIn()) { Task { await model.login(id) } }
                                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
                                    .disabled(agent.signingIn || agent.connecting || (!agent.connected && profile.traits.contains(.connectsAtLaunch)))
                            }
                            Button(L10n.text("Переподключить \(profile.name)", "Reconnect \(profile.name)")) { Task { await model.connect(id) } }
                                .buttonStyle(AppButtonStyle(compact: true))
                                .disabled(agent.connecting || agent.signingIn || model.anyBusy)
                        }
                    }
                    if agent.versionIssue != nil {
                        Button(L10n.text("Переподключить \(profile.name)", "Reconnect \(profile.name)")) { Task { await model.connect(id) } }
                            .buttonStyle(AppButtonStyle(compact: true))
                            .disabled(agent.connecting || agent.signingIn || model.anyBusy)
                    }
                } else {
                    Text(agent.authenticated ? L10n.text("Вход выполнен", "Signed in") : L10n.text("Вход не выполнен", "Not signed in"))
                    if let note = copy.note { Text(note()).font(.ui(.caption)).foregroundStyle(.secondary) }
                    HStack(spacing: .ui(8)) {
                        Button(copy.signIn()) { Task { await model.login(id) } }
                            .buttonStyle(AppButtonStyle(kind: agent.authenticated ? .secondary : .primary, compact: true))
                            .disabled(model.anyBusy || agent.connecting)
                        Button(L10n.text("Проверить вход", "Check sign-in")) {
                            Task { if model.agentState(id).connected { await model.refreshAccount(id) } else { await model.connect(id) } }
                        }
                        .buttonStyle(AppButtonStyle(compact: true))
                        .disabled(agent.connecting)
                        if agent.authenticated {
                            Button(copy.signOut()) { Task { await model.logout(id) } }
                                .buttonStyle(AppButtonStyle(compact: true))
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
        AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
            ForEach(Array(model.accountAgentIDs.enumerated()), id: \.element) { index, id in
                if index == 0 {
                    accountSection(id)
                        .settingsAnchor("accounts.signin", highlighted: highlightedAnchor)
                } else {
                    accountSection(id)
                }
            }
            if let catalog = model.modelCatalog(model.firstAgent(with: .catalogModels)) {
                AppSettingsCard(L10n.text("Советник Claude", "Claude advisor")) {
                    AppLabeledSelect(
                        title: L10n.text("Советник", "Advisor"),
                        selection: Binding(get: { model.state.claudeAdvisor ?? "" }, set: { model.selectClaudeAdvisor($0) }),
                        options: catalog.advisors.map { AppSelectOption(value: $0.id, title: $0.title) }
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
        AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
            AppSettingsCard(L10n.text("Мой Chrome", "My Chrome")) {
                Toggle(L10n.text("Разрешить подключение моего Chrome", "Allow my Chrome to connect"),
                       isOn: Binding(get: { model.state.userChromeEnabled != false }, set: { model.selectUserChromeEnabled($0) }))
                    .toggleStyle(.switch).pointingHandCursor()
                UserChromeSetupView(enabled: model.state.userChromeEnabled != false)
            }
            .settingsAnchor("browser.mychrome", highlighted: highlightedAnchor)

            AppSettingsCard(L10n.text("Браузер агента", "Agent browser")) {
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
                        .font(.ui(.callout)).foregroundStyle(AppPalette.attentionInk)
                } else if model.anyAgentConnecting {
                    Label(L10n.text("Подключение…", "Connecting…"), systemImage: "arrow.triangle.2.circlepath")
                        .font(.ui(.callout)).foregroundStyle(.secondary)
                }
                DisclosureGroup(L10n.text("Дополнительные настройки и совместимость", "Advanced settings & compatibility"), isExpanded: $browserAdvancedExpanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        AppLabeledSelect(
                            title: L10n.text("Одновременно открытых браузеров", "Simultaneously open browsers"),
                            selection: Binding(get: { parallelBrowserLimit }, set: {
                                guard $0 != parallelBrowserLimit else { return }
                                parallelBrowserLimit = $0; browserApply.schedule(model: model)
                            }),
                            options: (1...8).map { AppSelectOption(value: $0, title: String($0)) }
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
                        .buttonStyle(AppButtonStyle(compact: true))
                    }.padding(.top, 8)
                }
            }
            .settingsAnchor("browser.agent", highlighted: highlightedAnchor)
        }
    }
}

/// The user's switch for everything the coordinator's automation does by itself (`CoordinatorEventRouter.swift`).
struct CoordinatorAutonomySettings: View {
    @ObservedObject var model: WorkspaceModel
    @State private var watchdogStatus = AutonomyWatchdogStatus.notInstalled
    /// Read once: the bundle of a running app does not change.
    private static let bundledWatchdog = AutonomyWatchdog.bundledSHA256()

    static var summary: String {
        L10n.text("Когда включено, координатор без уведомлений показывает сводку по завершённым чатам, которые он запустил, и один раз продолжает замолчавший ход. Простые запросы на очистку временных папок и кэша сборки он проверяет в режиме, выбранном ниже. Выключение сразу останавливает такую работу. Твои просьбы координатору выполняются и без автономии.",
                  "When on, the coordinator shows a silent digest of the finished chats it started and continues a turn that went silent once. It checks plain requests to clean temporary and build folders in the mode chosen below. Turning it off stops such work at once. Your own requests to the coordinator work without autonomy.")
    }

    static var launchTitle: String { L10n.text("Запуск задач", "Launch tasks") }
    static var launchSummary: String {
        L10n.text("Когда включено вместе с автономией, координатор по твоей просьбе сам запускает карточки и шаги планов: до \(CoordinatorWakeupBudget.Bucket.taskLaunch.perHour ?? 0) в час и \(CoordinatorWakeupBudget.Bucket.taskLaunch.perDay) в сутки, при остатке лимита от \(CoordinatorQuotaFloor.minimumRemainingPercent) %. Следующие шаги его планов запускаются сами: до \(AutonomyQueueBudget.perHour) в час и \(AutonomyQueueBudget.perDay) в сутки. В проекте с секретами из Связки ключей агент работает без них, без внешних папок, файлов .env и браузера. Координатор не запускает задачи в проектах с ролью «Оператор», без песочницы, а без таких секретов — и в проектах с твоим Chrome или почтой. Выключение сразу ставит его планы на паузу.",
                  "When on together with autonomy, the coordinator launches cards and plan steps itself at your request: up to \(CoordinatorWakeupBudget.Bucket.taskLaunch.perHour ?? 0) an hour and \(CoordinatorWakeupBudget.Bucket.taskLaunch.perDay) a day, with at least \(CoordinatorQuotaFloor.minimumRemainingPercent)% of the limit left. The next steps of its plans start by themselves: up to \(AutonomyQueueBudget.perHour) an hour and \(AutonomyQueueBudget.perDay) a day. In a project with Keychain secrets the agent works without them, outside folders, .env files and the browser. The coordinator does not launch tasks in projects with the Operator role or no sandbox, nor, without such secrets, in projects with your Chrome or mail. Turning it off pauses its plans at once.")
    }

    static var unknownQuotaTitle: String { L10n.text("Запускать и при неизвестных лимитах", "Launch with unknown limits too") }
    static var unknownQuotaSummary: String {
        L10n.text("Если лимиты агента не удалось узнать, без тебя начнётся не больше \(AutonomyUnknownQuotaPolicy.maximumLaunches) задач, потом работа ждёт. Твои просьбы координатору выполняются с предупреждением.",
                  "When an agent's limits cannot be read, at most \(AutonomyUnknownQuotaPolicy.maximumLaunches) tasks start without you, then the work waits. Your own requests to the coordinator go on with a warning.")
    }

    static var workersTitle: String { L10n.text("Автономных агентов одновременно", "Autonomous agents at once") }
    static var workersSummary: String {
        L10n.text("Считаются задачи, которые запустил координатор, и самопочинка. Твои запуски не ограничены.",
                  "Counts the tasks the coordinator launched and the self-repair. Your own launches are not limited.")
    }
    static var wakeupTitle: String { L10n.text("Разбирать сбои без тебя", "Look at failures without you") }
    static var wakeupSummary: String {
        L10n.text("Когда чат координатора останавливается из-за сбоя, модель без инструментов один раз смотрит на него. Приложение продолжает чат или план либо оставляет решение тебе: до \(CoordinatorWakeupBudget.Bucket.failureWakeup.perHour ?? 0) разборов в час и \(CoordinatorWakeupBudget.Bucket.failureWakeup.perDay) в сутки. После выключения новые разборы не начинаются, а уже начатое действие завершается само.",
                  "When a chat of the coordinator stops with a failure, a model without tools looks at it once. The app continues the chat or the plan, or leaves the decision to you: up to \(CoordinatorWakeupBudget.Bucket.failureWakeup.perHour ?? 0) looks an hour and \(CoordinatorWakeupBudget.Bucket.failureWakeup.perDay) a day. After you turn it off, no new look starts, and an action under way ends by itself.")
    }
    static var wakeupModelTitle: String { L10n.text("Модель для разбора сбоев", "Model for failures") }
    static var wakeupModelSummary: String {
        L10n.text("Если эта модель недоступна, разбирает другая из списка. Агенты, которым проект не разрешён, данных не получают.",
                  "When this model is unavailable, another one of the list looks. Agents that may not see the project get no data.")
    }
    static var autoReadyLightTitle: String { L10n.text("Авто-ready для простых задач (light)", "Auto-ready for light tasks") }
    static var autoReadyLightSummary: String {
        L10n.text("Понятные light-задачи (1–\(AutonomyBacklogGroomer.autoReadyLightMaxFiles) файлов, без вопросов, секретов и защищённых путей), разобранные после включения, сами получают статус ready (до \(AutonomyBacklogGroomer.autoReadyLightDailyCapPerProject) в проект в сутки). Перед слиянием и публикацией приложение снова проверяет реальный git diff. После выключения новые задачи не продвигаются и не стартуют; уже запущенные доходят до границы шага и ждут решения.",
                  "Clear light items (1–\(AutonomyBacklogGroomer.autoReadyLightMaxFiles) files, no questions, secrets or protected paths) groomed after enabling auto-promote to ready (up to \(AutonomyBacklogGroomer.autoReadyLightDailyCapPerProject) per project per day). The app re-checks the real git diff before merge and deploy. After turning off, no new items auto-promote or launch; in-flight runs finish to their step boundary and wait for you.")
    }
    static var idleTakeoverTitle: String { L10n.text("Авто-ответ после 5 мин простоя", "Auto-reply after 5 min idle") }
    static var idleTakeoverSummary: String {
        L10n.text("Если тебя нет 5 минут (Mac, Switchboard и Web) и в чате открыт текстовый вопрос без свежего черновика и без карточек доступа, модель без инструментов отвечает только выбором предложенного варианта или обратимым дефолтом (до \(CoordinatorWakeupBudget.Bucket.idleTakeover.perHour ?? 0) в час и \(CoordinatorWakeupBudget.Bucket.idleTakeover.perDay) в сутки). Необратимые вопросы уходят в Решения. После выключения новые авто-ответы не начинаются, а уже отправленные остаются в чате.",
                  "When you are away for 5 minutes (Mac, Switchboard and Web) and a chat waits on a text question with no fresh draft or approval card, a tool-less model replies only by selecting an offered option or a reversible default (up to \(CoordinatorWakeupBudget.Bucket.idleTakeover.perHour ?? 0) an hour and \(CoordinatorWakeupBudget.Bucket.idleTakeover.perDay) a day). Irreversible questions go to Decisions. After turning off, no new auto-replies start; already delivered messages stay.")
    }
    static var idleTakeoverScopeTitle: String { L10n.text("Область авто-ответов", "Auto-reply scope") }
    static func idleTakeoverScopeLabel(_ scope: CoordinatorDeliveryGuard.Scope) -> String {
        switch scope {
        case .coordinatorAndPlans: L10n.text("Чаты координатора и планы", "Coordinator chats and plans")
        case .allAutonomousProjects: L10n.text("Все чаты автономных проектов", "All chats in autonomous projects")
        }
    }
    /// A model set elsewhere stays selectable.
    static func wakeupModels(_ current: String) -> [String] {
        CoordinatorWakeupTriage.choices.contains(current) ? CoordinatorWakeupTriage.choices : CoordinatorWakeupTriage.choices + [current]
    }
    static func breakerSummary(corrupt: Bool) -> String {
        corrupt ? L10n.text("Состояние предохранителя повреждено: самопочинка и запуски координатора остановлены, пока ты его не сбросишь.",
                            "The circuit breaker state is damaged: self-healing and the coordinator's launches are stopped until you reset it.")
            : L10n.text("Предохранитель открыт: самопочинка и запуски координатора на паузе после серии сбоев.",
                        "Circuit breaker open: self-healing and the coordinator's launches are paused after repeated failures.")
    }

    var body: some View {
        AppSettingsCard(L10n.text("Автономия координатора", "Coordinator autonomy")) {
            Toggle(L10n.text("Разрешить координатору действовать самому", "Let the coordinator act by itself"),
                   isOn: Binding(get: { model.state.isCoordinatorAutonomyEnabled }, set: { model.setCoordinatorAutonomyEnabled($0) }))
                .pointingHandCursor()
            Text(Self.summary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let pause = model.coordinatorAutonomyPause {
                Label(pause, systemImage: "pause.circle").font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk)
            }
            Toggle(Self.launchTitle, isOn: Binding(get: { model.state.isCoordinatorLaunchMandateEnabled }, set: { model.setCoordinatorLaunchMandateEnabled($0) }))
                .pointingHandCursor().disabled(!model.state.isCoordinatorAutonomyEnabled)
            Text(Self.launchSummary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(Self.unknownQuotaTitle, isOn: Binding(get: { model.state.isUnattendedUnknownQuotaAllowed }, set: { model.setUnknownQuotaAllowUnattended($0) }))
                .pointingHandCursor().disabled(!model.state.coordinatorMayLaunch)
            Text(Self.unknownQuotaSummary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            AppLabeledSelect(
                title: Self.workersTitle,
                selection: Binding(get: { model.state.resolvedMaxConcurrentAutonomousWorkers(clampedTo: model.tierMaxWorkers) },
                                   set: { model.updateMaxConcurrentAutonomousWorkers($0) }),
                options: (1...max(1, model.tierMaxWorkers)).map { AppSelectOption(value: $0, title: String($0)) }
            )
            Text(Self.workersSummary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(Self.wakeupTitle, isOn: Binding(get: { model.state.isCoordinatorWakeupEnabled }, set: { model.setCoordinatorWakeupEnabled($0) }))
                .pointingHandCursor().disabled(!model.state.coordinatorMayLaunch)
            Text(Self.wakeupSummary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            AppLabeledSelect(
                title: Self.wakeupModelTitle,
                selection: Binding(get: { model.state.resolvedCoordinatorWakeupModel }, set: { model.setCoordinatorWakeupModel($0) }),
                options: Self.wakeupModels(model.state.resolvedCoordinatorWakeupModel).map { AppSelectOption(value: $0, title: model.crossReviewModelTitle($0)) }
            )
            .disabled(!model.state.coordinatorMayLaunch || !model.state.isCoordinatorWakeupEnabled)
            Text(Self.wakeupModelSummary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(Self.autoReadyLightTitle, isOn: Binding(get: { model.state.isBacklogAutoReadyLightEnabled }, set: { model.setBacklogAutoReadyLightEnabled($0) }))
                .pointingHandCursor().disabled(!model.state.isCoordinatorAutonomyEnabled)
            Text(Self.autoReadyLightSummary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(Self.idleTakeoverTitle, isOn: Binding(get: { model.state.isIdleChatTakeoverEnabled }, set: { model.setIdleChatTakeoverEnabled($0) }))
                .pointingHandCursor().disabled(!model.state.isCoordinatorAutonomyEnabled)
            Text(Self.idleTakeoverSummary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            AppLabeledSelect(
                title: Self.idleTakeoverScopeTitle,
                selection: Binding(get: { model.state.resolvedIdleChatTakeoverScope }, set: { model.setIdleChatTakeoverScope($0) }),
                options: CoordinatorDeliveryGuard.Scope.allCases.map { AppSelectOption(value: $0, title: Self.idleTakeoverScopeLabel($0)) }
            )
            .disabled(!model.state.isCoordinatorAutonomyEnabled || !model.state.isIdleChatTakeoverEnabled)
            HStack(spacing: .ui(10)) {
                Text(CoordinatorAccessModeSelect.title)
                CoordinatorAccessModeSelect(model: model)
            }
            Text(CoordinatorAccessModeSelect.summary(model.state.resolvedCoordinatorAccessMode)).font(.ui(.caption)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(CoordinatorAccessModeSelect.trialSummary(model.state)).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: .ui(10)) {
                Text(Self.selfHealingTitle)
                Picker("", selection: Binding(get: { model.state.autonomySelfHealingMode ?? .off },
                                              set: { model.setAutonomySelfHealingMode($0) })) {
                    Text(L10n.text("Выключено", "Off")).tag(AutonomySelfHealingMode.off)
                    Text(L10n.text("Теневой (диагноз)", "Shadow (diagnose)")).tag(AutonomySelfHealingMode.shadow)
                    Text(L10n.text("Боевой (самопочинка)", "Live (self-healing)")).tag(AutonomySelfHealingMode.live)
                }
                .labelsHidden().pickerStyle(.menu).frame(maxWidth: .ui(220))
                .disabled(!model.state.isCoordinatorAutonomyEnabled)
            }
            Text(Self.selfHealingSummary(model.state.autonomySelfHealingMode ?? .off))
                .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let breaker = model.state.autonomyCircuitBreaker, breaker.isOpen {
                HStack(spacing: .ui(8)) {
                    Label(Self.breakerSummary(corrupt: breaker.isCorrupt), systemImage: breaker.isCorrupt ? "exclamationmark.octagon" : "exclamationmark.triangle")
                        .font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk)
                    Button(L10n.text("Сбросить", "Reset")) { model.resetAutonomyCircuitBreaker() }
                        .buttonStyle(AppButtonStyle(compact: true))
                }
            }
            providerOrder
            Divider()
            watchdog
        }
    }

    static var watchdogSummary: String {
        L10n.text("Отдельный скрипт, который ставит сборку, сделанную самим Switchboard, и возвращает прежнюю сборку и данные, если новая не запустилась. Он работает только при таком перезапуске. Установи его сам: Switchboard запустит только файл с этой контрольной суммой.",
                  "A separate script that installs a build made by Switchboard itself and brings back the previous build and data when the new one does not start. It runs only for such a restart. You install it yourself: Switchboard starts only the file with this checksum.")
    }

    private var watchdog: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            Text(verbatim: "Watchdog")
            Text(Self.watchdogSummary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let hash = Self.bundledWatchdog {
                HStack(spacing: .ui(6)) {
                    Text(verbatim: "SHA-256")
                    Text(verbatim: String(hash.prefix(16)) + "…").monospaced().help(hash).accessibilityLabel(hash)
                }.font(.ui(.caption)).foregroundStyle(.secondary)
            }
            Label(watchdogStatus.title(), systemImage: watchdogStatus == .current ? "checkmark.circle" : "exclamationmark.circle")
                .font(.ui(.caption)).foregroundStyle(watchdogStatus == .changed ? AppPalette.attentionInk : .secondary)
            if let error = model.autonomyWatchdogError {
                Label(error, systemImage: "exclamationmark.triangle").font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if watchdogStatus != .current {
                Button(watchdogStatus.installTitle()) { model.installAutonomyWatchdog(); watchdogStatus = model.autonomyWatchdogStatus() }
                    .buttonStyle(AppButtonStyle(compact: true)).disabled(Self.bundledWatchdog == nil)
            }
        }
        .onAppear { watchdogStatus = model.autonomyWatchdogStatus() }
    }

    static var selfHealingTitle: String { L10n.text("Самовосстановление Switchboard", "Switchboard self-healing") }
    static func selfHealingSummary(_ mode: AutonomySelfHealingMode) -> String {
        switch mode {
        case .off:
            L10n.text("Выключено: сбои только показываются в Обзоре.",
                      "Off: problems are only listed in Overview.")
        case .shadow:
            L10n.text("Теневой режим: модель без инструментов называет вероятную причину сбоев (до 6 в час и 24 в сутки, при остатке лимита от \(CoordinatorQuotaFloor.minimumRemainingPercent) %). Ничего не меняет и не запускает.",
                      "Shadow mode: a model without tools names the likely cause of problems (up to 6 an hour and 24 a day, with at least \(CoordinatorQuotaFloor.minimumRemainingPercent)% quota left). Changes and starts nothing.")
        case .live:
            L10n.text("Боевой режим (только проект switchboard): узкий воркер готовит фикс в worktree, 3 стадии nono проверяют и собирают его, независимая модель оценивает дифф, Watchdog ставит сборку в окно простоя, а публикация идёт после 10 минут стабильной работы. Защищённые файлы и запросы доступа уходят тебе.",
                      "Live mode (switchboard project only): a narrow worker prepares a fix in a worktree, 3 nono stages test and build it, an independent model evaluates the diff, Watchdog installs it in the idle window, and publish runs after 10 minutes of stable operation. Protected files and approval prompts go to you.")
        }
    }
    static var shadowTitle: String { L10n.text("Выяснять причины сбоев (теневой режим)", "Find the causes of problems (shadow mode)") }
    static var shadowSummary: String { selfHealingSummary(.shadow) }
    static var orderTitle: String { L10n.text("Порядок провайдеров", "Provider order") }

    /// The first provider with enough of its limit left is asked.
    private var providerOrder: some View {
        let order = AutonomyQuotaRouter.order(model.state.autonomyProviderOrder)
        return VStack(alignment: .leading, spacing: .ui(4)) {
            Text(Self.orderTitle)
            ForEach(Array(order.enumerated()), id: \.element) { index, agent in
                let name = LocalHistory.agentName(for: agent)
                HStack(spacing: .ui(6)) {
                    Text(verbatim: "\(index + 1). \(name)").frame(minWidth: .ui(120), alignment: .leading)
                    Button { model.moveAutonomyProvider(agent, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(AppButtonStyle(compact: true)).disabled(index == 0)
                        .accessibilityLabel(L10n.text("Поднять: ", "Move up: ") + name)
                    Button { model.moveAutonomyProvider(agent, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(AppButtonStyle(compact: true)).disabled(index == order.count - 1)
                        .accessibilityLabel(L10n.text("Опустить: ", "Move down: ") + name)
                }
            }
        }
    }
}

/// Off, Trial or Live for the coordinator's check of harmless approval requests: in Settings and in the coordinator's header.
struct CoordinatorAccessModeSelect: View {
    @ObservedObject var model: WorkspaceModel
    var showsTitle = false

    static var title: String { L10n.text("Запросы доступа", "Access requests") }
    static func summary(_ mode: CoordinatorAccessMode) -> String {
        switch mode {
        case .off: L10n.text("Координатор не смотрит на запросы.", "The coordinator does not look at requests.")
        case .trial: L10n.text("Координатор только пишет рекомендацию на карточке. Отвечаешь ты.",
                               "The coordinator only writes a recommendation on the card. You answer.")
        case .live: L10n.text("Координатор сам разрешает один раз простую очистку временных папок и кэша сборки. Уведомление ждёт его проверки до 25 секунд. При сомнении решаешь ты. По твоей просьбе он может разрешить или отклонить такой запрос и при выключенной автономии.",
                              "The coordinator allows plain cleanup of temporary and build folders once by itself. The notification waits up to 25 seconds for its check. When in doubt, you decide. At your request it can allow or decline such a request, also with autonomy off.")
        }
    }
    static func trialSummary(_ state: SavedState) -> String {
        L10n.text("Пробный режим. ", "Trial mode. ") + (state.coordinatorAccessTrialStats ?? .init()).summary()
    }

    var body: some View {
        let mode = model.state.resolvedCoordinatorAccessMode
        AppSelect(title: Self.title, selection: Binding(get: { mode }, set: { model.setCoordinatorAccessMode($0) }),
                  options: CoordinatorAccessMode.allCases.map { AppSelectOption(value: $0, title: $0.title(), help: Self.summary($0)) }, showsTitle: showsTitle)
            .help(Self.summary(mode) + "\n" + Self.trialSummary(model.state))
    }
}

private struct CodingWorkerSettingsCard: View {
    @ObservedObject var model: WorkspaceModel

    private var current: CodingWorkerSettings { model.codingWorkerSettings }

    private var modelOptions: [AppSelectOption<String>] {
        var options: [AppSelectOption<String>]
        if let catalog = model.modelCatalog(AgentIntegrationFactory.codingWorkerConnection) {
            options = catalog.runnable.map { AppSelectOption(value: $0.id, title: $0.menuTitle) }
        } else {
            options = [AppSelectOption(value: CodingWorkerSettings.defaultModel, title: "Opus 5.6")]
        }
        if !options.contains(where: { $0.value == current.model }) {
            options.append(AppSelectOption(value: current.model, title: current.model))
        }
        return options
    }

    private var effortOptions: [AppSelectOption<String>] {
        if let catalog = model.modelCatalog(AgentIntegrationFactory.codingWorkerConnection), !catalog.efforts.isEmpty {
            return catalog.efforts.map { AppSelectOption(value: $0.id, title: $0.title) }
        }
        return [
            AppSelectOption(value: "low", title: L10n.text("Низкое", "Low")),
            AppSelectOption(value: "medium", title: L10n.text("Среднее", "Medium")),
            AppSelectOption(value: "high", title: L10n.text("Высокое", "High")),
            AppSelectOption(value: "xhigh", title: L10n.text("Повышенное", "Extra high")),
            AppSelectOption(value: "max", title: L10n.text("Максимальное", "Maximum")),
        ]
    }

    private var maxTurnsOptions: [AppSelectOption<Int>] {
        [10, 15, 25, 35, 45, 50, 60].map { AppSelectOption(value: $0, title: "\($0)") }
    }

    private var timeoutOptions: [AppSelectOption<Int>] {
        [300, 600, 900, 1200, 1800].map { sec in
            AppSelectOption(value: sec, title: L10n.text("\(sec / 60) мин", "\(sec / 60) min"))
        }
    }

    var body: some View {
        AppSettingsCard(L10n.text("Кодер Claude для Gemini", "Claude coding worker for Gemini")) {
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
                AppLabeledSelect(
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
                AppLabeledSelect(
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
                AppLabeledSelect(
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
                AppLabeledSelect(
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

private struct VisualTaskRoutingSettingsCard: View {
    @ObservedObject var model: WorkspaceModel

    private var current: VisualTaskRoutingSettings { model.visualTaskRoutingSettings }

    private var modelOptions: [AppSelectOption<String>] {
        var options: [AppSelectOption<String>]
        if let catalog = model.modelCatalog(AgentIntegrationFactory.codingWorkerConnection) {
            options = catalog.runnable.map { AppSelectOption(value: $0.id, title: $0.menuTitle) }
        } else {
            options = [AppSelectOption(value: VisualTaskRoutingSettings.defaultModel, title: "Opus 5.6")]
        }
        if !options.contains(where: { $0.value == current.model }) {
            options.append(AppSelectOption(value: current.model, title: current.model))
        }
        return options
    }

    var body: some View {
        AppSettingsCard(L10n.text("Маршрутизация визуальных задач", "Visual task routing")) {
            Toggle(
                L10n.text("Направлять изображения, макеты и UI-редизайн в Claude", "Route images, visual mockups, and UI redesign to Claude"),
                isOn: Binding(
                    get: { current.enabled },
                    set: { value in
                        var next = current
                        next.enabled = value
                        model.updateVisualTaskRoutingSettings(next)
                    }
                )
            )
            .toggleStyle(.switch).pointingHandCursor()
            Text(L10n.text(
                "Во всех проектах координатор и автономия запускают профильные визуальные задачи сразу на Claude, а чаты Antigravity (Gemini) делегируют работу с изображениями, макетами и UI-редизайном в Claude CLI (при включённом кодере). Явный выбор модели в запросе всегда имеет приоритет.",
                "Across all projects, the coordinator and autonomy spawn visual/UI tasks directly on Claude, while Antigravity (Gemini) chats delegate image, mockup, and UI redesign work to Claude CLI (when the coding worker is enabled). An explicit model in your prompt always takes precedence."
            ))
            .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            if current.enabled {
                Divider()
                AppLabeledSelect(
                    title: L10n.text("Модель Claude", "Claude model"),
                    selection: Binding(
                        get: { current.model },
                        set: { value in
                            var next = current
                            next.model = value
                            model.updateVisualTaskRoutingSettings(next)
                        }
                    ),
                    options: modelOptions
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
                    .foregroundStyle(selected ? AppPalette.accentDeep : AppPalette.muted)
                Text(tab.title)
                    .font(.ui(.callout).weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? AppPalette.ink : AppPalette.inkSoft)
                    .lineLimit(1)
            }
            .padding(.horizontal, .ui(11)).padding(.vertical, .ui(6))
            .background(
                selected ? AppPalette.surface : hovered ? AppPalette.rowHover : .clear,
                in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: .ui(8), style: .continuous)
                    .strokeBorder(selected ? AppPalette.border : .clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
