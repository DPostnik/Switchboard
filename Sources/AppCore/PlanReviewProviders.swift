import Foundation
import AgentContract

public struct PlanReviewer: Equatable, Sendable {
    public let connection: AgentConnectionID
    public let model: String
    public let effort: String

    public init(connection: AgentConnectionID, model: String, effort: String = "high") {
        self.connection = connection; self.model = model; self.effort = effort
    }
}

public struct PlanAuthor: Equatable, Sendable {
    public let connection: AgentConnectionID
    public let model: String
    public let effort: String

    public init(connection: AgentConnectionID, model: String, effort: String) {
        self.connection = connection; self.model = model; self.effort = effort
    }
}

/// Everything cross-review knows about one provider. Each adapter owns its own value; `PlanReviewDirectory` reads only
/// these, so a provider is added without a change to the resolution, the review flow or another provider. The adapter
/// must also run the `planReviewV1` recipe isolated and declare `.planReview`.
public struct PlanReviewProvider: Sendable {
    public struct Catalog: Sendable {
        public let models: [String]
        public let efforts: [String]
        public init(models: [String], efforts: [String]) { self.models = models; self.efforts = efforts }
    }

    public let connection: AgentConnectionID
    public let name: String
    /// Reviews plans written in this provider's chats unless the user names another reviewer; a model of another provider.
    public let defaultReviewer: PlanReviewer
    /// Take over, in this order, when the account of an unlocked reviewer has little quota left; models of other providers.
    public let fallbackReviewers: [PlanReviewer]
    public var defaultReviewers: [PlanReviewer] { [defaultReviewer] + fallbackReviewers }
    /// Lowercased provider names accepted before a slash (`gemini/neon`).
    public let names: Set<String>
    /// Lowercased short names and spellings, by the model ID they mean.
    public let aliases: [String: String]
    /// Aliases shown as examples when a model name is unknown.
    public let examples: [String]
    /// Runnable models and efforts of an engine that lists none itself; nil uses what the engine listed.
    public let catalog: (@Sendable () -> Catalog)?
    /// An ID with this prefix belongs to the provider even when the engine has not listed it; nil accepts known models only.
    public let modelPrefix: String?
    /// Efforts accepted while the engine has listed none; empty leaves the check to the engine.
    public let fallbackEfforts: [String]
    /// Raises an author turn on a lower effort to `high`.
    public let raisesAuthorEffort: Bool
    /// Titles of models the engine has not listed yet, by model ID.
    public let titles: [String: String]

    public init(connection: AgentConnectionID, name: String, defaultReviewer: PlanReviewer, names: Set<String>,
                aliases: [String: String], examples: [String], catalog: (@Sendable () -> Catalog)? = nil, modelPrefix: String? = nil,
                fallbackEfforts: [String] = [], raisesAuthorEffort: Bool = false, titles: [String: String] = [:],
                fallbackReviewers: [PlanReviewer] = []) {
        self.connection = connection; self.name = name; self.defaultReviewer = defaultReviewer; self.names = names
        self.aliases = aliases; self.examples = examples; self.catalog = catalog; self.modelPrefix = modelPrefix
        self.fallbackEfforts = fallbackEfforts; self.raisesAuthorEffort = raisesAuthorEffort; self.titles = titles
        self.fallbackReviewers = fallbackReviewers
    }
}

/// Chooses the author and the reviewer of a cross-review among the registered providers.
public struct PlanReviewDirectory: Sendable {
    public let providers: [PlanReviewProvider]

    public init(providers: [PlanReviewProvider]) { self.providers = providers }

    public func defaultReviewer(for author: AgentConnectionID) -> PlanReviewer? { provider(author)?.defaultReviewer }

    /// The default reviewer, then its fallbacks.
    public func defaultReviewers(for author: AgentConnectionID) -> [PlanReviewer] { provider(author)?.defaultReviewers ?? [] }

    public func title(of model: String) -> String? { providers.lazy.compactMap { $0.titles[model] }.first }

    public func provider(_ connection: AgentConnectionID) -> PlanReviewProvider? { providers.first { $0.connection == connection } }

    private func name(_ connection: AgentConnectionID) -> String { provider(connection)?.name ?? connection.agent.rawValue }

    private var examples: String { providers.flatMap(\.examples).joined(separator: ", ") }

    private var unavailable: ClientFailure {
        let names = providers.map(\.name).joined(separator: ", ")
        return ClientFailure(L10n.text("Кросс-ревью доступно в чатах: \(names).", "Cross-review is available in these chats: \(names)."))
    }

    /// For an agent with `raisesAuthorEffort`, raises an author turn from `low`/`medium`/unset to `high` while preserving `high`/`xhigh`.
    private func authorDefaultEffort(for connection: AgentConnectionID, model: String, currentEffort: String,
                                     models: [AgentModelInfo]) -> String {
        guard provider(connection)?.raisesAuthorEffort == true else { return currentEffort }
        let normalized = PlanReview.normalizeEffort(currentEffort)
        let listed = models.first(where: { $0.id == model })?.efforts ?? []
        if let normalized, normalized == "high" || normalized == "xhigh" {
            if listed.isEmpty || listed.contains(normalized) { return normalized }
        }
        if !listed.isEmpty, !listed.contains("high") { return currentEffort }
        return "high"
    }

    public func resolveAuthor(existingChat: AgentConnectionID?, currentConnection: AgentConnectionID,
                              currentModel: String, currentEffort: String, spec: PlanReview.ModelSpec?,
                              defaultEffort: (AgentConnectionID) -> String,
                              models: (AgentConnectionID) -> [AgentModelInfo],
                              installed: (AgentConnectionID) -> Bool) throws -> PlanAuthor {
        let baseConnection = existingChat ?? currentConnection
        if let spec, !spec.isEmpty {
            let targetConnection: AgentConnectionID
            let resolvedModel: String
            if let rawModel = spec.model {
                guard let matched = matchModel(rawModel, preferredProvider: existingChat, models: models) else {
                    throw ClientFailure(L10n.text("Неизвестная модель исполнителя «\(rawModel)». Примеры: \(examples).",
                                                  "Unknown author model \"\(rawModel)\". Examples: \(examples)."))
                }
                if let existingChat, matched.connection != existingChat {
                    let currentName = name(existingChat)
                    let targetName = name(matched.connection)
                    throw ClientFailure(L10n.text("Нельзя сменить провайдера исполнителя на \(targetName) внутри уже начатого чата \(currentName). Начни новый чат или укажи модель \(currentName).",
                                                  "Cannot switch the author provider to \(targetName) inside an existing \(currentName) chat. Start a new chat or choose a \(currentName) model."))
                }
                guard defaultReviewer(for: matched.connection) != nil else {
                    throw unavailable
                }
                if matched.connection != baseConnection, !installed(matched.connection) {
                    let targetName = name(matched.connection)
                    throw ClientFailure(L10n.text("Провайдер исполнителя \(targetName) не установлен. Проверь Настройки → Аккаунты.",
                                                  "Author provider \(targetName) is not installed. Check Settings → Accounts."))
                }
                targetConnection = matched.connection
                resolvedModel = matched.model
            } else {
                guard defaultReviewer(for: baseConnection) != nil else {
                    throw unavailable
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
                try validateEffort(normalized, connection: targetConnection, model: resolvedModel, models: models(targetConnection))
                resolvedEffort = normalized
            } else if targetConnection != baseConnection {
                let providerDefault = defaultEffort(targetConnection)
                resolvedEffort = authorDefaultEffort(for: targetConnection, model: resolvedModel, currentEffort: providerDefault,
                                                         models: models(targetConnection))
            } else {
                resolvedEffort = authorDefaultEffort(for: targetConnection, model: resolvedModel, currentEffort: currentEffort,
                                                         models: models(targetConnection))
            }
            return PlanAuthor(connection: targetConnection, model: resolvedModel, effort: resolvedEffort)
        }

        guard defaultReviewer(for: baseConnection) != nil else {
            throw unavailable
        }
        let resolvedEffort = authorDefaultEffort(for: baseConnection, model: currentModel, currentEffort: currentEffort,
                                                     models: models(baseConnection))
        return PlanAuthor(connection: baseConnection, model: currentModel, effort: resolvedEffort)
    }

    public func resolveReviewer(for author: AgentConnectionID, spec: PlanReview.ModelSpec?,
                                base: PlanReviewer? = nil,
                                models: (AgentConnectionID) -> [AgentModelInfo]) throws -> PlanReviewer {
        guard let fallback = base ?? defaultReviewer(for: author) else {
            throw unavailable
        }
        guard let spec, !spec.isEmpty else { return fallback }

        let targetConnection: AgentConnectionID
        let resolvedModel: String
        if let rawModel = spec.model {
            guard let matched = matchModel(rawModel, preferredProvider: nil, models: models) else {
                throw ClientFailure(L10n.text("Неизвестная модель ревьюера «\(rawModel)». Примеры: \(examples).",
                                              "Unknown reviewer model \"\(rawModel)\". Examples: \(examples)."))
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
        try validateEffort(resolvedEffort, connection: targetConnection, model: resolvedModel, models: models(targetConnection))
        return PlanReviewer(connection: targetConnection, model: resolvedModel, effort: resolvedEffort)
    }

    private func validateEffort(_ effort: String, connection: AgentConnectionID, model: String,
                                models: [AgentModelInfo]) throws {
        let provider = provider(connection)
        let listed = models.first(where: { $0.id == model })?.efforts ?? []
        let valid = provider?.catalog?().efforts ?? (listed.isEmpty ? provider?.fallbackEfforts ?? [] : listed)
        guard valid.isEmpty || valid.contains(effort) else {
            let list = valid.joined(separator: ", ")
            throw ClientFailure(L10n.text("Уровень усилий «\(effort)» не поддерживается для \(model). Доступны: \(list).",
                                          "Effort \"\(effort)\" is not supported for \(model). Supported: \(list)."))
        }
    }

    /// Finds the provider and model ID a name, alias or `provider/model` means. `allowPrefixFallback: false` accepts only
    /// aliases and listed models, so an invented ID with a known prefix does not match.
    public func matchModel(_ raw: String, preferredProvider: AgentConnectionID?, allowPrefixFallback: Bool = true,
                           models: (AgentConnectionID) -> [AgentModelInfo]) -> (connection: AgentConnectionID, model: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var candidates = providers
        var modelToken = trimmed
        if let slash = trimmed.firstIndex(of: "/") {
            let prefix = String(trimmed[..<slash]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            modelToken = String(trimmed[trimmed.index(after: slash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            candidates = candidates.filter { $0.names.contains(prefix) }
            guard !modelToken.isEmpty else { return nil }
        } else if let preferredProvider,
                  let exact = models(preferredProvider).first(where: { $0.id.lowercased() == modelToken.lowercased() }) {
            // An engine can list another provider's models (Antigravity lists Claude); in its own chat they stay its models.
            return (preferredProvider, exact.id)
        }

        let key = modelToken.lowercased()
        for provider in candidates {
            let catalog = provider.catalog?().models
            if let mapped = provider.aliases[key], catalog?.contains(mapped) ?? true { return (provider.connection, mapped) }
            if let exact = (catalog ?? models(provider.connection).map(\.id)).first(where: { $0.lowercased() == key }) {
                return (provider.connection, exact)
            }
            if allowPrefixFallback, let prefix = provider.modelPrefix, key.hasPrefix(prefix) { return (provider.connection, modelToken) }
        }
        return nil
    }
}
