import Foundation
import AgentContract
import ContextCore
import CodexAdapter
import ClaudeAdapter
import ACPAdapter

/// Composition root only; orchestration and UI depend on the common contract.
/// A new agent is one more `AgentProfile` in `profiles` and a case in `registrations`; the app iterates them.
enum AgentIntegrationFactory {
    struct PlanReviewer: Equatable {
        let connection: AgentConnectionID
        let model: String
        let effort: String

        init(connection: AgentConnectionID, model: String, effort: String = "high") {
            self.connection = connection
            self.model = model
            self.effort = effort
        }
    }

    struct PlanAuthor: Equatable {
        let connection: AgentConnectionID
        let model: String
        let effort: String
    }

    static func planReviewer(for author: AgentConnectionID) -> PlanReviewer? {
        switch author {
        case antigravityProfile.connection: PlanReviewer(connection: claudeProfile.connection, model: "claude-fable-5-2", effort: "high")
        case codexProfile.connection: PlanReviewer(connection: claudeProfile.connection, model: "claude-fable-5-2", effort: "high")
        case claudeProfile.connection: PlanReviewer(connection: codexProfile.connection, model: "gpt-6.2-astra", effort: "high")
        default: nil
        }
    }

    /// Raises an Antigravity author turn from `low`/`medium`/unset to `high` by default while preserving `high`/`xhigh`.
    static func planAuthorDefaultEffort(for connection: AgentConnectionID, model: String, currentEffort: String,
                                        models: [AgentModelInfo]) -> String {
        guard connection == antigravityProfile.connection else { return currentEffort }
        let normalized = PlanReview.normalizeEffort(currentEffort)
        let listed = models.first(where: { $0.id == model })?.efforts ?? []
        if let normalized, normalized == "high" || normalized == "xhigh" {
            if listed.isEmpty || listed.contains(normalized) { return normalized }
        }
        if !listed.isEmpty, !listed.contains("high") { return currentEffort }
        return "high"
    }

    static func resolvePlanAuthor(existingChat: AgentConnectionID?, currentConnection: AgentConnectionID,
                                  currentModel: String, currentEffort: String, spec: PlanReview.ModelSpec?,
                                  defaultEffort: (AgentConnectionID) -> String,
                                  models: (AgentConnectionID) -> [AgentModelInfo],
                                  installed: (AgentConnectionID) -> Bool) throws -> PlanAuthor {
        let baseConnection = existingChat ?? currentConnection
        if let spec, !spec.isEmpty {
            let targetConnection: AgentConnectionID
            let resolvedModel: String
            if let rawModel = spec.model {
                guard let matched = matchPlanModel(rawModel, preferredProvider: existingChat, allowAntigravity: true, models: models) else {
                    throw ClientFailure(L10n.text("Неизвестная модель исполнителя «\(rawModel)». Примеры: neon, fable, opus, astra, sol.",
                                                  "Unknown author model \"\(rawModel)\". Examples: neon, fable, opus, astra, sol."))
                }
                if let existingChat, matched.connection != existingChat {
                    let currentName = profiles.first(where: { $0.connection == existingChat })?.name ?? existingChat.agent.rawValue
                    let targetName = profiles.first(where: { $0.connection == matched.connection })?.name ?? matched.connection.agent.rawValue
                    throw ClientFailure(L10n.text("Нельзя сменить провайдера исполнителя на \(targetName) внутри уже начатого чата \(currentName). Начни новый чат или укажи модель \(currentName).",
                                                  "Cannot switch the author provider to \(targetName) inside an existing \(currentName) chat. Start a new chat or choose a \(currentName) model."))
                }
                guard planReviewer(for: matched.connection) != nil else {
                    throw ClientFailure(L10n.text("Кросс-ревью доступно в чатах Antigravity, Claude и Codex.",
                                                  "Cross-review is available in Antigravity, Claude, and Codex chats."))
                }
                if matched.connection != baseConnection, !installed(matched.connection) {
                    let targetName = profiles.first(where: { $0.connection == matched.connection })?.name ?? matched.connection.agent.rawValue
                    throw ClientFailure(L10n.text("Провайдер исполнителя \(targetName) не установлен. Проверь Настройки → Аккаунты.",
                                                  "Author provider \(targetName) is not installed. Check Settings → Accounts."))
                }
                targetConnection = matched.connection
                resolvedModel = matched.model
            } else {
                guard planReviewer(for: baseConnection) != nil else {
                    throw ClientFailure(L10n.text("Кросс-ревью доступно в чатах Antigravity, Claude и Codex.",
                                                  "Cross-review is available in Antigravity, Claude, and Codex chats."))
                }
                targetConnection = baseConnection
                resolvedModel = currentModel
            }

            let resolvedEffort: String
            if let rawEffort = spec.effort {
                guard let normalized = PlanReview.normalizeEffort(rawEffort) else {
                    throw ClientFailure(L10n.text("Неизвестный уровень усилий «\(rawEffort)». Доступны: low, medium, high, xhigh, max.",
                                                  "Unknown effort level \"\(rawEffort)\". Supported: low, medium, high, xhigh, max."))
                }
                try validatePlanEffort(normalized, connection: targetConnection, model: resolvedModel, models: models(targetConnection))
                resolvedEffort = normalized
            } else if targetConnection != baseConnection {
                let providerDefault = defaultEffort(targetConnection)
                resolvedEffort = planAuthorDefaultEffort(for: targetConnection, model: resolvedModel, currentEffort: providerDefault,
                                                         models: models(targetConnection))
            } else {
                resolvedEffort = planAuthorDefaultEffort(for: targetConnection, model: resolvedModel, currentEffort: currentEffort,
                                                         models: models(targetConnection))
            }
            return PlanAuthor(connection: targetConnection, model: resolvedModel, effort: resolvedEffort)
        }

        guard planReviewer(for: baseConnection) != nil else {
            throw ClientFailure(L10n.text("Кросс-ревью доступно в чатах Antigravity, Claude и Codex.",
                                          "Cross-review is available in Antigravity, Claude, and Codex chats."))
        }
        let resolvedEffort = planAuthorDefaultEffort(for: baseConnection, model: currentModel, currentEffort: currentEffort,
                                                     models: models(baseConnection))
        return PlanAuthor(connection: baseConnection, model: currentModel, effort: resolvedEffort)
    }

    static func resolvePlanReviewer(for author: AgentConnectionID, spec: PlanReview.ModelSpec?,
                                    base: PlanReviewer? = nil,
                                    models: (AgentConnectionID) -> [AgentModelInfo]) throws -> PlanReviewer {
        guard let fallback = base ?? planReviewer(for: author) else {
            throw ClientFailure(L10n.text("Кросс-ревью доступно в чатах Antigravity, Claude и Codex.",
                                          "Cross-review is available in Antigravity, Claude, and Codex chats."))
        }
        guard let spec, !spec.isEmpty else { return fallback }

        let targetConnection: AgentConnectionID
        let resolvedModel: String
        if let rawModel = spec.model {
            guard let matched = matchPlanModel(rawModel, preferredProvider: nil, allowAntigravity: true, models: models) else {
                throw ClientFailure(L10n.text("Неизвестная модель ревьюера «\(rawModel)». Примеры: fable, opus, astra, sol.",
                                              "Unknown reviewer model \"\(rawModel)\". Examples: fable, opus, astra, sol."))
            }
            if matched.connection == antigravityProfile.connection {
                throw ClientFailure(L10n.text("Antigravity (Gemini) сейчас поддерживается только как исполнитель, не как ревьюер. Выбери модель Claude или Codex (например, fable, opus, astra или sol).",
                                              "Antigravity (Gemini) is currently supported as an author only, not as an isolated reviewer. Choose a Claude or Codex model (for example, fable, opus, astra, or sol)."))
            }
            targetConnection = matched.connection
            resolvedModel = matched.model
        } else {
            targetConnection = fallback.connection
            resolvedModel = fallback.model
        }

        let resolvedEffort: String
        if let rawEffort = spec.effort {
            guard let normalized = PlanReview.normalizeEffort(rawEffort) else {
                throw ClientFailure(L10n.text("Неизвестный уровень усилий ревьюера «\(rawEffort)». Доступны: low, medium, high, xhigh, max.",
                                              "Unknown reviewer effort \"\(rawEffort)\". Supported: low, medium, high, xhigh, max."))
            }
            resolvedEffort = normalized
        } else {
            resolvedEffort = spec.model == nil ? fallback.effort : "high"
        }
        try validatePlanEffort(resolvedEffort, connection: targetConnection, model: resolvedModel, models: models(targetConnection))
        return PlanReviewer(connection: targetConnection, model: resolvedModel, effort: resolvedEffort)
    }

    private static func validatePlanEffort(_ effort: String, connection: AgentConnectionID, model: String,
                                           models: [AgentModelInfo]) throws {
        if connection == claudeProfile.connection {
            guard claudeCatalog.efforts.contains(where: { $0.id == effort }) else {
                let valid = claudeCatalog.efforts.map(\.id).joined(separator: ", ")
                throw ClientFailure(L10n.text("Уровень усилий «\(effort)» не поддерживается Claude. Доступны: \(valid).",
                                              "Effort \"\(effort)\" is not supported by Claude. Supported: \(valid)."))
            }
            return
        }
        if let listed = models.first(where: { $0.id == model })?.efforts, !listed.isEmpty {
            guard listed.contains(effort) else {
                let valid = listed.joined(separator: ", ")
                throw ClientFailure(L10n.text("Уровень усилий «\(effort)» не поддерживается для \(model). Доступны: \(valid).",
                                              "Effort \"\(effort)\" is not supported for \(model). Supported: \(valid)."))
            }
            return
        }
        if connection == antigravityProfile.connection {
            let valid = ["low", "medium", "high", "xhigh"]
            guard valid.contains(effort) else {
                throw ClientFailure(L10n.text("Уровень усилий «\(effort)» не поддерживается Antigravity. Доступны: low, medium, high, xhigh.",
                                              "Effort \"\(effort)\" is not supported by Antigravity. Supported: low, medium, high, xhigh."))
            }
        }
    }

    private static func matchPlanModel(_ raw: String, preferredProvider: AgentConnectionID?,
                                       allowAntigravity: Bool,
                                       models: (AgentConnectionID) -> [AgentModelInfo]) -> (connection: AgentConnectionID, model: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let explicitProvider: AgentConnectionID?
        let modelToken: String
        if let slash = trimmed.firstIndex(of: "/") {
            let prefix = String(trimmed[..<slash]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let suffix = String(trimmed[trimmed.index(after: slash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !suffix.isEmpty else { return nil }
            switch prefix {
            case "antigravity", "gemini", "google": explicitProvider = antigravityProfile.connection
            case "claude", "anthropic": explicitProvider = claudeProfile.connection
            case "codex", "openai", "gpt": explicitProvider = codexProfile.connection
            default: return nil
            }
            modelToken = suffix
        } else {
            explicitProvider = nil
            modelToken = trimmed
        }

        let key = modelToken.lowercased()
        let claudeAliases: [String: String] = [
            "claude": "claude-fable-5-2",
            "fable": "claude-fable-5-2", "fable-5-2": "claude-fable-5-2", "fable-5.2": "claude-fable-5-2",
            "claude-fable": "claude-fable-5-2", "claude-fable-5-2": "claude-fable-5-2",
            "opus": "claude-opus-5-5", "opus-5-5": "claude-opus-5-5", "opus-5.5": "claude-opus-5-5",
            "claude-opus": "claude-opus-5-5", "claude-opus-5-5": "claude-opus-5-5",
            "sonnet": "claude-sonnet-5-5", "sonnet-5-5": "claude-sonnet-5-5", "sonnet-5.5": "claude-sonnet-5-5",
            "claude-sonnet": "claude-sonnet-5-5", "claude-sonnet-5-5": "claude-sonnet-5-5"
        ]
        let codexAliases: [String: String] = [
            "codex": "gpt-6.2-astra",
            "astra": "gpt-6.2-astra", "gpt-astra": "gpt-6.2-astra", "gpt-6.2-astra": "gpt-6.2-astra", "gpt-6-2-astra": "gpt-6.2-astra",
            "sol": "gpt-6.2-sol", "gpt-sol": "gpt-6.2-sol", "gpt-6.2-sol": "gpt-6.2-sol", "gpt-6-2-sol": "gpt-6.2-sol"
        ]
        let antigravityAliases: [String: String] = [
            "antigravity": AntigravityProfile.defaultModel,
            "gemini": AntigravityProfile.defaultModel,
            "neon": "gemini-4-neon", "gemini-neon": "gemini-4-neon", "gemini-4-neon": "gemini-4-neon",
            "carbon": "gemini-4-carbon", "gemini-carbon": "gemini-4-carbon", "gemini-4-carbon": "gemini-4-carbon",
            "hydrogen": "gemini-4-hydrogen", "gemini-hydrogen": "gemini-4-hydrogen", "gemini-4-hydrogen": "gemini-4-hydrogen"
        ]

        func matchClaude() -> (AgentConnectionID, String)? {
            if let mapped = claudeAliases[key], claudeCatalog.runnable.contains(where: { $0.id == mapped }) {
                return (claudeProfile.connection, mapped)
            }
            if let exact = claudeCatalog.runnable.first(where: { $0.id.lowercased() == key }) {
                return (claudeProfile.connection, exact.id)
            }
            return nil
        }

        func matchCodex() -> (AgentConnectionID, String)? {
            if let mapped = codexAliases[key] { return (codexProfile.connection, mapped) }
            if let exact = models(codexProfile.connection).first(where: { $0.id.lowercased() == key }) {
                return (codexProfile.connection, exact.id)
            }
            if key.hasPrefix("gpt-") { return (codexProfile.connection, modelToken) }
            return nil
        }

        func matchAntigravity() -> (AgentConnectionID, String)? {
            guard allowAntigravity else { return nil }
            if let mapped = antigravityAliases[key] { return (antigravityProfile.connection, mapped) }
            if let exact = models(antigravityProfile.connection).first(where: { $0.id.lowercased() == key }) {
                return (antigravityProfile.connection, exact.id)
            }
            if key.hasPrefix("gemini-") { return (antigravityProfile.connection, modelToken) }
            return nil
        }

        if let explicitProvider {
            switch explicitProvider {
            case antigravityProfile.connection: return matchAntigravity()
            case claudeProfile.connection: return matchClaude()
            case codexProfile.connection: return matchCodex()
            default: return nil
            }
        }

        if preferredProvider == antigravityProfile.connection, allowAntigravity {
            if let exact = models(antigravityProfile.connection).first(where: { $0.id.lowercased() == key }) {
                return (antigravityProfile.connection, exact.id)
            }
        }
        return matchClaude() ?? matchCodex() ?? matchAntigravity()
    }

    static func quotaProvider(_ engine: JobEngine) -> ScheduledLimitPolicy.Provider? {
        switch engine { case .codex: .codex; case .claude: .claude; case .antigravity: .antigravity; case .gemini: .unreported; default: nil }
    }

    static func progressSummaryModels(for connection: AgentConnectionID) -> [String] {
        connection == antigravityProfile.connection ? AntigravityProfile.progressSummaryModels : []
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

    static let claudeVersion = ClaudeJobRunner.version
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
    /// and the checks it makes before planning (Claude: the rollback switch and the user's Chrome). Nil for a provider
    /// without the external boundary. `userChromeReady` is an approximation here: the app's Chrome extension is installed
    /// (a launch asks for the chat's grant, which also needs a paired profile).
    static func proposalBoundaryKind(_ profile: AgentProfile, home: URL, executable: URL?, resources: URL?, userChromeEnabled: Bool,
                                     userChromeReady: Bool = UserChromeControl.isInstalled,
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
            guard ClaudeIntegration.boundaryCandidate(permissions, userChromeEnabled: userChromeEnabled, userChromeReady: userChromeReady) else { return nil }
            var input = ExternalSandboxPlanner.Input(project: project.path, profile: permissions, providerHome: home,
                                                     providerExecutable: executable, resources: resources)
            input.settingsFile = true
            input.modelDomains = ClaudeIntegration.modelDomains
            return input
        }
    }
    static func gemini() -> any AgentIntegration { ACPIntegration(profile: GeminiProfile.profile) }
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
    static let profiles: [AgentProfile] = [codexProfile, claudeProfile, antigravityProfile, geminiProfile]

    static let codexProfile = AgentProfile(
        connection: .originalCodex, engine: .codex, name: "Codex", productName: "Codex",
        traits: [.connectsAtLaunch, .sharedEngine, .optimizerPlugins, .remoteChatSettings, .chatDirectory],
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
        traits: [.catalogModels, .remoteChatSettings, .chatDirectory, .chatSearchHost, .adapterHistory],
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

    /// Gemini CLI over ACP (stage D): one `gemini --acp` process serves every Gemini chat; models come from the session's
    /// model option; sign-in is the agent's own `authenticate` (Google account in the browser). Listed only when the CLI is
    /// found: the catalog install (`<root>/agents/gemini`, Settings → Accounts → Install Gemini CLI), the earlier
    /// app-owned folder (`<GeminiProfile.home>/cli`), then Homebrew, then PATH.
    static let geminiProfile = AgentProfile(
        connection: GeminiProfile.connection, engine: .gemini, name: "Gemini", productName: "Gemini CLI",
        traits: [.sharedEngine, .sessionModels, .adapterHistory],
        accountLine: { state in
            if !state.installed { return L10n.text("Gemini · CLI не установлен", "Gemini · CLI not installed") }
            if state.connecting { return L10n.text("Gemini · подключение…", "Gemini · connecting…") }
            return state.authenticated ? L10n.text("Gemini · подключён", "Gemini · connected") : L10n.text("Gemini · вход не выполнен", "Gemini · not signed in")
        },
        accountLabel: { $0.authenticated ? L10n.text("Google · вход выполнен", "Google · signed in") : L10n.text("Вход не выполнен", "Not signed in") },
        signInPrompt: { L10n.text("Войди в Gemini CLI через аккаунт Google в настройках.", "Sign in to Gemini CLI with your Google account in settings.") },
        noLimitsNotice: {
            L10n.text("Gemini CLI не сообщает лимиты через ACP.", "Gemini CLI reports no usage limits over ACP.")
        },
        browserImportTool: "browser_import_session", remoteAgent: nil, restartRequester: nil, routineCapabilities: nil,
        accountCopy: AgentAccountCopy(section: { L10n.text("Gemini CLI", "Gemini CLI") },
                                      signIn: { L10n.text("Войти через Google", "Sign in with Google") },
                                      signOut: { L10n.text("Выйти из Gemini CLI в этом приложении", "Sign out of Gemini CLI in this app") },
                                      note: {
            L10n.text("Вход выполняет сам Gemini CLI: он открывает страницу Google в браузере и ждёт до 5 минут. Данные входа хранятся в отдельном профиле Switchboard; твой ~/.gemini не меняется. Ключ API здесь не вводится.",
                      "Gemini CLI runs the sign-in itself: it opens a Google page in your browser and waits up to 5 minutes. Credentials stay in a separate Switchboard profile; your ~/.gemini is unchanged. API keys are not entered here.")
        }, limitsScope: {
            L10n.text("Лимиты Gemini общие для аккаунта Google и через ACP не сообщаются.", "Gemini limits belong to your Google account and are not reported over ACP.")
        }, limitsSignIn: {
            L10n.text("Войди в Gemini CLI в настройках приложения.", "Sign in to Gemini CLI in the app’s settings.")
        }, handoffSignIn: {
            L10n.text("Сначала войди в Gemini CLI в настройках.", "First sign in to Gemini CLI in settings.")
        }), modelCatalog: nil,
        installation: AgentInstallation(
            isInstalled: { (try? GeminiProfile.profile.executable(home: GeminiProfile.home)) != nil },
            missing: { L10n.text("Gemini CLI не установлен", "Gemini CLI not installed") },
            hint: {
                L10n.text("«Установить Gemini CLI» ставит его из каталога агентов ACP в папку Switchboard (нужен Node.js с npm, например brew install node). Если Gemini CLI уже установлен иначе (brew install gemini-cli), нажми «Проверить снова». Проверенная версия: \(GeminiProfile.verifiedVersions.joined(separator: ", ")).",
                          "Install Gemini CLI puts it into Switchboard's own folder from the ACP agent catalog (needs Node.js with npm, for example brew install node). If you installed Gemini CLI another way (brew install gemini-cli), click Check again. Verified version: \(GeminiProfile.verifiedVersions.joined(separator: ", ")).")
            },
            catalog: AgentCatalogLink(
                id: GeminiProfile.catalogID, verifiedVersions: GeminiProfile.verifiedVersions,
                fallback: AgentCatalogEntry(id: GeminiProfile.catalogID, name: "Gemini CLI", version: GeminiProfile.verifiedVersions.last ?? "0.66.0",
                                            description: "Google's official CLI for Gemini",
                                            distribution: .init(npx: .init(package: "@google/gemini-cli", version: GeminiProfile.verifiedVersions.last, args: ["--acp"]))),
                checkEnvironment: GeminiProfile.installCheckEnvironment)),
        // Scheduled runs work only with an unrestricted role: Gemini CLI has no external boundary, so every request of an
        // unattended restricted turn is refused (user decision 2026-12-09). Legacy: Google replaces Gemini CLI with
        // Antigravity (geminicli.com, 2026-12-08).
        systemImage: "sparkles", legacy: true)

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
                let version = AntigravityProfile.verifiedVersions.joined(separator: ", ")
                guard AntigravityProfile.pinnedArchive != nil else {
                    return L10n.text("Для этого Mac нет проверенной сборки Antigravity (нужен Apple silicon).",
                                     "There is no verified Antigravity build for this Mac (Apple silicon is required).")
                }
                return L10n.text("«Установить Antigravity» скачивает официальный CLI Google версии \(version) в папку Switchboard и сверяет контрольную сумму. Другой agy на этом Mac не используется.",
                                 "Install Antigravity downloads Google's official CLI \(version) into Switchboard's own folder and checks its checksum. Another agy on this Mac is never used.")
            },
            catalog: AntigravityProfile.pinnedArchive.map { archive in
                AgentCatalogLink(
                    id: AntigravityProfile.catalogID, verifiedVersions: AntigravityProfile.verifiedVersions,
                    fallback: AgentCatalogEntry(id: AntigravityProfile.catalogID, name: "Antigravity", version: AntigravityProfile.verifiedVersions[0],
                                                description: "Google's agentic coding CLI", website: "https://antigravity.google",
                                                distribution: .init(binary: [AgentCatalog.currentPlatform: archive])),
                    checkEnvironment: AntigravityProfile.installCheckEnvironment)
            }),
        systemImage: "sparkle",
        sessionDefault: (model: AntigravityProfile.defaultModel, effort: AntigravityProfile.defaultEffort),
        subagentsByDefault: { AgentModelContext.delegatesByDefault(model: $0, provider: .antigravity) })

    /// The Claude adapter's model, effort and advisor catalog in the app's neutral form.
    static var claudeCatalog: AgentModelCatalog {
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
                              gemini: any AgentIntegration = gemini(), geminiProfile: AgentProfile = AgentIntegrationFactory.geminiProfile,
                              antigravity: any AgentIntegration = antigravity(),
                              summaryExecutable: URL? = nil, summaryHome: URL = Locations.codexHome,
                              claudeHome: URL = Locations.claudeHome, geminiHome: URL = GeminiProfile.home,
                              antigravityHome: URL = AntigravityProfile.home) -> [AgentRegistration] {
        [AgentRegistration(profile: codexProfile, integration: codex, home: Locations.codexHome,
                           generationHome: summaryHome, generationExecutable: summaryExecutable),
         AgentRegistration(profile: claudeProfile, integration: claude, home: claudeHome,
                           generationHome: claudeHome, generationExecutable: nil),
         // The ACP agents run no isolated generation (titles and summaries stay on the agents that offer it).
         AgentRegistration(profile: antigravityProfile, integration: antigravity, home: antigravityHome,
                           generationHome: antigravityHome, generationExecutable: nil),
         AgentRegistration(profile: geminiProfile, integration: gemini, home: geminiHome,
                           generationHome: geminiHome, generationExecutable: nil)]
    }

    @MainActor static let scheduledReadiness: [JobEngine: @MainActor (DeskModel) -> Bool] = {
        var map: [JobEngine: @MainActor (DeskModel) -> Bool] = [:]
        for profile in profiles where profile.scheduledJobs {
            let connection = profile.connection
            map[profile.engine] = { $0.scheduledAgentReady(connection) }
        }
        return map
    }()
    /// Every agent runs a scheduled task as a resumable chat of its own connection (Claude in the app's own Claude profile).
    @MainActor static let scheduled: [JobEngine: @MainActor (DeskModel, ManagedJob, JobRun, Project) -> any AgentScheduledExecutor] = {
        var map: [JobEngine: @MainActor (DeskModel, ManagedJob, JobRun, Project) -> any AgentScheduledExecutor] = [:]
        for profile in profiles where profile.scheduledJobs {
            let connection = profile.connection
            map[profile.engine] = { ChatScheduledExecutor(model: $0, agent: connection, job: $1, run: $2, project: $3) }
        }
        return map
    }()
    /// Legacy print runner (the installed CLI's `~/.claude` profile); not used for new runs. Claude print runs get the same per-run Switchboard browser as Codex chats when it is enabled and installed.
    static func claudeRunner(browserEnabled: Bool, job: ManagedJob, resources: URL? = Bundle.main.resourceURL,
                             root: URL = BrowserEnvironmentStore.directory, executable: URL? = nil) -> ClaudeJobRunner {
        guard browserEnabled, let resources, FileManager.default.fileExists(atPath: root.appendingPathComponent("runtime.json").path),
              FileManager.default.fileExists(atPath: resources.appendingPathComponent("BrowserRuntime/server.py").path) else {
            return ClaudeJobRunner(executable: executable,
                                   browserBlocker: job.browserSessionImport == nil ? nil : ScheduledBrowserImport.unavailable.message)
        }
        return ClaudeJobRunner(executable: executable, browser: .init(resources: resources, root: root, policy: job.browserSessionImport))
    }
}

extension DeskModel {
    /// The app's model with the registered agents; tests replace the Codex and Claude integrations and homes.
    convenience init(connection: any AgentIntegration = AgentIntegrationFactory.codex(),
                     claudeIntegration: any AgentIntegration = AgentIntegrationFactory.claude(),
                     store: AppStore = AppStore(file: Locations.root.appendingPathComponent("metadata.sqlite")),
                     capabilityLedger: CapabilityLedger = CapabilityLedger(file: Locations.root.appendingPathComponent("capability-ledger.sqlite")),
                     pluginDirectory: URL = PluginCatalog.defaultDirectory,
                     summaryResources: URL? = Bundle.main.resourceURL?.appendingPathComponent("Skills"),
                     summaryExecutable: URL? = nil, summaryHome: URL = Locations.codexHome, claudeHome: URL = Locations.claudeHome,
                     jobStore: JobStore = JobStore(file: Locations.root.appendingPathComponent("scheduled-jobs.json"))) {
        self.init(agents: AgentIntegrationFactory.registrations(codex: connection, claude: claudeIntegration, summaryExecutable: summaryExecutable,
                                                                summaryHome: summaryHome, claudeHome: claudeHome),
                  store: store, capabilityLedger: capabilityLedger, pluginDirectory: pluginDirectory,
                  summaryResources: summaryResources, summaryHome: summaryHome, jobStore: jobStore)
    }
}
