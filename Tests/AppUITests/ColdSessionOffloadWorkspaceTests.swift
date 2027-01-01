import AgentContract
import Foundation
import Testing
import TestSupport
@testable import AppCore
@testable import AppUI
@testable import ClaudeAdapter

/// Keeps one transcript per session in `folder` and records the calls in their order.
private actor ColdAgent: AgentIntegration {
    nonisolated let events: AsyncStream<AgentEvent>
    private let sink: AsyncStream<AgentEvent>.Continuation
    private let connection: AgentConnectionID, context: AgentContext, folder: URL
    private(set) var calls: [String] = []

    init(_ connection: AgentConnectionID, folder: URL) {
        self.connection = connection; self.folder = folder
        context = AgentContext(connection: connection, accountRevision: UUID())
        (events, sink) = AsyncStream.makeStream()
    }
    private var value: AgentDescriptor {
        AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: [.interactiveSessions, .contextCompaction],
                        permissions: AgentPermissionSupport(roleProfiles: true), routes: [.direct])
    }
    private func transcript(_ session: AgentSessionReference) -> URL { folder.appendingPathComponent(session.nativeID + ".jsonl") }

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
        calls.append("resume")
        return .success(request.session ?? .init(connection: connection, nativeID: "new"))
    }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> {
        calls.append("submit")
        return .success(.init(context: context, requestID: request.id, session: request.session, turnID: "turn-\(calls.count)"))
    }
    func compact(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { calls.append("compact"); return .success(()) }
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> { .unavailable }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> { .unavailable }
    func rejectInteraction(_ id: UUID) async {}
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> { .success([]) }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .unavailable }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { calls.append("delete"); return .success(()) }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> { .unavailable }
    func cancelGeneration(_ id: UUID) async {}

    func sessionOffloadPlan(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSessionOffloadPlan?> {
        let file = transcript(session)
        guard let data = try? Data(contentsOf: file) else { return .success(.init(files: [], hasSentHistory: true, isResumable: false)) }
        return .success(.init(files: [.init(url: file, archivePath: file.lastPathComponent, size: Int64(data.count), modified: .distantPast)],
                              hasSentHistory: true, isResumable: true))
    }
    func restoreOffloadedSession(_ session: AgentSessionReference, from directory: URL, context: AgentContext) async -> AgentResult<Void> {
        do { try FileManager.default.moveItem(at: directory.appendingPathComponent(session.nativeID + ".jsonl"), to: transcript(session)) } catch { return .unavailable }
        calls.append("restore")
        return .success(())
    }
    func removeOffloadedSessionFiles(_ session: AgentSessionReference, paths: [AgentSessionOffloadPlan.File], context: AgentContext) async -> AgentResult<Void> {
        for file in paths { try? FileManager.default.removeItem(at: file.url) }
        return .success(())
    }
}

/// The app with one chat that nobody used for 31 days, an exported key and a fake Drive.
@MainActor private struct ColdFixture {
    let root: URL, model: WorkspaceModel, agent: ColdAgent, project: Project
    let id = "cold-chat"
    var transcript: URL { root.appendingPathComponent("agent/native.jsonl") }
    var isLocal: Bool { FileManager.default.fileExists(atPath: transcript.path) }
    var state: ColdSessionState? { model.chat(id)?.coldSessionRef?.state }
    private var drive: URL { root.appendingPathComponent("rclone", isDirectory: true) }

    static func with(_ body: (ColdFixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cold-ui-" + UUID().uuidString, isDirectory: true)
        let home = root.appendingPathComponent("agent", isDirectory: true), work = root.appendingPathComponent("project", isDirectory: true)
        let drive = root.appendingPathComponent("rclone", isDirectory: true)
        for folder in [home, work, drive.appendingPathComponent("drive"), drive.appendingPathComponent("trash")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        // `fail`: Drive is offline. `hold`: every call waits until the file is gone; `held` says that one does.
        let script = #"""
        #!\#(fixturePython)
        import hashlib, json, os, pathlib, shutil, sys, time
        home = pathlib.Path(__file__).resolve().parent
        args = sys.argv[1:]
        while (home / 'hold').exists(): (home / 'held').touch(); time.sleep(0.02)
        if (home / 'fail').exists(): print('dial tcp: no such host', file=sys.stderr); sys.exit(1)
        def local(path): return pathlib.Path(path) if path.startswith('/') else home / 'drive' / path.split(':', 1)[1]
        def entry(file):
            data = file.read_bytes()
            return {'Path': file.name, 'Name': file.name, 'Size': len(data), 'IsDir': False, 'ID': str(file.stat().st_ino),
                    'ModTime': '2026-12-01T00:00:00.000000000Z', 'Hashes': {'md5': hashlib.md5(data).hexdigest()}}
        if args[0] == 'lsjson':
            path = home / 'trash' if '--drive-trashed-only' in args else local(args[1])
            if not path.exists(): print('ERROR : not found', file=sys.stderr); sys.exit(3)
            print(json.dumps(entry(path) if '--stat' in args else [entry(file) for file in path.iterdir() if file.is_file()]))
        elif args[0] == 'copyto':
            source, target = [local(path) for path in args[2:4]]
            if not source.exists(): print('ERROR : not found', file=sys.stderr); sys.exit(4)
            target.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(source, target)
        elif args[0] == 'deletefile': os.replace(local(args[1]), home / 'trash' / local(args[1]).name)
        elif args[:2] == ['backend', 'copyid']:
            shutil.copyfile(next(file for file in home.glob('*/**/*') if file.is_file() and str(file.stat().st_ino) == args[3]), args[4])
        else: sys.exit(2)
        """#
        let executable = drive.appendingPathComponent("rclone")
        try Data(script.utf8).write(to: executable)
        try installFixtureExecutable(at: executable)
        try Data("[switchboard-gdrive]\ntype = drive\n".utf8).write(to: root.appendingPathComponent("rclone.conf"))

        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        profile.traits.insert(.sessionOffload)
        let agent = ColdAgent(profile.connection, folder: home)
        let model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
                                   store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                                   capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                                   summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
                                   jobStore: JobStore(file: root.appendingPathComponent("jobs.json")), hostResourceProvider: StaticHostResourceProvider())
        let key = SQLiteBackupCrypto.generateKey(), stored = key.withUnsafeBytes { Data($0) }
        let keychain = SQLiteBackupKeychain(storage: .init(read: { $0 == .encryptionKey ? stored : nil }, write: { _, _ in }, exists: { $0 == .encryptionKey }))
        model.coldSessionManager = ColdSessionOffloadManager(dataRoot: root, keychain: keychain, rcloneExecutables: [executable])
        model.coldOffloadTransportBackoff = .zero
        model.coldOffloadControlDirectory = root.appendingPathComponent("cold-offload-control", isDirectory: true)
        model.coldRestoreRetryDelays = Array(repeating: .milliseconds(20), count: 3)
        let project = Project(path: work.path)
        model.state.projects = [project]
        model.state.sqliteBackup = SQLiteBackupConfig(keyExportConfirmedKeyID: SQLiteBackupCrypto.keyID(for: key))
        let fixture = ColdFixture(root: root, model: model, agent: agent, project: project)
        var chat = Chat(session: .init(connection: profile.connection, nativeID: "native"), projectID: project.id, title: "Old chat", model: "m")
        chat.id = fixture.id
        chat.updated = Date().addingTimeInterval(-31 * 24 * 3600)
        model.state.chats = [chat]
        try Data("transcript".utf8).write(to: fixture.transcript)
        // Not from `refreshBackupStatusNow`: it reads the Keychain of the user.
        var status = SQLiteBackupStatus(config: model.currentBackupConfig)
        status.googleDriveConfigured = true; status.keyExportConfirmed = true
        model.sqliteBackupStatus = status
        await model.connect(profile.connection)
        try await body(fixture)
        try? fixture.clear("hold")
        await model.stopColdSessionOffload()
    }

    /// Newer than the first chat, and in this order.
    func addOldChats(_ count: Int) throws {
        for index in 1...count {
            var chat = Chat(session: .init(connection: model.state.chats[0].nativeSession!.connection, nativeID: "native-\(index)"), projectID: project.id, title: "Old \(index)", model: "m")
            chat.id = "old-\(index)"
            chat.updated = Date().addingTimeInterval(-31 * 24 * 3600 + Double(index))
            model.state.chats.append(chat)
            try Data("transcript".utf8).write(to: root.appendingPathComponent("agent/native-\(index).jsonl"))
        }
    }
    var coldIDs: [String] { model.state.chats.filter { $0.coldSessionRef?.state == .cold }.map(\.id) }
    func set(_ name: String) throws { try Data().write(to: drive.appendingPathComponent(name)) }
    func clear(_ name: String) throws { try FileManager.default.removeItem(at: drive.appendingPathComponent(name)) }
    func files(_ folder: String) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: drive.path + "/" + folder)) ?? [] }
    func wait(_ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async throws {
        for _ in 0..<1200 { if await condition() { return }; try await Task.sleep(for: .milliseconds(25)) }
        Issue.record(what, sourceLocation: sourceLocation)
    }
    /// Until a call of rclone waits for the end of `hold`.
    func waitUntilHeld() async throws { try await wait("rclone was not called") { FileManager.default.fileExists(atPath: drive.appendingPathComponent("held").path) } }
    func goCold() async throws {
        try await model.offloadSession(forChat: id)
        #expect(state == .cold && !isLocal && model.offloadingChatIDs.isEmpty)
    }
    func send(_ text: String = "Hello") async -> DeliveryOutcome {
        await model.sendOrQueue(text, project: project, threadID: id, localID: "local-user:" + UUID().uuidString, model: "m", effort: "low")
    }
    func enqueue(_ text: String = "Queued") {
        model.state.queuedMessages = model.queuedMessages + [QueuedMessage(id: UUID().uuidString, threadID: id, projectID: project.id, text: text, model: "m", effort: "low")]
        model.resumeQueue(threadID: id)
    }
    var alerts: [String] { model.overviewCategories(projectID: nil).items(.attention).map(\.id) }
}

@MainActor struct ColdSessionOffloadWorkspaceTests {
    @Test func aMessageBringsTheSessionBackBeforeTheResume() async throws {
        try await ColdFixture.with { fixture in
            try await fixture.goCold()
            #expect(try await fixture.model.store.load().chats.first?.coldSessionRef?.state == .cold)
            #expect(await fixture.send() == .accepted, "\(fixture.model.error ?? "")")
            #expect(await fixture.agent.calls == ["restore", "resume", "submit"])
            #expect(fixture.state == .hot && fixture.isLocal && fixture.model.restoringChatIDs.isEmpty)
        }
    }

    @Test func aSecondMessageDuringTheCheckWaitsInTheQueue() async throws {
        try await ColdFixture.with { fixture in
            async let first = fixture.send("One")
            async let second = fixture.send("Two")
            #expect(await Set([first, second]) == [.accepted, .queued])
            #expect(await fixture.agent.calls == ["resume", "submit"])
            #expect(fixture.model.queue(for: fixture.id).count == 1)
        }
    }

    @Test func aFailedRestoreKeepsTheTextAndSendsNothing() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model
            try await fixture.goCold()
            try fixture.set("fail")
            model.updateDraft(chatID: fixture.id) { _ in "Draft" }
            #expect(await fixture.send() == .rejected)
            var draft = ""
            model.updateDraft(chatID: fixture.id) { draft = $0; return $0 }
            #expect(draft == "Draft\n\nHello" && model.error != nil && fixture.state == .cold)
            #expect(model.queuePauseOwner(threadID: fixture.id) == .appError && !model.isBusy(threadID: fixture.id) && !model.isSending(threadID: fixture.id) && model.restoringChatIDs.isEmpty)
            #expect(await !model.compactChat(fixture.id))
            #expect(await fixture.agent.calls.isEmpty)

            try fixture.clear("fail")
            #expect(await model.compactChat(fixture.id), "\(model.error ?? "")")
            #expect(await fixture.agent.calls == ["restore", "resume", "compact"])
        }
    }

    @Test func aQueueTriesAgainAndThenWaitsForTheUser() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model, id = fixture.id
            #expect(WorkspaceModel(agents: [], store: model.store, capabilityLedger: model.capabilityLedger, summaryResources: nil, summaryHome: fixture.root,
                                   jobStore: model.jobStore).coldRestoreRetryDelays == [.seconds(60), .seconds(300), .seconds(900)])
            try await fixture.goCold()
            try fixture.set("fail")
            fixture.enqueue()
            try await fixture.wait("not paused") { model.queuePauseOwner(threadID: id) == .coldRestore }
            #expect(model.coldRestoreRetries[id]?.failures == 4 && model.coldRestoreRetries[id]?.code == .network)
            #expect(model.queue(for: id).map(\.text) == ["Queued"] && fixture.alerts == ["cold-restore:" + id])
            #expect(model.queueWaitReason(for: id) == .queuePaused)
            #expect(await fixture.agent.calls.isEmpty)

            try fixture.clear("fail")
            await model.retryColdRestore(chatID: id)
            try await fixture.wait("not sent") { await fixture.agent.calls == ["restore", "resume", "submit"] }
            #expect(model.queue(for: id).isEmpty && fixture.alerts.isEmpty && model.coldRestoreRetries.isEmpty && model.state.queuePauseOwners?[id] == nil)
        }
    }

    @Test func aWaitingQueueDoesNotTryEarlyAndGoesOnWhenDriveAnswers() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model, id = fixture.id
            model.coldRestoreRetryDelays = [.seconds(3600)]
            try await fixture.goCold()
            try fixture.set("fail")
            fixture.enqueue()
            try await fixture.wait("no retry") { model.waitsForColdRestoreRetry(id) }
            #expect(await fixture.send("Second") == .queued)
            #expect(model.coldRestoreRetries[id]?.failures == 1 && model.queuePauseOwner(threadID: id) == nil && fixture.alerts.isEmpty)

            // The user's own pause survives.
            model.pauseQueue(id, owner: .user)
            try fixture.clear("fail")
            model.resumeAllColdRestores()
            #expect(model.queuePauseOwner(threadID: id) == .user && model.coldRestoreRetries.isEmpty)
            model.resumeQueue(threadID: id)
            try await fixture.wait("not sent") { await fixture.agent.calls == ["restore", "resume", "submit"] }

            // A pause that is left from an earlier run of the app.
            model.runs[id] = nil
            model.state.queuePauseOwners = [id: .coldRestore]
            model.resumeAllColdRestores()
            #expect(model.queuePauseOwner(threadID: id) == nil)
        }
    }

    @Test func aRestoreHoldsTheRestartAndNamesItsReason() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model, id = fixture.id
            try await fixture.goCold()
            #expect(!model.hasWorkOutsideArchiveSummaries && model.restartBlockers.allSatisfy { !$0.contains("Google Drive") })
            try fixture.set("hold")
            fixture.enqueue("One")
            try await fixture.waitUntilHeld()
            #expect(model.restoringChatIDs == [id] && model.queueWaitReason(for: id) == .restoringSession)
            #expect(model.anyBusy && model.hasBusyWorkBlockingRestart && model.restartBlockers.contains { $0.contains("Google Drive") })
            #expect(!model.isChangingChat(id))
            // The user can still change the queue.
            let first = try #require(model.queue(for: id).first)
            #expect(model.editQueuedMessage(first.id, text: "Edited", threadID: id) == .applied)
            model.pauseQueue(id, owner: .user)
            try fixture.clear("hold")
            try await fixture.wait("not restored") { model.restoringChatIDs.isEmpty && !model.isSending(threadID: id) }
            #expect(fixture.state == .hot && model.queue(for: id).map(\.text) == ["Edited"] && model.queuePauseOwner(threadID: id) == .user)
            #expect(await fixture.agent.calls == ["restore"])
        }
    }

    @Test func otherWorkStopsARunningOffload() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model, id = fixture.id
            @MainActor func start() async throws -> Task<Void, Error> {
                model.state.chats[0].updated = Date().addingTimeInterval(-31 * 24 * 3600)
                model.state.chats[0].restoredAt = nil
                model.state.chats[0].turnInFlightID = nil
                // The process of the previous round has ended.
                try? fixture.clear("held")
                try fixture.set("hold")
                let task = Task { try await model.offloadSession(forChat: id) }
                try await fixture.waitUntilHeld()
                #expect(model.offloadingChatIDs == [id] && !model.isChangingChat(id) && !model.hasWorkOutsideArchiveSummaries)
                return task
            }
            @MainActor func expectStopped(_ task: Task<Void, Error>, sourceLocation: SourceLocation = #_sourceLocation) async {
                await #expect(throws: ColdSessionFailure(.cancelled), sourceLocation: sourceLocation) { try await task.value }
                #expect(model.offloadingChatIDs.isEmpty && fixture.isLocal, sourceLocation: sourceLocation)
            }
            var task = try await start()
            await #expect(throws: ColdSessionFailure(.sessionBusy)) { try await model.offloadSession(forChat: id) }
            await model.cancelAllOffloads()
            await expectStopped(task)

            task = try await start()
            #expect(await fixture.send() == .accepted, "\(model.error ?? "")")
            await expectStopped(task)
            #expect(await fixture.agent.calls == ["resume", "submit"])
            model.runs[id] = ChatRunState()

            model.state.chats[0].archived = true
            task = try await start()
            #expect(await model.setChatArchived(id, archived: false, openRestored: false), "\(model.error ?? "")")
            await expectStopped(task)

            task = try await start()
            #expect(await model.deleteChat(id), "\(model.error ?? "")")
            await expectStopped(task)
        }
    }

    @Test func aDeletedChatMovesItsArchiveToTheTrash() async throws {
        try await ColdFixture.with { fixture in
            try await fixture.goCold()
            #expect(fixture.files("drive/Switchboard/sessions").count == 1)
            #expect(await fixture.model.deleteChat(fixture.id))
            try await fixture.wait("not trashed") { fixture.files("trash").count == 1 }
            #expect(fixture.files("drive/Switchboard/sessions").isEmpty)
        }
    }

    @Test func theFirstPassSettlesWhatTheLastRunLeft() async throws {
        try await ColdFixture.with { fixture in
            let session = try #require(fixture.model.chat(fixture.id)?.nativeSession)
            fixture.model.state.chats[0].coldSessionRef = ColdSessionRef(state: .offloading, remoteName: ColdSessionOffloadManager.remoteName(chatID: fixture.id, session: session))
            fixture.model.startColdSessionReconcile(every: .milliseconds(20))
            try await fixture.wait("not settled") { fixture.state == .hot }
            await fixture.model.stopColdSessionOffload()
            #expect(fixture.model.coldSessionLoop == nil)
        }
    }

    @Test func onlyOldUnusedChatsGoToDrive() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model, id = fixture.id
            @MainActor func isCandidate() -> Bool { !model.offloadCandidates(in: model.state.chats).isEmpty }
            #expect(isCandidate())
            model.runs[id] = ChatRunState(); model.runs[id]?.sending = true
            #expect(!isCandidate())
            model.runs[id] = nil
            model.configuringBrowserChats = [id]
            #expect(!isCandidate())
            model.configuringBrowserChats = []
            model.restoringChatIDs = [id]
            #expect(!isCandidate())
            model.restoringChatIDs = []
            #expect(isCandidate())
            model.restartRequested = true
            await #expect(throws: ColdSessionFailure(.sessionBusy)) { try await model.offloadSession(forChat: id) }
        }
    }

    @Test func aRunIsLimitedAndLeavesUsedChatsAlone() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model, id = fixture.id
            try fixture.addOldChats(4)
            await model.runColdOffloadBatch(manual: false)
            #expect(fixture.coldIDs.isEmpty && model.coldOffloadProgress == ColdOffloadProgress())
            model.state.sqliteBackup?.coldOffloadEnabled = true
            model.sqliteBackupStatus?.keyExportConfirmed = false
            await model.runColdOffloadBatch(manual: true)
            #expect(fixture.coldIDs.isEmpty && !model.coldOffloadStatus.canEnable)
            model.sqliteBackupStatus?.keyExportConfirmed = true
            await model.runColdOffloadBatch(manual: false, maxDuration: .zero)
            #expect(fixture.coldIDs.isEmpty && model.coldOffloadProgress == ColdOffloadProgress(total: 5))

            // The oldest chat works, and the files of the next one are gone: neither takes a place of the run.
            model.activityCleanupBusyPause = .milliseconds(1)
            model.runs[id] = ChatRunState(running: true)
            try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("agent/native-1.jsonl"))
            await model.runColdOffloadBatch(manual: false, maxChats: 2)
            #expect(fixture.coldIDs == ["old-2", "old-3"] && model.coldOffloadProgress == ColdOffloadProgress(completed: 2, total: 2))
            #expect(model.coldOffloadCandidates.map(\.id) == ["old-4"])
            let status = model.coldOffloadStatus
            #expect(status.coldCount == 2 && status.freedBytes == 20 && status.candidateCount == 1 && status.enabled && !status.running)

            model.state.sqliteBackup?.coldOffloadInactivityDays = 40
            #expect(model.coldOffloadCandidates.isEmpty)
        }
    }

    @Test func aRunEndsWhenDriveDoesNotAnswerAndTheUserCanTryAgain() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model
            try fixture.addOldChats(4)
            try fixture.set("fail")
            await model.runColdOffloadBatch(manual: true)
            #expect(model.state.chats.map { $0.coldSessionRef?.failureCount ?? 0 } == [1, 1, 1, 0, 0])
            #expect(model.coldOffloadProgress == ColdOffloadProgress(total: 5, lastErrorCode: .network))

            try fixture.clear("fail")
            model.state.chats[0].coldSessionRef?.skippedReason = .network
            #expect(model.coldOffloadStatus.skippedCount == 1 && model.coldOffloadCandidates.map(\.id) == ["old-3", "old-4"])
            try await model.resetSkippedColdSessions()
            #expect(model.coldOffloadStatus.skippedCount == 0 && model.coldOffloadCandidates.map(\.id) == [fixture.id, "old-3", "old-4"])
            #expect(try await model.store.load().chats.first?.coldSessionRef?.failureCount == 0)

            try await model.resetSkippedColdSessions(includePendingRetries: true)
            #expect(model.state.chats.allSatisfy { ($0.coldSessionRef?.failureCount ?? 0) == 0 && $0.coldSessionRef?.nextRetryAt == nil })
            #expect(model.coldOffloadCandidates.count == 5)
        }
    }

    @Test func onlyTheNightlyRunHasACap() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model
            try fixture.addOldChats(55)
            model.state.sqliteBackup?.coldOffloadEnabled = true
            // The run has its total before its first upload.
            try fixture.set("hold")
            for (manual, total) in [(false, 50), (true, 56)] {
                let run = Task { await model.runColdOffloadBatch(manual: manual) }
                try await fixture.wait("not started") { model.coldOffloadBatch != nil }
                #expect(model.coldOffloadProgress.total == total)
                await model.cancelColdOffloadBatch()
                await run.value
            }
        }
    }

    @Test func anAgentControlsTheOffload() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model, folder = model.coldOffloadControlDirectory
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var agent = Chat(session: .init(connection: model.state.chats[0].nativeSession!.connection, nativeID: "agent"), projectID: fixture.project.id, title: "Agent", model: "m")
            agent.id = "agent-chat"; agent.roleID = AgentRoleID.developer
            model.state.chats.append(agent)
            /// The answer, or nil when the request was dropped. The request file is gone in both cases.
            @MainActor func ask(_ action: ColdOffloadControlRequest.Action, pending: Bool? = nil, from source: String = "agent-chat", expiresIn seconds: TimeInterval = 60) async throws -> ColdOffloadControlReply? {
                let id = UUID().uuidString, request = folder.appendingPathComponent(id + ".request.json"), answer = folder.appendingPathComponent(id + ".response.json")
                try JSONEncoder().encode(ColdOffloadControlRequest(id: id, sourceChatID: source, action: action, includePendingRetries: pending,
                                                                   expiresAt: Date().timeIntervalSince1970 + seconds)).write(to: request)
                await model.processColdOffloadControlRequests()
                #expect(!FileManager.default.fileExists(atPath: request.path))
                guard let data = try? Data(contentsOf: answer) else { return nil }
                #expect(try FileManager.default.attributesOfItem(atPath: answer.path)[.posixPermissions] as? Int == 0o600)
                return try JSONDecoder().decode(ColdOffloadControlReply.self, from: data)
            }
            let status = try #require(try await ask(.status))
            #expect(status.status == .unchanged && status.coldOffload == model.coldOffloadStatus && status.coldOffload.candidateCount == 1)
            #expect(try await ask(.cancel)?.status == .unchanged)
            #expect(try await ask(.run, from: "missing")?.status == .refused)
            #expect(try await ask(.run, expiresIn: -1) == nil)
            model.state.chats[1].roleID = AgentRoleID.editor
            #expect(try await ask(.run)?.status == .refused)
            #expect(try await ask(.status)?.status == .refused)
            model.state.chats[1].roleID = AgentRoleID.developer
            model.sqliteBackupStatus?.keyExportConfirmed = false
            #expect(try await ask(.run)?.status == .refused && model.coldOffloadBatch == nil)
            model.sqliteBackupStatus?.keyExportConfirmed = true

            try fixture.set("hold")
            let started = try #require(try await ask(.run))
            #expect(started.status == .done && started.coldOffload.running && started.coldOffload.total == 1)
            #expect(try await ask(.run)?.status == .unchanged)
            #expect(try await ask(.resetSkipped)?.status == .refused)
            try await fixture.waitUntilHeld()
            let cancelled = try #require(try await ask(.cancel))
            #expect(cancelled.status == .done && !cancelled.coldOffload.running && fixture.isLocal && model.coldOffloadBatch == nil)
            try fixture.clear("hold")

            model.state.chats[0].coldSessionRef?.failureCount = 1
            model.state.chats[0].coldSessionRef?.nextRetryAt = Date().addingTimeInterval(3600)
            #expect(try await ask(.resetSkipped)?.coldOffload.candidateCount == 0)
            let reset = try #require(try await ask(.resetSkipped, pending: true))
            #expect(reset.status == .done && reset.coldOffload.candidateCount == 1)
            #expect(try await ask(.run)?.status == .done)
            try await fixture.wait("not offloaded") { fixture.state == .cold && model.coldOffloadBatch == nil }
        }
    }

    @Test func theUserStopsARun() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model
            try fixture.addOldChats(2)
            try fixture.set("hold")
            let run = Task { await model.runColdOffloadBatch(manual: true) }
            try await fixture.waitUntilHeld()
            #expect(model.coldOffloadStatus.running && model.offloadingChatIDs == [fixture.id])
            await model.cancelColdOffloadBatch()
            await run.value
            #expect(fixture.coldIDs.isEmpty && fixture.isLocal && model.offloadingChatIDs.isEmpty && model.coldOffloadBatch == nil)
            #expect(model.coldOffloadProgress == ColdOffloadProgress(total: 3))
        }
    }

    @Test func theChatSaysWhereItsSessionIs() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model, id = fixture.id
            @MainActor func remote() throws -> RemoteColdSession? { model.remoteColdSession(try #require(model.chat(id))) }
            #expect(try remote() == nil)
            try await fixture.goCold()
            #expect(try remote()?.state == .cold && remote()?.errorCode == nil && remote()?.originalBytes == 10 && remote()?.offloadedAt != nil)

            try fixture.set("fail")
            await model.restoreColdSessionNow(forChat: id)
            #expect(try model.coldRestoreErrors == [id: .network] && remote()?.state == .cold && remote()?.errorCode == .network)
            model.updateDraft(chatID: id) { _ in "Draft" }
            model.openNewChatFromCold(chatID: id)
            #expect(model.chatID == nil && model.projectID == fixture.project.id && model.draft == "Draft" && model.draft(chatID: id) == "Draft")

            try fixture.clear("fail")
            await model.restoreColdSessionNow(forChat: id)
            #expect(try fixture.state == .hot && fixture.isLocal && model.coldRestoreErrors.isEmpty && remote() == nil)
            // The next run leaves it here.
            #expect(model.coldOffloadCandidates.isEmpty)
        }
    }

    @Test func theWebClientControlsTheOffload() async throws {
        try await ColdFixture.with { fixture in
            let model = fixture.model, id = fixture.id, owner = UUID().uuidString, device = UUID().uuidString, project = fixture.project.id.uuidString
            #expect(try await model.executeRemote(.runColdOffloadNow(owner: owner, device: device, project: project)) == "submitted")
            try await fixture.wait("not offloaded") { fixture.state == .cold && model.coldOffloadBatch == nil }
            #expect(model.remoteBackupStatus()?.coldOffload?.coldCount == 1)
            #expect(await model.remoteSnapshot(projects: [project]).chats.first { $0.id == id }?.coldSession?.state == .cold)
            #expect(try await model.executeRemote(.restoreColdSession(owner: owner, device: device, project: project, chat: id)) == "submitted")
            try await fixture.wait("not restored") { fixture.state == .hot && model.restoringChatIDs.isEmpty }
            #expect(await model.remoteSnapshot(projects: [project]).chats.first { $0.id == id }?.coldSession == nil)

            var config = model.currentBackupConfig
            config.coldOffloadEnabled = true
            model.sqliteBackupStatus?.keyExportConfirmed = false
            await #expect(throws: RemoteFailure.self) { try await model.configureRemoteBackup(RemoteBackupConfig(config)) }
            #expect(!model.currentBackupConfig.coldOffloadEnabled)
        }
    }

    @Test func aCodingWorkerKeepsTheTranscriptsOfTheChats() throws {
        let args = try ClaudeCodingWorkerRunner.arguments(profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile, model: "m", effort: "low", maxTurns: 5,
                                                          cwd: "/tmp/project", diagnosticsServerArguments: nil, boundary: true)
        let text = args[try #require(args.firstIndex(of: "--settings")) + 1]
        #expect(try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))["cleanupPeriodDays"].int == 90)
    }
}
