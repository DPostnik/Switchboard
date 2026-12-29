import Darwin
import Foundation
import Testing
import AppCore
@testable import AppUI

private func decodeStatus(_ json: String) throws -> VerificationStatus {
    try VerificationStatus.decode(Data(json.utf8))
}

@Test func verificationPolicyWakesFirstValidSameProjectChatOnce() throws {
    let entry1 = "11111111-1111-1111-1111-111111111111"
    let entry2 = "22222222-2222-2222-2222-222222222222"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 2,
      "release_slot": null,
      "waitlist": [
        {"id": "\(entry1)", "kind": "live", "requester": {"claudeSession": "archived"}, "title": "Archived", "queued_at": 10, "attempts": 0, "status": "waiting"},
        {"id": "\(entry2)", "kind": "live", "requester": {"antigravityConversation": "live-2"}, "title": "Live 2", "queued_at": 20, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let decision1 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1",
        status: status,
        hostState: VerificationHostProjectState(),
        now: 1000,
        restartRequested: false,
        executorLocked: false,
        buildingFreeSince: nil,
        resolveChat: { req in
            req["antigravityConversation"] == "live-2" ? (chatID: "chat-2", isBusy: false, isAvailable: true) : nil
        },
        hasQueuedLocalID: { _ in false }
    )
    #expect(decision1.wakes.count == 1)
    #expect(decision1.wakes.first?.chatID == "chat-2")
    #expect(decision1.wakes.first?.entryID == entry2)
    #expect(decision1.updatedState.removedWaitlistIds == [entry1])
    #expect(decision1.updatedState.reservedWaitlist?.entry_id == entry2)

    // Evaluating again within claim window does not double-wake.
    let decision2 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1",
        status: status,
        hostState: decision1.updatedState,
        now: 1030,
        restartRequested: false,
        executorLocked: false,
        buildingFreeSince: nil,
        resolveChat: { req in
            req["antigravityConversation"] == "live-2" ? (chatID: "chat-2", isBusy: false, isAvailable: true) : nil
        },
        hasQueuedLocalID: { _ in false }
    )
    #expect(decision2.wakes.isEmpty)
}

@Test func verificationPolicyBlocksWakesWhenRestartPending() throws {
    let entry1 = "11111111-1111-1111-1111-111111111111"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 2,
      "release_slot": null,
      "waitlist": [
        {"id": "\(entry1)", "kind": "live", "requester": {"antigravityConversation": "live-1"}, "title": "Live 1", "queued_at": 10, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let decision = VerificationQueuePolicy.evaluate(
        projectID: "proj-1",
        status: status,
        hostState: VerificationHostProjectState(),
        now: 1000,
        restartRequested: true,
        executorLocked: false,
        buildingFreeSince: nil,
        resolveChat: { _ in (chatID: "chat-1", isBusy: false, isAvailable: true) },
        hasQueuedLocalID: { _ in false }
    )
    #expect(decision.wakes.isEmpty)
}

@Test func verificationPolicyDemotesUnresponsiveHeadAndAdvancesToNext() throws {
    let entry1 = "11111111-1111-1111-1111-111111111111"
    let entry2 = "22222222-2222-2222-2222-222222222222"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 3,
      "release_slot": null,
      "waitlist": [
        {"id": "\(entry1)", "kind": "live", "requester": {"antigravityConversation": "c1"}, "title": "C1", "queued_at": 10, "attempts": 0, "status": "waiting"},
        {"id": "\(entry2)", "kind": "live", "requester": {"antigravityConversation": "c2"}, "title": "C2", "queued_at": 20, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let resolve: ([String: String]) -> (chatID: String, isBusy: Bool, isAvailable: Bool)? = { req in
        if req["antigravityConversation"] == "c1" { return ("chat-1", true, true) }
        if req["antigravityConversation"] == "c2" { return ("chat-2", false, true) }
        return nil
    }
    let d1 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: VerificationHostProjectState(),
        now: 1000, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d1.wakes.map(\.chatID) == ["chat-1"])

    // Busy head gets up to 5 minutes; at +4 min it still holds the line.
    let d2 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d1.updatedState,
        now: 1000 + 4 * 60, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d2.wakes.isEmpty)

    // At +5 min busy head is demoted and chat-2 is woken.
    let d3 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d2.updatedState,
        now: 1000 + 5 * 60 + 1, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d3.updatedState.demotedWaitlistIds.contains(where: { $0.id == entry1 && $0.generation == 3 }))
    #expect(d3.wakes.map(\.chatID) == ["chat-2"])
}

@Test func verificationPolicyDetectsCrashedBuildingExecutorAndWakesNext() throws {
    let slotID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    let entry1 = "11111111-1111-1111-1111-111111111111"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 5,
      "release_slot": {
        "slot_id": "\(slotID)",
        "generation": 5,
        "holder_requester": {"antigravityConversation": "dead"},
        "holder_title": "Crashed",
        "batch_id": "b1",
        "reserved_entry_id": null,
        "stage": "building",
        "acquired_at": 900,
        "stage_updated_at": 900,
        "expires_at": null,
        "expired": false
      },
      "waitlist": [
        {"id": "\(entry1)", "kind": "live", "requester": {"antigravityConversation": "next"}, "title": "Next", "queued_at": 950, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let d1 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: VerificationHostProjectState(),
        now: 1015, restartRequested: false, executorLocked: false, buildingFreeSince: 1000,
        resolveChat: { req in req["antigravityConversation"] == "next" ? ("chat-next", false, true) : nil },
        hasQueuedLocalID: { _ in false }
    )
    #expect(d1.updatedState.forceReleasedSlots.contains(where: { $0.slot_id == slotID && $0.reason == "crashed_executor" }))
    #expect(d1.wakes.map(\.chatID) == ["chat-next"])
}

@Test func verificationQueueIOProbesExecutorLockAccurately() throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("verif-io-\(UUID().uuidString)")
    let dir = temp.appendingPathComponent(".build/verification", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let lockURL = dir.appendingPathComponent("executor.lock")
    FileManager.default.createFile(atPath: lockURL.path, contents: Data())

    #expect(VerificationQueueIO.probeExecutorLocked(projectPath: temp.path) == false)
    let fd = open(lockURL.path, O_RDWR)
    #expect(fd >= 0)
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(VerificationQueueIO.probeExecutorLocked(projectPath: temp.path) == true)
    _ = flock(fd, LOCK_UN)
    close(fd)
    #expect(VerificationQueueIO.probeExecutorLocked(projectPath: temp.path) == false)
}

@Test @MainActor func verificationObserverPerFileScanSkipsUnchangedAndUpdatesSnapshotOnlyWhenChanged() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("verif-scan-\(UUID().uuidString)")
    let verifDir = root.appendingPathComponent(".build/verification", isDirectory: true)
    try FileManager.default.createDirectory(at: verifDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let statusURL = verifDir.appendingPathComponent("status.json")
    let statusV1 = """
    {"schemaVersion":1,"tasks":[],"slot_generation":1,"release_slot":null,"waitlist":[]}
    """
    try Data(statusV1.utf8).write(to: statusURL)

    let model = WorkspaceModel(
        agents: [],
        store: AppStore(file: root.appendingPathComponent("metadata.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    let project = Project(path: root.path)
    model.state.projects = [project]

    let observer = VerificationQueueObserver(hostStateURL: root.appendingPathComponent("host-state.json"))
    observer.start(model: model)
    defer { observer.stop() }

    await observer.reconcileAllAsync()
    let diag1 = await observer.diagnosticsSnapshot()
    #expect(diag1.statusReadCount == 1)
    #expect(observer.snapshots[root.path]?.status?.slot_generation == 1)

    var publishCount = 0
    let cancellable = observer.objectWillChange.sink { _ in publishCount += 1 }
    defer { cancellable.cancel() }

    // Unchanged status.json: no re-read and no redundant snapshot publish.
    await observer.reconcileAllAsync()
    let diag2 = await observer.diagnosticsSnapshot()
    #expect(diag2.statusReadCount == 1)
    #expect(publishCount == 0)

    // Modified status.json: triggers re-read and publishes updated snapshot.
    let statusV2 = """
    {"schemaVersion":1,"tasks":[],"slot_generation":2,"release_slot":null,"waitlist":[]}
    """
    try Data(statusV2.utf8).write(to: statusURL, options: .atomic)
    await observer.reconcileAllAsync()
    let diag3 = await observer.diagnosticsSnapshot()
    #expect(diag3.statusReadCount == 2)
    #expect(observer.snapshots[root.path]?.status?.slot_generation == 2)
    #expect(publishCount == 1)
}

@Test @MainActor func verificationObserverFiltersSelfWriteAndDetectsConcurrentExternalWrite() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("verif-ext-\(UUID().uuidString)")
    let verifDir = root.appendingPathComponent(".build/verification", isDirectory: true)
    try FileManager.default.createDirectory(at: verifDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let statusURL = verifDir.appendingPathComponent("status.json")
    try Data(#"{"schemaVersion":1,"tasks":[],"slot_generation":1,"release_slot":null,"waitlist":[]}"#.utf8).write(to: statusURL)

    let model = WorkspaceModel(
        agents: [],
        store: AppStore(file: root.appendingPathComponent("metadata.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.state.projects = [Project(path: root.path)]

    let observer = VerificationQueueObserver(hostStateURL: root.appendingPathComponent("host-state.json"))
    observer.start(model: model)
    defer { observer.stop() }
    await observer.reconcileAllAsync(forceWritePaths: [root.path])

    // The queue reads the heavy-job count from the app, because `ps` cannot run under the external boundary.
    let written = try JSONDecoder().decode(VerificationHostDirectives.self,
                                           from: Data(contentsOf: verifDir.appendingPathComponent("host-directives.json")))
    #expect((written.heavyJobCount ?? -1) >= 0)

    // Immediately after our own write, the self-write filter matches (inode, mtime, contentDigest).
    #expect(await observer.shouldFilterEventForTesting(projectPath: root.path) == true)

    // Concurrent external write replacing host-directives.json atomically (new inode + content).
    let directivesURL = verifDir.appendingPathComponent("host-directives.json")
    try Data(#"{"schemaVersion":1,"appPid":99999,"observerAliveAt":1,"restartPending":true}"#.utf8)
        .write(to: directivesURL, options: .atomic)
    #expect(await observer.shouldFilterEventForTesting(projectPath: root.path) == false)

    // Rewrite via observer, then simulate same-inode in-place overwrite with preserved mtime (contentDigest differs).
    let directives = VerificationHostDirectives(
        appPid: ProcessInfo.processInfo.processIdentifier,
        observerAliveAt: 42,
        restartPending: false,
        busyChatRequesters: [],
        forceReleasedSlots: [],
        removedWaitlistIds: [],
        demotedWaitlistIds: [],
        reservedWaitlist: nil
    )
    await observer.writeHostDirectives(projectPath: root.path, directives: directives, revision: 99)
    #expect(await observer.shouldFilterEventForTesting(projectPath: root.path) == true)

    var beforeStat = stat()
    #expect(lstat(directivesURL.path, &beforeStat) == 0)
    let handle = try FileHandle(forWritingTo: directivesURL)
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data(#"{"tampered":true}"#.utf8))
    try handle.close()
    // Restore original mtime so inode and mtime both match while contentDigest differs.
    var times = [
        timespec(tv_sec: beforeStat.st_atimespec.tv_sec, tv_nsec: beforeStat.st_atimespec.tv_nsec),
        timespec(tv_sec: beforeStat.st_mtimespec.tv_sec, tv_nsec: beforeStat.st_mtimespec.tv_nsec)
    ]
    _ = utimensat(AT_FDCWD, directivesURL.path, &times, 0)
    #expect(await observer.shouldFilterEventForTesting(projectPath: root.path) == false)
}

@Test @MainActor func verificationObserverMonotonicRevisionAndWriteInterruptionDurability() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("verif-rev-\(UUID().uuidString)")
    let verifDir = root.appendingPathComponent(".build/verification", isDirectory: true)
    try FileManager.default.createDirectory(at: verifDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let hostStateURL = root.appendingPathComponent("host-state.json")
    let observer = VerificationQueueObserver(hostStateURL: hostStateURL)

    var stateV1 = VerificationHostState()
    stateV1.projects["p1"] = VerificationHostProjectState(removedWaitlistIds: ["old-entry"])
    var stateV2 = VerificationHostState()
    stateV2.projects["p1"] = VerificationHostProjectState(removedWaitlistIds: ["new-entry"])

    // Write rev 2, then attempt stale rev 1 (simulating re-entrant read-modify-write).
    await observer.persistHostState(stateV2, revision: 2)
    await observer.persistHostState(stateV1, revision: 1)

    let dirsV1 = VerificationHostDirectives(
        appPid: 1, observerAliveAt: 10, restartPending: false,
        busyChatRequesters: [], forceReleasedSlots: [], removedWaitlistIds: ["old-entry"],
        demotedWaitlistIds: [], reservedWaitlist: nil
    )
    let dirsV2 = VerificationHostDirectives(
        appPid: 1, observerAliveAt: 20, restartPending: true,
        busyChatRequesters: [], forceReleasedSlots: [], removedWaitlistIds: ["new-entry"],
        demotedWaitlistIds: [], reservedWaitlist: nil
    )
    await observer.writeHostDirectives(projectPath: root.path, directives: dirsV2, revision: 2)
    await observer.writeHostDirectives(projectPath: root.path, directives: dirsV1, revision: 1)

    let diag = await observer.diagnosticsSnapshot()
    #expect(diag.skippedStaleHostStateWrites == 1)
    #expect(diag.skippedStaleDirectiveWrites == 1)

    let loadedState = try JSONDecoder().decode(VerificationHostState.self, from: Data(contentsOf: hostStateURL))
    #expect(loadedState.projects["p1"]?.removedWaitlistIds == ["new-entry"])
    let directivesURL = verifDir.appendingPathComponent("host-directives.json")
    let loadedDirs = try JSONDecoder().decode(VerificationHostDirectives.self, from: Data(contentsOf: directivesURL))
    #expect(loadedDirs.restartPending == true)
    #expect(loadedDirs.removedWaitlistIds == ["new-entry"])

    // Write interruption: cancel a task mid-write and verify atomic files stay valid with no .tmp leftovers.
    var stateV3 = VerificationHostState()
    stateV3.projects["p1"] = VerificationHostProjectState(removedWaitlistIds: ["v3-entry"])
    let dirsV3 = VerificationHostDirectives(
        appPid: 2, observerAliveAt: 30, restartPending: false,
        busyChatRequesters: [], forceReleasedSlots: [], removedWaitlistIds: ["v3-entry"],
        demotedWaitlistIds: [], reservedWaitlist: nil
    )
    let interrupted = Task {
        await observer.persistHostState(stateV3, revision: 3)
        await observer.writeHostDirectives(projectPath: root.path, directives: dirsV3, revision: 3)
    }
    interrupted.cancel()
    await interrupted.value
    // Drain ioQueue via diagnosticsSnapshot to ensure all queued atomic renames have settled.
    _ = await observer.diagnosticsSnapshot()

    let afterState = try JSONDecoder().decode(VerificationHostState.self, from: Data(contentsOf: hostStateURL))
    #expect(afterState.projects["p1"]?.removedWaitlistIds == ["v3-entry"])
    let afterDirs = try JSONDecoder().decode(VerificationHostDirectives.self, from: Data(contentsOf: directivesURL))
    #expect(afterDirs.removedWaitlistIds == ["v3-entry"])
    let leftoverTemps = try FileManager.default.contentsOfDirectory(atPath: verifDir.path).filter { $0.hasSuffix(".tmp") }
    #expect(leftoverTemps.isEmpty)
}

@Test @MainActor func wave2BOffMainObserverProposalsAndHandoffsHaveZeroMainThreadIO() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("wave2b-offmain-\(UUID().uuidString)")
    let verifDir = root.appendingPathComponent(".build/verification", isDirectory: true)
    let settingsInbox = root.appendingPathComponent("settings-proposals", isDirectory: true)
    let handoffInbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    let plansDir = root.appendingPathComponent("handoff-plans", isDirectory: true)
    try FileManager.default.createDirectory(at: verifDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: settingsInbox, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: handoffInbox, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    try Data(#"{"schemaVersion":1,"tasks":[],"slot_generation":1,"release_slot":null,"waitlist":[]}"#.utf8)
        .write(to: verifDir.appendingPathComponent("status.json"))

    Perf.resetMainThreadIOCounts()

    let model = WorkspaceModel(
        agents: [],
        store: AppStore(file: root.appendingPathComponent("metadata.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    let project = Project(path: root.path)
    let chat = Chat(id: "chat-offmain", projectID: project.id, title: "OffMain", model: "m")
    model.state.projects = [project]
    model.state.chats = [chat]
    model.settingsProposalDirectory = settingsInbox
    model.handoffProposalDirectory = handoffInbox
    model.handoffPlansDirectory = plansDir

    // Stage a handoff plan with a staged step so refreshHandoffPlansAsync must reconcile & restore the card off-main.
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 1", status: .staged)
    let plan = HandoffPlan(sourceChatID: chat.id, title: "OffMain Plan", steps: [step1])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))

    let observer = VerificationQueueObserver(hostStateURL: root.appendingPathComponent("host-state.json"))
    observer.start(model: model)
    defer { observer.stop() }

    await observer.reconcileAllAsync(forceWritePaths: [root.path])
    await model.refreshSettingsProposalsAsync()
    #expect(model.settingsProposalsLoaded == true)
    await model.refreshSettingsProposalsAsync()
    await model.refreshHandoffProposalsAsync()
    await model.refreshHandoffPlansAsync()

    let expectedDetID = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step1.id)
    #expect(model.handoffProposals.map(\.id) == [expectedDetID])

    let counts = Perf.mainThreadIOSnapshot()
    // Observer/host-state keys are never invoked on @MainActor by any test; proposal/handoff async paths
    // are additionally verified fatally under SWITCHBOARD_ASSERT_OFF_MAIN=1.
    #expect(counts["VerificationHostState.load"] == nil)
    #expect(counts["VerificationHostState.save"] == nil)
    #expect(counts["VerificationQueueIO.readStatus"] == nil)
    #expect(counts["VerificationQueueIO.probeExecutorLocked"] == nil)
    #expect(counts["VerificationQueueIO.writeHostDirectives"] == nil)
}

@Test @MainActor func verificationObserverAcceptsTurnsOfLinkedWorktreesAndRejectsUnrelatedProjects() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("verif-worktree-\(UUID().uuidString)").resolvingSymlinksInPath()
    defer { try? files.removeItem(at: root) }
    let main = root.appendingPathComponent("main"), worktree = root.appendingPathComponent("worktree"), other = root.appendingPathComponent("other")
    let gitDirectory = main.appendingPathComponent(".git/worktrees/worktree"), bundle = main.appendingPathComponent("build/Switchboard.app")
    for folder in [gitDirectory, bundle, worktree, other] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
    let link = worktree.appendingPathComponent(".git")
    try Data("gitdir: \(gitDirectory.path)\n".utf8).write(to: link)
    try Data("\(link.path)\n".utf8).write(to: gitDirectory.appendingPathComponent("gitdir"))
    try Data("../..\n".utf8).write(to: gitDirectory.appendingPathComponent("commondir"))

    let model = WorkspaceModel(
        agents: [],
        store: AppStore(file: root.appendingPathComponent("metadata.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.hostBundle = (bundle, bundle.appendingPathComponent("Contents/MacOS/Switchboard"))
    let projects = [main, worktree, other].map { Project(path: $0.path) }
    model.state.projects = projects
    model.state.chats = zip(["main", "worktree", "other"], projects).map { Chat(id: $0, projectID: $1.id, title: $0, model: "m") }

    let observer = VerificationQueueObserver(hostStateURL: root.appendingPathComponent("host-state.json"))
    observer.start(model: model)
    defer { observer.stop() }
    for id in ["main", "worktree", "other", "missing"] { observer.turnEnded(in: id, stopped: false) }
    #expect(observer.runningBuild.activeChats == ["main", "worktree"])
}

@Test func verificationPolicyKeepsARolledBackBatchUntilTheQueueEndsIt() throws {
    let entry = "11111111-1111-1111-1111-111111111111"
    func status(_ task: String) throws -> VerificationStatus {
        try decodeStatus("""
        {
          "schemaVersion": 1, "slot_generation": 4,
          "tasks": [{"id": "t", "status": "\(task)", "batch_id": "b"}],
          "release_slot": {"slot_id": "22222222-2222-2222-2222-222222222222", "generation": 4, "holder_title": "T", "batch_id": "b",
                           "stage": "awaiting_restart", "acquired_at": 1, "stage_updated_at": 1, "expires_at": 9000000},
          "waitlist": [{"id": "\(entry)", "kind": "live", "requester": {"claudeSession": "s"}, "title": "Next", "queued_at": 10, "attempts": 0, "status": "waiting"}]
        }
        """)
    }
    func evaluate(_ task: String, now: TimeInterval) throws -> VerificationWakeDecision {
        VerificationQueuePolicy.evaluate(
            projectID: "p", status: try status(task),
            hostState: VerificationHostProjectState(rolledBackBatches: [.init(batch_id: "b", reason: "crash_loop", at: 1000)]),
            now: now, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
            resolveChat: { _ in (chatID: "next", isBusy: false, isAvailable: true) }, hasQueuedLocalID: { _ in false })
    }
    // The slot of the batch counts as free, so the next chat is woken for the coming generation.
    let waiting = try evaluate("awaiting_live", now: 1010)
    #expect(waiting.updatedState.rolledBackBatches.map(\.batch_id) == ["b"] && waiting.wakes.map(\.chatID) == ["next"])
    #expect(waiting.updatedState.reservedWaitlist?.generation == 5)
    let ended = try evaluate("blocked", now: 1010)
    #expect(ended.updatedState.rolledBackBatches.isEmpty && ended.directivesChanged && ended.wakes.isEmpty)
    #expect(try evaluate("awaiting_live", now: 1000 + 24 * 3600 + 1).updatedState.rolledBackBatches.isEmpty)
}

@Test func verificationHostStateOfAnOlderBuildStillLoads() throws {
    let old = #"{"projects": {"p": {"forceReleasedSlots": [], "removedWaitlistIds": ["w"], "demotedWaitlistIds": [], "deliveredWakes": {"k": 1}, "lastWakeByChat": {}}}}"#
    let state = try JSONDecoder().decode(VerificationHostState.self, from: Data(old.utf8))
    #expect(state.projects["p"] == VerificationHostProjectState(removedWaitlistIds: ["w"], deliveredWakes: ["k": 1]))
    let new = VerificationHostState(projects: ["p": .init(graceRewakes: ["g": 2], lastAppPid: 42, rolledBackBatches: [.init(batch_id: "b", reason: "r", at: 1)])])
    #expect(try JSONDecoder().decode(VerificationHostState.self, from: JSONEncoder().encode(new)) == new)
}

@Test func verificationPolicyRewakesAfterRestartPendingTransitionAndPidChange() throws {
    let liveEntry = "11111111-1111-1111-1111-111111111111"
    let nonLiveEntry = "22222222-2222-2222-2222-222222222222"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 4,
      "release_slot": {
        "slot_id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        "generation": 4,
        "holder_requester": {"antigravityConversation": "live-1"},
        "holder_title": "Live 1",
        "batch_id": null,
        "reserved_entry_id": "\(liveEntry)",
        "stage": "reserved",
        "acquired_at": 990,
        "stage_updated_at": 990,
        "expires_at": 1170,
        "expired": false
      },
      "waitlist": [
        {"id": "\(liveEntry)", "kind": "live", "requester": {"antigravityConversation": "live-1"}, "title": "Live 1", "queued_at": 10, "attempts": 0, "status": "waiting"},
        {"id": "\(nonLiveEntry)", "kind": "non_live", "requester": {"antigravityConversation": "nonlive-1"}, "title": "NonLive 1", "queued_at": 20, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let resolve: ([String: String]) -> (chatID: String, isBusy: Bool, isAvailable: Bool)? = { req in
        if req["antigravityConversation"] == "live-1" { return ("chat-live", false, true) }
        if req["antigravityConversation"] == "nonlive-1" { return ("chat-nonlive", false, true) }
        return nil
    }

    // 1. Initial wake right before restart_pending flips on.
    let d1 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: VerificationHostProjectState(),
        now: 1000, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        appPid: 100, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(Set(d1.wakes.map(\.chatID)) == Set(["chat-live", "chat-nonlive"]))

    // 2. Restart becomes pending: no wakes emitted and pre-restart wake tokens for active waiters are cleared.
    let d2 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d1.updatedState,
        now: 1005, restartRequested: true, executorLocked: false, buildingFreeSince: nil,
        appPid: 100, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d2.wakes.isEmpty)
    #expect(d2.updatedState.deliveredWakes.isEmpty)
    #expect(d2.updatedState.lastWakeByChat.isEmpty)

    // 3. Restart clears 15 s later (within the 60 s rate-limit window): both waiters wake immediately.
    let d3 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d2.updatedState,
        now: 1020, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        appPid: 200, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(Set(d3.wakes.map(\.chatID)) == Set(["chat-live", "chat-nonlive"]))

    // 4. Even if the app restarts without persisting a restartRequested=true pass, a new PID still triggers re-wake.
    let d4 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d3.updatedState,
        now: 1035, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        appPid: 300, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(Set(d4.wakes.map(\.chatID)) == Set(["chat-live", "chat-nonlive"]))
}

@Test func verificationPolicyGraceWindowRewakesIdleHolderAndEmitsIncidentOnTimeout() throws {
    let entry1 = "11111111-1111-1111-1111-111111111111"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 7,
      "release_slot": null,
      "waitlist": [
        {"id": "\(entry1)", "kind": "live", "requester": {"antigravityConversation": "c1"}, "title": "Stranded Task", "queued_at": 10, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let resolve: ([String: String]) -> (chatID: String, isBusy: Bool, isAvailable: Bool)? = { req in
        req["antigravityConversation"] == "c1" ? ("chat-1", false, true) : nil
    }

    let d1 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: VerificationHostProjectState(),
        now: 1000, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        appPid: 100, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d1.wakes.map(\.chatID) == ["chat-1"])
    #expect(d1.incidents.isEmpty)

    // Before the grace window elapses, no duplicate wake is sent.
    let d2 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d1.updatedState,
        now: 1050, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        appPid: 100, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d2.wakes.isEmpty)
    #expect(d2.incidents.isEmpty)

    // Past the grace window while still idle and not queued: one retry wake is emitted.
    let d3 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d2.updatedState,
        now: 1000 + VerificationQueuePolicy.idleRewakeGraceSeconds,
        restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        appPid: 100, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d3.wakes.count == 1)
    #expect(d3.wakes.first?.chatID == "chat-1")
    #expect(d3.wakes.first?.localID.hasSuffix(":retry") == true)
    #expect(d3.incidents.isEmpty)

    // No third wake before the claim timeout.
    let d4 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d3.updatedState,
        now: 1140, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        appPid: 100, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d4.wakes.isEmpty)
    #expect(d4.incidents.isEmpty)

    // Past the idle claim timeout: head is demoted and one incident is emitted.
    let d5 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d4.updatedState,
        now: 1000 + VerificationQueuePolicy.idleClaimTimeoutSeconds + 1,
        restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        appPid: 100, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d5.updatedState.demotedWaitlistIds.contains(where: { $0.id == entry1 && $0.generation == 7 }))
    #expect(d5.incidents.count == 1)
    #expect(d5.incidents.first?.chatID == "chat-1")
    #expect(d5.incidents.first?.entryID == entry1)
    #expect(d5.incidents.first?.title == "Stranded Task")

    // Subsequent ticks do not re-emit the same incident for the demoted entry.
    let d6 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d5.updatedState,
        now: 1300, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        appPid: 100, resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d6.incidents.isEmpty)
}

@Test func verificationPolicyPrunesArchivedWaitlistEntryEvenWhileReleaseSlotIsBusy() throws {
    let slotID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    let archivedEntry = "11111111-1111-1111-1111-111111111111"
    let activeEntry = "22222222-2222-2222-2222-222222222222"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 4,
      "release_slot": {
        "slot_id": "\(slotID)",
        "generation": 4,
        "holder_requester": {"antigravityConversation": "holder"},
        "holder_title": "Active Build",
        "batch_id": "b1",
        "reserved_entry_id": null,
        "stage": "building",
        "acquired_at": 900,
        "stage_updated_at": 900,
        "expires_at": null,
        "expired": false
      },
      "waitlist": [
        {"id": "\(archivedEntry)", "kind": "live", "requester": {"claudeSession": "archived-sess"}, "title": "Archived Task", "queued_at": 910, "attempts": 0, "status": "waiting"},
        {"id": "\(activeEntry)", "kind": "live", "requester": {"antigravityConversation": "active-conv"}, "title": "Active Task", "queued_at": 920, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let decision = VerificationQueuePolicy.evaluate(
        projectID: "proj-1",
        status: status,
        hostState: VerificationHostProjectState(),
        now: 1000,
        restartRequested: false,
        executorLocked: true,
        buildingFreeSince: nil,
        resolveChat: { req in
            if req["antigravityConversation"] == "active-conv" { return ("chat-active", false, true) }
            return nil
        },
        hasQueuedLocalID: { _ in false }
    )
    #expect(decision.wakes.isEmpty)
    #expect(decision.directivesChanged == true)
    #expect(decision.updatedState.removedWaitlistIds == [archivedEntry])
    #expect(decision.orphanedWaitlistCleanups == [.init(entryID: archivedEntry, title: "Archived Task", kind: "live")])
}

@Test @MainActor func verificationObserverBlocksArchivingQueuedChatAndCleansUpOrphanedWaitlist() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("verif-archive-\(UUID().uuidString)")
    let verifDir = root.appendingPathComponent(".build/verification", isDirectory: true)
    try FileManager.default.createDirectory(at: verifDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let profile = try #require(AgentIntegrationFactory.profiles.first(where: { $0.restartRequester != nil }))
    let reqKey = try #require(profile.restartRequester?.key)

    let slotID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    let waitEntryID = "22222222-2222-2222-2222-222222222222"
    let statusURL = verifDir.appendingPathComponent("status.json")
    try Data("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 2,
      "release_slot": {
        "slot_id": "\(slotID)",
        "generation": 2,
        "holder_requester": {"\(reqKey)": "holder-sess"},
        "holder_title": "Holder Task",
        "batch_id": "b1",
        "reserved_entry_id": null,
        "stage": "preparing",
        "acquired_at": 100,
        "stage_updated_at": 100,
        "expires_at": 9999999999,
        "expired": false
      },
      "waitlist": [
        {"id": "\(waitEntryID)", "kind": "live", "requester": {"\(reqKey)": "waiter-sess"}, "title": "Waiter Task", "queued_at": 110, "attempts": 0, "status": "waiting"}
      ]
    }
    """.utf8).write(to: statusURL)

    let model = WorkspaceModel(
        agents: [],
        store: AppStore(file: root.appendingPathComponent("metadata.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    let project = Project(path: root.path)
    var holderChat = Chat(id: "chat-holder", projectID: project.id, title: "Holder", model: "fixture")
    holderChat.nativeSession = AgentSessionReference(connection: profile.connection, nativeID: "holder-sess")
    var waiterChat = Chat(id: "chat-waiter", projectID: project.id, title: "Waiter", model: "fixture")
    waiterChat.nativeSession = AgentSessionReference(connection: profile.connection, nativeID: "waiter-sess")
    var idleChat = Chat(id: "chat-idle", projectID: project.id, title: "Idle", model: "fixture")
    idleChat.nativeSession = AgentSessionReference(connection: profile.connection, nativeID: "idle-sess")
    model.state.projects = [project]
    model.state.chats = [holderChat, waiterChat, idleChat]

    model.verificationObserver.start(model: model)
    defer { model.verificationObserver.stop() }
    await model.verificationObserver.reconcileAllAsync()

    let holderReasonEN = model.archiveBlockReason(holderChat.id, language: .english)
    let holderReasonRU = model.archiveBlockReason(holderChat.id, language: .russian)
    #expect(holderReasonEN?.contains("release slot") == true)
    #expect(holderReasonRU?.contains("слот релиза") == true)

    let waiterReasonEN = model.archiveBlockReason(waiterChat.id, language: .english)
    let waiterReasonRU = model.archiveBlockReason(waiterChat.id, language: .russian)
    #expect(waiterReasonEN?.contains("position 1") == true)
    #expect(waiterReasonRU?.contains("позиции 1") == true)
    #expect(model.archiveBlockReason(idleChat.id, language: .english) == nil)

    // Explicit cleanup (as called on deleteChat/archive fallback) writes removedWaitlistIds and clears the hold.
    await model.verificationObserver.cleanupOrphanedWaitlistAsync(for: waiterChat, projectPath: root.path)
    let directives = try JSONDecoder().decode(VerificationHostDirectives.self,
                                              from: Data(contentsOf: verifDir.appendingPathComponent("host-directives.json")))
    #expect(directives.removedWaitlistIds.contains(waitEntryID))
    #expect(model.archiveBlockReason(waiterChat.id, language: .english) == nil)
}
