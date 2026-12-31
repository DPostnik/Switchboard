import AgentContract
import CSQLite
import Foundation
import Testing
@testable import AppCore

private func expectTolerant<Value: UnknownTolerantEnum & Encodable & Equatable>(_ known: [String], fallback: Value) throws {
    func decode(_ stored: some Encodable) throws -> [Value] {
        try JSONDecoder().decode([Value].self, from: JSONEncoder().encode(stored))
    }
    #expect(try decode(["from_newer_build"]) == [fallback])
    let values = try decode(known)
    #expect(values.map(\.rawValue) == known)
    #expect(try JSONDecoder().decode([String].self, from: JSONEncoder().encode(values)) == known)
    #expect(throws: DecodingError.self) { try decode([1]) }
    #expect(throws: DecodingError.self) { try decode([String?.none]) }
}

@Test func storedEnumsReadUnknownValuesAsTheirFallbackAndKeepKnownOnes() throws {
    try expectTolerant(["active", "done", "cancelled"], fallback: ChatJob.Status.cancelled)
    try expectTolerant(["running", "completed", "blocked", "max_turns", "timed_out", "cancelled", "rate_limited", "auth_error", "failed"],
                       fallback: CodingWorkerStatus.cancelled)
    try expectTolerant(["running", "paused", "completed", "failed"], fallback: CrossReviewStatus.paused)
    try expectTolerant(ProjectAutonomyMode.allCases.map(\.rawValue), fallback: ProjectAutonomyMode.off)
    try expectTolerant(AutonomySelfHealingMode.allCases.map(\.rawValue), fallback: AutonomySelfHealingMode.off)
    try expectTolerant(AutonomySeverity.allCases.map(\.rawValue), fallback: AutonomySeverity.info)
    try expectTolerant(AutonomyIncidentKind.allCases.map(\.rawValue), fallback: AutonomyIncidentKind.unknown)
    try expectTolerant(AutonomyIncidentState.allCases.map(\.rawValue), fallback: AutonomyIncidentState.quarantined)
    try expectTolerant(["draft", "review", "feedback"], fallback: CrossReviewStageKind.draft)
    try expectTolerant(["pending", "in_progress", "completed", "interrupted", "failed"], fallback: CrossReviewStageStatus.interrupted)
    try expectTolerant(["preparing", "launching", "launched", "uncertain"], fallback: HandoffPlanStepLaunchState.uncertain)
    try expectTolerant(HandoffPlanPauseReason.allCases.map(\.rawValue), fallback: HandoffPlanPauseReason.planModified)
    try expectTolerant(["waiting", "predecessorFailed", "expired"], fallback: HandoffPlanQueueState.predecessorFailed)
    try expectTolerant(["gmail", "icloud", "fastmail", "custom"], fallback: MailAccountConfig.Preset.custom)
    try expectTolerant(["standard", "fullAccess"], fallback: AccessMode.standard)
    try expectTolerant(["waiting", "running", "failed", "notConfirmed"], fallback: OverviewActionRecord.State.notConfirmed)
}

@Test func savedStateWithUnknownValuesKeepsItsChatsAndProjectsAndResumesNothing() throws {
    let project = Project(path: "/sample/app")
    var chat = Chat(id: "chat", projectID: project.id, title: "Title", model: "model")
    chat.job = ChatJob(doneWhen: "Checks pass")
    chat.crossReview = CrossReviewState.start(task: "Task", totalRounds: 1, authorModel: nil, authorEffort: nil,
                                              reviewerModel: "model", reviewerEffort: "high",
                                              reviewerModelLocked: false, reviewerEffortLocked: false)
    chat.codingWorker = CodingWorkerState(id: "worker", goal: "Goal", model: "model", effort: "high", maxTurns: 5, timeoutSeconds: 60)
    var state = SavedState()
    state.projects = [project]
    state.chats = [chat]
    state.mailAccount = MailAccountConfig()
    state.handoffPlanControls = ["plan": HandoffPlanControl(stepLaunchStates: ["step": .launched], autoAdvanceEnabled: true,
                                                            pausedReason: .userPaused)]
    let newer = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        .replacingOccurrences(of: #""(status|kind|preset|pausedReason|step)":"[^"]+""#, with: #""$1":"from_newer_build""#,
                              options: .regularExpression)

    let loaded = try ConversationIdentity.migrated(JSONDecoder().decode(SavedState.self, from: Data(newer.utf8)))
    #expect(loaded.projects == [project])
    #expect(loaded.chats.map(\.id) == ["chat"])
    let restored = try #require(loaded.chats.first)
    #expect(restored.job?.status == .cancelled)
    #expect(restored.codingWorker?.status == .cancelled)
    #expect(restored.crossReview?.status == .paused)
    #expect(restored.crossReview?.rounds.first?.stages.map(\.status) == [.interrupted, .interrupted, .interrupted])
    #expect(loaded.mailAccount?.preset == .custom)
    #expect(loaded.mailAccount?.imapHost == state.mailAccount?.imapHost)
    let control = try #require(loaded.handoffPlanControls?["plan"])
    #expect(control.stepLaunchStates == ["step": .uncertain])
    #expect(control.autoAdvanceEnabled)
    #expect(control.pausedReason?.requiresReapproval == true)
}

/// Paths whose value in `expected` is missing or different in `actual`.
private func lostPaths(_ expected: JSONValue, in actual: JSONValue?, at path: String = "state") -> [String] {
    switch (expected, actual) {
    case (.object(let expected), .object(let actual)):
        expected.flatMap { lostPaths($0.value, in: actual[$0.key], at: "\(path).\($0.key)") }
    case (.array(let expected), .array(let actual)) where expected.count == actual.count:
        zip(expected, actual).enumerated().flatMap { lostPaths($1.0, in: $1.1, at: "\(path)[\($0)]") }
    default:
        expected == actual ? [] : [path]
    }
}

/// `ChatDirectoryRuntime` reads the stored JSON by property name, so a renamed property would silently read as empty there.
/// `scripts/test-chat-directory-state.py` runs its readers on the same file.
@Test func savedStateKeepsEveryKeyOfTheFixtureSharedWithPython() throws {
    let fixture = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/saved-state.json"))
    let state = try JSONDecoder().decode(SavedState.self, from: fixture)
    let stored = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(state))
    #expect(lostPaths(try JSONDecoder().decode(JSONValue.self, from: fixture), in: stored) == [])
}

/// A state with every stored enum set to a known value that differs from its fallback.
private func stateWithEveryEnum() throws -> SavedState {
    var project = Project(path: "/sample/app")
    project.accessMode = .fullAccess
    project.defaultChatAccessMode = .fullAccess
    project.autonomyMode = .fullCycle
    var chat = Chat(id: "chat", projectID: project.id, title: "Title", model: "model")
    chat.accessMode = .fullAccess
    chat.route = .direct
    chat.job = ChatJob(doneWhen: "Checks pass", announced: "Checks pass")
    chat.crossReview = CrossReviewState.start(task: "Task", totalRounds: 1, authorModel: nil, authorEffort: nil,
                                              reviewerModel: "model", reviewerEffort: "high",
                                              reviewerModelLocked: false, reviewerEffortLocked: false)
    chat.codingWorker = CodingWorkerState(id: "worker", goal: "Goal", model: "model", effort: "high", maxTurns: 5, timeoutSeconds: 60)
    let action = try JSONDecoder().decode(OverviewActionRecord.self, from: Data("""
        {"id":"action","projectID":"\(project.id.uuidString)","cardID":"card","actionID":"send","label":"Send","digest":"d",
         "usesHandler":false,"state":"failed","created":0}
        """.utf8))
    var profile = AgentPermissionProfile.unrestricted
    profile.audit = true
    var state = SavedState()
    state.projects = [project]
    state.chats = [chat]
    state.defaultRoute = .direct
    state.autonomySelfHealingMode = .live
    state.mailAccount = MailAccountConfig()
    state.overviewActions = [action]
    state.roles = AgentRoleCatalog(custom: [AgentRole(id: "custom", titleRU: "Роль", titleEN: "Role", summaryRU: "", summaryEN: "",
                                                      profile: profile, builtin: false)])
    state.handoffPlanControls = ["plan": HandoffPlanControl(stepLaunchStates: ["step": .launched], pausedReason: .userPaused)]
    return state
}

/// `json` with the value at `path` replaced; a number in the path is an array index.
private func replacing(_ json: Any, at path: ArraySlice<String>, with value: Any) throws -> Any {
    guard let key = path.first else { return value }
    if var array = json as? [Any] {
        let index = try #require(Int(key))
        array[index] = try replacing(array[index], at: path.dropFirst(), with: value)
        return array
    }
    var object = try #require(json as? [String: Any])
    object[key] = try replacing(#require(object[key], "no stored value at \(key)"), at: path.dropFirst(), with: value)
    return object
}
private func newerBuild(_ state: SavedState, at path: String, _ value: Any = "from_newer_build") throws -> Data {
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state))
    return try JSONSerialization.data(withJSONObject: replacing(json, at: path.split(separator: ".").map(String.init)[...], with: value))
}
private func decodeReporting(_ data: Data) throws -> (state: SavedState, lossy: Bool) {
    let report = DowngradeReport(), decoder = JSONDecoder()
    decoder.userInfo[SavedState.downgradeReportKey] = report
    return (try decoder.decode(SavedState.self, from: data), report.isLossy)
}

@Test func everyStoredEnumFallsBackSafelyAndReportsTheDowngrade() throws {
    let state = try stateWithEveryEnum()
    #expect(try !decodeReporting(JSONEncoder().encode(state)).lossy)
    let cases: [(path: String, isSafe: (SavedState) -> Bool)] = [
        ("projects.0.accessMode", { $0.projects[0].accessMode == .standard }),
        ("projects.0.defaultChatAccessMode", { $0.projects[0].defaultChatAccessMode == .standard }),
        ("projects.0.autonomyMode", { $0.projects[0].resolvedAutonomyMode == .off }),
        ("autonomySelfHealingMode", { $0.autonomySelfHealingMode == .off }),
        ("chats.0.accessMode", { $0.chats[0].accessMode == .standard }),
        ("chats.0.job.status", { $0.chats[0].job?.status == .cancelled && $0.chats[0].job?.announced == nil && $0.chats[0].job?.pendingNote == nil }),
        ("chats.0.crossReview.status", { $0.chats[0].crossReview?.status == .paused }),
        ("chats.0.crossReview.rounds.0.review.kind", { $0.chats[0].crossReview?.rounds[0].review.kind == .draft }),
        ("chats.0.crossReview.rounds.0.review.status", { $0.chats[0].crossReview?.rounds[0].review.status == .interrupted }),
        ("chats.0.codingWorker.status", { $0.chats[0].codingWorker?.status == .cancelled }),
        ("mailAccount.preset", { $0.mailAccount?.preset == .custom }),
        ("overviewActions.0.state", { $0.overviewActions?[0].state == .notConfirmed }),
        ("handoffPlanControls.plan.stepLaunchStates.step", { $0.handoffPlanControls?["plan"]?.stepLaunchStates == ["step": .uncertain] }),
        ("handoffPlanControls.plan.pausedReason", { $0.handoffPlanControls?["plan"]?.pausedReason == .planModified }),
    ]
    for (path, isSafe) in cases {
        let loaded = try decodeReporting(newerBuild(state, at: path))
        #expect(loaded.lossy, "\(path)")
        #expect(isSafe(loaded.state), "\(path)")
        #expect(loaded.state.projects.map(\.id) == state.projects.map(\.id) && loaded.state.chats.map(\.id) == ["chat"], "\(path)")
    }
    // Every route of older builds reads as direct too, so it says nothing about a newer one.
    for path in ["chats.0.route", "defaultRoute"] {
        let loaded = try decodeReporting(newerBuild(state, at: path))
        #expect(!loaded.lossy && loaded.state.chats[0].route == .direct && loaded.state.defaultRoute == .direct)
    }
}

@Test func aCustomRoleOfANewerBuildLosesEveryRightWhileTheProfileItselfStaysStrict() throws {
    let state = try stateWithEveryEnum()
    let minimal = AgentPermissionProfile(filesystem: .readOnly, network: false, webSearch: false, shell: .off, projectWrites: .ask,
                                         browser: .off, connectors: .off, cookieImport: .none, approvals: .blocked)
    let newerCase = ["from_newer_build": [String: String]()]
    let dimensions: [(name: String, value: Any)] = [
        ("filesystem", newerCase), ("shell", "from_newer_build"), ("projectWrites", "from_newer_build"), ("browser", "from_newer_build"),
        ("connectors", "from_newer_build"), ("cookieImport", newerCase), ("approvals", "from_newer_build"),
    ]
    let profile = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AgentPermissionProfile.unrestricted))
    for (name, value) in dimensions {
        let loaded = try decodeReporting(newerBuild(state, at: "roles.custom.0.profile." + name, value))
        let role = try #require(loaded.state.roles?.custom.first)
        #expect(loaded.lossy && role.profile == minimal && role.id == "custom" && role.titleEN == "Role", "\(name)")
        #expect(!role.profile.effective.isUnrestricted && role.legacyAccessMode == .standard, "\(name)")
        let strict = try JSONSerialization.data(withJSONObject: replacing(profile, at: [name], with: value))
        #expect(throws: DecodingError.self, "\(name)") { try JSONDecoder().decode(AgentPermissionProfile.self, from: strict) }
    }
}

/// The file as another build left it: `app` rows are written by this connection and stay in the WAL while it is open.
private final class NewerBuildDatabase {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("metadata.sqlite")
    var backup: URL { file.appendingPathExtension("pre-downgrade-backup") }
    private var db: OpaquePointer?
    init() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB NOT NULL)", nil, nil, nil) == SQLITE_OK)
    }
    deinit { sqlite3_close(db); try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    func write(_ app: Data) {
        let hex = app.map { String(format: "%02x", $0) }.joined()
        #expect(sqlite3_exec(db, "INSERT OR REPLACE INTO state VALUES ('app', x'\(hex)')", nil, nil, nil) == SQLITE_OK)
    }
    func app(in url: URL) throws -> Data {
        var handle: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(handle) }
        try #require(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        try #require(sqlite3_prepare_v2(handle, "SELECT value FROM state WHERE key='app'", -1, &statement, nil) == SQLITE_OK)
        try #require(sqlite3_step(statement) == SQLITE_ROW)
        return Data(bytes: try #require(sqlite3_column_blob(statement, 0)), count: Int(sqlite3_column_bytes(statement, 0)))
    }
}

@Test func aNewerBuildsStateIsBackedUpBeforeTheFirstWrite() async throws {
    let database = try NewerBuildDatabase()
    let state = try stateWithEveryEnum()
    database.write(try JSONEncoder().encode(state))
    let store = AppStore(file: database.file)
    _ = try await store.load()
    #expect(await store.consumeDowngradeBackup() == nil)
    #expect(!FileManager.default.fileExists(atPath: database.backup.path))

    // A fresh start of an older build. The newer row is still only in the WAL.
    let newer = try newerBuild(state, at: "chats.0.job.status")
    database.write(newer)
    let older = AppStore(file: database.file)
    var loaded = try await older.load()
    #expect(await older.consumeDowngradeBackup() == database.backup)
    #expect(await older.consumeDowngradeBackup() == nil)
    loaded.chats[0].title = "Renamed"
    try await older.save(loaded)
    #expect(try database.app(in: database.file) != newer)
    #expect(try database.app(in: database.backup) == newer)

    // A newer build writes while this one runs, and the next read happens inside a write transaction.
    let later = try newerBuild(state, at: "projects.0.accessMode")
    database.write(later)
    try await older.saveDeletingChat(loaded, threadID: "gone")
    #expect(try database.app(in: database.backup) == later)
    #expect(try FileManager.default.contentsOfDirectory(atPath: database.file.deletingLastPathComponent().path)
        .allSatisfy { !$0.contains("pre-downgrade-backup.") })
}

@Test func aFailedDowngradeBackupKeepsTheStoredStateUntouched() async throws {
    let database = try NewerBuildDatabase()
    let state = try stateWithEveryEnum(), newer = try newerBuild(state, at: "chats.0.job.status")
    database.write(newer)
    // A folder with content in place of the backup file cannot be replaced.
    try FileManager.default.createDirectory(at: database.backup.appendingPathComponent("kept"), withIntermediateDirectories: true)
    let store = AppStore(file: database.file)
    await #expect(throws: ClientFailure.self) { try await store.load() }
    await #expect(throws: ClientFailure.self) { try await store.save(state) }
    #expect(try database.app(in: database.file) == newer)
}

@Test func identityVersionsUpTo3AreAcceptedAndNeverLowered() throws {
    var state = SavedState()
    state.chats = [Chat(id: "chat", projectID: UUID(), title: "Title", model: "model")]
    for (stored, expected) in [(nil, 2), (1, 2), (2, 2), (3, 3)] as [(Int?, Int)] {
        state.identityVersion = stored
        #expect(try ConversationIdentity.migrated(state).identityVersion == expected)
    }
    for unsupported in [-1, 0, 4, 99] {
        state.identityVersion = unsupported
        #expect(throws: ClientFailure.self) { try ConversationIdentity.migrated(state) }
    }
    // Only a state before version 2 gets the missing references filled in.
    state.chats[0].nativeSession = nil; state.defaultConnection = nil
    state.identityVersion = 1
    #expect(try ConversationIdentity.migrated(state).chats[0].nativeSession?.nativeID == "chat")
    for version in [2, 3] {
        state.identityVersion = version
        #expect(throws: ClientFailure.self) { try ConversationIdentity.migrated(state) }
    }
}
