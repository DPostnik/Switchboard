import Foundation
import AgentContract

/// Read-only access to other Switchboard chats: a snapshot file the app rewrites every scheduler tick and a small
/// stdio MCP server (`ChatDirectoryRuntime/server.py`) that answers `list_chats`, `read_chat`, search tools and
/// `inspect_chat`. Attached to every interactive chat whose agent supports `.chatDirectory` (user decision 2026-12-11).
public enum ChatDirectory {
    public static let serverName = "switchboard_chats"
    public static let fileName = "chat-directory.json"
    /// Messages kept per chat, each cut to `messageLimit` characters.
    public static let messageCount = 8, messageLimit = 1500

    public struct ProjectEntry: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var hidden: Bool?
        /// Default model and effort of the project's new chats, by `HandoffProvider.id`.
        public var defaultModels: [String: String]?
        public var defaultEfforts: [String: String]?
        /// `HandoffProvider.id` of the project's own default provider; nil when it follows the app default.
        public var defaultProvider: String?
        public init(id: String, name: String, hidden: Bool? = nil,
                    defaultModels: [String: String]? = nil, defaultEfforts: [String: String]? = nil,
                    defaultProvider: String? = nil) {
            self.id = id; self.name = name; self.hidden = hidden
            self.defaultModels = defaultModels; self.defaultEfforts = defaultEfforts
            self.defaultProvider = defaultProvider
        }
    }

    /// One provider a handoff may name, so the handoff tools resolve a model exactly as the card does.
    public struct HandoffProvider: Codable, Equatable, Sendable {
        public struct Model: Codable, Equatable, Sendable {
            public var id: String
            public var title: String
            public var efforts: [String]
            public init(id: String, title: String, efforts: [String]) { self.id = id; self.title = title; self.efforts = efforts }
        }
        /// `AgentID` raw value, as stored in a chat's session.
        public var id: String
        public var name: String
        /// Lowercased names accepted before a slash.
        public var names: [String]
        public var aliases: [String: String]
        public var modelPrefix: String?
        public var installed: Bool
        /// Connected and signed in.
        public var connected: Bool
        public var models: [Model]
        public init(id: String, name: String, names: [String], aliases: [String: String], modelPrefix: String?,
                    installed: Bool, connected: Bool, models: [Model]) {
            self.id = id; self.name = name; self.names = names; self.aliases = aliases; self.modelPrefix = modelPrefix
            self.installed = installed; self.connected = connected; self.models = models
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public var generatedAt: Date
        public var chats: [Entry]
        public var projects: [ProjectEntry]?
        public var handoffProviders: [HandoffProvider]?
        /// App default provider of a handoff that names no model; `ProjectEntry.defaultProvider` wins.
        public var defaultHandoffProvider: String?
        public init(generatedAt: Date, chats: [Entry], projects: [ProjectEntry]? = nil,
                    handoffProviders: [HandoffProvider]? = nil, defaultHandoffProvider: String? = nil) {
            self.generatedAt = generatedAt; self.chats = chats; self.projects = projects
            self.handoffProviders = handoffProviders; self.defaultHandoffProvider = defaultHandoffProvider
        }
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var project: String
        public var agent: String
        /// `needs-approval`, `needs-answer`, `failed`, `unread`, `working` or `idle`.
        public var state: String
        public var detail: String?
        public var activity: String?
        public var updated: Date
        public var messages: [Message]
        /// Running background tasks and sub-agents as `id: title`; nil when none run.
        public var runningBackgroundTasks: [String]? = nil
        /// `Project.id`; a server limited to one project (`Flag.assistantInvestigator`) shows only chats that have its ID here.
        public var projectID: String? = nil
        public init(id: String, title: String, project: String, agent: String, state: String, detail: String?, activity: String?,
                    updated: Date, messages: [Message], runningBackgroundTasks: [String]? = nil, projectID: String? = nil) {
            self.id = id; self.title = title; self.project = project; self.agent = agent; self.state = state
            self.detail = detail; self.activity = activity; self.updated = updated; self.messages = messages
            self.runningBackgroundTasks = runningBackgroundTasks; self.projectID = projectID
        }
    }

    public struct Message: Codable, Equatable, Sendable {
        public var role: String
        public var text: String
        /// Who wrote a user message; nil means the user.
        public var origin: MessageOrigin?
        public init(role: String, text: String, origin: MessageOrigin? = nil) {
            self.role = role; self.origin = origin
            self.text = text.count > ChatDirectory.messageLimit ? String(text.prefix(ChatDirectory.messageLimit)) + "…" : text
        }
    }

    public static func state(_ state: ChatState, unread: Bool) -> String {
        switch state {
        case .waiting(.approval): "needs-approval"
        case .waiting(.question), .waiting(.browser), .waiting(.coordinatorPaused), .waiting(.reply): "needs-answer"
        case .waiting(.failed): "failed"
        case .inProgress(.running): "working"
        case .waiting(.important), .waiting(.pullRequest), .inProgress, .done: unread ? "unread" : "idle"
        }
    }

    private enum IO {
        /// Lazily initialized serial queue for off-main snapshot writes and removals.
        static let queue = DispatchQueue(label: AppIdentity.bundleID + ".chat-directory", qos: .utility)
    }

    public static func write(_ snapshot: Snapshot, to url: URL) throws { try writeOwnerOnly(snapshot, to: url) }
    /// Writes the value owner-only and atomically; never leaves a world-readable copy behind.
    /// The bytes that `writeOwnerOnly` stores.
    static func ownerOnlyData(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    static func writeOwnerOnly(_ value: some Encodable, to url: URL) throws {
        let data = try ownerOnlyData(value)
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + "." + UUID().uuidString)
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Writes the snapshot off the main actor on the dedicated serial `DispatchQueue`.
    public static func writeAsync(_ snapshot: Snapshot, to url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            IO.queue.async {
                Perf.recordMainThreadIO("WorkspaceModel.refreshChatDirectory")
                do {
                    try write(snapshot, to: url)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Removes the snapshot file off the main actor on the dedicated serial `DispatchQueue`.
    public static func removeAsync(at url: URL) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            IO.queue.async {
                try? FileManager.default.removeItem(at: url)
                continuation.resume()
            }
        }
    }

    /// Waits for enqueued directory I/O to finish, bounded by `timeout` (default 1 s) so shutdown never hangs.
    @discardableResult public static func flush(timeout: TimeInterval = 1.0) async -> Bool {
        let bounded = max(0, timeout)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let state = NSLock()
            nonisolated(unsafe) var resumed = false
            let finish: @Sendable (Bool) -> Void = { completed in
                state.lock()
                let shouldResume = !resumed
                resumed = true
                state.unlock()
                if shouldResume { continuation.resume(returning: completed) }
            }
            let timer = DispatchWorkItem { finish(false) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + bounded, execute: timer)
            IO.queue.async {
                timer.cancel()
                finish(true)
            }
        }
    }

    /// Ceiling for one chat, backlog or state tool result in the Overview coordinator's long conversation.
    /// Antigravity keeps its lower inline ceiling (`BrowserGuidance.antigravityObservationBudgetBytes`).
    public static let coordinatorObservationBudgetBytes = 12_000

    /// CLI flags shared between `serverArguments(...)` and `Capabilities.from(serverArguments:)` so
    /// the spawned MCP server and Antigravity's system-prompt cheat sheet stay in lockstep.
    public enum Flag {
        public static let snapshot = "--snapshot"
        public static let chat = "--chat"
        public static let index = "--index"
        public static let recipe = "--recipe"
        public static let root = "--root"
        public static let references = "--references"
        public static let diagnosticsProject = "--diagnostics-project"
        public static let language = "--language"
        public static let hostApp = "--host-app"
        public static let logSubsystem = "--log-subsystem"
        /// Keeps `app_log` and removes `request_app_restart`: a scheduled run never restarts the app.
        public static let noRestart = "--no-restart"
        /// Removes only `request_app_restart`, because the release pool restarts the app; `run_autonomy_self_check` stays.
        public static let poolNoRestart = "--pool-no-restart"
        public static let handoffInbox = "--handoff-inbox"
        public static let handoffPlans = "--handoff-plans"
        public static let crossReviewInbox = "--cross-review-inbox"
        public static let planReview = "--plan-review"
        public static let backlogProject = "--backlog-project"
        public static let backlogProjectName = "--backlog-project-name"
        public static let backlogHub = "--backlog-hub"
        public static let backlogHubFile = "--backlog-hub-file"
        public static let backlogHubInbox = "--backlog-hub-inbox"
        public static let backlogAllowWrites = "--backlog-allow-writes"
        public static let appState = "--app-state"
        public static let scheduleControl = "--schedule-control"
        public static let codingWorker = "--coding-worker"
        public static let chatArchive = "--chat-archive"
        public static let autoArchiveControl = "--auto-archive-control"
        public static let coldOffloadControl = "--cold-offload-control"
        public static let chatControl = "--chat-control"
        public static let chatControlToken = "--chat-control-token-file"
        public static let maxObservationBytes = "--max-observation-bytes"
        public static let coordinator = "--coordinator"
        public static let autonomySelfCheck = "--autonomy-self-check"
        public static let batchPool = "--batch-pool"
        public static let settingsProposalsDir = "--settings-proposals-dir"
        /// Limits the server to one project and to reading, and adds the `git_readonly_*` tools. Its folder is a `HostGitReadOnlyMailbox`.
        public static let assistantInvestigator = "--assistant-investigator"
    }

    /// Cross-agent coding worker (`--coding-worker`) is limited to interactive Antigravity chats in writable
    /// built-in `Developer` or `Operator` roles (same role gate as `appStateAllowed`).
    public static func codingWorkerAllowed(roleID: String?) -> Bool {
        appStateAllowed(roleID: roleID)
    }

    /// Read-only Switchboard state tools (`--app-state`) are limited to interactive chats in the built-in
    /// `Developer` or `Operator` roles (user decision 3a.2, 2026-12-19). `Reader`, `Editor`, `Routine operator`,
    /// custom roles, `nil`, scheduled runs, chat-search, diagnostics-only and `--references` stay excluded.
    /// The Overview coordinator, a Reader, keeps them (user decision 2026-12-26).
    public static func appStateAllowed(roleID: String?, coordinator: Bool = false) -> Bool {
        if coordinator { return true }
        guard let roleID else { return false }
        return roleID == AgentRoleID.developer || roleID == AgentRoleID.fullOperator
    }

    /// The autonomy self-check (`--autonomy-self-check`) is limited to interactive chats in the built-in `Developer` or `Operator`
    /// roles of the running app's own project, never the coordinator.
    public static func autonomySelfCheckAllowed(roleID: String?, coordinator: Bool) -> Bool {
        !coordinator && (roleID == AgentRoleID.developer || roleID == AgentRoleID.fullOperator)
    }

    /// Parking a finished branch in the release pool (`--batch-pool`) has the role gate of the autonomy self-check, and the
    /// integrator of a batch hands its result over the same way.
    /// The project must have `scripts/verify-project.py` (`supportsVerifyBuild`).
    public static func batchPoolAllowed(roleID: String?, coordinator: Bool) -> Bool {
        autonomySelfCheckAllowed(roleID: roleID, coordinator: coordinator) || !coordinator && roleID == AgentRoleID.autonomyBatchIntegrator
    }

    /// Creating and editing scheduled jobs (`--schedule-control`) is limited to interactive chats in the
    /// built-in `Operator` role (user decision 2026-12-21). All other roles, custom roles, `nil`,
    /// scheduled runs, chat-search, diagnostics-only and `--references` stay excluded.
    public static func scheduleWriteAllowed(roleID: String?) -> Bool {
        roleID == AgentRoleID.fullOperator
    }

    /// App-owned backlog scope passed to `ChatDirectoryRuntime/server.py` (Channel 3).
    /// Every path comes from Switchboard project/app settings, never from agent input.
    public struct BacklogConfiguration: Equatable, Hashable, Sendable {
        public var projectPath: String
        public var projectName: String
        public var hub: BacklogHubConfig?
        public var allowWrites: Bool

        public init(projectPath: String, projectName: String, hub: BacklogHubConfig? = nil, allowWrites: Bool = false) {
            self.projectPath = projectPath
            self.projectName = projectName
            self.hub = hub
            self.allowWrites = allowWrites
        }

        public var arguments: [String] {
            var args = [Flag.backlogProject, projectPath, Flag.backlogProjectName, projectName]
            if let hub {
                args += [Flag.backlogHub, hub.hubPath, Flag.backlogHubFile, hub.backlogFile]
                if let inbox = hub.inboxFolder, !inbox.isEmpty {
                    args += [Flag.backlogHubInbox, inbox]
                }
            }
            if allowWrites {
                args.append(Flag.backlogAllowWrites)
            }
            return args
        }
    }

    /// Typed capability flags for `ChatDirectoryRuntime/server.py`, mirroring its `tools/list` gates.
    public struct Capabilities: Equatable, Hashable, Sendable {
        public var coreChats: Bool
        public var search: Bool
        public var inspect: Bool
        public var diagnostics: Bool
        /// `app_log`.
        public var hostLog: Bool
        /// `request_app_restart`; a scheduled run and a chat with `--pool-no-restart` have only the log.
        public var hostRestart: Bool
        public var hostTools: Bool { hostRestart }
        public var handoff: Bool
        public var handoffPlan: Bool
        public var crossReviewStart: Bool
        public var planReview: Bool
        public var backlogRead: Bool
        public var backlogWrite: Bool
        public var appState: Bool
        public var scheduleWrite: Bool
        public var codingWorker: Bool
        public var chatArchive: Bool
        /// `configure_auto_archive`.
        public var autoArchiveControl: Bool
        /// `cold_offload`.
        public var coldOffloadControl: Bool
        /// `send_chat_message`, `stop_chat`, `continue_chat`, `set_chat_model`, `list_pending_access_requests`, `decide_access_request` and the eight card and plan tools of `CoordinatorPlanControlHandling`.
        public var chatControl: Bool
        /// The Overview coordinator chat: it gets `CoordinatorNote.systemPrompt`.
        public var coordinator: Bool
        /// `run_autonomy_self_check`.
        public var autonomySelfCheck: Bool
        /// `park_branch`.
        public var batchPool: Bool
        /// `propose_settings_change`.
        public var settingsProposals: Bool
        /// `git_readonly_status`, `git_readonly_log`, `git_readonly_show` and `git_readonly_diff`; no tool that writes goes with them.
        public var assistantInvestigator: Bool

        public init(coreChats: Bool = false, search: Bool = false, inspect: Bool = false,
                    diagnostics: Bool = false, hostTools: Bool = false, hostLog: Bool? = nil,
                    handoff: Bool = false, handoffPlan: Bool = false, crossReviewStart: Bool = false,
                    planReview: Bool = false,
                    backlogRead: Bool = false, backlogWrite: Bool = false,
                    appState: Bool = false, scheduleWrite: Bool = false,
                    codingWorker: Bool = false, chatArchive: Bool = false, chatControl: Bool = false,
                    coordinator: Bool = false, autonomySelfCheck: Bool = false, autoArchiveControl: Bool = false, coldOffloadControl: Bool = false,
                    batchPool: Bool = false, settingsProposals: Bool = false, assistantInvestigator: Bool = false) {
            self.coreChats = coreChats
            self.search = search
            self.inspect = inspect
            self.diagnostics = diagnostics
            self.hostLog = hostLog ?? hostTools
            self.hostRestart = hostTools
            self.handoff = handoff
            self.handoffPlan = handoffPlan
            self.crossReviewStart = crossReviewStart
            self.planReview = planReview
            self.backlogRead = backlogRead
            self.backlogWrite = backlogWrite
            self.appState = appState
            self.scheduleWrite = scheduleWrite
            self.codingWorker = codingWorker
            self.chatArchive = chatArchive
            self.autoArchiveControl = autoArchiveControl
            self.coldOffloadControl = coldOffloadControl
            self.chatControl = chatControl
            self.coordinator = coordinator
            self.autonomySelfCheck = autonomySelfCheck
            self.batchPool = batchPool
            self.settingsProposals = settingsProposals
            self.assistantInvestigator = assistantInvestigator
        }

        /// Every tool of an ordinary chat; `assistantInvestigator` replaces most of them, so it is not here.
        public static let all = Capabilities(coreChats: true, search: true, inspect: true,
                                             diagnostics: true, hostTools: true,
                                             handoff: true, handoffPlan: true, crossReviewStart: true,
                                             planReview: true,
                                             backlogRead: true, backlogWrite: true,
                                             appState: true, scheduleWrite: true,
                                             codingWorker: true, chatArchive: true, chatControl: true, autonomySelfCheck: true, autoArchiveControl: true, coldOffloadControl: true,
                                             batchPool: true, settingsProposals: true)

        public var isEmpty: Bool {
            !(coreChats || search || inspect || diagnostics || hostLog || hostRestart || handoff || handoffPlan || crossReviewStart || planReview || backlogRead || backlogWrite || appState || scheduleWrite || codingWorker || chatArchive || autoArchiveControl || coldOffloadControl || chatControl || autonomySelfCheck || batchPool || settingsProposals || assistantInvestigator)
        }

        /// Derives enabled capabilities from `ChatDirectoryRuntime/server.py` argv (including `--plan-review`).
        public static func from(serverArguments args: [String]) -> Capabilities {
            func value(after flag: String) -> String? {
                guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
                let value = args[index + 1]
                return value.isEmpty ? nil : value
            }
            let hasSnapshot = value(after: Flag.snapshot) != nil
            let hasIndex = value(after: Flag.index) != nil
            let hasRoot = value(after: Flag.root) != nil
            let hasReferences = value(after: Flag.references) != nil
            let hasChat = value(after: Flag.chat) != nil
            let hasDiagnostics = value(after: Flag.diagnosticsProject) != nil
            let hasHost = hasDiagnostics && value(after: Flag.hostApp) != nil && value(after: Flag.logSubsystem) != nil
            let hasHandoff = value(after: Flag.handoffInbox) != nil && hasChat && (hasSnapshot || hasRoot)
            let hasHandoffPlan = value(after: Flag.handoffPlans) != nil && hasHandoff && hasRoot
            let hasCrossReviewStart = value(after: Flag.crossReviewInbox) != nil && hasChat
            let hasPlanReview = value(after: Flag.planReview) != nil
            let hasBacklogRead = value(after: Flag.backlogProject) != nil
            let hasBacklogWrite = hasBacklogRead && args.contains(Flag.backlogAllowWrites)
            let hasAppState = hasRoot && !hasReferences && args.contains(Flag.appState)
            let hasScheduleWrite = hasAppState && value(after: Flag.scheduleControl) != nil
            let hasCodingWorker = value(after: Flag.codingWorker) != nil && hasChat
            let hasChatArchive = value(after: Flag.chatArchive) != nil && hasChat
            let hasAutoArchiveControl = hasAppState && value(after: Flag.autoArchiveControl) != nil && hasChat
            let hasColdOffloadControl = hasAppState && value(after: Flag.coldOffloadControl) != nil && hasChat
            let hasSettingsProposals = hasAppState && value(after: Flag.settingsProposalsDir) != nil && hasChat
            let hasChatControl = value(after: Flag.chatControl) != nil && value(after: Flag.chatControlToken) != nil && hasChat
            let hasAutonomySelfCheck = hasHost && !args.contains(Flag.noRestart) && !hasReferences && !args.contains(Flag.coordinator)
                && value(after: Flag.autonomySelfCheck) != nil
            let hasBatchPool = value(after: Flag.batchPool) != nil && hasChat && !hasReferences && !args.contains(Flag.coordinator)
            // The server ignores every other flag then, and does not start without the folder.
            if args.contains(Flag.assistantInvestigator) {
                return Capabilities(coreChats: hasSnapshot, search: hasIndex, inspect: hasRoot, diagnostics: hasDiagnostics, hostLog: hasHost,
                                    backlogRead: hasBacklogRead, assistantInvestigator: value(after: Flag.assistantInvestigator) != nil)
            }
            return Capabilities(coreChats: hasSnapshot, search: hasIndex, inspect: hasRoot,
                                diagnostics: hasDiagnostics,
                                hostTools: hasHost && !args.contains(Flag.noRestart) && !args.contains(Flag.poolNoRestart), hostLog: hasHost,
                                handoff: hasHandoff,
                                handoffPlan: hasHandoffPlan,
                                crossReviewStart: hasCrossReviewStart,
                                planReview: hasPlanReview,
                                backlogRead: hasBacklogRead,
                                backlogWrite: hasBacklogWrite,
                                appState: hasAppState,
                                scheduleWrite: hasScheduleWrite,
                                codingWorker: hasCodingWorker,
                                chatArchive: hasChatArchive,
                                chatControl: hasChatControl,
                                coordinator: args.contains(Flag.coordinator),
                                autonomySelfCheck: hasAutonomySelfCheck,
                                autoArchiveControl: hasAutoArchiveControl,
                                coldOffloadControl: hasColdOffloadControl,
                                batchPool: hasBatchPool,
                                settingsProposals: hasSettingsProposals)
        }
    }

    /// The MCP server's command line for one chat. `snapshot` adds `list_chats` and `read_chat`; `index` adds the
    /// full-text search tools; `recipe` makes the server hand its search instructions to a chat-search chat; `root`
    /// (the app's data folder) adds `inspect_chat`, limited to the chats in `references` when that file is given;
    /// `handoffInbox` adds `list_projects` and `prepare_handoff` (confirmation card only, never auto-launches);
    /// `autoArchiveControlDir` adds `configure_auto_archive` next to the `appState` tools, never without them;
    /// `coldOffloadControlDir` adds `cold_offload` under the same condition;
    /// `settingsProposalsDir`, the chat's own proposal folder, adds `propose_settings_change` under the same condition;
    /// `chatArchiveDir` adds `archive_chat` and `unarchive_chat` and is given only to the Overview coordinator;
    /// `chatControl` adds the coordinator's tools that act on other chats: their request folder and the file with its token;
    /// `noRestart` keeps the host's `app_log` without `request_app_restart` (scheduled runs);
    /// `poolNoRestart` removes `request_app_restart` and keeps the autonomy self-check;
    /// `autonomySelfCheckDir` adds `run_autonomy_self_check` next to the host tools, never with `noRestart`;
    /// `batchPoolDir` adds `park_branch`, never for the coordinator or with `references`;
    /// `assistantInvestigatorDir` makes the server read-only for one project (use `assistantInvestigatorArguments`);
    /// `coordinator` gives that chat short defaults in `list_backlog` and `inspect_chat`, and its role in the system prompt.
    public static func serverArguments(script: String, snapshot: String?, chat: String, index: String? = nil, recipe: String? = nil,
                                       root: String? = nil, references: String? = nil, diagnosticsProject: String? = nil,
                                       host: HostApplication? = nil, noRestart: Bool = false, poolNoRestart: Bool = false, handoffInbox: String? = nil,
                                       handoffPlans: String? = nil, crossReviewInbox: String? = nil,
                                       backlog: BacklogConfiguration? = nil,
                                       appState: Bool = false, scheduleControl: String? = nil,
                                       codingWorkerDir: String? = nil,
                                       chatArchiveDir: String? = nil,
                                       autoArchiveControlDir: String? = nil,
                                       coldOffloadControlDir: String? = nil,
                                       chatControl: (directory: String, tokenFile: String)? = nil,
                                       coordinator: Bool = false,
                                       autonomySelfCheckDir: String? = nil,
                                       batchPoolDir: String? = nil,
                                       settingsProposalsDir: String? = nil,
                                       assistantInvestigatorDir: String? = nil,
                                       maxObservationBytes: Int? = nil) -> [String] {
        var diagnostics: [String] = []
        if let diagnosticsProject {
            diagnostics = [Flag.diagnosticsProject, diagnosticsProject, Flag.language, L10n.language.rawValue] 
                + (host.map { $0.arguments + (noRestart ? [Flag.noRestart] : []) + (poolNoRestart ? [Flag.poolNoRestart] : []) } ?? [])
        }
        let includeAppState = appState && root != nil && references == nil
        let includeSelfCheck = diagnosticsProject != nil && host != nil && !noRestart && references == nil && !coordinator
        let includeScheduleControl = includeAppState ? scheduleControl : nil
        return [script] + (snapshot.map { [Flag.snapshot, $0] } ?? []) + [Flag.chat, chat] + (index.map { [Flag.index, $0] } ?? []) + diagnostics
            + (recipe.map { [Flag.recipe, $0] } ?? []) + (root.map { [Flag.root, $0] } ?? []) + (references.map { [Flag.references, $0] } ?? [])
            + (handoffInbox.map { [Flag.handoffInbox, $0] } ?? [])
            + (handoffPlans.map { [Flag.handoffPlans, $0] } ?? [])
            + (crossReviewInbox.map { [Flag.crossReviewInbox, $0] } ?? [])
            + (backlog?.arguments ?? [])
            + (includeAppState ? [Flag.appState] : [])
            + (includeScheduleControl.map { [Flag.scheduleControl, $0] } ?? [])
            + (codingWorkerDir.map { [Flag.codingWorker, $0] } ?? [])
            + (chatArchiveDir.map { [Flag.chatArchive, $0] } ?? [])
            + (includeAppState ? autoArchiveControlDir.map { [Flag.autoArchiveControl, $0] } ?? [] : [])
            + (includeAppState ? coldOffloadControlDir.map { [Flag.coldOffloadControl, $0] } ?? [] : [])
            + (includeAppState ? settingsProposalsDir.map { [Flag.settingsProposalsDir, $0] } ?? [] : [])
            + (chatControl.map { [Flag.chatControl, $0.directory, Flag.chatControlToken, $0.tokenFile] } ?? [])
            + (coordinator ? [Flag.coordinator] : [])
            + (includeSelfCheck ? autonomySelfCheckDir.map { [Flag.autonomySelfCheck, $0] } ?? [] : [])
            + (references == nil && !coordinator ? batchPoolDir.map { [Flag.batchPool, $0] } ?? [] : [])
            + (assistantInvestigatorDir.map { [Flag.assistantInvestigator, $0] } ?? [])
            + (maxObservationBytes.map { [Flag.maxObservationBytes, String($0)] } ?? [])
    }

    /// The server of an assistant that investigates one project: it reads that project's chats, backlog, log and git history
    /// and has no tool that writes. The backlog comes without the hub, which holds other projects.
    static func assistantInvestigatorArguments(script: String, investigatorDir: String, snapshot: String, index: String, root: String,
                                               projectPath: String, projectName: String, host: HostApplication? = nil,
                                               maxObservationBytes: Int = coordinatorObservationBudgetBytes) -> [String] {
        serverArguments(script: script, snapshot: snapshot, chat: "", index: index, root: root, diagnosticsProject: projectPath,
                        host: host, noRestart: true, backlog: .init(projectPath: projectPath, projectName: projectName),
                        assistantInvestigatorDir: investigatorDir, maxObservationBytes: maxObservationBytes)
    }
    /// The same for one of the projects that the assistant works in; nil for every other one.
    public static func assistantInvestigatorArguments(script: String, investigatorDir: String, snapshot: String, index: String, root: String,
                                                      project: Project, enabledProjects: Set<UUID>, host: HostApplication? = nil,
                                                      maxObservationBytes: Int = coordinatorObservationBudgetBytes) -> [String]? {
        guard !project.isRemoved, enabledProjects.contains(project.id) else { return nil }
        return assistantInvestigatorArguments(script: script, investigatorDir: investigatorDir, snapshot: snapshot, index: index, root: root,
                                              projectPath: project.path, projectName: project.name, host: host, maxObservationBytes: maxObservationBytes)
    }

    /// The running app as the diagnostics server sees it: its executable and log subsystem. Present only when the app
    /// bundle lies inside the chat's project, so `app_log` and `request_app_restart` reach only chats that work on the
    /// running app itself. Decided by the app from its own bundle, never from agent input; the server checks it again.
    public struct HostApplication: Equatable, Sendable {
        public let executable: String
        public let subsystem: String
        public var arguments: [String] { [Flag.hostApp, executable, Flag.logSubsystem, subsystem] }
    }
    /// The app's unified-log subsystem (`AppLog.subsystem`).
    public static let logSubsystem = Perf.subsystem

    /// `bundle` and `executable` are the running app's (`Bundle.main.bundleURL`, `Bundle.main.executableURL`); injected
    /// so tests can pass their own. The executable path keeps the bundle path as the app sees it: the restart request
    /// names that path, and the running app listens for exactly it.
    public static func hostApplication(bundle: URL, executable: URL?, project: String, subsystem: String = logSubsystem) -> HostApplication? {
        guard bundle.isFileURL, bundle.pathExtension == "app", let executable, executable.isFileURL, !project.isEmpty else { return nil }
        let standardized = bundle.standardizedFileURL
        let name = executable.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..",
              executable.standardizedFileURL.path == standardized.appendingPathComponent("Contents/MacOS/\(name)").path else { return nil }
        let root = URL(fileURLWithPath: project).resolvingSymlinksInPath().standardizedFileURL.path
        let real = standardized.resolvingSymlinksInPath().path
        let insideProject = root != "/" && real.hasPrefix(root + "/")
        let insideWorktreeMain = !insideProject && (worktreeMainRoot(for: root).map { $0 != "/" && real.hasPrefix($0 + "/") } ?? false)
        guard insideProject || insideWorktreeMain else { return nil }
        return HostApplication(executable: standardized.appendingPathComponent("Contents/MacOS/\(name)").path, subsystem: subsystem)
    }

    /// Resolves the main repository root for a linked git worktree, verified bidirectionally so an unrelated project cannot
    /// spoof a `.git` file pointing into another repository: `<project>/.git` must point to `<main>/.git/worktrees/<name>`
    /// AND `<main>/.git/worktrees/<name>/gitdir` must point back to `<project>/.git`.
    public static func worktreeMainRoot(for projectRoot: String, manager: FileManager = .default) -> String? {
        let dotGit = URL(fileURLWithPath: projectRoot).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: dotGit.path, isDirectory: &isDirectory), !isDirectory.boolValue,
              let data = try? Data(contentsOf: dotGit), data.count <= 4096,
              let text = String(data: data, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return nil }
        let worktreeGitDir = (raw.hasPrefix("/")
            ? URL(fileURLWithPath: raw)
            : URL(fileURLWithPath: projectRoot).appendingPathComponent(raw)).resolvingSymlinksInPath().standardizedFileURL
        let backPointer = worktreeGitDir.appendingPathComponent("gitdir")
        guard let backData = try? Data(contentsOf: backPointer), backData.count <= 4096,
              let backRaw = String(data: backData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !backRaw.isEmpty else { return nil }
        let backURL = (backRaw.hasPrefix("/")
            ? URL(fileURLWithPath: backRaw)
            : worktreeGitDir.appendingPathComponent(backRaw)).resolvingSymlinksInPath().standardizedFileURL
        guard backURL.path == dotGit.resolvingSymlinksInPath().standardizedFileURL.path else { return nil }
        let commonDir: URL
        let commonFile = worktreeGitDir.appendingPathComponent("commondir")
        if let commonData = try? Data(contentsOf: commonFile), commonData.count <= 4096,
           let commonRaw = String(data: commonData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !commonRaw.isEmpty {
            commonDir = (commonRaw.hasPrefix("/")
                ? URL(fileURLWithPath: commonRaw)
                : worktreeGitDir.appendingPathComponent(commonRaw)).resolvingSymlinksInPath().standardizedFileURL
        } else {
            guard worktreeGitDir.deletingLastPathComponent().lastPathComponent == "worktrees" else { return nil }
            commonDir = worktreeGitDir.deletingLastPathComponent().deletingLastPathComponent()
        }
        guard commonDir.lastPathComponent == ".git" else { return nil }
        return commonDir.deletingLastPathComponent().path
    }

    /// True when `projectPath` (or its verified git worktree main root) contains `scripts/verify-project.py`.
    public static func supportsVerifyBuild(projectPath: String, manager: FileManager = .default) -> Bool {
        guard !projectPath.isEmpty else { return false }
        let check: (String) -> Bool = { root in
            let script = URL(fileURLWithPath: root).appendingPathComponent("scripts/verify-project.py").path
            var isDirectory: ObjCBool = false
            return manager.fileExists(atPath: script, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        if check(projectPath) { return true }
        if let mainRoot = worktreeMainRoot(for: projectPath, manager: manager) {
            return check(mainRoot)
        }
        return false
    }
}
