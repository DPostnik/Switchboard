import CryptoKit
import Foundation
import Testing
import TestSupport
@testable import AppCore
@testable import ClaudeAdapter

struct ColdSessionOffloadTests {
    // MARK: fixtures

    /// What `Commit` saved, in order.
    private actor Records {
        private(set) var saved: [String: [ColdSessionRef]] = [:]
        private var isFailing = false
        func save(_ id: String, _ ref: ColdSessionRef) throws {
            if isFailing { throw CocoaError(.fileWriteUnknown) }
            saved[id, default: []].append(ref)
        }
        func fail(_ value: Bool) { isFailing = value }
        func states(_ id: String) -> [ColdSessionState] { saved[id, default: []].map(\.state) }
        func last(_ id: String) -> ColdSessionRef? { saved[id]?.last }
    }

    /// One Claude chat with a transcript, a fake Drive and an exported key.
    private struct Rig {
        let root: URL, fake: FakeRclone, home: URL, project: URL, adapter: ClaudeIntegration, client: AgentClient
        let manager: ColdSessionOffloadManager, key: SymmetricKey, keychain: SQLiteBackupKeychain, records = Records()
        var chat: Chat, config: SQLiteBackupConfig
        var id: String { chat.nativeSession!.nativeID }
        var name: String { ColdSessionOffloadManager.remoteName(chatID: chat.id, session: chat.nativeSession!) }
        var projects: URL { home.appendingPathComponent("projects", isDirectory: true) }
        /// The folder that `--resume` reads.
        var folder: URL { projects.appendingPathComponent(ClaudeIntegration.transcriptFolder(project.resolvingSymlinksInPath().path), isDirectory: true) }
        var transcript: URL { folder.appendingPathComponent(id + ".jsonl") }
        var side: URL { folder.appendingPathComponent(id + "/subagents/agent-1.jsonl") }
        var record: URL { home.appendingPathComponent(AppIdentity.claudeSessionsDir + "/" + id + ".json") }
        var commit: ColdSessionOffloadManager.Commit { { [records] in try await records.save($0, $1) } }

        func newManager(noProgress: TimeInterval = 30, lookup: TimeInterval = 60) -> ColdSessionOffloadManager {
            ColdSessionOffloadManager(dataRoot: root, keychain: keychain, rcloneExecutables: [fake.executable], noProgressTimeout: noProgress, lookupTimeout: lookup)
        }
        func write(_ text: String, to file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }
        func text(_ file: URL) throws -> String { try String(contentsOf: file, encoding: .utf8) }
        func saveSession(sent: Bool) throws {
            try write(#"{"version":1,"id":"\#(id)","cwd":"\#(project.path)","access":"standard","sent":\#(sent),"turns":[],"current":[]}"#, to: record)
        }
        @discardableResult func offload(_ manager: ColdSessionOffloadManager? = nil, now: Date = Date()) async throws -> ColdSessionRef {
            try await (manager ?? self.manager).offload(chat, client: client, config: config, now: now, commit: commit)
        }
        func restore(_ ref: ColdSessionRef?, _ manager: ColdSessionOffloadManager? = nil, now: Date = Date()) async throws -> Bool {
            var chat = chat
            chat.coldSessionRef = ref
            return try await (manager ?? self.manager).ensureHotSession(chat, client: client, config: config, now: now, commit: commit)
        }
        func reconcile(_ ref: ColdSessionRef, client: AgentClient?) async {
            var chat = chat
            chat.coldSessionRef = ref
            await manager.reconcile(chats: { [chat] in [chat] }, client: client, commit: commit)
        }
    }

    private func withRig(_ body: (Rig) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cold-" + UUID().uuidString, isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true), home = root.appendingPathComponent("claude", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("claude-cli")
        try Data("#!\(fixturePython)\nimport sys\nprint('\(ClaudeRuntime.pinnedVersion) (Claude Code)' if '--version' in sys.argv else '{\"loggedIn\": false}')\n".utf8).write(to: binary)
        try installFixtureExecutable(at: binary)
        let adapter = ClaudeIntegration(), key = SQLiteBackupCrypto.generateKey()
        _ = try await adapter.connect(.init(executable: binary, home: home)).value()
        let stored = key.withUnsafeBytes { Data($0) }
        let keychain = SQLiteBackupKeychain(storage: .init(read: { $0 == .encryptionKey ? stored : nil }, write: { _, _ in }, exists: { $0 == .encryptionKey }))
        let fake = try FakeRclone(in: root)
        try Data("[switchboard-gdrive]\ntype = drive\n".utf8).write(to: root.appendingPathComponent("rclone.conf"))
        let rig = Rig(root: root, fake: fake, home: home, project: project, adapter: adapter, client: AgentClient(integration: adapter),
                      manager: ColdSessionOffloadManager(dataRoot: root, keychain: keychain, rcloneExecutables: [fake.executable]), key: key, keychain: keychain,
                      chat: Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString.lowercased()), projectID: UUID(), title: "t", model: "m"),
                      config: SQLiteBackupConfig(keyExportConfirmedKeyID: SQLiteBackupCrypto.keyID(for: key)))
        try rig.saveSession(sent: true)
        try rig.write("transcript", to: rig.transcript)
        try rig.write("agent", to: rig.side)
        try rig.write("notes", to: rig.folder.appendingPathComponent("memory/MEMORY.md"))
        try await body(rig)
        await adapter.disconnect()
    }
    private func code<T>(_ work: () async throws -> T) async -> ColdSessionErrorCode? {
        do { _ = try await work(); return nil } catch { return (error as? ColdSessionFailure)?.code ?? .failed }
    }

    private func expect<T>(_ expected: ColdSessionErrorCode, sourceLocation: SourceLocation = #_sourceLocation, _ work: () async throws -> T) async {
        let actual = await code(work)
        #expect(actual == expected, sourceLocation: sourceLocation)
    }

    // MARK: archive

    @Test func anArchiveRoundTripsAndEveryChangeToItFails() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Random bytes do not compress, so the payload has several chunks.
        var random = SystemRandomNumberGenerator()
        let big = Data((0..<(5 << 17)).flatMap { _ in withUnsafeBytes(of: random.next()) { Array($0) } }.prefix((5 << 19) + 11))
        let long = "session/" + String(repeating: "folder/", count: 40) + String(repeating: "x", count: 200) + ".txt"
        let sources = [("a.jsonl", big), (long, Data("deep".utf8)), ("empty", Data())].enumerated().map { index, item in
            (path: item.0, url: root.appendingPathComponent("source-\(index)"), data: item.1)
        }
        for source in sources { try source.data.write(to: source.url) }
        let files = sources.map { (path: $0.path, url: $0.url) }, archive = root.appendingPathComponent("a.enc"), key = SQLiteBackupCrypto.generateKey()
        let summary = try SessionArchive.create(at: archive, files: files, chatID: "chat", nativeSessionID: "native", key: key)
        let sealed = try Data(contentsOf: archive)
        #expect(summary.originalBytes == Int64(big.count + 4) && summary.compressedBytes == Int64(sealed.count))
        #expect(summary.sha256 == hex(SHA256.hash(data: sealed)))
        #expect(sealed.range(of: Data("a.jsonl".utf8)) == nil && sealed.range(of: Data("chat".utf8)) == nil)
        #expect(try FileManager.default.attributesOfItem(atPath: archive.path)[.posixPermissions] as? Int == 0o600)

        func extract(_ data: Data, key: SymmetricKey, limit: Int64 = SessionArchive.maximumBytes) throws -> (SessionArchive.Manifest, URL) {
            let file = root.appendingPathComponent(UUID().uuidString), folder = root.appendingPathComponent(UUID().uuidString)
            try data.write(to: file)
            let manifest = try SessionArchive.extract(file, to: folder, key: key, limit: limit)
            #expect(!FileManager.default.fileExists(atPath: file.path + ".payload"))
            return (manifest, folder)
        }
        let (manifest, folder) = try extract(sealed, key: key)
        #expect(manifest.schemaVersion == 1 && manifest.chatID == "chat" && manifest.nativeSessionID == "native" && manifest.keyID == SQLiteBackupCrypto.keyID(for: key))
        for source in sources { #expect(try Data(contentsOf: folder.appendingPathComponent(source.path)) == source.data) }

        #expect(throws: SQLiteBackupError.keyMissing) { try extract(sealed, key: SQLiteBackupCrypto.generateKey()) }
        #expect(throws: SQLiteBackupError.tooLarge) { try extract(sealed, key: key, limit: 100) }
        let header = SessionArchive.headerLength, chunk = (1 << 20) + 16
        #expect(sealed.count > header + 2 * chunk)
        var flipped = sealed; flipped[header + chunk + 5] ^= 1
        var salted = sealed; salted[header - 1] ^= 1
        let swapped = sealed.prefix(header) + sealed[(header + chunk)..<(header + 2 * chunk)] + sealed[header..<(header + chunk)] + sealed[(header + 2 * chunk)...]
        // The cut at a chunk border is found only by the flag of the last chunk.
        for damaged in [flipped, salted, swapped, sealed.prefix(header + 2 * chunk), sealed.dropLast(), sealed + sealed.suffix(chunk)] {
            #expect(throws: SQLiteBackupError.decryption) { try extract(Data(damaged), key: key) }
        }
        #expect(throws: SQLiteBackupError.archive("header")) { try extract(Data("SWS1".utf8), key: key) }
    }

    @Test func anArchiveHasACapAndRefusesUnsafePaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file"), sparse = root.appendingPathComponent("sparse"), key = SQLiteBackupCrypto.generateKey()
        try Data(count: 60).write(to: file)
        try Data().write(to: sparse)
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: UInt64(SessionArchive.maximumBytes) + 1)
        try handle.close()
        func create(_ files: [(path: String, url: URL)], limit: Int64 = SessionArchive.maximumBytes, checkpoint: () throws -> Void = {}) throws {
            _ = try SessionArchive.create(at: root.appendingPathComponent("a"), files: files, chatID: "c", nativeSessionID: "n", key: key, limit: limit, checkpoint: checkpoint)
        }
        #expect(SessionArchive.maximumBytes == 512 * 1024 * 1024)
        #expect(throws: SQLiteBackupError.tooLarge) { try create([("a", sparse)]) }
        #expect(throws: SQLiteBackupError.tooLarge) { try create([("a", file), ("b", file)], limit: 100) }
        try create([("a", file), ("b", file)], limit: 120)
        for path in ["", "/a", "../a", "a/../b", "a//b", "a/."] {
            #expect(throws: SQLiteBackupError.archive("path"), "\(path)") { try create([(path, file)]) }
        }
        #expect(throws: CancellationError.self) { try create([("a", file)], checkpoint: { throw CancellationError() }) }
    }

    // MARK: selection

    @Test func onlyOldUnusedChatsAreCandidates() throws {
        let now = Date(), old = now.addingTimeInterval(-31 * 24 * 3600)
        func chat(_ change: (inout Chat) -> Void = { _ in }) -> Chat {
            var chat = Chat(session: .init(connection: .appClaude, nativeID: "n"), projectID: UUID(), title: "t", model: "m")
            chat.updated = old
            change(&chat)
            return chat
        }
        func isCandidate(_ chat: Chat, queued: [QueuedMessage] = [], runs: [JobRun] = [], inUse: Set<String> = []) -> Bool {
            !ColdSessionOffloadManager.candidates(in: [chat], queued: queued, runs: runs, inUse: inUse, now: now).isEmpty
        }
        func ref(_ chat: Chat, _ change: (inout ColdSessionRef) -> Void) -> ColdSessionRef {
            var ref = ColdSessionRef(state: .hot, remoteName: ColdSessionOffloadManager.remoteName(chatID: chat.id, session: chat.nativeSession!))
            change(&ref)
            return ref
        }
        #expect(isCandidate(chat()) && isCandidate(chat { $0.restoredAt = old; $0.archived = true }))
        var review = CrossReviewState(task: "t", totalRounds: 1, defaultReviewerModel: "m", defaultReviewerEffort: "e", rounds: [])
        let worker = CodingWorkerState(id: "w", goal: "g", model: "m", effort: "e", maxTurns: 1, timeoutSeconds: 1)
        let excluded: [(String, (inout Chat) -> Void)] = [
            ("worker", { $0.codingWorker = worker }),
            ("recent", { $0.updated = now.addingTimeInterval(-29 * 24 * 3600) }), ("restored", { $0.restoredAt = now }), ("pinned", { $0.pinned = true }),
            ("keepActive", { $0.keepActive = true }), ("coordinator", { $0.coordinator = true }), ("handler", { $0.overviewHandler = true }),
            ("record", { $0.scheduledRecord = UUID() }), ("job", { $0.scheduledJobID = UUID() }), ("wakeup", { $0.autonomyRoleKind = .wakeupAudit }),
            ("joined wakeup", { $0.autonomyRoleKind = .takeoverAudit; $0.userJoined = true }), ("integrator", { $0.batchIntegratorBatchID = "b" }),
            ("assistant audit", { $0.autonomyRoleKind = .assistantAudit }), ("joined assistant audit", { $0.autonomyRoleKind = .assistantAudit; $0.userJoined = true }),
            ("role of a newer build", { $0.autonomyRoleKind = .unknown }),
            ("turn", { $0.turnInFlightID = "x" }), ("review", { [review] in $0.crossReview = review }), ("no session", { $0.nativeSession = nil }),
        ]
        for (label, change) in excluded { #expect(!isCandidate(chat(change)), "\(label)") }
        review.status = .completed
        #expect(isCandidate(chat { $0.crossReview = review }))
        let refs: [(String, Bool, (inout ColdSessionRef) -> Void)] = [
            ("hot", true, { _ in }), ("cold", false, { $0.state = .cold }), ("offloading", false, { $0.state = .offloading }), ("skipped", false, { $0.skippedReason = .tooLarge }),
            ("waiting", false, { $0.nextRetryAt = now.addingTimeInterval(1) }), ("due", true, { $0.nextRetryAt = now }),
            ("another session", true, { $0.state = .cold; $0.remoteName = "sessions/other" }),
        ]
        for (label, expected, change) in refs { #expect(isCandidate(chat { $0.coldSessionRef = ref($0, change) }) == expected, "\(label)") }

        let used = chat()
        #expect(!isCandidate(used, inUse: [used.id]))
        #expect(!isCandidate(used, queued: [QueuedMessage(id: "q", threadID: used.id, projectID: used.projectID, text: "", model: "", effort: "")]))
        var run = JobRun(jobID: UUID(), engine: .claude, name: "r", started: old)
        run.threadID = used.id
        for (status, expected) in [(JobRunStatus.running, false), (.waitingForQuota, false), (.completed, true)] {
            run.status = status
            #expect(isCandidate(used, runs: [run]) == expected)
        }
        let older = chat { $0.updated = old.addingTimeInterval(-60) }
        #expect(ColdSessionOffloadManager.candidates(in: [used, older], queued: [], runs: [], inUse: [], now: now).map(\.id) == [older.id, used.id])
    }

    @Test func theOffloadSettingsAreTolerantAndChecked() throws {
        let old = try JSONDecoder().decode(SQLiteBackupConfig.self, from: Data("{}".utf8))
        #expect(!old.coldOffloadEnabled && old.coldOffloadInactivityDays == 30)
        for days in [0, 3651] { #expect(throws: SQLiteBackupConfig.ValidationError.coldOffloadInactivityDays) { try SQLiteBackupConfig(coldOffloadInactivityDays: days).validated() } }

        var chat = Chat(session: .init(connection: .appClaude, nativeID: "n"), projectID: UUID(), title: "t", model: "m")
        chat.updated = Date().addingTimeInterval(-10 * 24 * 3600)
        for (days, count) in [(9, 1), (11, 0)] {
            #expect(ColdSessionOffloadManager.candidates(in: [chat], queued: [], runs: [], inUse: [], inactivityDays: days).count == count)
        }

        let stored = SQLiteBackupConfig(coldOffloadEnabled: true, coldOffloadInactivityDays: 60)
        var remote = RemoteBackupConfig(stored)
        #expect(try JSONDecoder().decode(RemoteBackupConfig.self, from: JSONEncoder().encode(remote)).validated() == stored)
        // A client that does not know the fields keeps them.
        remote.coldOffloadEnabled = nil; remote.coldOffloadInactivityDays = nil
        #expect(try remote.validated(merging: stored) == stored)
        remote.coldOffloadInactivityDays = 0
        #expect(throws: RemoteFailure.self) { try remote.validated(merging: stored) }
    }

    @Test func theWebProtocolCarriesCodesOnly() throws {
        func roundTrip<T: Codable>(_ value: T) throws -> (T, String) {
            let data = try JSONEncoder().encode(value)
            return (try JSONDecoder().decode(T.self, from: data), String(decoding: data, as: UTF8.self))
        }
        var chat = RemoteChat(id: "c", project: "p", title: "t", running: false, messages: [], approvals: [])
        #expect(try roundTrip(chat).0.coldSession == nil)
        chat.coldSession = RemoteColdSession(state: .cold, errorCode: .remoteMissing, offloadedAt: "2026-12-31T00:00:00Z", originalBytes: 5)
        let (decoded, text) = try roundTrip(chat)
        #expect(decoded == chat && text.contains(#""errorCode":"remote_missing""#) && !text.contains(ColdSessionErrorCode.remoteMissing.text))

        var status = RemoteBackupStatus(SQLiteBackupStatus(config: .default)) { _ in "" }
        #expect(try roundTrip(status).0.coldOffload == nil)
        status.coldOffload = RemoteColdOffloadStatus(enabled: true, inactivityDays: 30, canEnable: true, running: true, completed: 1, total: 3, candidateCount: 2,
                                                     coldCount: 4, skippedCount: 5, freedBytes: 6, lastErrorCode: .authRequired)
        let (sent, json) = try roundTrip(status)
        #expect(sent == status && json.contains(#""lastErrorCode":"auth_required""#) && !json.contains(ColdSessionErrorCode.authRequired.text))

        let owner = UUID().uuidString, device = UUID().uuidString, project = UUID().uuidString
        let commands: [(RemoteCommand, String, String)] = try [
            (.restoreColdSession(owner: owner, device: device, project: project, chat: "c"), "cold-restore:c", "restore_cold_session"),
            (.runColdOffloadNow(owner: owner, device: device, project: project), "cold-offload:run", "run_cold_offload_now"),
            (.cancelColdOffload(owner: owner, device: device, project: project), "cold-offload:cancel", "cancel_cold_offload"),
            (.resetSkippedColdSessions(owner: owner, device: device, project: project), "cold-offload:reset", "reset_skipped_cold_sessions"),
        ]
        for (command, column, action) in commands {
            try command.validate()
            #expect(try command.chat == column && command.control().action == action)
            var misplaced = command; misplaced.chat = "backup:now"
            #expect(throws: RemoteFailure.self, "\(action)") { try misplaced.validate() }
        }
    }

    @Test func recordsAreTolerantAndNamesAreSafe() throws {
        let session = AgentSessionReference(connection: .appClaude, nativeID: "n-1")
        #expect(ColdSessionOffloadManager.remoteName(chatID: "mobile:A/../b", session: session) == "sessions/mobile-A-..-b__n-1.tar.gz.enc")
        var chat = Chat(session: session, projectID: UUID(), title: "t", model: "m")
        chat.coldSessionRef = ColdSessionRef(state: .cold, remoteName: "r")
        chat.coldSessionRef?.keyID = "k"
        let data = try JSONEncoder().encode(chat)
        #expect(try JSONDecoder().decode(Chat.self, from: data) == chat)
        // The path that `SQLiteBackupManager.hasColdSessions` reads.
        #expect(try JSONDecoder().decode(JSONValue.self, from: data)["coldSessionRef"]["keyID"].string == "k")
        let later = try JSONDecoder().decode(ColdSessionRef.self, from: Data(#"{"state":"frozen","skippedReason":"new_reason"}"#.utf8))
        #expect(later.state == .cold && later.skippedReason == .failed && later.failureCount == 0)
        #expect(try JSONDecoder().decode([QueuePauseOwner].self, from: Data(#"["coldRestore","later"]"#.utf8)) == [.coldRestore, .user])
        for code in BackupRemoteErrorCode.allCases { #expect(ColdSessionErrorCode(SQLiteBackupError.remote(code)).rawValue == code.rawValue) }
        for code in ColdSessionErrorCode.allCases { #expect(!code.text.isEmpty && code.text != code.rawValue) }
        for language in [AppLanguage.russian, .english] { #expect(!QueueWaitReasonCode.restoringSession.localizedHint(language: language).isEmpty) }
    }

    // MARK: adapter

    @Test func theCLIKeepsTranscriptsLongerThanTheOffloadAge() throws {
        let arguments = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: AgentRoleCatalog.preset(AgentRoleID.editor).profile, model: "", effort: nil)
        let text = arguments[try #require(arguments.firstIndex(of: "--settings")) + 1]
        #expect(try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))["cleanupPeriodDays"].int == 90)
    }

    @Test func aPlanFindsEveryCopyAndLeavesMemoryAlone() async throws {
        try await withRig { rig in
            let old = rig.projects.appendingPathComponent("-old-folder", isDirectory: true)
            try rig.write("older", to: old.appendingPathComponent(rig.id + ".jsonl"))
            try rig.write("agent 0", to: old.appendingPathComponent(rig.id + "/subagents/agent-0.jsonl"))
            try rig.write("someone else", to: old.appendingPathComponent(UUID().uuidString + ".jsonl"))
            let session = try #require(rig.chat.nativeSession)
            let plan = try #require(try await rig.client.sessionOffloadPlan(session))
            #expect(plan.hasSentHistory && plan.isResumable)
            #expect(plan.files.map(\.archivePath) == [rig.id + ".jsonl", rig.id + "/subagents/agent-1.jsonl",
                                                       "copies/-old-folder/" + rig.id + ".jsonl", "copies/-old-folder/" + rig.id + "/subagents/agent-0.jsonl"])
            // A change after the plan: nothing goes.
            try rig.write("transcript and more", to: rig.transcript)
            await #expect(throws: AgentOperationFailure.self) { try await rig.client.removeOffloadedSessionFiles(session, paths: plan.files) }
            #expect(plan.files.allSatisfy { rig.exists($0.url) })
            let fresh = try #require(try await rig.client.sessionOffloadPlan(session))
            try await rig.client.removeOffloadedSessionFiles(session, paths: fresh.files)
            #expect(!fresh.files.contains { rig.exists($0.url) } && !rig.exists(rig.folder.appendingPathComponent(rig.id)))
            #expect(rig.exists(rig.record) && rig.exists(rig.folder.appendingPathComponent("memory/MEMORY.md")))
            #expect(try FileManager.default.contentsOfDirectory(atPath: old.path).count == 1)
            #expect(try await rig.client.sessionOffloadPlan(session) == AgentSessionOffloadPlan(files: [], hasSentHistory: true, isResumable: false))
        }
    }

    // MARK: offload and restore

    @Test func aSessionGoesToDriveAndComesBack() async throws {
        try await withRig { rig in
            let now = Date(), ref = try await rig.offload(now: now)
            #expect(ref.state == .cold && ref.offloadedAt == now && ref.keyID == SQLiteBackupCrypto.keyID(for: rig.key) && ref.remoteObjectID != nil && ref.originalBytes == 15)
            #expect(await rig.records.states(rig.chat.id) == [.offloading, .verifyingUpload, .verifyingUpload, .cold])
            #expect(!rig.exists(rig.transcript) && !rig.exists(rig.side) && rig.exists(rig.record) && rig.exists(rig.folder.appendingPathComponent("memory/MEMORY.md")))
            #expect(rig.fake.names("Switchboard/sessions") == [String(rig.name.dropFirst("sessions/".count))])
            // The folder is never listed.
            #expect(try rig.fake.calls().map { $0.args[0] } == ["copyto", "lsjson"] && rig.fake.calls().last?.args.contains("--stat") == true)
            // The app's own history answers without the archive.
            let calls = try rig.fake.calls().count
            _ = try? await rig.client.summarySource(#require(rig.chat.nativeSession))
            #expect(try rig.fake.calls().count == calls)

            #expect(try await rig.restore(ref))
            #expect(try rig.text(rig.transcript) == "transcript" && rig.text(rig.side) == "agent")
            for file in [rig.transcript, rig.side] {
                let modified = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
                #expect(abs(modified.timeIntervalSinceNow) < 60)
            }
            #expect(await rig.records.last(rig.chat.id)?.state == .hot && rig.fake.names("Switchboard/sessions").count == 1)
            // The next offload replaces the object.
            try rig.write("transcript 2", to: rig.transcript)
            try await rig.offload()
            #expect(rig.fake.names("Switchboard/sessions").count == 1 && rig.fake.trashed.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: rig.root.path + "/cold-sessions") == [])
        }
    }

    @Test func nothingIsRemovedWithoutTheExportedKeyOrWithAnotherProvider() async throws {
        try await withRig { rig in
            var other = rig
            for (key, provider, expected) in [(nil, SQLiteBackupRemoteProvider.googleDrive, ColdSessionErrorCode.keyExportRequired), ("0123456789abcdef", .googleDrive, .keyExportRequired),
                                              (rig.config.keyExportConfirmedKeyID, .s3, .unsupportedProvider)] as [(String?, SQLiteBackupRemoteProvider, ColdSessionErrorCode)] {
                other.config = SQLiteBackupConfig(remoteProvider: provider, keyExportConfirmedKeyID: key)
                await expect(expected) { [other] in try await other.offload() }
            }
            #expect(await rig.records.saved.isEmpty && rig.exists(rig.transcript))
            let calls = try rig.fake.calls()
            #expect(calls.isEmpty)
        }
    }

    @Test func failuresKeepTheFilesAndBackOff() async throws {
        try await withRig { rig in
            var rig = rig
            let now = Date(), day: TimeInterval = 24 * 3600
            try rig.fake.set("corrupt")
            for (count, days) in [(1, 1.0), (2, 3), (3, 7)] {
                await expect(.checksumMismatch) { [rig] in try await rig.offload(now: now) }
                let ref = try #require(await rig.records.last(rig.chat.id))
                #expect(ref.state == .hot && ref.failureCount == count && ref.nextRetryAt == now.addingTimeInterval(days * day) && ref.remoteObjectID == nil)
                #expect(ref.skippedReason == (count == 3 ? .checksumMismatch : nil))
                rig.chat.coldSessionRef = ref
            }
            // The bad upload is in the trash.
            #expect(rig.exists(rig.transcript) && rig.exists(rig.side) && rig.fake.names("Switchboard/sessions").isEmpty && rig.fake.trashed.count == 1)

            // A sparse file is larger than the cap without using the disk.
            try rig.fake.clear("corrupt")
            rig.chat.coldSessionRef = nil
            let file = try FileHandle(forWritingTo: rig.side)
            try file.truncate(atOffset: UInt64(SessionArchive.maximumBytes) + 1)
            try file.close()
            await expect(.tooLarge) { [rig] in try await rig.offload() }
            let skipped = await rig.records.last(rig.chat.id)
            #expect(skipped?.skippedReason == .tooLarge && skipped?.nextRetryAt == nil)
        }
    }

    @Test func aFailedLastSaveLeavesARecordThatFindsTheArchive() async throws {
        try await withRig { rig in
            let records = rig.records
            let commit: ColdSessionOffloadManager.Commit = { id, ref in
                if ref.state == .cold { throw CocoaError(.fileWriteUnknown) }
                try await records.save(id, ref)
            }
            await expect(.failed) { try await rig.manager.offload(rig.chat, client: rig.client, config: rig.config, commit: commit) }
            let ref = try #require(await records.last(rig.chat.id))
            #expect(ref.state == .verifyingUpload && ref.remoteObjectID != nil && !rig.exists(rig.transcript))
            await rig.reconcile(ref, client: rig.client)
            #expect(await records.last(rig.chat.id)?.state == .cold)
            #expect(try await rig.restore(ref) && rig.exists(rig.transcript))
        }
    }

    @Test func aMessageStopsARunningOffload() async throws {
        try await withRig { rig in
            try rig.fake.set("hang")
            let task = Task { await code { try await rig.offload() } }
            let pid = rig.fake.folder.appendingPathComponent("pid")
            for _ in 0..<1200 where !rig.exists(pid) { try await Task.sleep(for: .milliseconds(25)) }
            #expect(rig.exists(pid))
            await expect(.sessionBusy) { try await rig.offload() }
            let clock = ContinuousClock(), start = clock.now
            #expect(try await !rig.restore(rig.records.last(rig.chat.id)))
            #expect(clock.now - start < .seconds(10))
            #expect(await task.value == .cancelled)
            let ref = try #require(await rig.records.last(rig.chat.id))
            #expect(ref.state == .hot && ref.failureCount == 0 && ref.nextRetryAt == nil && rig.exists(rig.transcript))
        }
    }

    @Test func aStalledUploadEndsAndKeepsTheFiles() async throws {
        try await withRig { rig in
            try rig.fake.set("stall")
            await expect(.network) { try await rig.offload(rig.newManager(noProgress: 1)) }
            #expect(rig.exists(rig.transcript))
        }
    }

    @Test func aFailedRestoreStaysColdAndNeverOverwritesLocalFiles() async throws {
        try await withRig { rig in
            let ref = try await rig.offload()
            try rig.fake.set("fail", "1 dial tcp: no such host")
            await expect(.network) { try await rig.restore(ref) }
            try rig.fake.clear("fail")
            // One damaged byte: the archive is refused and the session stays cold.
            let file = rig.fake.drive.appendingPathComponent("Switchboard/" + rig.name), sound = try Data(contentsOf: file)
            var damaged = sound; damaged[damaged.count - 1] ^= 1
            try damaged.write(to: file)
            await expect(.archiveDamaged) { try await rig.restore(ref) }
            #expect(await rig.records.last(rig.chat.id)?.state == .cold && !rig.exists(rig.transcript))
            try sound.write(to: file)

            // After a rollback of the database the record says cold, but the files are here and newer.
            try rig.write("newer", to: rig.transcript)
            #expect(try await !rig.restore(ref))
            #expect(try rig.text(rig.transcript) == "newer")
            #expect(await rig.records.last(rig.chat.id)?.state == .hot)
        }
    }

    @Test func aLostRecordIsFoundByNameOnlyWithHistory() async throws {
        try await withRig { rig in
            try await rig.offload()
            // A rollback to a database without the record.
            #expect(try await rig.restore(nil) && rig.text(rig.transcript) == "transcript")
            #expect(await rig.records.last(rig.chat.id)?.keyID != nil)
            try await rig.offload()

            try rig.saveSession(sent: false)
            let manager = rig.newManager(), before = try rig.fake.calls().count
            #expect(try await !rig.restore(nil, manager))
            #expect(try rig.fake.calls().count == before)
            try rig.saveSession(sent: true)

            // Absent: asked once in ten minutes.
            try FileManager.default.removeItem(at: rig.fake.drive.appendingPathComponent("Switchboard/" + rig.name))
            let now = Date()
            #expect(try await !rig.restore(nil, manager, now: now))
            let asked = try rig.fake.calls().count
            #expect(asked > before)
            #expect(try await !rig.restore(nil, manager, now: now.addingTimeInterval(599)))
            #expect(try rig.fake.calls().count == asked)
            #expect(try await !rig.restore(nil, manager, now: now.addingTimeInterval(601)))
            #expect(try rig.fake.calls().count > asked)

            // A Drive that does not answer is left to the resume.
            try rig.fake.set("hang")
            #expect(try await !rig.restore(nil, rig.newManager(lookup: 0.5)))
        }
    }

    @Test func aDeletedChatComesBackFromTheTrash() async throws {
        try await withRig { rig in
            var deleted = rig.chat
            deleted.coldSessionRef = try await rig.offload()
            // Offline: the request waits.
            try rig.fake.set("fail", "1 dial tcp: no such host")
            await rig.manager.trashSession(of: deleted, config: rig.config)
            #expect(await rig.manager.pendingTrash == [rig.name] && rig.fake.trashed.isEmpty)
            try rig.fake.clear("fail")
            // Another run of the app; the chat is still deleted.
            let next = rig.newManager()
            await next.retryPendingTrash(config: rig.config, keeping: [])
            #expect(await next.pendingTrash.isEmpty)
            #expect(rig.fake.names("Switchboard/sessions").isEmpty && rig.fake.trashed.count == 1)

            // The rollback brings the chat back, with and without its record.
            #expect(try await rig.restore(deleted.coldSessionRef) && rig.text(rig.transcript) == "transcript")
            try FileManager.default.removeItem(at: rig.transcript)
            #expect(try await rig.restore(nil) && rig.exists(rig.transcript))
        }
    }

    @Test func aChatThatCameBackKeepsItsArchive() async throws {
        try await withRig { rig in
            var chat = rig.chat
            chat.coldSessionRef = try await rig.offload()
            try rig.fake.set("fail", "1 dial tcp: no such host")
            await rig.manager.trashSession(of: chat, config: rig.config)
            try rig.fake.clear("fail")
            await rig.manager.retryPendingTrash(config: rig.config, keeping: [chat])
            #expect(await rig.manager.pendingTrash.isEmpty && rig.fake.names("Switchboard/sessions").count == 1)
        }
    }

    // MARK: reconciliation

    @Test func theLocalFilesDecideAfterARestart() async throws {
        var ref = ColdSessionRef(state: .hot, remoteName: "r")
        for (state, id, expected) in [(ColdSessionState.offloading, nil, [ColdSessionState.hot, .hot, .hot]), (.verifyingUpload, nil, [.hot, .hot, .hot]),
                                      (.verifyingUpload, "x", [.hot, .cold, .verifyingUpload]), (.restoring, "x", [.hot, .cold, .cold]), (.cold, "x", [.hot, .cold, .cold])] as [(ColdSessionState, String?, [ColdSessionState])] {
            ref.state = state; ref.remoteObjectID = id
            #expect([true, false, nil].map { ColdSessionOffloadManager.settled(ref, isResumable: $0) } == expected, "\(state)")
        }
        try await withRig { rig in
            let staging = rig.root.appendingPathComponent("cold-sessions/staging-old/session.enc")
            try rig.write("left", to: staging)
            var ref = ColdSessionRef(state: .cold, remoteName: rig.name)
            await rig.reconcile(ref, client: rig.client)
            #expect(await rig.records.last(rig.chat.id)?.state == .hot && !rig.exists(staging.deletingLastPathComponent()))
            // Without an agent an interrupted offload still settles.
            ref.state = .offloading
            await rig.reconcile(ref, client: nil)
            #expect(await rig.records.states(rig.chat.id) == [.hot, .hot])

            // The loop runs at once and then again.
            let chat = { var chat = rig.chat; chat.coldSessionRef = ref; return chat }()
            let loop = Task { await rig.manager.keepReconciled(every: .milliseconds(20), chats: { [chat] }, client: { rig.client }, config: { rig.config }, commit: rig.commit) }
            for _ in 0..<1200 where await rig.records.states(rig.chat.id).count < 4 { try await Task.sleep(for: .milliseconds(25)) }
            loop.cancel()
            await loop.value
            #expect(await rig.records.states(rig.chat.id).count >= 4)
        }
    }
}
