import SwiftUI
import AppKit
import AppCore
import AgentContract
import AppTranscript

/// Project settings sheet (project menu): default roles, folders outside the project, cookie import sites,
/// phone visibility and approved MCP servers. Declared here by the user; an agent, a phone or a schedule-control
/// request can never change them. Every edit applies on Save.
struct ProjectSettingsView: View {
    enum Pane: String, CaseIterable, Identifiable, Hashable, Sendable {
        case roles, model, sandbox, browser, overview, advanced
        var id: String { rawValue }
        var title: String {
            switch self {
            case .roles: L10n.text("Что можно агентам", "What agents may do")
            case .model: L10n.text("Модель", "Model")
            case .sandbox: L10n.text("Песочница команд", "Command sandbox")
            case .browser: L10n.text("Браузер и вход", "Browser & sign-in")
            case .overview: L10n.text("Обзор", "Overview")
            case .advanced: L10n.text("MCP-серверы", "MCP servers")
            }
        }
        var icon: String {
            switch self {
            case .roles: "shield.lefthalf.filled"
            case .model: "cpu"
            case .sandbox: "lock.square"
            case .browser: "globe"
            case .overview: "tray.full"
            case .advanced: "puzzlepiece.extension"
            }
        }
    }

    @ObservedObject var model: WorkspaceModel
    let project: Project
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var section: Pane
    @State private var search = ""
    @State private var sidebarHover = SidebarHover()
    @State private var scrollTarget: String?
    @State private var scrollTrigger = 0
    @State private var highlightedAnchor: String?
    @State private var highlightTask: Task<Void, Never>?
    @State private var chatRole: String
    @State private var jobRole: String
    @State private var chatAddOns: Set<RoleAddOn>
    @State private var extraRoots: [AgentPermissionProfile.Root]
    @State private var foldersExpanded = false
    @State private var sandboxEnabled: Bool
    @State private var expertSandboxExpanded = false
    @State private var accessPresets: Set<String>
    @State private var sandboxCommands: String
    @FocusState private var sandboxCommandsFocused: Bool
    /// Named Keychain items the project's scripts may read under the external boundary (`KeychainItemRule`).
    @State private var keychainItems: [AgentPermissionProfile.KeychainItem]
    @State private var developmentEnvFiles: Bool
    @State private var allowedDomains: String
    @FocusState private var allowedDomainsFocused: Bool
    @State private var proxyCredentials: [AgentPermissionProfile.ProxyCredential]
    @State private var newProxyName = ""
    @State private var newProxyUpstream = ""
    @State private var newProxyService = ""
    @State private var newProxyAccount = ""
    @State private var newProxyEnvVar = ""
    @State private var proxyIssue: String?
    @State private var sshTargets: [AgentPermissionProfile.SSHTarget]
    @State private var sshStatuses: [AgentPermissionProfile.SSHTarget: SSHTargetHostStatus] = [:]
    @State private var newSSHUser = ""
    @State private var newSSHHost = ""
    @State private var newSSHPort = ""
    @State private var newSSHKey = ""
    @State private var sshIssue: String?
    @State private var newKeychainService = ""
    @State private var newKeychainAccount = ""
    @State private var keychainIssue: String?
    /// Presets the project's files suggest, marked in the list.
    private let suggestedPresets: Set<String>
    @State private var cookieSites: String
    @FocusState private var cookieSitesFocused: Bool
    @State private var browserProfiles: [SavedProfile] = []
    @State private var browserProfilesIssue: String?
    /// Approvals as saved; a server whose `.mcp.json` entry changed since shows as off and must be approved again.
    @State private var mcpServers: [String: String]
    private let projectServers: [ProjectMCPServers.Server]
    /// Agent ID -> the project's default model and effort for new chats.
    @State private var chatModels: [String: ModelChoice]
    @State private var codingWorkerOverride: CodingWorkerOverride
    @State private var overview: OverviewModule
    @State private var autonomyMode: ProjectAutonomyMode
    @State private var autonomyVerifyCommand: String
    @State private var autonomyPrepareCommand: String
    @State private var autonomyHotspots: String
    @State private var autonomyProtectedPaths: String
    @State private var memoryScopeKind: MemoryScopeChoice
    @State private var memorySharedSlug: String

    private enum MemoryScopeChoice: String, CaseIterable, Identifiable {
        case isolated, personal, shared, off
        var id: String { rawValue }
        var title: String {
            switch self {
            case .isolated: return L10n.text("Изолированный (по умолчанию)", "Isolated (default)")
            case .personal: return L10n.text("Личный (personal)", "Personal (personal)")
            case .shared: return L10n.text("Общий скоуп…", "Shared scope…")
            case .off: return L10n.text("Выключено для проекта", "Off for this project")
            }
        }
    }

    init(model: WorkspaceModel, project: Project, section: Pane = .roles) {
        self.model = model; self.project = project
        _section = State(initialValue: section)
        let catalog = model.roleCatalog
        _chatRole = State(initialValue: project.chatRole(catalog).id)
        _jobRole = State(initialValue: project.jobRole(catalog).id)
        _chatAddOns = State(initialValue: WorkspaceModel.projectAddOns(project))
        _extraRoots = State(initialValue: project.extraRoots ?? [])
        _sandboxEnabled = State(initialValue: project.usesCommandSandbox)
        _accessPresets = State(initialValue: Set(project.accessPresets ?? []))
        _sandboxCommands = State(initialValue: (project.sandboxCommands ?? []).joined(separator: "\n"))
        _keychainItems = State(initialValue: KeychainItemRule.usable(project.keychainItems ?? []))
        _developmentEnvFiles = State(initialValue: project.developmentEnvFiles != false)
        _allowedDomains = State(initialValue: (project.allowedDomains ?? []).joined(separator: "\n"))
        _proxyCredentials = State(initialValue: ProxyCredentialRule.usable(project.proxyCredentials ?? []))
        _sshTargets = State(initialValue: SSHTargetRule.usable(project.sshTargets ?? []))
        suggestedPresets = Set(AccessPresetCatalog.detect(projectPath: project.path))
        _cookieSites = State(initialValue: (project.cookieSites ?? []).joined(separator: "\n"))
        _mcpServers = State(initialValue: project.mcpServers ?? [:])
        _chatModels = State(initialValue: project.chatModels ?? [:])
        _codingWorkerOverride = State(initialValue: project.codingWorker ?? CodingWorkerOverride())
        _overview = State(initialValue: project.overview ?? OverviewModule())
        _autonomyMode = State(initialValue: project.resolvedAutonomyMode)
        _autonomyVerifyCommand = State(initialValue: project.autonomyVerifyCommand ?? "")
        _autonomyPrepareCommand = State(initialValue: project.autonomyVerifyPrepareCommand ?? "")
        _autonomyHotspots = State(initialValue: (project.autonomyHotspots ?? []).joined(separator: "\n"))
        _autonomyProtectedPaths = State(initialValue: (project.autonomyProtectedPaths ?? []).joined(separator: "\n"))
        switch project.resolvedMemoryScope {
        case .isolated:
            _memoryScopeKind = State(initialValue: .isolated)
            _memorySharedSlug = State(initialValue: "")
        case .personal:
            _memoryScopeKind = State(initialValue: .personal)
            _memorySharedSlug = State(initialValue: "")
        case .shared(let slug):
            _memoryScopeKind = State(initialValue: .shared)
            _memorySharedSlug = State(initialValue: slug)
        case .off:
            _memoryScopeKind = State(initialValue: .off)
            _memorySharedSlug = State(initialValue: "")
        }
        projectServers = ProjectMCPServers.servers(projectPath: project.path)
    }

    private var trimmedSearch: String {
        search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchResult: SettingsSearch.Result<ProjectSettingsTarget> {
        SettingsSearch.match(ProjectSettingsCatalog.entries(), query: trimmedSearch)
    }

    private var expertRuleCount: Int {
        ProjectSandboxMetrics.expertRuleCount(
            commandsText: sandboxCommands,
            keychainCount: keychainItems.count,
            proxyCount: proxyCredentials.count,
            sshCount: sshTargets.count,
            domainsText: allowedDomains
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sectionList
                AppPalette.border.frame(width: 1)
                if !trimmedSearch.isEmpty {
                    SettingsSearchResultsList(query: trimmedSearch, result: searchResult) { target in
                        jump(to: target)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: .ui(14)) {
                                Text(section.title).font(.ui(.title3).weight(.semibold)).foregroundStyle(AppPalette.ink)
                                    .accessibilityAddTraits(.isHeader)
                                switch section {
                                case .roles: rolesPane
                                case .model: modelPane
                                case .sandbox: sandboxPane
                                case .browser: browserPane
                                case .overview: overviewPane
                                case .advanced: advancedPane
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, .ui(22)).padding(.vertical, .ui(20))
                        }
                        .background(AppPalette.canvas)
                        .onAppear { performScroll(proxy) }
                        .onChange(of: scrollTrigger) { _, _ in performScroll(proxy) }
                    }
                }
            }
            Divider()
            HStack(spacing: .ui(8)) {
                Spacer()
                Button(L10n.text("Отмена", "Cancel"), role: .cancel) { dismiss() }
                    .buttonStyle(AppButtonStyle(kind: .secondary)).keyboardShortcut(.cancelAction)
                Button(L10n.text("Сохранить", "Save")) { save() }
                    .buttonStyle(AppButtonStyle(kind: .primary)).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, .ui(16)).padding(.vertical, .ui(12))
            .background(AppPalette.canvas)
        }
        .frame(width: 780, height: 560)
        .appSheetSurface()
        .disclosureGroupStyle(PointerDisclosureStyle())
        .task(id: project.path) { await loadBrowserProfiles() }
        .onDisappear { highlightTask?.cancel() }
    }

    private func performScroll(_ proxy: ScrollViewProxy) {
        guard let target = scrollTarget else { return }
        DispatchQueue.main.async {
            if reduceMotion {
                proxy.scrollTo(target, anchor: .top)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
        }
    }

    private func jump(to target: ProjectSettingsTarget) {
        search = ""
        section = target.pane
        if target.expandFolders { foldersExpanded = true }
        if target.expandExpertSandbox { expertSandboxExpanded = true }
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

    // MARK: Sections

    private var sectionList: some View {
        VStack(alignment: .leading, spacing: .ui(4)) {
            Text(project.name).font(.ui(.headline)).foregroundStyle(AppPalette.ink).lineLimit(1).truncationMode(.middle)
                .help(project.path)
                .padding(.horizontal, .ui(6)).padding(.top, .ui(18)).padding(.bottom, .ui(6))
                .accessibilityAddTraits(.isHeader)
            AppSearchField(
                prompt: L10n.text("Найти настройку…", "Find setting…"),
                text: $search,
                clearable: true
            )
            .onSubmit {
                if let first = searchResult.local.first?.target { jump(to: first) }
            }
            .padding(.bottom, .ui(6))
            ForEach(Pane.allCases) { item in
                SectionRow(pane: item, selected: trimmedSearch.isEmpty && section == item, hover: sidebarHover) {
                    search = ""
                    scrollTarget = nil
                    highlightedAnchor = nil
                    section = item
                }
            }
            Spacer()
        }
        .padding(.horizontal, .ui(10))
        .frame(width: .ui(224), alignment: .leading)
        .frame(maxHeight: .infinity)
        .background(AppPalette.sidebar)
    }

    private var rolesPane: some View {
        VStack(alignment: .leading, spacing: .ui(14)) {
            VStack(alignment: .leading, spacing: .ui(10)) {
                hint(L10n.text("Роль по умолчанию для новых чатов. В отдельном чате её можно сменить чипом с замком.",
                               "Default role for new chats. Individual chats can change it via the lock chip."))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: .ui(10), alignment: .top), count: 3),
                          alignment: .leading, spacing: .ui(10)) {
                    ForEach(model.roleCatalog.interactive) { role in
                        RoleCard(title: role.title, summary: Self.shortSummary(role), detail: role.summary, selected: chatRole == role.id) {
                            chatRole = role.id
                        }
                    }
                }
                if let role = model.roleCatalog.role(chatRole) { hint(role.summary) }
            }
            .settingsAnchor("roles.chat", highlighted: highlightedAnchor, cornerRadius: 10)

            VStack(alignment: .leading, spacing: .ui(6)) {
                ForEach(RoleAddOn.projectDefaultCases) { addOn in
                    Toggle(isOn: Binding(get: { chatAddOns.contains(addOn) },
                                         set: { if $0 { chatAddOns.insert(addOn) } else { chatAddOns.remove(addOn) } })) {
                        VStack(alignment: .leading, spacing: .ui(1)) {
                            Text(addOn.title).font(.ui(.body)).foregroundStyle(AppPalette.ink)
                            Text(addOn.summary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                }
                hint(L10n.text("Добавляется к роли чатов проекта (кроме рутин по расписанию).",
                               "Added to the project’s chat role (does not apply to scheduled routines)."))
            }
            .settingsAnchor("roles.addons", highlighted: highlightedAnchor, cornerRadius: 10)

            Divider()
            VStack(alignment: .leading, spacing: .ui(8)) {
                row(L10n.text("Задания по расписанию", "Scheduled jobs use"),
                    L10n.text("Роль для рутин этого проекта", "Role for routines in this project")) {
                    AppSelect(
                        title: L10n.text("Задания по расписанию", "Scheduled jobs use"),
                        selection: $jobRole,
                        options: model.roleCatalog.scheduled.map { AppSelectOption(value: $0.id, title: $0.title) }
                    )
                }
                if let role = model.roleCatalog.role(jobRole) {
                    hint(role.summary)
                    if role.profile.audit == true {
                        hint(L10n.text("Ограничения роли действуют реально; если системная изоляция недоступна, включается режим проверки без блокировки.",
                                       "Role restrictions are enforced directly; if OS isolation is unavailable, check-only mode is used."))
                    }
                }
            }
            .settingsAnchor("roles.jobs", highlighted: highlightedAnchor, cornerRadius: 10)

            Divider()
            VStack(alignment: .leading, spacing: .ui(10)) {
                row(L10n.text("Папки вне проекта", "Folders outside the project"), foldersSummary) {
                    Button(foldersExpanded ? L10n.text("Готово", "Done") : L10n.text("Изменить…", "Edit…")) {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            foldersExpanded.toggle()
                        }
                    }
                    .buttonStyle(AppButtonStyle(kind: .secondary))
                    .accessibilityLabel(foldersExpanded ? L10n.text("Скрыть папки вне проекта", "Hide folders outside the project")
                                                        : L10n.text("Изменить папки вне проекта", "Edit folders outside the project"))
                }
                if foldersExpanded {
                    folderEditor
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .settingsAnchor("roles.folders", highlighted: highlightedAnchor, cornerRadius: 10)
        }
    }

    private var folderEditor: some View {
        FolderRootsEditor(roots: $extraRoots,
                          emptyHint: L10n.text("Роли «Разработчик» и «Оператор рутин» видят только папку проекта. Добавь папки, которые нужны без подтверждений.",
                                               "The Developer and Routine operator roles see only the project folder. Add the folders they need without prompts."),
                          add: chooseFolder)
    }

    struct ModelOption: Identifiable { let id: String; let title: String }

    /// Agents with models to choose from: the app's catalog or the engine's list.
    private var modelAgents: [AgentConnectionID] {
        model.agentIDs.filter { model.modelCatalog($0) != nil || !model.agentState($0).models.isEmpty }
    }

    private var modelPane: some View {
        VStack(alignment: .leading, spacing: .ui(14)) {
            hint(L10n.text("С чего начинается новый чат этого проекта. Выбор в чипе модели нового чата действует только на этот чат.",
                           "What a new chat in this project starts with. A choice in a new chat's model chip applies to that chat only."))
            if modelAgents.isEmpty {
                hint(L10n.text("Список моделей появится, когда агент подключится.", "The model list appears once an agent connects."))
            }
            ForEach(modelAgents, id: \.self) { agent in
                VStack(alignment: .leading, spacing: .ui(8)) {
                    Text(model.agentName(agent)).font(.ui(.callout).weight(.semibold))
                    row(L10n.text("Модель", "Model"), L10n.text("Для новых чатов проекта", "For the project's new chats")) {
                        AppSelect(
                            title: L10n.text("Модель", "Model"),
                            selection: choice(agent, \.model),
                            options: [AppSelectOption(value: "", title: L10n.text("Как во всех проектах: ", "As in all projects: ") + modelTitle(agent, model.resolvedDefaultModel(agent)))]
                                + modelOptions(agent).map { AppSelectOption(value: $0.id, title: $0.title) }
                        )
                    }
                    let efforts = effortOptions(agent)
                    if !efforts.isEmpty {
                        row(L10n.text("Рассуждение", "Reasoning"), L10n.text("Для новых чатов проекта", "For the project's new chats")) {
                            AppSelect(
                                title: L10n.text("Рассуждение", "Reasoning"),
                                selection: choice(agent, \.effort),
                                options: [AppSelectOption(value: "", title: L10n.text("Как во всех проектах: ", "As in all projects: ") + effortTitle(agent, model.resolvedDefaultEffort(agent)))]
                                    + efforts.map { AppSelectOption(value: $0.id, title: $0.title) }
                            )
                        }
                    }
                }
                Divider()
            }
            hint(L10n.text("Умолчание для всех проектов задаётся в чипе модели: «Сделать по умолчанию во всех проектах».",
                           "The default for all projects is set in the model chip: Make default in all projects."))
            Divider()
            codingWorkerSection
        }
        .settingsAnchor("model.default", highlighted: highlightedAnchor, cornerRadius: 10)
    }

    private var codingWorkerSection: some View {
        let workerAgent = AgentIntegrationFactory.codingWorkerConnection
        let global = model.codingWorkerSettings
        let globalStateLabel = global.enabled
            ? L10n.text("Вкл (\(modelTitle(workerAgent, global.model)), \(effortTitle(workerAgent, global.effort)))",
                        "On (\(modelTitle(workerAgent, global.model)), \(effortTitle(workerAgent, global.effort)))")
            : L10n.text("Выкл", "Off")
        let effectiveEnabled = codingWorkerOverride.enabled ?? global.enabled
        return VStack(alignment: .leading, spacing: .ui(8)) {
            Text(L10n.text("Кодер Claude для Gemini", "Claude coding worker for Gemini"))
                .font(.ui(.callout).weight(.semibold))
            row(L10n.text("Делегирование", "Delegation"),
                L10n.text("Переопределение для этого проекта", "Override for this project")) {
                AppSelect(
                    title: L10n.text("Делегирование", "Delegation"),
                    selection: Binding<String>(
                        get: {
                            switch codingWorkerOverride.enabled {
                            case nil: return ""
                            case true: return "on"
                            case false: return "off"
                            }
                        },
                        set: { value in
                            switch value {
                            case "on": codingWorkerOverride.enabled = true
                            case "off": codingWorkerOverride.enabled = false
                            default: codingWorkerOverride.enabled = nil
                            }
                        }
                    ),
                    options: [
                        AppSelectOption(value: "", title: L10n.text("Как во всех проектах: ", "As in all projects: ") + globalStateLabel),
                        AppSelectOption(value: "on", title: L10n.text("Включён", "Enabled")),
                        AppSelectOption(value: "off", title: L10n.text("Выключен", "Disabled")),
                    ]
                )
            }
            if effectiveEnabled {
                row(L10n.text("Модель Claude", "Claude model"),
                    L10n.text("Для кодера в этом проекте", "For coding worker in this project")) {
                    AppSelect(
                        title: L10n.text("Модель Claude", "Claude model"),
                        selection: Binding<String>(
                            get: { codingWorkerOverride.model ?? "" },
                            set: { codingWorkerOverride.model = $0.isEmpty ? nil : $0 }
                        ),
                        options: [AppSelectOption(value: "", title: L10n.text("Как во всех проектах: ", "As in all projects: ") + modelTitle(workerAgent, global.model))]
                            + modelOptions(workerAgent).map { AppSelectOption(value: $0.id, title: $0.title) }
                    )
                }
                let efforts = effortOptions(workerAgent)
                if !efforts.isEmpty {
                    row(L10n.text("Рассуждение", "Reasoning"),
                        L10n.text("Для кодера в этом проекте", "For coding worker in this project")) {
                        AppSelect(
                            title: L10n.text("Рассуждение", "Reasoning"),
                            selection: Binding<String>(
                                get: { codingWorkerOverride.effort ?? "" },
                                set: { codingWorkerOverride.effort = $0.isEmpty ? nil : $0 }
                            ),
                            options: [AppSelectOption(value: "", title: L10n.text("Как во всех проектах: ", "As in all projects: ") + effortTitle(workerAgent, global.effort))]
                                + efforts.map { AppSelectOption(value: $0.id, title: $0.title) }
                        )
                    }
                }
            }
        }
        .settingsAnchor("model.codingWorker", highlighted: highlightedAnchor, cornerRadius: 10)
    }

    private var overviewPane: some View {
        VStack(alignment: .leading, spacing: .ui(14)) {
            VStack(alignment: .leading, spacing: .ui(6)) {
                row(L10n.text("Автономность", "Autonomy"), L10n.text("Что приложение делает в этом проекте само", "What the app does in this project by itself")) {
                    AppSelect(title: L10n.text("Автономность", "Autonomy"), selection: $autonomyMode,
                              options: ProjectAutonomyMode.allCases.map { AppSelectOption(value: $0, title: Self.title($0)) })
                }
                hint(Self.hint(autonomyMode) + " " + L10n.text("Работает, только если включена автономность координатора.", "Works only while the coordinator's autonomy is on."))
            }
            if autonomyMode >= .branchOnly { autonomyExecution }
            Divider()
            VStack(alignment: .leading, spacing: .ui(6)) {
                Toggle(L10n.text("Модуль обзора", "Overview module"), isOn: $overview.enabled).toggleStyle(.switch).pointingHandCursor()
                hint(L10n.text("Страница «Обзор» показывает карточки, показатели и события из файла проекта и его рутины. Чаты рутин скрыты из боковой панели, пока ты не закрепишь такой чат или не напишешь в нём. Ошибки и запросы одобрения остаются в «Ждёт тебя». Выключение вернёт чаты и ничего не удалит.",
                               "The Overview page shows cards, metrics and events from the project's file, and its routines. Routine chats are hidden from the sidebar until you pin one or write in it. Failures and approval requests stay in Waiting for you. Turning this off brings the chats back and deletes nothing."))
            }
            if overview.enabled {
                Divider()
                overviewPath(L10n.text("Файл данных", "Data file"), $overview.dataFile, default: OverviewModule.defaultDataFile, allowsEmpty: false)
                overviewPath(L10n.text("Скрипт действий", "Action script"), $overview.actionScript, default: OverviewModule.defaultActionScript, allowsEmpty: true)
                hint(L10n.text("Пути внутри проекта. Кнопки карточек запускают этот скрипт внутри внешней границы с ролью фоновых задач, до 30 секунд, или пишут в чат обработчика с ролью чатов проекта. Одно нажатие разрешает одно действие.",
                               "Paths inside the project. Card buttons run this script inside the external boundary with the role for background jobs, for up to 30 seconds, or write to the handler chat, which has the project's chat role. One click authorizes one action."))
                Divider()
                overviewHandler
            }
        }
        .settingsAnchor("overview.module", highlighted: highlightedAnchor, cornerRadius: 10)
    }

    @ViewBuilder private var autonomyExecution: some View {
        ProjectAutonomyBlockers(model: model, executor: model.autonomyBacklogExecutor, edited: editedProject)
        AutonomySettingField(title: L10n.text("Команда проверки", "Check command"), text: $autonomyVerifyCommand, prompt: "make test",
                             explanation: L10n.text("Проверяет готовую ветку. Без команды ветка остаётся непроверенной. Switchboard проверяет себя сам.",
                                                    "Checks a finished branch. Without a command the branch stays unverified. Switchboard checks itself."))
        AutonomySettingField(title: L10n.text("Команда подготовки (необязательно)", "Prepare command (optional)"), text: $autonomyPrepareCommand, prompt: "npm ci",
                             explanation: L10n.text("Ставит зависимости для проверки на неизменённой основной ветке.", "Installs the dependencies of the check on the unchanged base branch."))
        AutonomySettingField(title: L10n.text("Общие файлы", "Shared files"), text: $autonomyHotspots, prompt: "src/routes/**, db/schema.sql",
                             explanation: L10n.text("Такие файлы одновременно меняет только одна задача. Шаблоны через запятую или с новой строки.", "Only one task at a time changes these files. Patterns separated by commas or new lines."),
                             isPatternList: true)
        AutonomySettingField(title: L10n.text("Защищённые файлы", "Protected files"), text: $autonomyProtectedPaths, prompt: "infra/**, *.tf",
                             explanation: L10n.text("Автономный агент не может менять эти файлы. Они дополняют встроенный список; Switchboard использует свой.", "An autonomous agent must not change these files. They add to the built-in list; Switchboard uses its own."),
                             isPatternList: true)
    }

    /// The project with the rights as they are now in this window.
    private var editedProject: Project {
        var edited = project
        edited.chatRoleID = chatRole
        edited.commandSandbox = sandboxEnabled ? nil : false
        edited.keychainItems = keychainItems.isEmpty ? nil : keychainItems
        edited.proxyCredentials = proxyCredentials.isEmpty ? nil : proxyCredentials
        return edited
    }

    static func title(_ mode: ProjectAutonomyMode, language: AppLanguage = L10n.language) -> String {
        switch mode {
        case .off: L10n.text("Выключена", "Off", language: language)
        case .groomingOnly: L10n.text("Только разбор бэклога", "Backlog grooming only", language: language)
        case .branchOnly: L10n.text("Работа в ветках", "Work on branches", language: language)
        case .fullCycle: L10n.text("Полный цикл", "Full cycle", language: language)
        }
    }
    static func hint(_ mode: ProjectAutonomyMode, language: AppLanguage = L10n.language) -> String {
        switch mode {
        case .off: L10n.text("Приложение не читает бэклог проекта и ничего не делает само.", "The app does not read the project's backlog and does nothing by itself.", language: language)
        case .groomingOnly: L10n.text("Модель без инструментов готовит задачи `raw` из бэклога и не меняет файлы. Решения ждут тебя в «Обзоре». Текст задач и до трёх файлов проекта получает только агент, который уже работает в проекте.",
                                      "A model without tools prepares `raw` backlog items and changes no file. Decisions wait for you in Overview. Only an agent the project already uses gets the item text and up to three project files.", language: language)
        case .branchOnly: L10n.text("Разбор бэклога. Подтверждённые тобой задачи `ready` агент выполняет сам в отдельной копии проекта, а готовая ветка ждёт тебя в «Обзоре». Самовосстановление тоже останавливается на ветке.",
                                    "Backlog grooming. An agent does the `ready` items you confirmed by itself in a separate copy of the project, and the finished branch waits for you in Overview. Self-healing also stops at a branch.", language: language)
        case .fullCycle: L10n.text("Разбор бэклога и выполнение подтверждённых тобой задач `ready`. В проекте Switchboard с установленным Watchdog приложение само проверяет, собирает, устанавливает и публикует задачи и исправления. В других проектах оно само сливает ветки, которые прошли команду проверки, и отправляет их в origin, если включён набор GitHub. Остальные ветки ждут тебя в «Обзоре».",
                                   "Backlog grooming and work on the `ready` items you confirmed. In the Switchboard project with the Watchdog installed, the app checks, builds, installs and publishes tasks and fixes by itself. In other projects it merges the branches that passed the check command and pushes them to origin if the GitHub set is on. All other branches wait for you in Overview.", language: language)
        }
    }

    private func overviewPath(_ title: String, _ value: Binding<String?>, default standard: String, allowsEmpty: Bool) -> some View {
        let path = (value.wrappedValue ?? standard).trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = path.isEmpty || OverviewModule.components(path) != nil
        return VStack(alignment: .leading, spacing: .ui(4)) {
            Text(title).font(.ui(.callout)).foregroundStyle(AppPalette.ink)
            TextField(title, text: Binding(get: { value.wrappedValue ?? standard }, set: { value.wrappedValue = $0 }), prompt: Text(verbatim: allowsEmpty ? "" : standard))
                .textFieldStyle(.roundedBorder).font(.ui(.callout).monospaced()).labelsHidden()
            if !valid {
                Text(L10n.text("Путь должен вести внутрь проекта, без «..» и «/» в начале.", "The path must stay inside the project, without .. or a leading /."))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.problemInk)
            } else if path.isEmpty, allowsEmpty {
                hint(L10n.text("Без скрипта: такие действия будут недоступны.", "No script: such actions will be unavailable."))
            }
        }
    }

    @ViewBuilder private var overviewHandler: some View {
        let agent = modelAgents.first { $0.agent.rawValue == overview.handlerAgent }
        let standard = AppSelectOption(value: "", title: L10n.text("По умолчанию", "Default"))
        row(L10n.text("Агент обработчика", "Handler agent"), L10n.text("Для чата, который выполняет действия карточек", "For the chat that carries out card actions")) {
            AppSelect(title: L10n.text("Агент обработчика", "Handler agent"),
                       selection: Binding(get: { overview.handlerAgent ?? "" }, set: { overview.handlerAgent = $0.isEmpty ? nil : $0; overview.handler = nil }),
                       options: [standard] + modelAgents.map { AppSelectOption(value: $0.agent.rawValue, title: model.agentName($0)) })
        }
        if let agent {
            row(L10n.text("Модель", "Model"), L10n.text("Для чата обработчика", "For the handler chat")) {
                AppSelect(title: L10n.text("Модель", "Model"), selection: handlerChoice(\.model),
                           options: [standard] + modelOptions(agent, saved: overview.handler?.model).map { AppSelectOption(value: $0.id, title: $0.title) })
            }
            let efforts = effortOptions(agent, saved: overview.handler)
            if !efforts.isEmpty {
                row(L10n.text("Рассуждение", "Reasoning"), L10n.text("Для чата обработчика", "For the handler chat")) {
                    AppSelect(title: L10n.text("Рассуждение", "Reasoning"), selection: handlerChoice(\.effort),
                               options: [standard] + efforts.map { AppSelectOption(value: $0.id, title: $0.title) })
                }
            }
        }
    }

    private func handlerChoice(_ field: WritableKeyPath<ModelChoice, String?>) -> Binding<String> {
        Binding(get: { overview.handler?[keyPath: field] ?? "" },
                set: { value in
                    var choice = overview.handler ?? ModelChoice()
                    choice[keyPath: field] = value.isEmpty ? nil : value
                    overview.handler = choice.isEmpty ? nil : choice
                })
    }

    private func choice(_ agent: AgentConnectionID, _ field: WritableKeyPath<ModelChoice, String?>) -> Binding<String> {
        let key = agent.agent.rawValue
        return Binding(get: { chatModels[key]?[keyPath: field] ?? "" },
                       set: { value in
                           var choice = chatModels[key] ?? ModelChoice()
                           choice[keyPath: field] = value.isEmpty ? nil : value
                           chatModels[key] = choice.isEmpty ? nil : choice
                       })
    }

    private func modelOptions(_ agent: AgentConnectionID) -> [ModelOption] { modelOptions(agent, saved: chatModels[agent.agent.rawValue]?.model) }

    private func modelOptions(_ agent: AgentConnectionID, saved: String?) -> [ModelOption] {
        var options: [ModelOption]
        if let catalog = model.modelCatalog(agent) { options = catalog.runnable.map { ModelOption(id: $0.id, title: $0.menuTitle) } }
        else { options = model.selectableModels(for: agent).map { ModelOption(id: $0.id, title: $0.displayName) } }
        // A saved model the list no longer offers stays visible verbatim.
        if let saved, !options.contains(where: { $0.id == saved }) { options.append(ModelOption(id: saved, title: saved)) }
        return options
    }

    private func effortOptions(_ agent: AgentConnectionID) -> [ModelOption] { effortOptions(agent, saved: chatModels[agent.agent.rawValue]) }

    private func effortOptions(_ agent: AgentConnectionID, saved choice: ModelChoice?) -> [ModelOption] {
        var options: [ModelOption]
        if let catalog = model.modelCatalog(agent) { options = catalog.efforts.map { ModelOption(id: $0.id, title: $0.title) } }
        else {
            let selected = choice?.model ?? model.resolvedDefaultModel(agent)
            options = (model.agentState(agent).models.first { $0.id == selected }?.efforts ?? []).map { ModelOption(id: $0, title: $0) }
        }
        if let saved = choice?.effort, !options.contains(where: { $0.id == saved }) { options.append(ModelOption(id: saved, title: saved)) }
        return options
    }

    private func modelTitle(_ agent: AgentConnectionID, _ id: String) -> String {
        if let catalog = model.modelCatalog(agent) { return catalog.title(id) }
        if id.isEmpty { return L10n.text("Авто", "Auto") }
        return model.agentState(agent).models.first { $0.id == id }?.displayName ?? id
    }

    private func effortTitle(_ agent: AgentConnectionID, _ id: String) -> String {
        if id.isEmpty { return L10n.text("Авто", "Auto") }
        return model.modelCatalog(agent)?.effortTitle(id) ?? id
    }

    private var sandboxPane: some View {
        VStack(alignment: .leading, spacing: .ui(14)) {
            Toggle(isOn: $sandboxEnabled) {
                VStack(alignment: .leading, spacing: .ui(2)) {
                    Text(L10n.text("Запускать команды агента в песочнице", "Run agent commands in a sandbox")).font(.ui(.body)).foregroundStyle(AppPalette.ink)
                    Text(L10n.text("Команды видят только папку проекта, добавленные папки и отмеченные ниже наборы доступа; остальной Mac закрыт.",
                                   "Commands see only the project folder, added folders, and ticked access sets below; the rest of your Mac stays closed."))
                        .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch).pointingHandCursor()
            .settingsAnchor("sandbox.toggle", highlighted: highlightedAnchor, cornerRadius: 10)

            Toggle(isOn: $developmentEnvFiles) {
                VStack(alignment: .leading, spacing: .ui(2)) {
                    Text(L10n.text("Разрешить «Разработчику» читать dev-файлы .env", "Allow Developer to read development .env files")).font(.ui(.body)).foregroundStyle(AppPalette.ink)
                    Text(L10n.text("Только чтение для .env, .env.local, .env.development* и .env.test* в папке проекта (чтобы приложения запускались). Храни там только dev-ключи; .env.production остаётся закрытым.",
                                   "Read-only access to .env, .env.local, .env.development*, and .env.test* in the project folder so apps can start. Keep only dev keys there; .env.production stays closed."))
                        .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch).pointingHandCursor().disabled(!sandboxEnabled)
            .settingsAnchor("sandbox.env", highlighted: highlightedAnchor, cornerRadius: 10)

            Divider()
            VStack(alignment: .leading, spacing: .ui(8)) {
                Text(L10n.text("Наборы доступа", "Access sets")).font(.ui(.callout).weight(.semibold))
                ForEach(AccessPresetCatalog.all) { preset in
                    Toggle(isOn: Binding(get: { accessPresets.contains(preset.id) },
                                         set: { if $0 { accessPresets.insert(preset.id) } else { accessPresets.remove(preset.id) } })) {
                        VStack(alignment: .leading, spacing: .ui(1)) {
                            HStack(spacing: .ui(6)) {
                                Text(preset.title).font(.ui(.body)).foregroundStyle(AppPalette.ink)
                                if suggestedPresets.contains(preset.id) {
                                    Text(L10n.text("подходит проекту", "fits this project")).font(.ui(.caption)).foregroundStyle(AppPalette.accentDeep)
                                }
                            }
                            Text(preset.summary).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                    .help(((preset.read + preset.write) + [project.grantOrigins?[GrantOrigin.presetKey(preset.id)]?.summary()].compactMap { $0 }).joined(separator: "\n"))
                }
                hint(L10n.text("Готовые наборы инструментов для сборок и CLI. Новый проект автоматически отмечает подходящие.",
                               "Ready-made tool sets for builds and CLIs. New projects pre-select sets matching their files."))
            }
            .disabled(!sandboxEnabled)
            .settingsAnchor("sandbox.presets", highlighted: highlightedAnchor, cornerRadius: 10)

            Divider()
            VStack(alignment: .leading, spacing: .ui(4)) {
                DisclosureGroup(isExpanded: $expertSandboxExpanded) {
                    VStack(alignment: .leading, spacing: .ui(14)) {
                        VStack(alignment: .leading, spacing: .ui(6)) {
                            Text(L10n.text("Команды вне песочницы", "Commands outside the sandbox")).font(.ui(.callout).weight(.semibold))
                            TextEditor(text: $sandboxCommands)
                                .font(.ui(.body).monospaced()).scrollContentBackground(.hidden).focused($sandboxCommandsFocused)
                                .padding(.ui(6)).frame(minHeight: 68, maxHeight: 100)
                                .modifier(AppFieldChrome(focused: sandboxCommandsFocused))
                                .accessibilityLabel(L10n.text("Команды вне песочницы", "Commands outside the sandbox"))
                                .disabled(!sandboxEnabled)
                            hint(L10n.text("По одной команде в строке (начало команды, например zsh scripts/build-app.sh). В Claude эти команды получают полный доступ к Mac без вопроса; Codex всё равно запрашивает подтверждение.",
                                           "One command prefix per line (for example zsh scripts/build-app.sh). In Claude these run with full Mac access without asking; Codex still prompts for approval."))
                        }
                        .settingsAnchor("sandbox.commands", highlighted: highlightedAnchor, cornerRadius: 10)

                        Divider()
                        keychainSection
                            .disabled(!sandboxEnabled)
                            .settingsAnchor("sandbox.keychain", highlighted: highlightedAnchor, cornerRadius: 10)

                        Divider()
                        proxyCredentialsSection
                            .disabled(!sandboxEnabled)
                            .settingsAnchor("sandbox.proxy", highlighted: highlightedAnchor, cornerRadius: 10)

                        Divider()
                        sshTargetsSection
                            .disabled(!sandboxEnabled)
                            .settingsAnchor("sandbox.ssh", highlighted: highlightedAnchor, cornerRadius: 10)

                        Divider()
                        VStack(alignment: .leading, spacing: .ui(6)) {
                            Text(L10n.text("Разрешённые домены сети (необязательно)", "Allowed network domains (optional)")).font(.ui(.callout).weight(.semibold))
                            TextEditor(text: $allowedDomains)
                                .font(.ui(.body).monospaced()).scrollContentBackground(.hidden).focused($allowedDomainsFocused)
                                .padding(.ui(6)).frame(minHeight: 60, maxHeight: 100)
                                .modifier(AppFieldChrome(focused: allowedDomainsFocused))
                                .accessibilityLabel(L10n.text("Разрешённые домены сети (необязательно)", "Allowed network domains (optional)"))
                                .disabled(!sandboxEnabled)
                            hint(L10n.text("По одному домену в строке, например github.com или *.npmjs.org. Пустой список оставляет сеть открытой для «Разработчика». Заполненный список пропускает только указанные домены и API модели (git работает с github.com).",
                                           "One domain per line, such as github.com or *.npmjs.org. Empty keeps network open for Developer. When filled, only listed domains and the model API are allowed (git stays pinned to github.com)."))
                        }
                        .settingsAnchor("sandbox.domains", highlighted: highlightedAnchor, cornerRadius: 10)
                    }
                    .padding(.top, .ui(10))
                } label: {
                    HStack(spacing: .ui(8)) {
                        VStack(alignment: .leading, spacing: .ui(2)) {
                            HStack(spacing: .ui(8)) {
                                Text(L10n.text("Экспертные настройки", "Expert settings"))
                                    .font(.ui(.callout).weight(.semibold))
                                    .foregroundStyle(AppPalette.ink)
                                Text(ProjectSandboxMetrics.expertRulesBadge(expertRuleCount))
                                    .font(.ui(.caption).monospacedDigit())
                                    .foregroundStyle(expertRuleCount > 0 ? AppPalette.accentDeep : AppPalette.muted)
                                    .padding(.horizontal, .ui(7)).padding(.vertical, .ui(1))
                                    .background(expertRuleCount > 0 ? AppPalette.accentWash : AppPalette.subtle, in: Capsule())
                            }
                            if !expertSandboxExpanded {
                                Text(L10n.text("Команды вне песочницы, Связка ключей (Keychain), прокси-секреты, SSH-цели и домены сети",
                                               "Unsandboxed commands, Keychain items, proxy secrets, SSH targets, and network domains"))
                                    .font(.ui(.caption))
                                    .foregroundStyle(AppPalette.muted)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.ui(12))
            .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: .ui(10), style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: .ui(10), style: .continuous).strokeBorder(AppPalette.border, lineWidth: 1))
        }
    }

    private var keychainSection: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            Text(L10n.text("Пароли из Связки ключей (Keychain)", "Keychain items")).font(.ui(.callout).weight(.semibold))
            ForEach(keychainItems, id: \.self) { item in
                HStack(spacing: .ui(8)) {
                    Image(systemName: "key").foregroundStyle(AppPalette.attention).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: .ui(1)) {
                        Text(KeychainItemRule.label(item)).font(.ui(.callout).monospaced()).textSelection(.enabled)
                        if let origin = project.grantOrigins?[GrantOrigin.keychainKey(item)] {
                            Text(origin.summary()).font(.ui(.caption)).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(L10n.text("Убрать", "Remove")) { keychainItems.removeAll { $0 == item } }
                        .buttonStyle(.borderless).pointingHandCursor()
                        .accessibilityLabel(L10n.text("Убрать запись \(KeychainItemRule.label(item))", "Remove item \(KeychainItemRule.label(item))"))
                }
            }
            HStack(spacing: .ui(8)) {
                TextField(L10n.text("Сервис", "Service"), text: $newKeychainService).textFieldStyle(.roundedBorder)
                TextField(L10n.text("Учётная запись (необязательно)", "Account (optional)"), text: $newKeychainAccount).textFieldStyle(.roundedBorder)
                Button(L10n.text("Добавить", "Add")) { addKeychainItem() }
                    .buttonStyle(AppButtonStyle(compact: true))
                    .disabled(newKeychainService.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let keychainIssue { Text(keychainIssue).font(.ui(.caption)).foregroundStyle(AppPalette.problem) }
            hint(L10n.text("Скрипты проекта могут читать только эти записи командой security find-generic-password -s <сервис> [-a <учётная запись>] -w. Остальная Связка ключей остаётся закрытой.",
                           "Project scripts can read only these entries via security find-generic-password -s <service> [-a <account>] -w. The rest of Keychain stays closed."))
        }
    }

    private func addKeychainItem() {
        let candidate = AgentPermissionProfile.KeychainItem(service: newKeychainService, account: newKeychainAccount)
        switch KeychainItemRule.checked(candidate) {
        case .failure(let rejection): keychainIssue = rejection.message(candidate)
        case .success(let item):
            if keychainItems.contains(item) { keychainIssue = nil }
            else if keychainItems.count >= KeychainItemRule.maximumPerProject { keychainIssue = KeychainItemRule.limitMessage(); return }
            else { keychainItems.append(item); keychainIssue = nil }
            newKeychainService = ""; newKeychainAccount = ""
        }
    }

    private var proxyCredentialsSection: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            Text(L10n.text("Секреты через защищённый прокси", "Secrets via protected proxy")).font(.ui(.callout).weight(.semibold))
            ForEach(proxyCredentials, id: \.name) { cred in
                HStack(spacing: .ui(8)) {
                    Image(systemName: "shield.lefthalf.filled").foregroundStyle(AppPalette.accentDeep).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: .ui(1)) {
                        Text("\(cred.name) · \(cred.envVar) → \(cred.upstream)").font(.ui(.callout).monospaced()).textSelection(.enabled)
                        Text(KeychainItemRule.label(.init(service: cred.keychainService, account: cred.keychainAccount))
                             + (project.grantOrigins?[GrantOrigin.proxyKey(cred.name)].map { " · " + $0.summary() } ?? ""))
                            .font(.ui(.caption)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.text("Убрать", "Remove")) { proxyCredentials.removeAll { $0.name == cred.name } }
                        .buttonStyle(.borderless).pointingHandCursor()
                }
            }
            HStack(spacing: .ui(6)) {
                TextField(L10n.text("Имя (deepgram)", "Name (deepgram)"), text: $newProxyName).textFieldStyle(.roundedBorder)
                TextField("https://api.example.com", text: $newProxyUpstream).textFieldStyle(.roundedBorder)
                TextField("ENV_VAR", text: $newProxyEnvVar).textFieldStyle(.roundedBorder)
            }
            HStack(spacing: .ui(6)) {
                TextField(L10n.text("Сервис Keychain", "Keychain service"), text: $newProxyService).textFieldStyle(.roundedBorder)
                TextField(L10n.text("Учётная запись (необяз.)", "Account (optional)"), text: $newProxyAccount).textFieldStyle(.roundedBorder)
                Button(L10n.text("Добавить", "Add")) { addProxyCredential() }
                    .buttonStyle(AppButtonStyle(compact: true))
                    .disabled(newProxyName.trimmingCharacters(in: .whitespaces).isEmpty || newProxyUpstream.trimmingCharacters(in: .whitespaces).isEmpty || newProxyService.trimmingCharacters(in: .whitespaces).isEmpty || newProxyEnvVar.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let proxyIssue { Text(proxyIssue).font(.ui(.caption)).foregroundStyle(AppPalette.problem) }
            hint(L10n.text("Агент получает временную заглушку в переменной окружения вместо настоящего ключа. Реальный секрет из Связки ключей подставляется на лету только при запросе к указанному HTTPS-адресу.",
                           "The agent sees only a temporary placeholder in the environment variable. The real Keychain secret is injected on the fly only for requests to the listed HTTPS host."))
        }
    }

    private func addProxyCredential() {
        let candidate = AgentPermissionProfile.ProxyCredential(
            name: newProxyName, upstream: newProxyUpstream, keychainService: newProxyService,
            keychainAccount: newProxyAccount.trimmingCharacters(in: .whitespaces).isEmpty ? nil : newProxyAccount,
            envVar: newProxyEnvVar
        )
        switch ProxyCredentialRule.checked(candidate) {
        case .failure(let rejection): proxyIssue = rejection.message()
        case .success(let valid):
            if proxyCredentials.contains(where: { $0.name == valid.name }) { proxyIssue = nil }
            else if proxyCredentials.count >= ProxyCredentialRule.maximumPerProject { proxyIssue = KeychainItemRule.limitMessage(); return }
            else { proxyCredentials.append(valid); proxyIssue = nil }
            newProxyName = ""; newProxyUpstream = ""; newProxyService = ""; newProxyAccount = ""; newProxyEnvVar = ""
        }
    }

    private var sshTargetsSection: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            Text(L10n.text("SSH-цели", "SSH targets")).font(.ui(.callout).weight(.semibold))
            ForEach(sshTargets, id: \.self) { target in
                HStack(spacing: .ui(8)) {
                    Image(systemName: RoleAddOn.ssh.symbol).foregroundStyle(AppPalette.accentDeep).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: .ui(2)) {
                        Text(SSHTargetRule.label(target)).font(.ui(.callout).monospaced()).textSelection(.enabled)
                        Text(L10n.text("Ключ: ", "Key: ") + target.keyName
                             + (project.grantOrigins?[GrantOrigin.sshTargetKey(target)].map { " · " + $0.summary() } ?? ""))
                            .font(.ui(.caption)).foregroundStyle(.secondary)
                        if let status = sshStatuses[target] {
                            HStack(spacing: .ui(5)) {
                                sshBadge(status.keyIssue, ready: L10n.text("Ключ найден", "Key found"))
                                sshBadge(status.hostIssue, ready: L10n.text("Хост известен", "Host known"))
                            }
                        }
                    }
                    Spacer()
                    Button(L10n.text("Убрать", "Remove")) { sshTargets.removeAll { $0 == target } }
                        .buttonStyle(.borderless).pointingHandCursor()
                        .accessibilityLabel(L10n.text("Убрать цель \(SSHTargetRule.label(target))", "Remove target \(SSHTargetRule.label(target))"))
                }
            }
            HStack(spacing: .ui(6)) {
                TextField(L10n.text("Пользователь", "User"), text: $newSSHUser).textFieldStyle(.roundedBorder)
                TextField(L10n.text("Хост", "Host"), text: $newSSHHost).textFieldStyle(.roundedBorder)
                TextField(L10n.text("Порт (22)", "Port (22)"), text: $newSSHPort).textFieldStyle(.roundedBorder).frame(width: .ui(76))
            }
            HStack(spacing: .ui(6)) {
                TextField(L10n.text("Файл ключа в ~/.ssh (id_ed25519)", "Key file in ~/.ssh (id_ed25519)"), text: $newSSHKey).textFieldStyle(.roundedBorder)
                Button(L10n.text("Добавить", "Add")) { addSSHTarget() }
                    .buttonStyle(AppButtonStyle(compact: true))
                    .disabled([newSSHUser, newSSHHost, newSSHKey].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty })
            }
            if let sshIssue { Text(sshIssue).font(.ui(.caption)).foregroundStyle(AppPalette.problem) }
            hint(L10n.text("Агент выполняет команды на этих серверах, только если ты включишь «SSH-доступ» в меню роли чата. Сам ключ агенту не виден. Проверка команд и список разрешённых доменов на SSH не действуют.",
                           "The agent runs commands on these servers only in a chat where you turn on SSH access in the role menu. It cannot see the key. Command checks and the allowed domains list do not apply to SSH."))
        }
        .task(id: sshTargets) { await refreshSSHStatuses() }
        // The user confirms a host key in Terminal and comes back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await refreshSSHStatuses() } }
    }

    private func sshBadge(_ issue: SSHTargetSkipReason?, ready: String) -> some View {
        let title = switch issue {
        case nil: ready
        case .keyMissing: L10n.text("Ключ не найден", "Key missing")
        case .keyNotRegular: L10n.text("Не закрытый ключ", "Not a private key")
        case .keyOutsideSSH: L10n.text("Ключ вне ~/.ssh", "Key outside ~/.ssh")
        case .keyEncrypted: L10n.text("Ключ с паролем", "Key has a passphrase")
        case .knownHostsFileMissing: L10n.text("Нет файла known_hosts", "No known_hosts file")
        case .knownHostsHostMissing: L10n.text("Хоста нет в known_hosts", "Host not in known_hosts")
        }
        return OverviewTag(title: title, tone: issue == nil ? .neutral : .attention)
            .help(issue?.message() ?? "")
            .accessibilityHint(issue?.message() ?? "")
    }

    /// Reads key headers and `known_hosts`, so not in the view's body.
    private func refreshSSHStatuses() async {
        let targets = sshTargets
        let statuses = await Task.detached { Dictionary(uniqueKeysWithValues: targets.map { ($0, SSHTargetHostStatus($0)) }) }.value
        if targets == sshTargets { sshStatuses = statuses }
    }

    private func addSSHTarget() {
        let port = newSSHPort.trimmingCharacters(in: .whitespaces)
        // Port 0 is refused by the rule, as any other text that is not a port.
        let candidate = AgentPermissionProfile.SSHTarget(host: newSSHHost, user: newSSHUser, keyName: newSSHKey, port: port.isEmpty ? nil : Int(port) ?? 0)
        switch SSHTargetRule.adding(candidate, to: sshTargets) {
        case .failure(let rejection): sshIssue = rejection.message()
        case .success(let targets):
            sshTargets = targets; sshIssue = nil
            newSSHUser = ""; newSSHHost = ""; newSSHPort = ""; newSSHKey = ""
        }
    }

    private var browserPane: some View {
        VStack(alignment: .leading, spacing: .ui(14)) {
            VStack(alignment: .leading, spacing: .ui(6)) {
                Text(L10n.text("Сайты для импорта cookie", "Cookie import sites")).font(.ui(.callout).weight(.semibold))
                TextEditor(text: $cookieSites)
                    .font(.ui(.body)).scrollContentBackground(.hidden).focused($cookieSitesFocused)
                    .padding(.ui(6)).frame(minHeight: 90, maxHeight: 120)
                    .modifier(AppFieldChrome(focused: cookieSitesFocused))
                    .accessibilityLabel(L10n.text("Сайты для импорта cookie", "Cookie import sites"))
                hint(L10n.text("По одному домену в строке, например linkedin.com. Этот список использует роль «Оператор рутин» для импорта входа из Chrome.",
                               "One domain per line, such as linkedin.com. Only the Routine operator role uses this list to import a Chrome sign-in."))
            }
            .settingsAnchor("browser.cookies", highlighted: highlightedAnchor, cornerRadius: 10)
            Divider()
            VStack(alignment: .leading, spacing: .ui(6)) {
                Text(L10n.text("Сохранённые профили браузера", "Saved browser profiles")).font(.ui(.callout).weight(.semibold))
                if let browserProfilesIssue {
                    Text(browserProfilesIssue).font(.ui(.caption)).foregroundStyle(AppPalette.problem).textSelection(.enabled)
                } else if browserProfiles.isEmpty {
                    hint(L10n.text("В этом проекте пока нет сохранённых профилей.", "This project has no saved profiles yet."))
                }
                ForEach(browserProfiles) { saved in
                    HStack(spacing: .ui(10)) {
                        Image(systemName: "globe").foregroundStyle(AppPalette.browser).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(saved.profile.name ?? String(saved.profile.id.uuidString.prefix(8))).font(.ui(.callout))
                            Text(saved.agent + " · " + profileStatus(saved.profile)).font(.ui(.caption)).foregroundStyle(AppPalette.muted)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, .ui(10)).padding(.vertical, .ui(7))
                    .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement(children: .combine)
                }
                hint(L10n.text("Профиль выбирается в меню «Браузер» чата.", "Profiles are chosen from the chat’s browser menu."))
            }
            .settingsAnchor("browser.profiles", highlighted: highlightedAnchor, cornerRadius: 10)
        }
    }

    private var advancedPane: some View {
        VStack(alignment: .leading, spacing: .ui(10)) {
            Text(L10n.text("MCP-серверы проекта", "Project MCP servers")).font(.ui(.callout).weight(.semibold))
            if projectServers.isEmpty {
                hint(L10n.text("В файле .mcp.json проекта нет серверов.", "The project’s .mcp.json file has no servers."))
            }
            ForEach(projectServers, id: \.name) { server in
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(server.name, isOn: approval(server)).toggleStyle(.checkbox).pointingHandCursor()
                    Text(server.summary).font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(2).truncationMode(.middle)
                        .help(server.summary)
                    if let saved = mcpServers[server.name], saved != server.fingerprint {
                        Text(L10n.text("Запись в .mcp.json изменилась после одобрения. Сервер выключен, пока ты не одобришь его снова.",
                                       "The .mcp.json entry changed after approval. The server stays off until you approve it again."))
                            .font(.ui(.caption)).foregroundStyle(AppPalette.attention)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, .ui(10)).padding(.vertical, .ui(8))
                .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
            }
            hint(L10n.text("Одобренные серверы запускаются в чатах Claude этого проекта от твоего имени, их инструменты работают без подтверждений. Одобряй только серверы, которым доверяешь.",
                           "Approved servers start in this project’s Claude chats as your user, and their tools run without prompts. Approve only servers you trust."))

            Divider().padding(.vertical, .ui(4))

            VStack(alignment: .leading, spacing: .ui(8)) {
                Text(L10n.text("Семантическая память (funes)", "Semantic memory (funes)")).font(.ui(.callout).weight(.semibold))
                Picker(L10n.text("Скоуп памяти", "Memory scope"), selection: $memoryScopeKind) {
                    ForEach(MemoryScopeChoice.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.menu)
                if memoryScopeKind == .shared {
                    TextField(L10n.text("Имя общего скоупа (например, acedia или client-acme)",
                                        "Shared scope name (e.g. acedia or client-acme)"), text: $memorySharedSlug)
                        .textFieldStyle(.roundedBorder)
                        .font(.ui(.callout))
                    if !memorySharedSlug.isEmpty && SemanticMemoryScope.normalizedSharedSlug(memorySharedSlug) == nil {
                        Text(L10n.text("Допустимы строчные латинские буквы, цифры, - и _ (1–48 символов).",
                                       "Use lowercase ASCII letters, digits, - or _ (1–48 characters)."))
                            .font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk)
                    }
                }
                hint(L10n.text(
                    "Определяет физически отдельную папку индекса funes для этого проекта. Изолированный режим гарантирует, что клиентские проекты никогда не смешаются с личными. Перенос не удаляет уже проиндексированные чаты из старой группы.",
                    "Selects the physically isolated funes index directory for this project. Isolated mode guarantees client repositories never mix with personal or other client memories. Moving the project does not remove chats already indexed in its old group."
                ))
            }
            .settingsAnchor("mcp.memory", highlighted: highlightedAnchor, cornerRadius: 10)
        }
        .settingsAnchor("mcp.servers", highlighted: highlightedAnchor, cornerRadius: 10)
    }

    // MARK: Pieces

    private func hint(_ text: String) -> some View {
        Text(text).font(.ui(.caption)).foregroundStyle(AppPalette.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func row<Control: View>(_ title: String, _ subtitle: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: .ui(12)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.ui(.callout)).foregroundStyle(AppPalette.ink)
                Text(subtitle).font(.ui(.caption)).foregroundStyle(AppPalette.muted)
            }
            Spacer()
            control()
        }
    }

    private var foldersSummary: String {
        let writable = extraRoots.filter(\.writable).count
        if extraRoots.isEmpty { return L10n.text("Только папка проекта", "Project folder only") }
        return L10n.text("Папок: \(extraRoots.count) · с записью: \(writable)", "\(extraRoots.count) folders · \(writable) writable")
    }

    /// One line per preset for the cards; the full summary stays in the tooltip and under the grid.
    static func shortSummary(_ role: AgentRole) -> String {
        switch role.id {
        case AgentRoleID.reader: L10n.text("Читает и ищет; пишет только в research/", "Reads and searches; writes only to research/")
        case AgentRoleID.editor: L10n.text("Правит файлы проекта; без сети", "Edits project files; no network")
        case AgentRoleID.developer: L10n.text("Команды, сборка, сеть; опасное спрашивает", "Commands, builds, network; risky ones ask")
        case AgentRoleID.routineOperator: L10n.text("Для заданий по расписанию; не ждёт тебя", "For scheduled jobs; never waits for you")
        case AgentRoleID.fullOperator: L10n.text("Полный доступ и твой Chrome; только этот чат", "Full access, your Chrome; this chat only")
        default: role.summary
        }
    }

    private func approval(_ server: ProjectMCPServers.Server) -> Binding<Bool> {
        Binding(get: { mcpServers[server.name] == server.fingerprint },
                set: { mcpServers[server.name] = $0 ? server.fingerprint : nil })
    }

    private func chooseFolder() {
        guard let path = FolderRootsEditor.chooseFolder(), !extraRoots.contains(where: { $0.path == path }), path != project.path else { return }
        extraRoots.append(.init(path: path, writable: false))
    }

    private func save() {
        model.updateProjectRoles(project.id, chatRole: chatRole, jobRole: jobRole, extraRoots: extraRoots,
                                 cookieSites: cookieSites.split(whereSeparator: \.isNewline).map(String.init), mcpServers: mcpServers,
                                 chatAddOns: chatAddOns,
                                 sandbox: (sandboxEnabled, Array(accessPresets), sandboxCommands.split(whereSeparator: \.isNewline).map(String.init)),
                                 keychainItems: keychainItems, developmentEnvFiles: developmentEnvFiles,
                                 allowedDomains: allowedDomains.split(whereSeparator: \.isNewline).map(String.init),
                                 proxyCredentials: proxyCredentials, sshTargets: sshTargets)
        model.updateProjectChatModels(project.id, chatModels)
        model.updateProjectCodingWorker(project.id, codingWorkerOverride.isEmpty ? nil : codingWorkerOverride)
        model.updateProjectOverview(project.id, overview)
        model.updateProjectAutonomyExecution(project.id, verifyCommand: autonomyVerifyCommand, prepareCommand: autonomyPrepareCommand,
                                             hotspots: AutonomySettingField.patterns(autonomyHotspots), protectedPaths: AutonomySettingField.patterns(autonomyProtectedPaths))
        model.updateProjectAutonomyMode(project.id, autonomyMode)
        let resolvedScope: SemanticMemoryScope = {
            switch memoryScopeKind {
            case .isolated: return .isolated
            case .personal: return .personal
            case .off: return .off
            case .shared:
                if let slug = SemanticMemoryScope.normalizedSharedSlug(memorySharedSlug) {
                    return .shared(slug)
                }
                return .isolated
            }
        }()
        model.updateProjectMemoryScope(project.id, scope: resolvedScope)
        // A new role, sandbox choice or pattern may let waiting items start.
        model.autonomyBacklogExecutor.reconcile()
        dismiss()
    }

    // MARK: Browser profiles (read-only)

    struct SavedProfile: Identifiable {
        let profile: BrowserProfile
        let agent: String
        var id: UUID { profile.id }
    }

    private func loadBrowserProfiles() async {
        let projectPath = project.path
        let agents = model.agentIDs.map { (id: $0, name: model.agentName($0)) }
        let outcome: Result<[SavedProfile], Error> = await Task.detached(priority: .userInitiated) {
            let store = BrowserProfileStore()
            return Result {
                try agents.flatMap { agent in
                    try store.profiles(project: projectPath, connection: agent.id).map {
                        SavedProfile(profile: $0, agent: agent.name)
                    }
                }
            }
        }.value
        guard !Task.isCancelled else { return }
        switch outcome {
        case .success(let loaded):
            browserProfiles = loaded
            browserProfilesIssue = nil
        case .failure(let error):
            browserProfiles = []
            browserProfilesIssue = error.localizedDescription
        }
    }

    private func profileStatus(_ profile: BrowserProfile) -> String {
        if let owner = profile.owner, let title = model.browserProfileOwnerName(owner) { return L10n.text("Чат: ", "Chat: ") + title }
        switch profile.state {
        case .available: return L10n.text("Доступен", "Available")
        case .active: return L10n.text("Управление у чата", "Controlled by a chat")
        case .human: return L10n.text("Ручное управление", "Manual control")
        case .pending: return L10n.text("Ожидает подключения", "Awaiting activation")
        case .configuring: return L10n.text("Подключение не подтверждено", "Activation not confirmed")
        }
    }
}

/// Left-column entry: selection fill on the active section, row hover via `SidebarHover` (no hover animation).
private struct SectionRow: View {
    let pane: ProjectSettingsView.Pane
    let selected: Bool
    let hover: SidebarHover
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text(pane.title)
                    .foregroundStyle(selected ? AppPalette.ink : AppPalette.inkSoft)
                    .lineLimit(1)
            } icon: {
                Image(systemName: pane.icon)
                    .foregroundStyle(selected ? AppPalette.accentDeep : AppPalette.muted)
                    .frame(width: .ui(18))
            }
            .font(.ui(.callout).weight(selected ? .semibold : .regular))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, .ui(10)).padding(.vertical, .ui(7))
            .background(SidebarRowBackground(hover: hover, rowID: pane.id, base: selected ? AppPalette.selection : .clear))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain).pointingHandCursor()
        .onHover { hover.set(pane.id, inside: $0) }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One role: title and one line of what it may do. Selected: moss wash with a 1.5 pt moss inner stroke.
private struct RoleCard: View {
    let title: String
    let summary: String
    let detail: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(title).font(.ui(.callout).weight(.semibold)).foregroundStyle(selected ? AppPalette.accentDeep : AppPalette.ink)
                Text(summary).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: .ui(58), alignment: .topLeading)
            .padding(.ui(10))
            .background(selected ? AppPalette.accentWash : hovering ? AppPalette.rowHover : AppPalette.subtle,
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AppPalette.accent, lineWidth: 1.5).opacity(selected ? 1 : 0))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain).pointingHandCursor()
        .onHover { hovering = $0 }
        .help(detail)
        .accessibilityLabel(title)
        .accessibilityValue(summary)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
