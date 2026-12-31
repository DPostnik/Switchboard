import AgentContract
@testable import ClaudeAdapter
@testable import CodexAdapter
import Foundation
import Testing
@testable import AppCore
@testable import AppUI
import TestSupport

/// A temporary repository plus a temporary worktree root; worktrees are never created in real repositories.
private struct Sandbox: Sendable {
    let folder: URL
    let repo: URL
    let root: URL
    let git = GitRunner()
    var engine: GitWorktrees { GitWorktrees(root: root) }

    static func make(name: String = "Мой проект") async throws -> Sandbox {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("worktrees-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // The real path, as git reports it (/private/var, not /var).
        let real = realpath(base.path, nil)
        defer { free(real) }
        let folder = URL(fileURLWithPath: real.map { String(cString: $0) } ?? base.path)
        let sandbox = Sandbox(folder: folder, repo: folder.appendingPathComponent(name), root: folder.appendingPathComponent("root"))
        try FileManager.default.createDirectory(at: sandbox.repo.appendingPathComponent("app"), withIntermediateDirectories: true)
        try Data("one\n".utf8).write(to: sandbox.repo.appendingPathComponent("app/tracked.txt"))
        try await sandbox.run("init", "-q", "-b", "main")
        try await sandbox.run("add", "-A")
        try await sandbox.run("commit", "-q", "--no-verify", "-m", "initial")
        return sandbox
    }

    @discardableResult func run(_ arguments: String..., in directory: String? = nil) async throws -> String {
        let result = try await git.run(["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                                        "-c", "core.hooksPath=/dev/null"] + arguments, in: directory ?? repo.path)
        #expect(result.succeeded, "git \(arguments.joined(separator: " ")): \(result.errors)")
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func branches() async throws -> [String] {
        try await run("for-each-ref", "--format=%(refname:short)", "refs/heads/").split(separator: "\n").map(String.init)
    }

    func remove() {
        _ = try? FileManager.default.removeItem(at: folder)
    }
}

@Test func worktreeSlugsTransliterateAndStayShort() {
    #expect(GitWorktrees.slug("Починить сборку") == "pochinit-sborku")
    #expect(GitWorktrees.slug("Щука и ёжик: Fix the BUILD!") == "shchuka-i-ezhik-fix-the-build")
    #expect(GitWorktrees.slug("Café déjà vu") == "cafe-deja-vu")
    #expect(GitWorktrees.slug("  ---  ") == "")
    #expect(GitWorktrees.slug("Мой проект") == "moy-proekt")
    let long = GitWorktrees.slug("Очень длинное название чата про исправление сборки приложения и тестов")
    #expect(long.count <= GitWorktrees.slugLimit)
    #expect(!long.hasSuffix("-") && !long.contains(" "))
    #expect(long.hasPrefix("ochen-dlinnoe-nazvanie"))
    #expect(GitWorktrees.temporarySlug().range(of: "^chat-[0-9a-f]{6}$", options: .regularExpression) != nil)
    #expect(GitWorktrees.uniqueBranch("fix", existing: []) == "switchboard/fix")
    #expect(GitWorktrees.uniqueBranch("fix", existing: ["switchboard/fix", "switchboard/fix-2"]) == "switchboard/fix-3")
    #expect(GitWorktrees.uniqueBranch("", existing: []) == "switchboard/chat")
}

@Test func worktreeListParsesPorcelain() {
    let text = "worktree /repo\nHEAD abc\nbranch refs/heads/main\n\nworktree /wt/one\nHEAD def\ndetached\n\nworktree /bare\nbare\n"
    #expect(GitWorktrees.parseList(text) == [.init(path: "/repo", branch: "main"), .init(path: "/wt/one", branch: nil),
                                             .init(path: "/bare", branch: nil, bare: true)])
}

@Test func worktreeIsCreatedFromTheProjectBranchWithoutSpaces() async throws {
    let sandbox = try await Sandbox.make()
    defer { sandbox.remove() }
    let worktree = try await sandbox.engine.create(projectPath: sandbox.repo.path)
    let branch = try #require(worktree.branch)
    #expect(branch.range(of: "^switchboard/chat-[0-9a-f]{6}$", options: .regularExpression) != nil)
    #expect(worktree.path == sandbox.root.appendingPathComponent("moy-proekt").appendingPathComponent(String(branch.dropFirst("switchboard/".count))).path)
    #expect(!worktree.path.contains(" "))
    #expect(worktree.subfolder == nil && worktree.existing == nil && worktree.branchSettled == nil)
    #expect(worktree.workingDirectory == worktree.path)
    #expect(FileManager.default.fileExists(atPath: worktree.path + "/app/tracked.txt"))
    #expect(try await sandbox.run("symbolic-ref", "--short", "HEAD", in: worktree.path) == branch)
    #expect(try await sandbox.run("rev-parse", "HEAD", in: worktree.path) == sandbox.run("rev-parse", "main"))
    // The project folder stays on its branch.
    #expect(try await sandbox.run("symbolic-ref", "--short", "HEAD") == "main")
    #expect(sandbox.engine.contains(worktree.path))
    // The repository's other worktrees are offered as existing ones; the project's own checkout is not.
    let listed = try await sandbox.engine.list(projectPath: sandbox.repo.path)
    #expect(listed.map(\.branch) == [branch])
    #expect(listed.first?.existing == true)
}

@Test func worktreeOfASubfolderProjectWorksInTheSameSubfolder() async throws {
    let sandbox = try await Sandbox.make(name: "repo")
    defer { sandbox.remove() }
    // A detached HEAD bases the worktree on the commit.
    try await sandbox.run("checkout", "-q", "--detach")
    let worktree = try await sandbox.engine.create(projectPath: sandbox.repo.appendingPathComponent("app").path)
    #expect(worktree.subfolder == "app")
    #expect(worktree.workingDirectory == worktree.path + "/app")
    #expect(FileManager.default.fileExists(atPath: worktree.workingDirectory + "/tracked.txt"))
}

@Test func worktreeCreationReportsGitFailures() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("plain-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("root-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: root) }
    await #expect(throws: GitWorktrees.Failure.self) { try await GitWorktrees(root: root).create(projectPath: folder.path) }
    #expect(!FileManager.default.fileExists(atPath: root.path))
    // A repository without commits has nothing to branch from.
    #expect(try await GitRunner().run(["init", "-q"], in: folder.path).succeeded)
    await #expect(throws: GitWorktrees.Failure.self) { try await GitWorktrees(root: root).create(projectPath: folder.path) }
}

@Test func worktreeBranchIsRenamedOnceToAUniqueTitleSlug() async throws {
    let sandbox = try await Sandbox.make()
    defer { sandbox.remove() }
    try await sandbox.run("branch", "switchboard/pochinit-sborku")
    let worktree = try await sandbox.engine.create(projectPath: sandbox.repo.path)
    let (renamed, problem) = await sandbox.engine.settleBranch(worktree, title: "Починить сборку")
    #expect(problem == nil)
    #expect(renamed.branch == "switchboard/pochinit-sborku-2")
    #expect(renamed.branchSettled == true)
    #expect(try await sandbox.run("symbolic-ref", "--short", "HEAD", in: worktree.path) == "switchboard/pochinit-sborku-2")
    // Once only: a later title changes nothing.
    let again = await sandbox.engine.settleBranch(renamed, title: "Другое название")
    #expect(again.worktree == renamed)
    #expect(try await sandbox.branches().contains("switchboard/pochinit-sborku-2"))

    // A branch with an upstream keeps its name; so does a picked existing worktree.
    let tracked = try await sandbox.engine.create(projectPath: sandbox.repo.path)
    try await sandbox.run("branch", "--set-upstream-to=main", tracked.branch!, in: tracked.path)
    let kept = await sandbox.engine.settleBranch(tracked, title: "Новая ветка")
    #expect(kept.worktree.branch == tracked.branch && kept.worktree.branchSettled == true)
    var picked = try await sandbox.engine.create(projectPath: sandbox.repo.path)
    picked.existing = true
    #expect(await sandbox.engine.settleBranch(picked, title: "Новая ветка").worktree.branch == picked.branch)
}

@Test func worktreeRemovalKeepsChangesAndNeverLeavesTheRoot() async throws {
    let sandbox = try await Sandbox.make()
    defer { sandbox.remove() }
    let dirty = try await sandbox.engine.create(projectPath: sandbox.repo.path)
    try Data("draft".utf8).write(to: URL(fileURLWithPath: dirty.path).appendingPathComponent("new.txt"))
    guard case .keptWithChanges = await sandbox.engine.remove(dirty, projectPath: sandbox.repo.path) else {
        Issue.record("A worktree with changes must be kept"); return
    }
    #expect(FileManager.default.fileExists(atPath: dirty.path + "/new.txt"))

    let clean = try await sandbox.engine.create(projectPath: sandbox.repo.path)
    #expect(await sandbox.engine.remove(clean, projectPath: sandbox.repo.path) == .removed)
    #expect(!FileManager.default.fileExists(atPath: clean.path))
    #expect(try await sandbox.branches().contains(clean.branch!)) // The branch is never deleted.

    // Outside the root: the project itself, the root's own folders and `..` escapes are refused before git runs.
    let outside = ChatWorktree(path: sandbox.repo.path, branch: "main")
    guard case .refused = await sandbox.engine.remove(outside, projectPath: sandbox.repo.path) else {
        Issue.record("A path outside the root must be refused"); return
    }
    #expect(FileManager.default.fileExists(atPath: sandbox.repo.path + "/app/tracked.txt"))
    #expect(!sandbox.engine.contains(sandbox.root.path))
    #expect(!sandbox.engine.contains(sandbox.root.appendingPathComponent("moy-proekt").path))
    #expect(!sandbox.engine.contains(sandbox.root.path + "/moy-proekt/../../" + sandbox.repo.lastPathComponent))
    #expect(!sandbox.engine.contains("relative/path"))
}

@Test func chatWorkingDirectoryFollowsItsWorktree() throws {
    let project = Project(path: "/tmp/project")
    var chat = Chat(id: "chat", projectID: project.id, title: "Chat", model: "")
    #expect(chat.workingDirectory(in: project) == "/tmp/project")
    chat.worktree = ChatWorktree(path: "/tmp/wt/project/chat-abcdef", branch: "switchboard/chat-abcdef")
    #expect(chat.workingDirectory(in: project) == "/tmp/wt/project/chat-abcdef")
    chat.worktree?.subfolder = "app"
    #expect(chat.workingDirectory(in: project) == "/tmp/wt/project/chat-abcdef/app")
    // The engines take the worktree as the chat's project root: writable for Codex, inside the project for Claude.
    let role = AgentRoleCatalog.preset(AgentRoleID.developer)
    let codex = role.profile(for: project).codexTurnParameters(projectPath: chat.workingDirectory(in: project))
    #expect(codex["sandboxPolicy"]?["writableRoots"].array.first?.string == "/tmp/wt/project/chat-abcdef/app")
    #expect(ClaudeIntegration.isWithinProject("/tmp/wt/project/chat-abcdef/app/main.swift", cwd: chat.workingDirectory(in: project)))
    #expect(!ClaudeIntegration.isWithinProject("/tmp/project/main.swift", cwd: chat.workingDirectory(in: project)))
}

@Test func chatsWithoutAWorktreeDecodeAsBefore() throws {
    let projectID = "00000000-0000-0000-0000-000000000001"
    let legacy = Data(#"{"projects":[{"id":"\#(projectID)","name":"legacy","path":"/tmp/legacy"}],"chats":[{"id":"c1","projectID":"\#(projectID)","title":"Old","model":"m","updated":0}],"model":""}"#.utf8)
    var state = try JSONDecoder().decode(SavedState.self, from: legacy)
    #expect(state.chats[0].worktree == nil)
    #expect(state.chats[0].workingDirectory(in: state.projects[0]) == "/tmp/legacy")
    var worktree = ChatWorktree(path: "/tmp/wt/legacy/chat-123456", branch: "switchboard/chat-123456", subfolder: "app")
    worktree.branchSettled = true
    state.chats[0].worktree = worktree
    let restored = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state))
    #expect(restored.chats[0].worktree == worktree)
}

@Test @MainActor func modelRoutesChatFoldersAndReusesTheNewChatWorktree() async throws {
    let sandbox = try await Sandbox.make()
    defer { sandbox.remove() }
    let data = sandbox.folder.appendingPathComponent("data")
    let model = WorkspaceModel(store: AppStore(file: data.appendingPathComponent("state.sqlite")),
                          jobStore: JobStore(file: data.appendingPathComponent("jobs.json")))
    model.worktrees = sandbox.engine
    let project = Project(path: sandbox.repo.path)
    model.state.projects = [project]
    let worktree = try await sandbox.engine.create(projectPath: project.path)
    var own = Chat(id: "own", projectID: project.id, title: "Own", model: "")
    own.worktree = worktree
    var shared = Chat(id: "shared", projectID: project.id, title: "Shared", model: "")
    shared.worktree = ChatWorktree(path: "/tmp/elsewhere", branch: "feature", existing: true)
    model.state.chats = [own, shared, Chat(id: "plain", projectID: project.id, title: "Plain", model: "")]
    #expect(model.workingDirectory(forChat: "own") == worktree.path)
    #expect(model.workingDirectory(forChat: "plain") == project.path)
    #expect(model.workingDirectory(forChat: "missing") == nil)
    #expect(model.trackedGitPaths == [project.path, worktree.path, "/tmp/elsewhere"])

    // A new chat's worktree is created once and reused by a send that did not go out.
    model.newChatWorkspaces[project.id] = .newWorktree
    let first = await model.worktreeForNewChat(project)
    #expect(!first.failed)
    let created = try #require(first.worktree)
    #expect(model.newChatWorkspaces[project.id] == .worktree(created))
    #expect(await model.worktreeForNewChat(project).worktree == created)
    model.consumeNewChatWorktree(created, project: project.id)
    #expect(model.newChatWorkspaces[project.id] == nil)
}

@Test func worktreeAddArgumentsEnableBoundedCheckoutWorkersWhenUnconfigured() async throws {
    let sandbox = try await Sandbox.make(name: "workers-test")
    defer { sandbox.remove() }
    let isolatedGit = GitRunner(environment: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"])
    let baseArgs = ["worktree", "add", "-b", "switchboard/chat-123456", "/tmp/wt", "main"]

    // Unconfigured checkout.workers: uses min(activeProcessorCount, 6) on macOS.
    let eightCore = GitWorktrees(root: sandbox.root, git: isolatedGit, processorCount: { 8 })
    let args8 = await eightCore.worktreeAddArguments(branch: "switchboard/chat-123456", path: "/tmp/wt", base: "main", in: sandbox.repo.path)
    #if os(macOS)
    #expect(args8 == ["-c", "checkout.workers=6"] + baseArgs)
    #else
    #expect(args8 == baseArgs)
    #endif

    let fourCore = GitWorktrees(root: sandbox.root, git: isolatedGit, processorCount: { 4 })
    let args4 = await fourCore.worktreeAddArguments(branch: "switchboard/chat-123456", path: "/tmp/wt", base: "main", in: sandbox.repo.path)
    #if os(macOS)
    #expect(args4 == ["-c", "checkout.workers=4"] + baseArgs)
    #else
    #expect(args4 == baseArgs)
    #endif

    let oneCore = GitWorktrees(root: sandbox.root, git: isolatedGit, processorCount: { 1 })
    let args1 = await oneCore.worktreeAddArguments(branch: "switchboard/chat-123456", path: "/tmp/wt", base: "main", in: sandbox.repo.path)
    #expect(args1 == baseArgs)

    // User/repo-configured checkout.workers is respected (no -c override).
    try await sandbox.run("config", "checkout.workers", "2")
    let configured = await eightCore.worktreeAddArguments(branch: "switchboard/chat-123456", path: "/tmp/wt", base: "main", in: sandbox.repo.path)
    #expect(configured == baseArgs)
}

@Test func worktreeAddArgumentsFallbackCleanlyOnConfigErrorOrTimeout() async throws {
    let sandbox = try await Sandbox.make(name: "workers-fallback")
    defer { sandbox.remove() }
    let baseArgs = ["worktree", "add", "-b", "switchboard/chat-abcdef", "/tmp/wt", "main"]

    // 1. Config command exits with non-1 error (exit 2 = invalid config)
    let failingGit = sandbox.folder.appendingPathComponent("fake-git-fail")
    try Data("#!\(fixturePython)\nimport sys\nsys.exit(2)\n".utf8).write(to: failingGit)
    try installFixtureExecutable(at: failingGit)
    let failEngine = GitWorktrees(root: sandbox.root, git: GitRunner(executable: failingGit.path, timeout: 5), processorCount: { 8 })
    let argsAfterError = await failEngine.worktreeAddArguments(branch: "switchboard/chat-abcdef", path: "/tmp/wt", base: "main", in: sandbox.repo.path)
    #expect(argsAfterError == baseArgs)

    // 2. Config command times out
    let slowGit = sandbox.folder.appendingPathComponent("fake-git-slow")
    try Data("#!\(fixturePython)\nimport time\ntime.sleep(5)\n".utf8).write(to: slowGit)
    try installFixtureExecutable(at: slowGit)
    let slowEngine = GitWorktrees(root: sandbox.root, git: GitRunner(executable: slowGit.path, timeout: 0.2), processorCount: { 8 })
    let argsAfterTimeout = await slowEngine.worktreeAddArguments(branch: "switchboard/chat-abcdef", path: "/tmp/wt", base: "main", in: sandbox.repo.path)
    #expect(argsAfterTimeout == baseArgs)
}

@Test @MainActor func archivingAndDeletingAWorktreeChatKeepsItsWorktree() async throws {
    let sandbox = try await Sandbox.make(name: "archive-wt")
    defer { sandbox.remove() }
    let data = sandbox.folder.appendingPathComponent("data")
    let model = WorkspaceModel(store: AppStore(file: data.appendingPathComponent("state.sqlite")),
                               jobStore: JobStore(file: data.appendingPathComponent("jobs.json")))
    model.worktrees = sandbox.engine
    let project = Project(path: sandbox.repo.path)
    model.state.projects = [project]
    let worktree = try await sandbox.engine.create(projectPath: project.path)
    let branch = try #require(worktree.branch)
    var chat = Chat(id: "worktree-chat", projectID: project.id, title: "Worktree chat", model: "")
    chat.worktree = worktree
    chat.scheduledRecord = UUID() // Archiving and deleting a scheduled-run record need no engine.
    model.state.chats = [chat]

    #expect(await model.setChatArchived(chat.id, archived: true, revealArchive: false))
    #expect(model.isArchived(chat.id))
    #expect(model.error == nil)
    #expect(FileManager.default.fileExists(atPath: worktree.path + "/app/tracked.txt"))

    await model.deleteChat(chat.id)
    #expect(model.state.chats.isEmpty)
    #expect(model.error == nil)
    #expect(FileManager.default.fileExists(atPath: worktree.path + "/app/tracked.txt"))
    #expect(try await sandbox.branches().contains(branch))
    #expect(try await sandbox.engine.list(projectPath: project.path).map(\.path) == [worktree.path])
}

// MARK: - Warm slots

/// Confirms everything and records the folders that the app names.
private actor WarmSlotAgent: AgentIntegration {
    nonisolated let events: AsyncStream<AgentEvent>
    private let sink: AsyncStream<AgentEvent>.Continuation
    private let connection: AgentConnectionID, context: AgentContext
    private var refusesRelocation = false
    private(set) var prepared: [String] = [], submitted: [String] = [], relocated: [String] = [], idleReleases = 0

    init(_ connection: AgentConnectionID) {
        self.connection = connection
        context = AgentContext(connection: connection, accountRevision: UUID())
        (events, sink) = AsyncStream.makeStream()
    }
    func refuseRelocation(_ value: Bool) { refusesRelocation = value }

    private var value: AgentDescriptor {
        AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: [.interactiveSessions],
                        permissions: AgentPermissionSupport(roleProfiles: true), routes: [.direct])
    }
    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> { .success(value) }
    func descriptor() async -> AgentResult<AgentDescriptor> { .success(value) }
    func disconnect() async {}
    func observe(sessions: [AgentSessionReference]) async {}
    func account() async -> AgentResult<AgentAccountInfo> { .success(.init(authenticated: true, plan: nil)) }
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> { .unavailable }
    func models() async -> AgentResult<[AgentModelInfo]> { .success([AgentModelInfo(id: "m", displayName: "M", defaultEffort: "low", efforts: ["low"])]) }
    func limits() async -> AgentResult<AccountLimits> { .rejected(.unsupported(.accountLimits)) }
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void> { .rejected(.unsupported(.toolRegistration)) }
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> {
        prepared.append(request.projectPath)
        return .success(request.session ?? .init(connection: connection, nativeID: "native-\(prepared.count)"))
    }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> {
        submitted.append(request.projectPath)
        return .success(.init(context: context, requestID: request.id, session: request.session, turnID: "turn-\(submitted.count)"))
    }
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> { .unavailable }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> { .unavailable }
    func rejectInteraction(_ id: UUID) async {}
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> { .success([]) }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .unavailable }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func relocate(_ session: AgentSessionReference, to directory: String, context: AgentContext) async -> AgentResult<Void> {
        guard !refusesRelocation else { return .rejected(.invalidInput) }
        relocated.append(directory)
        return .success(())
    }
    func releaseIdleWorkers() async { idleReleases += 1 }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> { .unavailable }
    func cancelGeneration(_ id: UUID) async {}
}

/// The app with a project that has a verification queue, two warm slots and one connected agent.
@MainActor private struct WarmSlotFixture {
    let sandbox: Sandbox, model: WorkspaceModel, agent: WarmSlotAgent, project: Project, connection: AgentConnectionID
    var pool: WorktreeSlotPool { model.warmSlotPool }

    static func with(_ body: (WarmSlotFixture) async throws -> Void) async throws {
        let sandbox = try await Sandbox.make(name: "desk")
        defer { sandbox.remove() }
        try FileManager.default.createDirectory(at: sandbox.repo.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try Data("#\n".utf8).write(to: sandbox.repo.appendingPathComponent("scripts/verify-project.py"))
        try await sandbox.run("add", "-A")
        try await sandbox.run("commit", "-q", "-m", "queue")
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        let agent = WarmSlotAgent(profile.connection), data = sandbox.folder.appendingPathComponent("data"), home = data.appendingPathComponent("agent")
        let model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
                                   store: AppStore(file: data.appendingPathComponent("state.sqlite")),
                                   capabilityLedger: CapabilityLedger(file: data.appendingPathComponent("ledger.sqlite")),
                                   summaryResources: nil, summaryHome: data.appendingPathComponent("claude"),
                                   jobStore: JobStore(file: data.appendingPathComponent("jobs.json")), hostResourceProvider: StaticHostResourceProvider())
        model.worktrees = sandbox.engine
        model.warmSlotStateRoot = sandbox.folder.appendingPathComponent("slots")
        model.warmSlotFreeDiskGB = { _ in 500 }
        model.hostResources.maxWarmWorktreeSlots = 2
        let project = Project(path: sandbox.repo.path)
        model.state.projects = [project]
        model.projectID = project.id
        await model.connect(profile.connection)
        try await body(WarmSlotFixture(sandbox: sandbox, model: model, agent: agent, project: project, connection: profile.connection))
    }

    func send(to id: String?, worktree: ChatWorktree? = nil) async -> DeliveryOutcome {
        await model.deliver(text: "Hello", project: project, threadID: id, localID: "local-user:" + UUID().uuidString,
                            selectedModel: "m", selectedEffort: "low", worktree: worktree)
    }
    /// The first message of a new chat, whose turn then ends.
    func newChat() async throws -> String {
        let known = Set(model.state.chats.map(\.id)), prepared = await model.worktreeForNewChat(project)
        #expect(!prepared.failed, "\(model.error ?? "")")
        #expect(await send(to: nil, worktree: prepared.worktree) == .accepted, "\(model.error ?? "")")
        let id = try #require(model.state.chats.first { !known.contains($0.id) }?.id)
        endTurn(id)
        model.chatID = nil
        return id
    }
    func endTurn(_ id: String) { model.runs[id] = ChatRunState() }
    func worktree(_ id: String) throws -> ChatWorktree { try #require(model.chat(id)?.worktree) }
    func owners() async throws -> [String] { try await pool.leases(projectPath: project.path).map { "\($0.slotIndex) \($0.ownerID)" } }
    func commit(_ name: String, in path: String) async throws {
        try Data(name.utf8).write(to: URL(fileURLWithPath: path).appendingPathComponent(name))
        try await sandbox.run("add", "-A", in: path)
        try await sandbox.run("commit", "-q", "-m", name, in: path)
    }
}

@Test @MainActor func newChatsOfAProjectWithAQueueStartInAWarmSlot() async throws {
    try await WarmSlotFixture.with { fixture in
        let model = fixture.model, project = fixture.project
        let plain = Project(path: fixture.sandbox.folder.path)
        #expect(model.effectiveNewChatWorkspace(for: plain) == .projectFolder && model.effectiveNewChatWorkspace(for: project) == .newWorktree)
        model.state.browserEnabled = true
        #expect(!WorkspaceToolbarButtons.showsBrowser(model))

        // A slot taken for a message that did not go out is used by the next attempt, also after a restart.
        let pending = try #require(await model.worktreeForNewChat(project).worktree)
        #expect(pending.poolSlotIndex == 0 && model.newChatWorkspaces[project.id] == .worktree(pending))
        model.newChatWorkspaces[project.id] = nil
        #expect(await model.worktreeForNewChat(project).worktree?.path == pending.path)

        let id = try await fixture.newChat()
        #expect(try fixture.worktree(id).path == pending.path && fixture.worktree(id).poolOwnerID == SlotOwnerID.chat(id))
        #expect(try await fixture.owners() == ["0 chat:\(id)"])
        #expect(await fixture.agent.submitted == [pending.path] && model.newChatWorkspaces[project.id] == nil)

        // The project folder is the user's choice for one chat.
        model.newChatWorkspaces[project.id] = .projectFolder
        #expect(WorkspaceToolbarButtons.showsBrowser(model))
        let inFolder = try await fixture.newChat()
        #expect(model.chat(inFolder)?.worktree == nil && model.effectiveNewChatWorkspace(for: project) == .newWorktree)

        // Slots are never offered as existing worktrees; other worktrees are.
        let own = try await fixture.sandbox.engine.create(projectPath: project.path)
        _ = await model.worktreeForNewChat(project)
        #expect(await model.existingWorktrees(project).map(\.branch) == [own.branch])
    }
}

@Test @MainActor func aFullDiskKeepsTheMessageOfANewChat() async throws {
    try await WarmSlotFixture.with { fixture in
        // The minimum of the hardware holds although an agent lowered the one in the file.
        fixture.model.hostResources.minFreeDiskGB = 10
        fixture.model.warmSlotFreeDiskGB = { _ in 15 }
        let prepared = await fixture.model.worktreeForNewChat(fixture.project)
        #expect(prepared.failed && prepared.worktree == nil && fixture.model.error?.contains("15") == true)
    }
}

@Test @MainActor func archivingGivesTheSlotBackAndRestoringReturnsToIt() async throws {
    try await WarmSlotFixture.with { fixture in
        let model = fixture.model, id = try await fixture.newChat(), before = try fixture.worktree(id)
        try await fixture.commit("work.txt", in: before.path)
        try Data("draft".utf8).write(to: URL(fileURLWithPath: before.path + "/draft.txt"))
        await model.archiveChats([id])
        #expect(model.isArchived(id), "\(model.error ?? "")")
        let archived = try fixture.worktree(id)
        #expect(archived.poolDetached == true && archived.poolSlotIndex == 0 && archived.branch == before.branch)
        #expect(try await fixture.owners().isEmpty)
        #expect(!model.isWorktreeMissing(forChat: id) && model.workingDirectory(forChat: id) == nil)
        #expect(await fixture.agent.idleReleases == 1 && !model.loadedThreads.contains(id))
        let rescue = try await fixture.sandbox.run("for-each-ref", "--format=%(refname)", "refs/switchboard/rescue")
        #expect(try await fixture.sandbox.run("show", rescue + ":draft.txt") == "draft")
        // Even without the folder the chat is not one with a deleted worktree.
        #expect(try await model.store.load().chats.first { $0.id == id }?.worktree?.poolDetached == true)

        #expect(await model.setChatArchived(id, archived: false, openRestored: false))
        #expect(try fixture.worktree(id).path == before.path && fixture.worktree(id).poolDetached == nil)
        #expect(FileManager.default.fileExists(atPath: before.path + "/work.txt"))
        // The same folder: the session stays where it was, and is attached again.
        #expect(await fixture.agent.relocated.isEmpty)
        #expect(await fixture.send(to: id) == .accepted)
        #expect(await fixture.agent.submitted == [before.path, before.path])
    }
}

@Test @MainActor func aChatWhoseSlotIsTakenMovesWithItsSession() async throws {
    try await WarmSlotFixture.with { fixture in
        let model = fixture.model, id = try await fixture.newChat(), before = try fixture.worktree(id)
        try await fixture.commit("work.txt", in: before.path)
        await model.releaseWarmSlot(forChat: id, onlyIfClean: true)
        #expect(try fixture.worktree(id).poolDetached == true)
        let other = try await fixture.newChat()
        #expect(try fixture.worktree(other).path == before.path)

        // The agent refuses the move: nothing is sent, the text stays, and the second slot is free again.
        await fixture.agent.refuseRelocation(true)
        #expect(await fixture.send(to: id) == .rejected)
        #expect(try fixture.worktree(id).poolDetached == true && model.draft(chatID: id) == "Hello" && !model.isChatBusy(id))
        #expect(try await fixture.owners() == ["0 chat:\(other)"])

        await fixture.agent.refuseRelocation(false)
        #expect(await fixture.send(to: id) == .accepted, "\(model.error ?? "")")
        let moved = try fixture.worktree(id)
        #expect(moved.poolSlotIndex == 1 && moved.poolDetached == nil && moved.branch == before.branch && FileManager.default.fileExists(atPath: moved.path + "/work.txt"))
        #expect(await fixture.agent.relocated == [moved.path])
        // Resumed and sent in the new folder.
        #expect(await fixture.agent.prepared.last == moved.path)
        #expect(await fixture.agent.submitted.last == moved.path)
        #expect(try await fixture.owners() == ["0 chat:\(other)", "1 chat:\(id)"])
    }
}

@Test @MainActor func onlyIdleFinishedOrAbandonedSlotsAreGivenBack() async throws {
    try await WarmSlotFixture.with { fixture in
        let model = fixture.model, path = fixture.project.path, id = try await fixture.newChat()
        let shipped = Date(), later = shipped.addingTimeInterval(3600), slot = try fixture.worktree(id)
        await model.releaseIdleShippedWarmSlots(now: later)
        #expect(try await fixture.owners() == ["0 chat:\(id)"])
        try await fixture.pool.markShipped(projectPath: path, ownerID: SlotOwnerID.chat(id), at: shipped)
        await model.releaseIdleShippedWarmSlots(now: shipped.addingTimeInterval(600))
        #expect(try fixture.worktree(id).poolDetached == nil)
        // A running turn and uncommitted changes keep the slot.
        model.runs[id, default: ChatRunState()].running = true
        await model.releaseIdleShippedWarmSlots(now: later)
        #expect(try fixture.worktree(id).poolDetached == nil)
        fixture.endTurn(id)
        let draft = URL(fileURLWithPath: slot.path + "/draft.txt")
        try Data("draft".utf8).write(to: draft)
        await model.releaseIdleShippedWarmSlots(now: later)
        #expect(try fixture.worktree(id).poolDetached == nil && FileManager.default.fileExists(atPath: draft.path))
        try FileManager.default.removeItem(at: draft)
        await model.releaseIdleShippedWarmSlots(now: later)
        #expect(try fixture.worktree(id).poolDetached == true)
        #expect(try await fixture.owners().isEmpty)

        // The slot of a chat that no longer exists comes back; a plan's slot stays, also when its chat is archived.
        _ = try await fixture.pool.acquire(projectPath: path, ownerID: SlotOwnerID.chat("gone"), maxSlots: 2, minFreeDiskGB: 1)
        let planSlot = try await fixture.pool.acquire(projectPath: path, ownerID: SlotOwnerID.plan("p"), maxSlots: 2, minFreeDiskGB: 1)
        var step = Chat(session: .init(connection: fixture.connection, nativeID: "step"), projectID: fixture.project.id, title: "Step", model: "m")
        step.worktree = planSlot
        model.state.chats.append(step)
        #expect(await model.setChatArchived(step.id, archived: true, revealArchive: false), "\(model.error ?? "")")
        await model.releaseIdleShippedWarmSlots(now: later)
        #expect(try await fixture.owners() == ["1 plan:p"] && fixture.worktree(step.id).poolDetached == nil)
    }
}

@Test @MainActor func aPlanBranchKeepsOneSlotUntilThePlanEnds() async throws {
    try await WarmSlotFixture.with { fixture in
        let model = fixture.model, project = fixture.project
        model.handoffPlansDirectory = fixture.sandbox.folder.appendingPathComponent("plans")
        model.handoffProposalDirectory = fixture.sandbox.folder.appendingPathComponent("cards")
        try FileManager.default.createDirectory(at: model.handoffPlansDirectory, withIntermediateDirectories: true)
        let source = Chat(session: .init(connection: fixture.connection, nativeID: "source"), projectID: project.id, title: "Source", model: "m")
        model.state.chats.append(source)
        var plan = HandoffPlan(sourceChatID: source.id, title: "Два шага", steps: (1...2).map {
            HandoffPlanStep(title: "Step \($0)", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do \($0)", status: .staged)
        }, deliveryPolicy: .planBranch)
        plan.createdAt = Date(timeIntervalSince1970: 1_000); plan.updatedAt = plan.createdAt
        let planID = plan.id, owner = "0 plan:" + plan.id
        @MainActor func save(_ plan: HandoffPlan) throws {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: planID, directory: model.handoffPlansDirectory))
            model.refreshHandoffPlans(); model.refreshHandoffProposals()
        }
        @MainActor func launch(_ index: Int) async throws -> Chat {
            let step = plan.steps[index]
            let chat = await model.launchHandoffProposal(HandoffPlan.deterministicProposalID(planID: planID, stepID: step.id), projectID: project.id, agent: fixture.connection, model: "m",
                                                         effort: "low", title: step.title, prompt: step.prompt, useWorktree: false, openAfterLaunch: false)
            let launched = try #require(chat, "\(model.error ?? "")")
            fixture.endTurn(launched.id)
            return launched
        }
        try save(plan)
        #expect(model.usesPlanBranch(plan))

        let first = try await launch(0), slot = try fixture.worktree(first.id)
        #expect(try await fixture.owners() == [owner])
        let started = try #require(model.handoffPlan(id: planID))
        #expect(started.planBranch == slot.branch && started.planWorktreePath == slot.path && slot.branch?.hasPrefix(GitWorktrees.branchPrefix + "plan-") == true)
        #expect(try await model.handoffPlanControl(for: planID).stepBaseSHAs[plan.steps[0].id] == fixture.sandbox.run("rev-parse", "HEAD"))
        try await fixture.commit("one.txt", in: slot.path)
        // An ignored file is not in any commit; the next step still finds it.
        try Data("*.log\n".utf8).write(to: URL(fileURLWithPath: fixture.sandbox.repo.path + "/.git/info/exclude"))
        try Data("notes".utf8).write(to: URL(fileURLWithPath: slot.path + "/notes.log"))

        // Archiving the first step's chat, and the periodic pass, leave the slot with the plan.
        #expect(await model.setChatArchived(first.id, archived: true, revealArchive: false), "\(model.error ?? "")")
        await model.releaseIdleShippedWarmSlots()
        #expect(try await fixture.owners() == [owner] && fixture.worktree(first.id).poolDetached == nil)

        plan = started
        plan.steps[0].status = .completed
        try save(plan)
        let second = try await launch(1)
        #expect(try fixture.worktree(second.id).path == slot.path && fixture.worktree(second.id).branch == slot.branch)
        #expect(["/one.txt", "/notes.log"].allSatisfy { FileManager.default.fileExists(atPath: slot.path + $0) })
        #expect(try await fixture.owners() == [owner])
        #expect(try await model.handoffPlanControl(for: planID).stepBaseSHAs[plan.steps[1].id] == fixture.sandbox.run("rev-parse", "HEAD", in: slot.path))

        // The finished plan gives the slot back, but not under a running turn.
        plan.steps[1].status = .completed
        try save(plan)
        model.runs[second.id, default: ChatRunState()].running = true
        await model.releasePlanWarmSlot(ifEnded: planID)
        #expect(try await fixture.owners() == [owner])
        fixture.endTurn(second.id)
        await model.releaseIdleShippedWarmSlots()
        #expect(try await fixture.owners().isEmpty && fixture.worktree(first.id).poolDetached == true && fixture.worktree(second.id).poolDetached == true)

        // A later message brings the branch back in a slot of the chat.
        #expect(await fixture.send(to: second.id) == .accepted, "\(model.error ?? "")")
        #expect(try await fixture.owners() == ["0 chat:" + second.id])
        #expect(try fixture.worktree(second.id).branch == slot.branch && FileManager.default.fileExists(atPath: slot.path + "/one.txt"))
    }
}

@Test @MainActor func cancellingAPlanGivesItsSlotBackAndAPolicyChangePausesIt() async throws {
    try await WarmSlotFixture.with { fixture in
        let model = fixture.model, project = fixture.project
        model.handoffPlansDirectory = fixture.sandbox.folder.appendingPathComponent("plans")
        model.handoffProposalDirectory = fixture.sandbox.folder.appendingPathComponent("cards")
        try FileManager.default.createDirectory(at: model.handoffPlansDirectory, withIntermediateDirectories: true)
        let plan = HandoffPlan(sourceChatID: "gone", title: "P", steps: (1...2).map {
            HandoffPlanStep(title: "Step \($0)", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do")
        }, deliveryPolicy: .planBranch)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
        model.refreshHandoffPlans()

        model.mutateHandoffPlanControl(for: plan.id) { $0.autoAdvanceEnabled = true; $0.planImmutableDigest = HandoffPlanAutoAdvance.planImmutableDigest(for: plan) }
        #expect(model.setHandoffPlanDeliveryPolicy(planID: plan.id, policy: .planBranch) && model.handoffPlanControl(for: plan.id).pausedReason == nil)
        #expect(model.setHandoffPlanDeliveryPolicy(planID: plan.id, policy: .perStep) && model.handoffPlanControl(for: plan.id).pausedReason == .planModified)
        #expect(model.handoffPlan(id: plan.id).map(model.usesPlanBranch) == false)
        #expect(model.setHandoffPlanDeliveryPolicy(planID: plan.id, policy: .planBranch))

        _ = try await model.planWorktree(for: plan.id, project: project, baseRef: nil)
        #expect(try await fixture.owners() == ["0 plan:" + plan.id])
        model.cancelHandoffPlan(plan.id)
        await model.releasePlanWarmSlot(ifEnded: plan.id)
        #expect(try await fixture.owners().isEmpty && !model.setHandoffPlanDeliveryPolicy(planID: plan.id, policy: .perStep))
    }
}

@Test func warmSlotFieldsAreOptionalInSavedChats() throws {
    let old = try JSONDecoder().decode(ChatWorktree.self, from: Data(#"{"path":"/r/p/slot-0","branch":"b"}"#.utf8))
    #expect(old == ChatWorktree(path: "/r/p/slot-0", branch: "b") && old.poolSlotIndex == nil && old.poolDetached == nil && old.shippedAt == nil)
    // The format before warm slots.
    struct EarlierWorktree: Decodable { var path: String, branch: String?, subfolder: String?, existing: Bool?, branchSettled: Bool? }
    var slot = old
    slot.poolSlotIndex = 0; slot.poolOwnerID = "chat:a"; slot.poolDetached = true; slot.shippedAt = Date()
    let data = try JSONEncoder().encode(slot)
    #expect(try JSONDecoder().decode(ChatWorktree.self, from: data) == slot)
    #expect(try JSONDecoder().decode(EarlierWorktree.self, from: data).path == "/r/p/slot-0")
}
