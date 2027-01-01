import Foundation
import os
import AgentContract
import AppCore
import CodexAdapter
import ClaudeAdapter
import ACPAdapter

/// Composition root only; orchestration and UI depend on the common contract.
/// A new agent is one more `AgentProfile` in `profiles` and a case in `registrations`; the app iterates them.
enum AgentIntegrationFactory {
    /// Cross-review providers. A new one is its own `PlanReviewProvider` in its adapter plus one line here.
    static let planReview = PlanReviewDirectory(providers: [
        CodexPlanReview.provider, ClaudePlanReview.provider, AntigravityPlanReview.provider
    ])

    static func quotaProvider(_ engine: JobEngine) -> ScheduledLimitPolicy.Provider? {
        switch engine { case .codex: .codex; case .claude: .claude; case .antigravity: .antigravity; default: nil }
    }

    static func progressSummaryModels(for connection: AgentConnectionID) -> [String] {
        connection == antigravityProfile.connection ? AntigravityProfile.progressSummaryModels : []
    }

    /// Light models that check a finished turn (`TurnTriage`), preferred first. `haiku` is Claude Code's alias of its current Haiku.
    static func turnTriageModels(for connection: AgentConnectionID) -> [String] {
        switch connection {
        case claudeProfile.connection: ["haiku"]
        case codexProfile.connection: ["gpt-6-luna", "gpt-5.6-luna"]
        default: []
        }
    }

    /// Models that diagnose an incident (`AutonomyIncidentTriage`), preferred first. At most 24 requests a day, so the everyday models.
    static func incidentTriageModels(for connection: AgentConnectionID) -> [String] {
        switch connection {
        case antigravityProfile.connection: [AntigravityProfile.defaultModel] + AntigravityProfile.progressSummaryModels
        case codexProfile.connection: [CodexModelDefaults.model] + turnTriageModels(for: connection)
        case claudeProfile.connection: ["claude-sonnet-5-6", "claude-sonnet-5-5"]
        default: []
        }
    }

    static func progressSummaryEffort(for connection: AgentConnectionID) -> String? {
        connection == antigravityProfile.connection ? AntigravityProfile.progressSummaryEffort : nil
    }

    /// Session-scoped directory where an agent saves generated images, or nil for providers without one.
    static func generatedImagesRoot(for session: AgentSessionReference) -> URL? {
        switch session.connection {
        case codexProfile.connection:
            guard UUID(uuidString: session.nativeID) != nil else { return nil }
            return Locations.codexHome.appendingPathComponent("generated_images")
                .appendingPathComponent(session.nativeID).standardizedFileURL
        case antigravityProfile.connection:
            return AntigravityProfile.sessionDirectory(home: AntigravityProfile.home, sessionID: session.nativeID)?.standardizedFileURL
        default:
            return nil
        }
    }

    static let claudeVersion = ClaudeIntegration.version
    /// The user's own skill folders, loaded read-only in chats (user decision 2026-11-04).
    static func codex() -> any AgentIntegration { CodexIntegration(userSkills: SkillCatalog.codexRoots[0]) }
    /// Eligible Claude chats run under the same external boundary as Codex (PERMISSIONS.md, channel 1).
    /// `defaults write local.daniil.switchboard ClaudeExternalBoundaryOff -bool YES` keeps Claude on the CLI sandbox (rollback switch).
    static func claude() -> any AgentIntegration {
        ClaudeIntegration(userSkills: SkillCatalog.claudeRoots[0],
                          boundary: UserDefaults.standard.bool(forKey: claudeBoundaryOffKey) ? nil : .live)
    }
    static let claudeBoundaryOffKey = "ClaudeExternalBoundaryOff"
    /// Voice dictation runs on the Claude profile's sign-in (PERMISSIONS.md, section 4). One connection without audio;
    /// returns the service's answer as text for the user.
    static func checkDictationConnection() async -> String {
        await ClaudeDictation.checkConnection(home: Locations.claudeHome, language: dictationLanguage, version: AppVersion.current.version).description()
    }
    static let dictationLanguages = ClaudeDictation.languages
    /// The user's choice in Settings; Russian until one is made (user decision 2026-12-01).
    static var dictationLanguage: String { UserDefaults.standard.string(forKey: DictationController.languageKey) ?? "ru" }
    static func dictationSession(project: String?, branch: String?) async -> Result<any DictationSession, DictationFailure> {
        await ClaudeDictation.session(home: Locations.claudeHome, language: dictationLanguage, project: project, branch: branch, version: AppVersion.current.version)
    }
    /// One provider's chats for the settings proposal review (`SettingsProposalBoundary`): the adapter's own planner input
    /// and the checks it makes before planning (Claude/Antigravity rollback switches). Nil for a provider without the external boundary.
    static func proposalBoundaryKind(_ profile: AgentProfile, home: URL, executable: URL?, resources: URL?,
                                     permissions: @escaping (Project) -> AgentPermissionProfile) -> SettingsProposalBoundary.Kind? {
        let executable = executable ?? URL(fileURLWithPath: "/usr/bin/true")
        if profile.engine == .codex {
            return .init(provider: profile.name) { project in
                CodexIntegration.boundaryInput(project: project.path, permissions: permissions(project), home: home, executable: executable,
                                               resources: resources, workflowDirectories: [], inbox: nil)
            }
        }
        if profile.engine == antigravityProfile.engine {
            guard !UserDefaults.standard.bool(forKey: antigravityBoundaryOffKey) else { return nil }
            return .init(provider: profile.name) { project in
                ACPIntegration.boundaryInput(project: project.path, permissions: permissions(project), home: home, executable: executable,
                                             resources: resources, inbox: nil)
            }
        }
        guard profile.engine == .claude, !UserDefaults.standard.bool(forKey: claudeBoundaryOffKey) else { return nil }
        return .init(provider: profile.name) { project in
            let permissions = permissions(project)
            var input = ExternalSandboxPlanner.Input(project: project.path, profile: permissions, providerHome: home,
                                                     providerExecutable: executable, resources: resources)
            input.settingsFile = true
            input.modelDomains = ClaudeIntegration.modelDomains
            return input
        }
    }
    /// Eligible Antigravity chats run under the same external boundary (`nono`) as Codex and Claude (PERMISSIONS.md, channel 1).
    /// `defaults write local.daniil.switchboard AntigravityExternalBoundaryOff -bool YES` keeps Antigravity on the primary process with prompts.
    static let antigravityBoundaryOffKey = "AntigravityExternalBoundaryOff"
    static func antigravity() -> any AgentIntegration {
        if UserDefaults.standard.bool(forKey: antigravityBoundaryOffKey) {
            return ACPIntegration(profile: AntigravityProfile.profile, boundaryHelper: nil)
        }
        return ACPIntegration(profile: AntigravityProfile.profile)
    }

    /// The presentation table: every agent this build supports, in the order the app lists them.
    static let profiles: [AgentProfile] = [codexProfile, claudeProfile, antigravityProfile]

    static let codexProfile = AgentProfile(
        connection: .originalCodex, engine: .codex, name: "Codex", productName: "Codex",
        traits: [.connectsAtLaunch, .sharedEngine, .remoteChatSettings, .chatDirectory],
        accountLine: { $0.connecting ? L10n.text("Подключение…", "Connecting…") : ($0.versionIssue ?? $0.accountLabel) },
        accountLabel: { account in
            account.authenticated ? L10n.text("ChatGPT · \(account.plan ?? "подключён")", "ChatGPT · \(account.plan ?? "connected")")
                : L10n.text("Вход не выполнен", "Not signed in")
        },
        signInPrompt: { L10n.text("Войди через ChatGPT, чтобы начать чат.", "Sign in with ChatGPT to start a chat.") },
        noLimitsNotice: nil, browserImportTool: "browser_import_session", remoteAgent: RemoteModelOption.codexAgent,
        restartRequester: (key: RestartContinuation.codexThreadKey, environment: "CODEX_THREAD_ID"), routineCapabilities: nil,
        accountCopy: AgentAccountCopy(section: { L10n.text("Аккаунт Codex", "Codex account") },
                                      signIn: { L10n.text("Войти через ChatGPT", "Sign in with ChatGPT") },
                                      signOut: { L10n.text("Выйти из аккаунта этого приложения", "Sign out of this app") }, note: nil,
                                      limitsScope: {
            L10n.text("Лимиты Codex общие для аккаунта во всех приложениях. Контекст отдельного чата показан рядом с полем сообщения.",
                      "Codex limits are shared across all apps on your account. Each chat’s context usage is shown next to the message field.")
        }, limitsSignIn: {
            L10n.text("Войди в ChatGPT в настройках приложения, чтобы увидеть лимиты.", "Sign in with ChatGPT in the app’s settings to see your limits.")
        }, handoffSignIn: nil), modelCatalog: nil, brandMark: .openAI,
        featuredComposerModels: ["gpt-6.2-sol", "gpt-6.2-astra"],
        composerModelTitles: ["gpt-6.2-astra": "GPT-6.2 Astra"],
        hiddenComposerEfforts: ["ultra", "max"],
        subagentsByDefault: { AgentModelContext.delegatesByDefault(model: $0, provider: .codex) })

    static let claudeProfile = AgentProfile(
        connection: .appClaude, engine: .claude, name: "Claude", productName: "Claude Code",
        traits: [.catalogModels, .remoteChatSettings, .chatDirectory, .chatSearchHost, .adapterHistory, .sessionOffload],
        accountLine: { $0.authenticated ? L10n.text("Claude · подключён", "Claude · connected") : L10n.text("Claude · вход не выполнен", "Claude · not signed in") },
        accountLabel: { $0.authenticated ? L10n.text("Вход выполнен", "Signed in") : L10n.text("Вход не выполнен", "Not signed in") },
        signInPrompt: { L10n.text("Войди по подписке Claude в отдельный профиль приложения.", "Sign in with your Claude subscription in the app’s separate profile.") },
        noLimitsNotice: {
            L10n.text("Claude Code не сообщает лимиты для этого аккаунта. Они доступны только для подписки Claude.",
                      "Claude Code reports no limits for this account. They are available only with a Claude subscription.")
        },
        browserImportTool: ScheduledBrowserImport.claudeImportTool, remoteAgent: RemoteModelOption.claudeAgent,
        restartRequester: (key: RestartContinuation.claudeSessionKey, environment: "CLAUDE_CODE_SESSION_ID"),
        // Routines of Claude jobs are checked against the print runner's capabilities.
        routineCapabilities: [.scheduledExecution, .interruption],
        accountCopy: AgentAccountCopy(section: { L10n.text("Подписка Claude", "Claude subscription") },
                                      signIn: { L10n.text("Войти по подписке Claude", "Sign in with Claude subscription") },
                                      signOut: { L10n.text("Выйти из Claude в этом приложении", "Sign out of Claude in this app") },
                                      note: {
            L10n.text("Официальный Claude Code \(ClaudeRuntime.pinnedVersion). Вход открывается в Terminal в отдельном профиле Switchboard, затем нажми «Проверить вход»; твой профиль Claude Code не меняется.",
                      "Official Claude Code \(ClaudeRuntime.pinnedVersion). Sign-in opens in Terminal in a separate Switchboard profile, then click Check sign-in; your own Claude Code profile is unchanged.")
        }, limitsScope: {
            L10n.text("Лимиты подписки Claude общие для аккаунта: Claude Code, claude.ai и другие приложения. Контекст отдельного чата показан рядом с полем сообщения.",
                      "Claude subscription limits are shared across your account: Claude Code, claude.ai and other apps. Each chat’s context usage is shown next to the message field.")
        }, limitsSignIn: {
            L10n.text("Войди в Claude в настройках приложения, чтобы увидеть лимиты.", "Sign in to Claude in the app’s settings to see your limits.")
        }, handoffSignIn: {
            L10n.text("Сначала войди по подписке Claude в настройках.", "First sign in with your Claude subscription in settings.")
        }), modelCatalog: { claudeCatalog }, brandMark: .anthropic,
        subagentsByDefault: { AgentModelContext.delegatesByDefault(model: $0, provider: .claude) })

    /// Google Antigravity CLI over ACP: a primary `antigravity acp` process handles auth, models, limits, Operator and
    /// fallback chats; eligible restricted chats (Developer) run in per-chat `nono` external boundary workers. Uses an
    /// isolated Switchboard profile (`Switchboard/antigravity/.gemini` + file token storage) so Keychain and `~/.gemini`
    /// stay untouched. Listed in pickers only when the app's own install exists (Settings → Accounts → Install Antigravity).
    static let antigravityProfile = AgentProfile(
        connection: AntigravityProfile.connection, engine: .antigravity, name: "Antigravity", productName: "Antigravity",
        traits: [.sharedEngine, .sessionModels, .remoteChatSettings, .chatDirectory, .adapterHistory],
        accountLine: { state in
            if !state.installed { return L10n.text("Antigravity · не установлен", "Antigravity · not installed") }
            if state.connecting { return L10n.text("Antigravity · подключение…", "Antigravity · connecting…") }
            return state.authenticated ? L10n.text("Antigravity · подключён", "Antigravity · connected")
                : L10n.text("Antigravity · вход не выполнен", "Antigravity · not signed in")
        },
        accountLabel: { $0.authenticated ? L10n.text("Google · вход выполнен", "Google · signed in") : L10n.text("Вход не выполнен", "Not signed in") },
        signInPrompt: { L10n.text("Войди в Antigravity через аккаунт Google в настройках.", "Sign in to Antigravity with your Google account in settings.") },
        noLimitsNotice: nil,
        browserImportTool: "browser_import_session", remoteAgent: RemoteModelOption.antigravityAgent,
        restartRequester: (key: RestartContinuation.antigravityConversationKey, environment: "ANTIGRAVITY_CONVERSATION_ID"), routineCapabilities: nil,
        accountCopy: AgentAccountCopy(section: { L10n.text("Google Antigravity", "Google Antigravity") },
                                      signIn: { L10n.text("Войти через Google", "Sign in with Google") },
                                      signOut: { L10n.text("Выйти из Antigravity в этом приложении", "Sign out of Antigravity in this app") },
                                      note: {
            L10n.text("Модели Gemini (и модели подписки) по подписке Google AI Pro или Ultra. Вход выполняет сам Antigravity в отдельном профиле Switchboard (твой ~/.gemini и Связка ключей не меняются). Чаты с ролью «Разработчик» работают под внешней границей Switchboard (nono) без лишних подтверждений; «Оператор» работает без границы.",
                      "Gemini (and subscription) models on a Google AI Pro or Ultra subscription. Antigravity runs sign-in itself in a separate Switchboard profile (your ~/.gemini and Keychain stay unchanged). Developer chats run inside Switchboard's external boundary (nono) without routine prompts; Operator runs without the boundary.")
        }, limitsScope: {
            L10n.text("Лимиты подписки Google AI. У каждой группы моделей (Gemini; Claude и GPT) своё окно 5 часов и своя неделя.",
                      "Google AI subscription limits. Each model group (Gemini; Claude and GPT) has its own 5-hour and weekly window.")
        }, limitsSignIn: {
            L10n.text("Войди в Antigravity в настройках приложения.", "Sign in to Antigravity in the app’s settings.")
        }, handoffSignIn: {
            L10n.text("Сначала войди в Antigravity в настройках.", "First sign in to Antigravity in settings.")
        }), modelCatalog: nil,
        installation: AgentInstallation(
            isInstalled: { (try? AntigravityProfile.profile.executable(home: AntigravityProfile.home)) != nil },
            missing: { L10n.text("Antigravity не установлен", "Antigravity not installed") },
            hint: {
                let version = AntigravityProfile.verifiedVersions[0]
                guard AntigravityProfile.pinnedArchive != nil else {
                    return L10n.text("Для этого Mac нет проверенной сборки Antigravity (нужен Apple silicon).",
                                     "There is no verified Antigravity build for this Mac (Apple silicon is required).")
                }
                return L10n.text("«Установить Antigravity» скачивает официальный CLI Google версии \(version) в папку Switchboard и сверяет контрольную сумму. Другой agy на этом Mac не используется.",
                                 "Install Antigravity downloads Google's official CLI \(version) into Switchboard's own folder and checks its checksum. Another agy on this Mac is never used.")
            },
            catalog: AntigravityProfile.pinnedArchive.map { archive in
                AgentCatalogLink(
                    id: AntigravityProfile.catalogID, name: "Antigravity",
                    version: AntigravityProfile.verifiedVersions[0], binary: archive,
                    checkEnvironment: AntigravityProfile.installCheckEnvironment)
            }),
        systemImage: "sparkle",
        sessionDefault: (model: AntigravityProfile.defaultModel, effort: AntigravityProfile.defaultEffort),
        hiddenModels: [
            "gemini-4-carbon",
            "gemini-helium",
            "gemini-4-hydrogen",
            "gemini-pro-orchestrator",
            "gemini-pro-orchestrator-neon",
        ],
        subagentsByDefault: { AgentModelContext.delegatesByDefault(model: $0, provider: .antigravity) })

    /// The Claude adapter's model, effort and advisor catalog in the app's neutral form.
    /// Built once per language: its titles are localized, everything else is fixed in the build.
    static var claudeCatalog: AgentModelCatalog {
        let language = L10n.language
        if let known = claudeCatalogs.withLock({ $0[language] }) { return known }
        let catalog = makeClaudeCatalog()
        // A switch of the language during the build would store titles of the other one.
        if L10n.language == language { claudeCatalogs.withLock { $0[language] = catalog } }
        return catalog
    }
    private static let claudeCatalogs = OSAllocatedUnfairLock<[AppLanguage: AgentModelCatalog]>(initialState: [:])
    private static func makeClaudeCatalog() -> AgentModelCatalog {
        AgentModelCatalog(
            entries: ClaudeModel.catalog.map { .init(id: $0.id, name: $0.name, menuTitle: $0.menuTitle, isCurrent: $0.isCurrent, requirementNote: $0.requirementNote()) },
            defaultModel: ClaudeModel.defaultID,
            efforts: ClaudeEffort.allCases.map { .init(id: $0.rawValue, title: $0.title) },
            defaultEffort: .init(id: ClaudeEffort.defaultLevel.rawValue, title: ClaudeEffort.defaultLevel.title),
            advisors: ClaudeAdvisor.options.map { .init(id: $0.id, title: $0.name) },
            resolveModel: { ClaudeModel.resolved($0) }, resolveEffort: { ClaudeEffort.resolved($0) },
            isDispatchableEffort: { ClaudeEffort.isDispatchable($0) },
            title: { ClaudeModel.title(for: $0) }, reasoningTitle: { ClaudeModel.reasoningTitle(for: $0) },
            requirementNote: { ClaudeModel.requirementNote(for: $0) },
            advisor: { ClaudeAdvisor.attached($0, mainModel: $1) })
    }
    /// The verified Claude Code build and the branch other builds connect on as unverified, for job copy.
    static let claudeBranch = ClaudeRuntime.branch

    /// The registered connections with their integrations and homes. Tests replace integrations and homes here.
    static func registrations(codex: any AgentIntegration = codex(), claude: any AgentIntegration = claude(),
                              antigravity: any AgentIntegration = antigravity(),
                              antigravityProfile: AgentProfile = AgentIntegrationFactory.antigravityProfile,
                              summaryExecutable: URL? = nil, summaryHome: URL = Locations.codexHome,
                              claudeHome: URL = Locations.claudeHome,
                              antigravityHome: URL = AntigravityProfile.home) -> [AgentRegistration] {
        [AgentRegistration(profile: codexProfile, integration: codex, home: Locations.codexHome,
                           generationHome: summaryHome, generationExecutable: summaryExecutable),
         AgentRegistration(profile: claudeProfile, integration: claude, home: claudeHome,
                           generationHome: claudeHome, generationExecutable: nil),
         // The ACP agent generates only progress digests and plan reviews (titles and summaries stay on the agents that offer them).
         AgentRegistration(profile: antigravityProfile, integration: antigravity, home: antigravityHome,
                           generationHome: antigravityHome, generationExecutable: nil)]
    }

    @MainActor static let scheduledReadiness: [JobEngine: @MainActor (WorkspaceModel) -> Bool] = {
        var map: [JobEngine: @MainActor (WorkspaceModel) -> Bool] = [:]
        for profile in profiles where profile.scheduledJobs {
            let connection = profile.connection
            map[profile.engine] = { $0.scheduledAgentReady(connection) }
        }
        return map
    }()
    /// Every agent runs a scheduled task as a resumable chat of its own connection (Claude in the app's own Claude profile).
    @MainActor static let scheduled: [JobEngine: @MainActor (WorkspaceModel, ManagedJob, JobRun, Project) -> any AgentScheduledExecutor] = {
        var map: [JobEngine: @MainActor (WorkspaceModel, ManagedJob, JobRun, Project) -> any AgentScheduledExecutor] = [:]
        for profile in profiles where profile.scheduledJobs {
            let connection = profile.connection
            map[profile.engine] = { ChatScheduledExecutor(model: $0, agent: connection, job: $1, run: $2, project: $3) }
        }
        return map
    }()
    static var codingWorkerConnection: AgentConnectionID { .appClaude }

    static func makeCodingWorkerRunner() -> any CodingWorkerExecuting {
        ClaudeCodingWorkerRunner()
    }
}

extension WorkspaceModel {
    /// The app's model with the registered agents; tests replace the Codex and Claude integrations and homes.
    convenience init(connection: any AgentIntegration = AgentIntegrationFactory.codex(),
                     claudeIntegration: any AgentIntegration = AgentIntegrationFactory.claude(),
                     store: AppStore = AppStore(file: Locations.root.appendingPathComponent("metadata.sqlite")),
                     capabilityLedger: CapabilityLedger = CapabilityLedger(file: Locations.root.appendingPathComponent("capability-ledger.sqlite")),
                     autonomyLedger: AutonomyLedger? = nil,
                     summaryResources: URL? = Bundle.main.resourceURL?.appendingPathComponent("Skills"),
                     summaryExecutable: URL? = nil, summaryHome: URL = Locations.codexHome, claudeHome: URL = Locations.claudeHome,
                     jobStore: JobStore = JobStore(file: Locations.root.appendingPathComponent("scheduled-jobs.json"))) {
        self.init(agents: AgentIntegrationFactory.registrations(codex: connection, claude: claudeIntegration, summaryExecutable: summaryExecutable,
                                                                summaryHome: summaryHome, claudeHome: claudeHome),
                  store: store, capabilityLedger: capabilityLedger,
                  autonomyLedger: autonomyLedger,
                  summaryResources: summaryResources, summaryHome: summaryHome, jobStore: jobStore)
    }
}
