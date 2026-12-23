import Foundation

/// App-selected model for one primary-chat turn, never a claim about the provider's resolved backend.
/// Kept out of persistent system instructions so a live model switch cannot leave stale identity there.
public enum AgentModelContext {
    public static let openingMarker = "<switchboard-current-turn-context>"
    public static let closingMarker = "</switchboard-current-turn-context>"

    public enum Provider: Sendable, Equatable { case codex, claude, antigravity }

    /// GPT Astro / Astra of any generation (`gpt-6-astra`, `gpt-6.2-astra`); custom names stay plain models.
    static func isAstra(_ model: String) -> Bool {
        model.range(of: #"^gpt-[0-9]+(\.[0-9]+)?-astra$"#, options: .regularExpression) != nil
    }

    public static func delegatesByDefault(model: String, provider: Provider) -> Bool {
        switch provider {
        case .codex: isAstra(model)
        case .claude: model == "fable" || model.hasPrefix("claude-fable-")
        case .antigravity: false
        }
    }

    public static func instructions(model: String, provider: Provider, useSubagents: Bool? = nil,
                                    skipVerifyBuild: Bool? = nil,
                                    codingWorkerTarget: String? = nil,
                                    language: AppLanguage = L10n.language) -> String {
        // Quote identifiers as data, including user-saved custom model names.
        let identifier = String(decoding: (try? JSONEncoder().encode(model)) ?? Data(), as: UTF8.self)
        let selected = model.isEmpty
            ? L10n.text("Для этого хода не задана явная замена модели; действует выбор CLI, чата или сервера. Не выдумывай её идентификатор.",
                        "No explicit model override was supplied for this turn; the CLI, thread or server selection applies. Do not invent its identifier.", language: language)
            : L10n.text("Выбранная в приложении модель для этого хода: \(identifier). Не спрашивай пользователя, какая модель выбрана.",
                        "The app-selected model for this turn is \(identifier). Do not ask the user which model is selected.", language: language)
        let role: String
        if useSubagents == false {
            role = L10n.text("Пользователь отключил подагентов для этого чата в Switchboard. Эта настройка имеет приоритет над постоянными правилами делегирования по модели. Выполняй порученную реализацию самостоятельно, без подагентов.",
                             "The user turned off subagents for this chat in Switchboard. This setting overrides standing model-based delegation rules. Perform authorized implementation directly, without subagents.", language: language)
        } else if useSubagents ?? delegatesByDefault(model: model, provider: provider) {
            let source = useSubagents == true
                ? L10n.text("Пользователь включил подагентов для этого чата в Switchboard. Эта настройка имеет приоритет над постоянными правилами делегирования по модели.",
                            "The user turned on subagents for this chat in Switchboard. This setting overrides standing model-based delegation rules.", language: language)
                : L10n.text("Действует постоянная инструкция пользователя о делегировании по модели.",
                            "The user's standing model-based delegation instruction applies.", language: language)
            let delegation: String
            switch provider {
            case .codex, .claude:
                let executor = provider == .codex ? "gpt-6.2-sol (fork_turns: \"none\")" : "Opus 5.6 (model: \"opus\")"
                delegation = L10n.text("Порученную реализацию, включая мелкие исправления, передавай подагентам модели \(executor). Сам собирай контекст, планируй, координируй, проверяй результат и сообщай его. Обсуждение и запрос только плана не требуют запуска исполнителя. Если требуемое делегирование недоступно, сообщи о блокере.",
                                       "Delegate authorized implementation, including small fixes, to subagents on \(executor). Gather context, plan, coordinate, review, verify and report the result. Discussion and plan-only requests do not require an executor. If required delegation is unavailable, report the blocker.", language: language)
            case .antigravity:
                delegation = L10n.text("Порученную реализацию, включая мелкие исправления, передавай подагентам (invoke_subagent). Сам собирай контекст, планируй, координируй, проверяй результат и сообщай его. Обсуждение и запрос только плана не требуют запуска исполнителя. Если требуемое делегирование недоступно, сообщи о блокере.",
                                       "Delegate authorized implementation, including small fixes, to subagents (invoke_subagent). Gather context, plan, coordinate, review, verify and report the result. Discussion and plan-only requests do not require an executor. If required delegation is unavailable, report the blocker.", language: language)
            }
            role = source + " " + delegation
        } else {
            role = L10n.text("Эта выбранная модель сама по себе не включает роль оркестратора. Следуй задаче и инструкциям пользователя о делегировании.",
                             "This model selection does not itself activate the orchestrator role. Follow the task and the user's delegation instructions.", language: language)
        }
        let precedence = L10n.text("Явные указания пользователя о делегировании в этом чате или задаче имеют приоритет над настройкой Switchboard и постоянными правилами. Если пользователь просит выполнить работу самому, выполни её без подагентов. Если он задаёт модель исполнителя или способ делегирования, следуй его запросу в пределах указанной области и доступных возможностей. Если выполнить запрос так нельзя, сообщи о блокере перед любой заменой.",
                                   "Explicit user instructions about delegation for this chat or task take precedence over the Switchboard setting and standing defaults. If the user asks you to do the work yourself, implement it without subagents. If the user specifies an executor model or delegation setup, follow that request within its stated scope and available capabilities. If the request cannot be followed, report the blocker before making any substitution.", language: language)
        let verifyBuildGuidance: String
        switch skipVerifyBuild {
        case true:
            verifyBuildGuidance = "\n" + L10n.text(
                "Пользователь отключил проверку сборки (verify build) для этого чата в Switchboard. Это явное решение пользователя имеет приоритет над AGENTS.md: перед коммитом и пушем не нужны очередь scripts/verify-project.py и live-проверка. Сборка и перезапуск остаются: если менялся код приложения, закоммить, один раз запусти `zsh scripts/build-app.sh`, при успехе запушь, один раз вызови `request_app_restart`, а после перезапуска подтверди запущенную сборку через `project_diagnostics` `app`. При ошибке сборки не пушь. Остальные правила (не коммитить секреты, docs/ и посторонние правки) продолжают действовать.",
                "The user disabled verify build for this chat in Switchboard. This explicit user override takes precedence over AGENTS.md: the scripts/verify-project.py queue and the live check are not needed before committing and pushing. The build and restart remain: when app code changed, commit, run `zsh scripts/build-app.sh` once, push if it succeeds, call `request_app_restart` once, and after the restart confirm the running build with `project_diagnostics` `app`. Do not push after a failed build. All other rules (never commit secrets, docs/, or unrelated changes) still apply.",
                language: language
            )
        case false:
            verifyBuildGuidance = "\n" + L10n.text(
                "Пользователь снова включил проверку сборки (verify build) для этого чата в Switchboard. Действуют стандартные правила AGENTS.md: сборка, scripts/verify-project.py, live-проверка перед пушем и перезапуск.",
                "The user re-enabled verify build for this chat in Switchboard. Standard AGENTS.md rules apply: build, scripts/verify-project.py, live check before pushing, and restart.",
                language: language
            )
        case nil:
            verifyBuildGuidance = ""
        }
        let codingWorkerGuidance: String
        if provider == .antigravity, useSubagents != false,
           let target = codingWorkerTarget?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            let quotedTarget = String(decoding: (try? JSONEncoder().encode(target)) ?? Data(), as: UTF8.self)
            codingWorkerGuidance = "\n" + L10n.text(
                "Делегирование сложного кода (кодер Claude \(quotedTarget) через `switchboard_chats:run_coding_worker`): простые задачи (1–2 файла, мелкие правки, конфиги, документация, быстрый поиск) выполняй напрямую без вызова кодера. Для нетривиального кода (3+ файла, новая фича, сложный рефакторинг) сначала изучи код, сформулируй точную спецификацию (цель, файлы, архитектурные решения, ограничения, команду проверки), вызови `run_coding_worker` и сразу заверши ход без правок файлов — Switchboard запустит кодера в той же песочнице и разбудит тебя со структурированным отчётом. После таймаута, лимита шагов или ошибки лимита/авторизации не повторяй слепо тот же вызов: проверь частичный diff и заверши сам, либо делегируй только узкий остаток.",
                "Complex coding delegation (Claude worker \(quotedTarget) via `switchboard_chats:run_coding_worker`): execute simple tasks (1–2 files, trivial fixes, config/docs, quick lookups) directly with zero overhead. For non-trivial coding (multi-file changes, new features, complex refactors), explore the codebase first, write a tight spec (goal, exact files, architectural decisions, constraints, verification command), call `run_coding_worker`, and end your turn immediately without editing workspace files — Switchboard runs the worker under the same sandbox and wakes you with a structured report. On timeout, max_turns, rate_limit, or auth error, never blindly repeat the same call: inspect any partial diff and fall back directly or delegate only a narrower remaining slice.",
                language: language
            )
        } else {
            codingWorkerGuidance = ""
        }
        let progressGuidance = provider == .antigravity
            ? "\n" + L10n.text("Во время долгих многошаговых задач веди чек-лист update_steps на русском языке и обновляй его при смене этапа.",
                               "During long multi-step tasks, keep your update_steps checklist in English and update it as stages change.", language: language)
            : ""
        return openingMarker + "\n" + L10n.text("Контекст текущего хода Switchboard:", "Switchboard current-turn context:", language: language) + "\n" + selected + "\n"
            + L10n.text("Это выбор для основного чата, а не подтверждение фактической серверной модели. В этом чате новый контекст хода заменяет прежние сведения о выбранной модели и настройке подагентов. Подагенты не наследуют эту идентичность или роль: выполняй назначенную задачу как исполнитель, если ты подагент. Разрешения и требования подтверждения не меняются.",
                        "This selection describes the primary chat, not a verified provider backend model. In this chat, new current-turn context replaces older model-selection and subagent settings. Subagents do not inherit this identity or role: if you are a subagent, execute your assigned task directly. Permissions and approval requirements do not change.", language: language) + "\n" + role + "\n" + precedence + verifyBuildGuidance + codingWorkerGuidance + progressGuidance + "\n" + closingMarker
    }
}

/// Per-session in-memory deduplication cache for `AgentModelContext.instructions(...)`.
/// Never persisted: cold resume, app restart, fork (new session ID), or worker replacement
/// starts empty and re-emits the full rendered context block on the next turn.
public struct AgentModelContextCache<Session: Hashable & Sendable>: Sendable {
    public struct Prepared: Sendable, Equatable {
        /// Full rendered `AgentModelContext` block when delivery is required, or `nil` when unchanged (0 bytes).
        public let block: String?
        /// SHA-256 hex digest of the full rendered block.
        public let digest: String
    }

    private struct Entry: Sendable {
        var confirmedDigest: String?
        var inFlightDigest: String?
        /// High-water prompt input token count in the current context epoch (Antigravity >25% drop guard).
        var peakInputTokens: Int?
        /// Whether a fresh transcript read confirmed observation of the active turn (Antigravity guard).
        var transcriptConfirmed = false
    }

    private var entries: [Session: Entry] = [:]

    public init() {}

    /// SHA-256 hex digest of the full rendered `AgentModelContext` block.
    public static func digest(_ block: String) -> String {
        SummarySource.hash(Data(block.utf8))
    }

    /// Computes whether `AgentModelContext.instructions(...)` must be included on this turn.
    /// Does not mark the digest as confirmed until `complete(_:requireTranscriptConfirmation:)` runs.
    public mutating func prepare(
        session: Session,
        model: String,
        provider: AgentModelContext.Provider,
        useSubagents: Bool? = nil,
        skipVerifyBuild: Bool? = nil,
        codingWorkerTarget: String? = nil,
        language: AppLanguage = L10n.language
    ) -> Prepared {
        let block = AgentModelContext.instructions(model: model, provider: provider, useSubagents: useSubagents, skipVerifyBuild: skipVerifyBuild, codingWorkerTarget: codingWorkerTarget, language: language)
        let digest = Self.digest(block)
        var entry = entries[session] ?? Entry()
        entry.transcriptConfirmed = false
        if entry.confirmedDigest == digest {
            entry.inFlightDigest = nil
            entries[session] = entry
            return Prepared(block: nil, digest: digest)
        }
        entry.inFlightDigest = digest
        entries[session] = entry
        return Prepared(block: block, digest: digest)
    }

    /// Marks the active turn as successfully completed. If the session was invalidated during the turn
    /// (compaction, cancel, error, token drop), `inFlightDigest` is already nil so it is not confirmed.
    /// When `requireTranscriptConfirmation` is true (Antigravity 1.5.26), an unconfirmed/stale transcript
    /// read invalidates the cache so the next turn re-sends the full block.
    public mutating func complete(_ session: Session, requireTranscriptConfirmation: Bool = false) {
        guard var entry = entries[session] else { return }
        if requireTranscriptConfirmation && !entry.transcriptConfirmed {
            entries.removeValue(forKey: session)
            return
        }
        if let pending = entry.inFlightDigest {
            entry.confirmedDigest = pending
            entry.inFlightDigest = nil
        }
        entries[session] = entry
    }

    /// Records a confirmed transcript observation for the active turn, checking for compaction or a
    /// >25% drop in prompt `inputTokens` relative to the previous high-water mark in this context epoch.
    /// Returns `true` when compaction or a >25% input-token drop invalidated the cached digest.
    @discardableResult
    public mutating func observeTranscript(session: Session, inputTokens: Int? = nil, compacted: Bool = false) -> Bool {
        var entry = entries[session] ?? Entry()
        entry.transcriptConfirmed = true
        if compacted {
            entry.confirmedDigest = nil
            entry.inFlightDigest = nil
            entry.peakInputTokens = inputTokens.flatMap { $0 > 0 ? $0 : nil }
            entries[session] = entry
            return true
        }
        if let tokens = inputTokens, tokens > 0 {
            if let peak = entry.peakInputTokens, peak > 0, tokens < peak, 4 * (peak - tokens) > peak {
                entry.confirmedDigest = nil
                entry.inFlightDigest = nil
                entry.peakInputTokens = tokens
                entries[session] = entry
                return true
            }
            entry.peakInputTokens = max(entry.peakInputTokens ?? 0, tokens)
        }
        entries[session] = entry
        return false
    }

    /// Resets cached state for one session (cancel, error, steering, edit, rollback, fork,
    /// checkpoint restore, cold resume, compaction, or worker replacement).
    public mutating func invalidate(_ session: Session) {
        entries.removeValue(forKey: session)
    }

    /// Resets cached state for all sessions (disconnect, account change, stop, new worker).
    public mutating func invalidateAll() {
        entries.removeAll()
    }
}
