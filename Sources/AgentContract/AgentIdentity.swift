import Foundation

/// Opaque identifiers survive missing integrations. Never interpret an unknown ID as Codex.
public struct AgentID: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let codex = Self(rawValue: "codex")
    public static let claudeCode = Self(rawValue: "claude-code")
    public static let antigravity = Self(rawValue: "antigravity")
}

public struct AgentConnectionID: Codable, Hashable, Sendable {
    public let agent: AgentID
    public let id: UUID
    public init(agent: AgentID, id: UUID) { self.agent = agent; self.id = id }
    /// The original app-owned Codex home. This identity is local to an app store.
    public static let originalCodex = Self(agent: .codex, id: UUID(uuidString: "F0362513-6DDA-4E2A-9F74-807F29BCE001")!)
    public static let appClaude = Self(agent: .claudeCode, id: UUID(uuidString: "F0362513-6DDA-4E2A-9F74-807F29BCE002")!)
}

/// Rotated on account changes; stale requests, approvals and model catalogs must be rejected.
public struct AgentContext: Codable, Hashable, Sendable {
    public let connection: AgentConnectionID
    public let accountRevision: UUID
    public init(connection: AgentConnectionID, accountRevision: UUID) {
        self.connection = connection; self.accountRevision = accountRevision
    }
}

public struct ConversationID: Codable, Hashable, Sendable {
    /// Legacy keys remain opaque app IDs; new conversations use fresh UUID strings.
    public let value: String
    public init(_ value: String = UUID().uuidString) { self.value = value }
}

public struct AgentSessionReference: Codable, Hashable, Sendable {
    public let connection: AgentConnectionID
    public let nativeID: String
    public init(connection: AgentConnectionID, nativeID: String) {
        self.connection = connection; self.nativeID = nativeID
    }
}

/// Routing is independent of identity. External CLI configuration is not a verified direct route.
public enum AgentRoute: Codable, Hashable, Sendable {
    case direct
    case externalConfiguration
}

public struct AgentModelSelection: Codable, Hashable, Sendable {
    public let context: AgentContext
    public let model: String
    public let effort: String?
    /// Claude advisor model consulted at decision points; nil runs without one.
    public let advisor: String?
    public init(context: AgentContext, model: String, effort: String? = nil, advisor: String? = nil) {
        self.context = context; self.model = model; self.effort = effort; self.advisor = advisor
    }
}

public enum AgentIdentityMode: String, Codable, Sendable {
    case appOwnedHome, externalCLI
}

public enum AgentCapability: String, Codable, CaseIterable, Sendable {
    case interactiveSessions, scheduledExecution, isolatedGeneration, planReview, liveProgressSummary
    case history, archive, streaming, approvals, userQuestions, interruption, taskCancellation, contextCompaction
    case authenticationManagement, modelDiscovery, usage, accountLimits
    case toolRegistration, workflowRegistration
    case browserProfiles
}

public struct AgentDescriptor: Sendable {
    public static let contractVersion = 1
    public let version: Int
    public let context: AgentContext
    public let identityMode: AgentIdentityMode
    public let capabilities: Set<AgentCapability>
    public let permissions: AgentPermissionSupport
    /// Only routes verified and available on this connection. Never add fallback routes.
    public let routes: Set<AgentRoute>
    /// The connected engine build; nil when the adapter does not identify one.
    public let engine: AgentEngineVersion?

    public init(version: Int = Self.contractVersion, context: AgentContext,
                identityMode: AgentIdentityMode, capabilities: Set<AgentCapability>,
                permissions: AgentPermissionSupport, routes: Set<AgentRoute>, engine: AgentEngineVersion? = nil) {
        self.version = version; self.context = context; self.identityMode = identityMode
        self.capabilities = capabilities; self.permissions = permissions; self.routes = routes; self.engine = engine
    }

    public func validate(_ request: AgentExecutionRequest) -> AgentRejection? {
        guard version == Self.contractVersion else { return .incompatibleContract }
        guard request.model.context == context else { return .staleContext }
        if let session = request.session, session.connection != context.connection { return .wrongConnection }
        guard capabilities.contains(request.kind.capability) else { return .unsupported(request.kind.capability) }
        if request.browserProfile != nil {
            guard capabilities.contains(.browserProfiles) else { return .unsupported(.browserProfiles) }
            guard request.kind == .interactive, request.session == nil else { return .invalidInput }
        }
        guard routes.contains(request.route) else { return .routeUnavailable }
        guard permissions.accepts(request.permissions) else { return .unsupportedPermissions }
        if case .profile(let profile, let root) = request.permissions, profile.filesystem != .unrestricted,
           root != request.projectPath { return .unsupportedPermissions }
        // An empty interactive model explicitly selects the engine default. Isolated generation requires a named model.
        guard request.projectPath.hasPrefix("/") else { return .invalidInput }
        // Print-mode execution cannot continue a native session.
        if request.session != nil && !capabilities.contains(.interactiveSessions) { return .unsupported(.interactiveSessions) }
        return nil
    }

    public func validate(_ request: AgentGenerationRequest) -> AgentRejection? {
        guard version == Self.contractVersion else { return .incompatibleContract }
        guard request.model.context == context else { return .staleContext }
        if request.recipe == .assistantInvestigatorV1, request.source != nil || request.route != .direct { return .wrongConnection }
        if let source = request.source {
            guard source.connection == context.connection else { return .wrongConnection }
        } else {
            let canReview = request.recipe == .planReviewV1 && request.route == .direct
            let canSummarize = [.archiveSummaryV1, .turnTriageV1, .coordinatorDigestV1, .coordinatorAccessTriageV1].contains(request.recipe)
                && (context.connection.agent == .codex || context.connection.agent == .claudeCode)
            let canDiagnose = [.autonomyIncidentTriageV1, .autonomyFixEvaluateV1, .autonomyBacklogGroomV1, .coordinatorWakeupTriageV1, .coordinatorTakeoverTriageV1, .assistantInvestigatorV1].contains(request.recipe) && request.route == .direct
                && [.codex, .claudeCode, .antigravity].contains(context.connection.agent)
            guard canReview || canSummarize || canDiagnose else { return .wrongConnection }
        }
        let requiredCapability: AgentCapability = switch request.recipe {
        case .turnProgressV1: .liveProgressSummary
        case .planReviewV1: .planReview
        // Antigravity runs isolated requests only as one-shot workers inside the external boundary, which `planReview` stands for.
        case .autonomyIncidentTriageV1, .autonomyFixEvaluateV1, .autonomyBacklogGroomV1, .coordinatorWakeupTriageV1, .coordinatorTakeoverTriageV1, .assistantInvestigatorV1: context.connection.agent == .antigravity ? .planReview : .isolatedGeneration
        case .chatTitleV1, .archiveSummaryV1, .turnTriageV1, .coordinatorDigestV1, .coordinatorAccessTriageV1: .isolatedGeneration
        }
        guard capabilities.contains(requiredCapability) else { return .unsupported(requiredCapability) }
        guard routes.contains(request.route) else { return .routeUnavailable }
        guard !request.model.model.isEmpty,
              request.historicalInput.utf8.count <= AgentGenerationRequest.maximumInputBytes else { return .invalidInput }
        return nil
    }
}

public enum AgentRejection: Equatable, Sendable {
    case incompatibleContract, staleContext, wrongConnection, routeUnavailable, unsupportedPermissions
    case unverifiedEngineVersion(String?)
    case unsupported(AgentCapability)
    case unknownRequest, invalidResponse, invalidInput
}
