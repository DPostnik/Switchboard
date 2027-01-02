import Foundation

/// App-issued authority for one chat and one paired Chrome profile. No secret travels in argv.
public struct AgentUserChromeGrant: Sendable, Equatable {
    public let chatID: String
    public let profileID: String
    public let stateDirectory: URL
    public let capabilityFile: URL
    public init(chatID: String, profileID: String, stateDirectory: URL, capabilityFile: URL) {
        self.chatID = chatID; self.profileID = profileID
        self.stateDirectory = stateDirectory; self.capabilityFile = capabilityFile
    }
}

/// App-issued authority for one chat's app-owned Mail MCP server. No secret travels in argv or env.
public struct AgentMailGrant: Sendable, Equatable {
    public let chatID: String
    public let socketURL: URL
    public let capabilityFile: URL
    public let allowWrites: Bool
    public init(chatID: String, socketURL: URL, capabilityFile: URL, allowWrites: Bool) {
        self.chatID = chatID; self.socketURL = socketURL
        self.capabilityFile = capabilityFile; self.allowWrites = allowWrites
    }
}

/// App-issued authority for one chat's isolated local semantic memory MCP server (`switchboard_memory`).
/// Paths are constructed strictly by Switchboard from `Project.memoryScope` (or `personal` for the Overview
/// coordinator); never from agent input.
public struct AgentMemoryGrant: Sendable, Equatable {
    public let scopeID: String
    public let binaryPath: URL
    public let funesHome: URL
    public let hfHome: URL
    public init(scopeID: String, binaryPath: URL, funesHome: URL, hfHome: URL) {
        self.scopeID = scopeID
        self.binaryPath = binaryPath
        self.funesHome = funesHome
        self.hfHome = hfHome
    }
}

public struct AgentExecutionRequest: Sendable {
    /// App-generated correlation ID; it is NOT permission to replay a request.
    public let id: UUID
    public let conversation: ConversationID
    public let session: AgentSessionReference?
    public let kind: Kind
    public let prompt: String
    public let projectPath: String
    public let permissions: AgentPermissionIntent
    public let model: AgentModelSelection
    public let route: AgentRoute
    public let browserProfile: AgentBrowserProfile?
    /// Command line of the app's read-only chat directory MCP server; nil unless the user opted this chat in.
    public let chatDirectory: [String]?
    public let userChromeGrant: AgentUserChromeGrant?
    public let mailGrant: AgentMailGrant?
    public let memoryGrant: AgentMemoryGrant?
    /// A chat's explicit delegation instruction. This does not control tool permissions.
    public let useSubagents: Bool?
    /// Explicit user override for project verify-build workflow (`true` = disabled, `false` = re-enabled, `nil` = default).
    public let skipVerifyBuild: Bool?
    /// Non-nil when the cross-agent coding worker (`run_coding_worker`) is active for this turn (e.g. `"claude-opus-5-6 (effort: medium)"`).
    public let codingWorkerTarget: String?
    /// Optional per-turn visual/UI task routing instruction (Coordinator spawn or Antigravity delegation to Claude).
    public let visualRoutingGuidance: String?

    public enum Kind: Sendable {
        case interactive, scheduled
        public var capability: AgentCapability { self == .interactive ? .interactiveSessions : .scheduledExecution }
    }
    public init(id: UUID = UUID(), conversation: ConversationID, session: AgentSessionReference? = nil,
                kind: Kind, prompt: String, projectPath: String, permissions: AgentPermissionIntent,
                model: AgentModelSelection, route: AgentRoute, browserProfile: AgentBrowserProfile? = nil, chatDirectory: [String]? = nil,
                userChromeGrant: AgentUserChromeGrant? = nil, mailGrant: AgentMailGrant? = nil, memoryGrant: AgentMemoryGrant? = nil,
                useSubagents: Bool? = nil, skipVerifyBuild: Bool? = nil, codingWorkerTarget: String? = nil,
                visualRoutingGuidance: String? = nil) {
        self.id = id; self.conversation = conversation; self.session = session; self.kind = kind
        self.prompt = prompt; self.projectPath = projectPath; self.permissions = permissions
        self.model = model; self.route = route
        self.browserProfile = browserProfile; self.chatDirectory = chatDirectory; self.userChromeGrant = userChromeGrant
        self.mailGrant = mailGrant; self.memoryGrant = memoryGrant; self.useSubagents = useSubagents
        self.skipVerifyBuild = skipVerifyBuild; self.codingWorkerTarget = codingWorkerTarget
        self.visualRoutingGuidance = visualRoutingGuidance
    }
}

/// Deliberately closed recipes; JSON schemas and native tool-disabling flags live in adapters.
public struct AgentGenerationRequest: Sendable {
    public static let maximumInputBytes = 128 * 1024
    public enum Recipe: String, Sendable { case chatTitleV1, archiveSummaryV1, planReviewV1, turnProgressV1, turnTriageV1, coordinatorDigestV1, coordinatorAccessTriageV1, autonomyIncidentTriageV1, autonomyFixEvaluateV1, autonomyBacklogGroomV1, coordinatorWakeupTriageV1, coordinatorTakeoverTriageV1, assistantInvestigatorV1 }
    public let id: UUID
    /// A Codex archive summary can receive bounded excerpts from another adapter without a Codex session.
    public let source: AgentSessionReference?
    public let recipe: Recipe
    public let historicalInput: String
    public let model: AgentModelSelection
    public let route: AgentRoute
    public let language: String
    /// Optional caller-scoped key enabling bounded session reuse for repeated digests of the same turn.
    public let scopeKey: String?
    public init(id: UUID = UUID(), source: AgentSessionReference?, recipe: Recipe, historicalInput: String,
                model: AgentModelSelection, route: AgentRoute, language: String, scopeKey: String? = nil) {
        self.id = id; self.source = source; self.recipe = recipe; self.historicalInput = historicalInput
        self.model = model; self.route = route; self.language = language; self.scopeKey = scopeKey
    }
}

public enum AgentGenerationOutput: Sendable {
    case title(String)
    case planReview(String)
    case summary(AgentSummary, usage: AgentUsage?, seconds: Double)
    /// A concise live progress digest JSON payload for a currently running turn.
    case turnProgress(String)
    /// Whether a finished turn waits for the user, with a short summary of the chat and, when it waits, what to decide.
    case turnTriage(waits: Bool, summary: String, question: AgentTurnQuestion?, usage: AgentUsage?)
    /// A short text about a finished group of chats that the coordinator started.
    case coordinatorDigest(String, usage: AgentUsage?)
    /// What to do with one approval request that the app itself found harmless. `suggestDeny` is a hint for the user.
    case coordinatorAccessTriage(decision: AgentAccessTriageDecision, suggestDeny: Bool, reason: String, usage: AgentUsage?)
    /// The likely cause of a failure the app noticed. A diagnosis only: nothing acts on it.
    case autonomyIncidentTriage(AgentIncidentDiagnosis, usage: AgentUsage?)
    /// An independent opinion about one candidate fix. The app's own checks run before it and still decide.
    case autonomyFixEvaluate(AgentFixEvaluation, usage: AgentUsage?)
    /// A proposal for one raw backlog item. The app's own checks decide what becomes of it.
    case autonomyBacklogGroom(AgentBacklogGroomingOutcome, usage: AgentUsage?)
    /// What to do about one failure in a chat the app started. A choice from a closed list: the app picks the chat and writes every message.
    case coordinatorWakeupTriage(AgentWakeupVerdict, usage: AgentUsage?)
    /// What to do about one open text question in an idle chat. Never free text: only an offered option index, a fixed template, or escalate.
    case coordinatorTakeoverTriage(AgentTakeoverVerdict, usage: AgentUsage?)
    /// The JSON object of a read-only project investigation, in the schema its caller asked for. Untrusted data.
    case assistantInvestigator(String, usage: AgentUsage?)
}

/// What a model without tools chose for one idle chat waiting on a text question. Never carries free text for the target chat;
/// `explanation` is shown only to the user in Overview and the audit log.
public struct AgentTakeoverVerdict: Codable, Hashable, Sendable {
    public enum Action: String, Codable, CaseIterable, Sendable {
        case selectOption = "select_option"
        case useRecommendedDefault = "use_recommended_default"
        case escalateToDecisions = "escalate_to_decisions"
        case noAction = "no_action"
        /// A stored action of a newer build leaves the decision to the user.
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .escalateToDecisions
        }
    }
    public enum EscalationReason: String, Codable, CaseIterable, Sendable {
        case irreversibleAction = "irreversible_action"
        case needsProductDecision = "needs_product_decision"
        case restrictedAction = "restricted_action"
        case missingAccess = "missing_access"
        case unclearQuestion = "unclear_question"
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unclearQuestion
        }
    }
    public let action: Action
    /// 1-based index into the numbered options offered by the chat itself; set only for `selectOption`.
    public let optionIndex: Int?
    /// Set only for `escalateToDecisions`.
    public let escalationReason: EscalationReason?
    /// Never sent to an agent.
    public let explanation: String
    public init(action: Action, optionIndex: Int? = nil, escalationReason: EscalationReason? = nil, explanation: String) {
        self.action = action; self.optionIndex = optionIndex; self.escalationReason = escalationReason; self.explanation = explanation
    }
}

/// What a model without tools chose for one failed chat. It names no chat, plan or command; `explanation` is only for the user to read.
public struct AgentWakeupVerdict: Codable, Hashable, Sendable {
    public enum Action: String, Codable, CaseIterable, Sendable {
        case continueWithStandardTemplate = "continue_with_standard_template", resumePlan = "resume_plan", advancePlanStep = "advance_plan_step"
        case parkToDecisions = "park_to_decisions", noAction = "no_action"
        /// A stored action of a newer build leaves the decision to the user.
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .parkToDecisions
        }
    }
    public enum StepStatus: String, Codable, CaseIterable, Sendable {
        case finished, unfinished, unknown
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }
    public enum ParkReason: String, Codable, CaseIterable, Sendable {
        case needsUserDecision = "needs_user_decision", restrictedAction = "restricted_action", missingAccess = "missing_access"
        case repeatedFailure = "repeated_failure", unclearCause = "unclear_cause"
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unclearCause
        }
    }
    public let action: Action
    public let stepStatus: StepStatus
    /// Set only for `parkToDecisions`.
    public let parkReason: ParkReason?
    /// Never sent to an agent.
    public let explanation: String
    public init(action: Action, stepStatus: StepStatus = .unknown, parkReason: ParkReason? = nil, explanation: String) {
        self.action = action; self.stepStatus = stepStatus; self.parkReason = parkReason; self.explanation = explanation
    }
}

/// What a model concluded about one incident. Plain text written by a model about untrusted evidence.
public struct AgentIncidentDiagnosis: Codable, Hashable, Sendable {
    public enum Action: String, Codable, CaseIterable, Sendable {
        case fix, retrySameWorkspace = "retry_same_workspace", needsCodeContext = "needs_code_context", quarantine
        case ignoreTransient = "ignore_transient"
        /// A stored action of a newer build leaves the decision to the user.
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .quarantine
        }
    }
    public let action: Action
    /// The main work is finished; only a last step failed.
    public let closeTail: Bool
    public let rootCause: String
    /// Names given by the model, relative to the project folder. Never a proof that such a file exists or may be read.
    public let targetFiles: [String]
    public let regressionTestPlan: String
    public let recommendedUserAction: String
    public init(action: Action, closeTail: Bool = false, rootCause: String, targetFiles: [String] = [], regressionTestPlan: String = "",
                recommendedUserAction: String = "") {
        self.action = action; self.closeTail = closeTail; self.rootCause = rootCause; self.targetFiles = targetFiles
        self.regressionTestPlan = regressionTestPlan; self.recommendedUserAction = recommendedUserAction
    }
}

/// What a second model concluded about one candidate fix. Plain text written by a model about untrusted evidence.
public struct AgentFixEvaluation: Codable, Hashable, Sendable {
    public enum Verdict: String, Codable, CaseIterable, Sendable {
        case approve, reject, quarantine
        /// A stored verdict of a newer build leaves the decision to the user.
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .quarantine
        }
    }
    public let verdict: Verdict
    /// The change removes the diagnosed cause, not only its symptom.
    public let fixesRootCause: Bool
    /// A test of the change fails without the fix.
    public let testCoversFix: Bool
    public let summary: String
    public let findings: [String]
    public init(verdict: Verdict, fixesRootCause: Bool, testCoversFix: Bool, summary: String, findings: [String] = []) {
        self.verdict = verdict; self.fixesRootCause = fixesRootCause; self.testCoversFix = testCoversFix
        self.summary = summary; self.findings = findings
    }
}

/// What a model proposed for one raw backlog item. Plain text written by a model about untrusted text.
public struct AgentBacklogGroomingOutcome: Codable, Hashable, Sendable {
    public enum Action: String, Codable, CaseIterable, Sendable {
        case groomed, needsCodeContext = "needs_code_context", needsDecision = "needs_decision"
        /// A stored action of a newer build leaves the decision to the user.
        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .needsDecision
        }
    }
    public struct Question: Codable, Hashable, Sendable {
        public let question: String
        public let options: [String]
        public let recommendation: String?
        public init(question: String, options: [String] = [], recommendation: String? = nil) {
            self.question = question; self.options = options; self.recommendation = recommendation
        }
    }
    public let action: Action
    public let summary: String
    /// Names given by the model, relative to the project folder. Never a proof that such a file exists or may be read.
    public let predictedFiles: [String]
    public let touchedModules: [String]
    /// Files that the model wants to see before it answers.
    public let requestedFiles: [String]
    public let decisionQuestions: [Question]
    public let requiresDevEnvFiles: Bool
    public let effort: String?
    public init(action: Action, summary: String, predictedFiles: [String] = [], touchedModules: [String] = [], requestedFiles: [String] = [],
                decisionQuestions: [Question] = [], requiresDevEnvFiles: Bool = false, effort: String? = nil) {
        self.action = action; self.summary = summary; self.predictedFiles = predictedFiles; self.touchedModules = touchedModules
        self.requestedFiles = requestedFiles; self.decisionQuestions = decisionQuestions
        self.requiresDevEnvFiles = requiresDevEnvFiles; self.effort = effort
    }
}

/// There is no "deny": a request that should not be allowed goes to the user.
public enum AgentAccessTriageDecision: String, Sendable {
    case allowOnce = "allow_once", escalate
}

/// What the user must decide, readable without the chat. Plain text written by a model about untrusted chat content.
public struct AgentTurnQuestion: Codable, Hashable, Sendable {
    /// The question in one line.
    public let text: String
    /// What happened and why it matters; empty when the model gave nothing.
    public let context: String
    /// Replies the agent itself offered. A button shows and sends exactly this text.
    public let options: [String]
    public init(text: String, context: String = "", options: [String] = []) {
        self.text = text; self.context = context; self.options = options
    }
}

public struct AgentSummary: Codable, Equatable, Sendable {
    public struct Activity: Codable, Equatable, Sendable {
        public let goal: String
        public let actions: [String]
        public let outcome: String
        public let unfinished: [String]
        public let reusableSteps: [String]
        public let variableInputs: [String]
        public let evidence: [String]
        public init(goal: String, actions: [String], outcome: String, unfinished: [String],
                    reusableSteps: [String], variableInputs: [String], evidence: [String]) {
            self.goal = goal; self.actions = actions; self.outcome = outcome; self.unfinished = unfinished
            self.reusableSteps = reusableSteps; self.variableInputs = variableInputs; self.evidence = evidence
        }
    }
    public let overview: String
    public let activities: [Activity]
    public init(overview: String, activities: [Activity]) {
        self.overview = overview; self.activities = activities
    }
}

public enum AgentAvailability<Value: Sendable>: Sendable {
    case available(Value)
    case unavailable
    case unsupported
}

public struct AgentAccount: Sendable {
    public enum Status: Sendable { case authenticated, signedOut, unknown }
    public let context: AgentContext
    public let status: Status
    public let displayName: String?
    public init(context: AgentContext, status: Status, displayName: String?) {
        self.context = context; self.status = status; self.displayName = displayName
    }
}

public struct AgentModel: Sendable {
    public let selection: AgentModelSelection
    public let displayName: String
    public let efforts: [String]
    public init(selection: AgentModelSelection, displayName: String, efforts: [String]) {
        self.selection = selection; self.displayName = displayName; self.efforts = efforts
    }
}

public struct AgentUsage: Codable, Equatable, Sendable {
    /// Missing counters are unavailable, never zero. Cached input is a subset of input.
    public let input: Int?
    public let cachedInput: Int?
    public let output: Int?
    public init(input: Int?, cachedInput: Int?, output: Int?) {
        self.input = input; self.cachedInput = cachedInput; self.output = output
    }
}

public struct AgentLimitWindow: Sendable {
    public let name: String
    public let usedFraction: Double?
    public let resetsAt: Date?
    public init(name: String, usedFraction: Double?, resetsAt: Date?) {
        self.name = name; self.usedFraction = usedFraction; self.resetsAt = resetsAt
    }
}

public struct AgentToolConfiguration: Sendable {
    public struct Server: Sendable {
        public let id: String
        public let executable: URL
        public let arguments: [String]
        public init(id: String, executable: URL, arguments: [String]) {
            self.id = id; self.executable = executable; self.arguments = arguments
        }
    }
    public let servers: [Server]
    public let workflowDirectories: [URL]
    public init(servers: [Server], workflowDirectories: [URL]) {
        self.servers = servers; self.workflowDirectories = workflowDirectories
    }
}

public enum AgentResult<Value: Sendable>: Sendable {
    case success(Value)
    /// Rejected before dispatch; not an execution failure and not an automatic retry instruction.
    case rejected(AgentRejection)
    case unavailable
    case failed(AgentFailure)
}

public struct AgentFailure: Sendable {
    public enum Delivery: String, Codable, Sendable { case notSent, confirmed, uncertain }
    public let delivery: Delivery
    /// Provider diagnostic data. The application owns localized surrounding copy.
    public let diagnostic: String?
    /// Set by the adapter from typed protocol fields only, never from the text of `diagnostic`.
    public let stopReason: AgentStopReason?
    public let usageLimit: AgentUsageLimitStop?
    /// The account's limit refused the request before any tool ran, so another provider may take it even after a confirmed delivery.
    public var isQuotaExhausted: Bool { stopReason == .usageLimit || usageLimit != nil }
    public init(delivery: Delivery, diagnostic: String? = nil, stopReason: AgentStopReason? = nil, usageLimit: AgentUsageLimitStop? = nil) {
        self.delivery = delivery; self.diagnostic = diagnostic
        self.stopReason = stopReason; self.usageLimit = usageLimit
    }
}

public struct AgentExecutionHandle: Codable, Hashable, Sendable {
    public let context: AgentContext
    public let requestID: UUID
    public let session: AgentSessionReference?
    public let turnID: String?
    public init(context: AgentContext, requestID: UUID, session: AgentSessionReference?, turnID: String? = nil) {
        self.context = context; self.requestID = requestID; self.session = session; self.turnID = turnID
    }
}

public enum AgentAuthenticationAction: Sendable { case beginSignIn, signOut }
public enum AgentAuthenticationStep: Sendable { case complete, openURL(URL), openLocalSignIn(URL), externalCLIRequired }
public enum AgentCancellation: Sendable { case confirmed, requested, uncertain, alreadyFinished }

/// What an adapter knows about a turn that has been silent for too long.
public struct AgentTurnWatchdogProbe: Sendable, Equatable {
    /// `gone`: no process runs this turn any more, so its completion will never arrive.
    public enum ProcessState: Sendable, Equatable { case alive, gone, unknown }
    public let processState: ProcessState
    /// The turn's final reply as stored by the engine or adapter; read only when the process is gone.
    public let finalAssistantReply: String?
    public init(processState: ProcessState, finalAssistantReply: String? = nil) {
        self.processState = processState; self.finalAssistantReply = finalAssistantReply
    }

    /// The reply that ends one turn's items. Text followed by a tool call or a new message is only a progress note.
    public static func finalReply(in items: [TranscriptItem]) -> String? {
        for item in items.reversed() {
            if item.kind == "activity" || item.kind == "user" { return nil }
            guard item.kind == "assistant", !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            return item.phase == "commentary" ? nil : item.text
        }
        return nil
    }
}

/// The raw engine files of one idle session, as the app may archive and remove them.
public struct AgentSessionOffloadPlan: Equatable, Sendable {
    public struct File: Equatable, Sendable {
        public let url: URL
        /// Relative path in the archive, which `restoreOffloadedSession` reads.
        public let archivePath: String
        public let size: Int64
        public let modified: Date
        public init(url: URL, archivePath: String, size: Int64, modified: Date) {
            self.url = url; self.archivePath = archivePath; self.size = size; self.modified = modified
        }
    }
    public let files: [File]
    /// The engine got a message in this session, so its files must exist somewhere.
    public let hasSentHistory: Bool
    /// The transcript that the engine resumes is on this Mac. A removal deletes it first and a restore writes it last, so
    /// false after an offload began means that only the archive is complete.
    public let isResumable: Bool
    public init(files: [File], hasSentHistory: Bool, isResumable: Bool) {
        self.files = files; self.hasSentHistory = hasSentHistory; self.isResumable = isResumable
    }
}

/// One adapter instance per connection. Implementations must validate immediately before dispatch.
/// A successful submit acknowledges delivery, not completion. Completion arrives through events.
/// No implementation may retry execution after uncertain delivery or change agent/account/route.
public protocol AgentIntegration: Sendable {
    var events: AsyncStream<AgentEvent> { get }
    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor>
    func descriptor() async -> AgentResult<AgentDescriptor>
    func disconnect() async
    func observe(sessions: [AgentSessionReference]) async
    func account() async -> AgentResult<AgentAccountInfo>
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep>
    func models() async -> AgentResult<[AgentModelInfo]>
    func limits() async -> AgentResult<AccountLimits>
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void>
    /// Session preparation is separate so the app can durably link a job before sending work.
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference>
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle>
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation>
    /// Stops one running background task or sub-agent (`task`), or all of the session's running ones (`nil`).
    /// The turn itself keeps running. Each stop request is sent once; an uncertain delivery is not retried.
    func stopTasks(_ task: String?, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void>
    /// Reads the end of a background task's output (`AgentBackgroundTask.hasOutput`). Read-only; starts no model turn.
    func taskOutput(_ task: String, session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentTaskOutput>
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void>
    func rejectInteraction(_ id: UUID) async
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]>
    /// Read-only check of a silent turn: whether its process still runs it, and its final reply when it does not.
    func probeRunningTurn(_ turnID: String, session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentTurnWatchdogProbe>
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource>
    /// Replaces the tool bodies in the adapter's own stored history of an idle, archived session with headlines and
    /// metadata. Returns nil when the history is already reduced. Adapters whose history lives with the engine do not support it.
    func reduceHistory(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentHistoryReduction?>
    /// The engine files of an idle session in every project folder, without the app's own history; nil when the adapter
    /// does not support offloading. A session in use is rejected with `.invalidInput`.
    func sessionOffloadPlan(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSessionOffloadPlan?>
    /// Moves the files of an unpacked archive to where the engine resumes the session. `directory` is on the volume of the
    /// engine home. A transcript that is already there stays as it is.
    func restoreOffloadedSession(_ session: AgentSessionReference, from directory: URL, context: AgentContext) async -> AgentResult<Void>
    /// Removes `paths`, all files of an earlier plan. Rejected with `.invalidInput` when the session is in use or any of its files changed since.
    func removeOffloadedSessionFiles(_ session: AgentSessionReference, paths: [AgentSessionOffloadPlan.File], context: AgentContext) async -> AgentResult<Void>
    /// Compacts the session's conversation context via an engine RPC (e.g. Codex `thread/compact/start`).
    func compact(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void>
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void>
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void>
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void>
    /// Points an idle session at a moved project folder, so the next turn resumes it from `directory`.
    /// Adapters that take the folder on every resume only check the session.
    func relocate(_ session: AgentSessionReference, to directory: String, context: AgentContext) async -> AgentResult<Void>
    /// Callback records the durable dispatch claim after isolation is verified, before any model turn.
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput>
    func cancelGeneration(_ id: UUID) async
    /// Releases any cached generation session associated with `scopeKey` (e.g., when a monitored turn finishes).
    func releaseGenerationScope(_ scopeKey: String) async
    /// Stops idle per-chat worker processes and releases cached session records without interrupting active turns or background tasks.
    func releaseIdleWorkers() async
}
extension AgentIntegration {
    public func releaseGenerationScope(_ scopeKey: String) async {}
    public func releaseIdleWorkers() async {}
    public func stopTasks(_ task: String?, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> {
        .rejected(.unsupported(.taskCancellation))
    }
    public func taskOutput(_ task: String, session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentTaskOutput> {
        .rejected(.unsupported(.streaming))
    }
    public func probeRunningTurn(_ turnID: String, session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentTurnWatchdogProbe> {
        .rejected(.unsupported(.history))
    }
    public func reduceHistory(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentHistoryReduction?> {
        .rejected(.unsupported(.history))
    }
    public func sessionOffloadPlan(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSessionOffloadPlan?> {
        .success(nil)
    }
    public func restoreOffloadedSession(_ session: AgentSessionReference, from directory: URL, context: AgentContext) async -> AgentResult<Void> {
        .rejected(.unsupported(.history))
    }
    public func removeOffloadedSessionFiles(_ session: AgentSessionReference, paths: [AgentSessionOffloadPlan.File], context: AgentContext) async -> AgentResult<Void> {
        .rejected(.unsupported(.history))
    }
    public func compact(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> {
        .rejected(.unsupported(.contextCompaction))
    }
    public func relocate(_ session: AgentSessionReference, to directory: String, context: AgentContext) async -> AgentResult<Void> {
        .rejected(.unsupported(.history))
    }
}
