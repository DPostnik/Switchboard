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

// MARK: - Trains

private func trainStatus(_ state: String, leader: Int? = nil, extra: String = "", slot: String = "null", tasks: String = "[]") throws -> VerificationStatus {
    let leader = leader.map(String.init) ?? "null"
    let train = #"{"id":"train-1","state":"\#(state)","base_head_sha":"b","batch_id":"batch-1","task_ids":["a","b"],"leader_requester":{"claudeSession":"s1"},"leader_pid":\#(leader)\#(extra)}"#
    return try decodeStatus(#"{"schemaVersion":1,"tasks":\#(tasks),"release_slot":\#(slot),"active_train":\#(train),"train_runs":[\#(train)]}"#)
}
/// Chats `s1`, `s2`, ... answer; process 42 is the only one alive.
private func evaluateTrain(_ status: VerificationStatus, _ state: VerificationHostProjectState = .init(), now: TimeInterval = 1000, executorLocked: Bool = false, appPid: Int32? = nil, startedAt: TimeInterval? = nil,
                           restartRequested: Bool = false, owned: Set<String>? = nil) -> VerificationWakeDecision {
    VerificationQueuePolicy.evaluate(
        projectID: "p", status: status, hostState: state, now: now, restartRequested: restartRequested, executorLocked: executorLocked, buildingFreeSince: nil, appPid: appPid,
        processStartedAt: startedAt, ownedBatchIDs: owned, pidIsAlive: { $0 == 42 },
        resolveChat: { $0["claudeSession"].map { (chatID: $0, isBusy: false, isAvailable: true) } }, hasQueuedLocalID: { _ in false })
}
private func reloaded(_ state: VerificationHostProjectState) throws -> VerificationHostProjectState {
    try JSONDecoder().decode(VerificationHostProjectState.self, from: JSONEncoder().encode(state))
}

@Test func anExpiredCollectionIsContinuedOnceInAWhile() throws {
    let status = try trainStatus("collecting", extra: #","deadline_at":990"#)
    #expect(evaluateTrain(status, now: 989).trainContinuations.isEmpty && evaluateTrain(status, executorLocked: true).trainContinuations.isEmpty)
    let first = evaluateTrain(status)
    #expect(first.trainContinuations == [.init(trainID: "train-1", reason: "collecting_deadline_expired", batchID: "batch-1")])
    let state = try reloaded(first.updatedState)
    #expect(evaluateTrain(status, state, now: 1060).trainContinuations.isEmpty && evaluateTrain(status, state, now: 1301).trainContinuations.count == 1)
    // A living leader gets a moment to end the collection by itself.
    let led = try trainStatus("collecting", leader: 42, extra: #","deadline_at":990"#)
    #expect(evaluateTrain(led).trainContinuations.isEmpty && evaluateTrain(led, now: 1021).trainContinuations.count == 1)
}

@Test(arguments: ["pre_check", "running", "flake_check", "isolating", "base_health_check", "recombining", "infra_requeue"])
func aTrainWithoutItsLeaderIsContinued(_ state: String) throws {
    #expect(evaluateTrain(try trainStatus(state, leader: 7)).trainContinuations.map(\.reason) == ["leader_dead"])
    #expect(evaluateTrain(try trainStatus(state)).trainContinuations.count == 1)
    #expect(try evaluateTrain(trainStatus(state, leader: 42)).trainContinuations.isEmpty && evaluateTrain(trainStatus(state, leader: 7), executorLocked: true).trainContinuations.isEmpty)
}

@Test func aTrainTaskWakesItsChatOnceForEachOutcome() throws {
    func status(_ outcome: String) throws -> VerificationStatus {
        try trainStatus("running", leader: 42, tasks: #"[{"id":"a","status":"\#(outcome)","train_id":"train-1","requester":{"claudeSession":"s1"}}]"#)
    }
    for outcome in ["conflict", "stale", "failed", "base_broken", "published", "reverted", "escalated"] {
        let first = evaluateTrain(try status(outcome))
        #expect(first.wakes.map(\.chatID) == ["s1"] && first.updatedState.deliveredWakes["train:train-1:a:\(outcome)"] == 1000, "\(outcome)")
        // Two days and a restart later the train is still listed, so nothing repeats.
        #expect(evaluateTrain(try status(outcome), try reloaded(first.updatedState), now: 1000 + 48 * 3600).wakes.isEmpty, "\(outcome)")
    }
    for outcome in ["batch_conflict", "queued", "running", "levitating"] { #expect(evaluateTrain(try status(outcome)).wakes.isEmpty, "\(outcome)") }
}

@Test(arguments: ["conflict", "stale"]) func aTaskThatNeverBoardedWakesItsChatOnce(_ outcome: String) throws {
    func status(_ fields: String, _ outcome: String = outcome) throws -> VerificationStatus {
        try decodeStatus(#"{"schemaVersion":1,"tasks":[{"id":"a","status":"\#(outcome)","requester":{"claudeSession":"s1"}\#(fields)}]}"#)
    }
    for fields in [#","wake_sent_at":9"#, #","train_eligible":true"#] {
        let refused = try status(fields), first = evaluateTrain(refused), wake = try #require(first.wakes.first)
        #expect(first.wakes.count == 1 && wake.chatID == "s1" && first.updatedState.deliveredWakes["train:boarding:a:\(outcome)"] == 1000)
        #expect(wake.message.contains("did not board (\(outcome))") && !wake.message.contains("train"))
        for later in [1070, 1000 + 48 * 3600] as [TimeInterval] { #expect(evaluateTrain(refused, try reloaded(first.updatedState), now: later).wakes.isEmpty) }
        #expect(try evaluateTrain(status(fields, "batch_conflict")).wakes.isEmpty)
    }
    // A task of no train at all.
    #expect(try evaluateTrain(status("")).wakes.isEmpty)
    // The queue shows only the latest trains; an outcome that was told stays told.
    let told = evaluateTrain(try trainStatus("running", leader: 42, tasks: #"[{"id":"a","status":"\#(outcome)","train_id":"train-1","train_eligible":true,"requester":{"claudeSession":"s1"}}]"#))
    #expect(told.wakes.count == 1)
    #expect(try evaluateTrain(status(#","train_id":"train-1","train_eligible":true"#), told.updatedState, now: 1000 + 48 * 3600).wakes.isEmpty)
}

@Test func anUnknownTrainStateChangesNothing() throws {
    let slot = #"{"slot_id":"s","generation":1,"batch_id":"batch-1","holder_title":"Train","stage":"levitating","acquired_at":990,"stage_updated_at":990,"slot_kind":"train","train_id":"train-1"}"#
    let decision = evaluateTrain(try trainStatus("teleporting", slot: slot))
    #expect(decision.trainContinuations.isEmpty && decision.wakes.isEmpty && decision.updatedState.forceReleasedSlots.isEmpty)
}

@Test func participantsConfirmTheRunningTrainAndTheLeaderAnswersForTheRest() throws {
    let slot = #"{"slot_id":"s","generation":1,"batch_id":"batch-1","holder_requester":{"claudeSession":"s1"},"holder_title":"Train","stage":"awaiting_restart","acquired_at":900,"stage_updated_at":1000,"expires_at":1900,"slot_kind":"train","train_id":"train-1","train_leader":{"claudeSession":"s1"},"participant_requesters":[{"claudeSession":"s1"},{"claudeSession":"s2"},{"claudeSession":"s3"}]}"#
    let status = try trainStatus("awaiting_restart", extra: #","participant_confirmations":{"{\"claudeSession\":\"s3\"}":{"at":1}}"#, slot: slot)
    func keys(_ decision: VerificationWakeDecision) -> Set<String> { Set(decision.updatedState.deliveredWakes.keys.filter { $0.hasPrefix("train:") }) }
    var state = VerificationHostProjectState()
    state.lastAppPid = 1
    // The old app still runs.
    #expect(keys(evaluateTrain(status, state, now: 1001, appPid: 1)).isEmpty)
    let restarted = evaluateTrain(status, state, now: 1010, appPid: 2)
    #expect(keys(restarted) == [#"train:train-1:{"claudeSession":"s1"}:live_confirm"#, #"train:train-1:{"claudeSession":"s2"}:live_confirm"#])
    let again = evaluateTrain(status, try reloaded(restarted.updatedState), now: 1200, appPid: 2)
    #expect(keys(again) == keys(restarted) && !again.wakes.contains { $0.kind == "train_live_confirm" })
    let expired = evaluateTrain(status, again.updatedState, now: 1901, appPid: 2)
    let wake = try #require(expired.wakes.first { $0.kind == "train_live_ttl" })
    #expect(wake.chatID == "s1" && wake.message.contains("--all-participants") && wake.message.contains("fail-live"))
    #expect(!evaluateTrain(status, expired.updatedState, now: 2100, appPid: 2).wakes.contains { $0.kind == "train_live_ttl" })
}

@Test func aLostHostStateStillAsksForTheLiveCheck() throws {
    let slot = #"{"slot_id":"s","generation":1,"batch_id":"batch-1","holder_title":"Train","stage":"awaiting_restart","acquired_at":900,"stage_updated_at":1000,"slot_kind":"train","train_id":"train-1","participant_requesters":[{"claudeSession":"s1"}]}"#
    let status = try trainStatus("awaiting_restart", slot: slot)
    func asks(_ decision: VerificationWakeDecision) -> Bool { decision.wakes.contains { $0.kind == "train_live_confirm" } }
    #expect(asks(evaluateTrain(status, now: 1010, appPid: 2)) && asks(evaluateTrain(status, now: 1010, appPid: 2, startedAt: 1005)))
    // This process is older than the installation.
    #expect(!asks(evaluateTrain(status, now: 1010, appPid: 2, startedAt: 990)))
    // The first look at a launch wakes nobody, and the next one still knows the start.
    let launch = evaluateTrain(status, now: 1006, appPid: 2, startedAt: 1005, restartRequested: true)
    #expect(launch.wakes.isEmpty && launch.updatedState.lastRestartAt == 1005)
    #expect(asks(evaluateTrain(status, try reloaded(launch.updatedState), now: 1010, appPid: 2, startedAt: 1005)))
}

@Test @MainActor func everyParticipantOfATrainHoldsTheQueue() throws {
    let slot = #"{"slot_id":"s","generation":1,"batch_id":"batch-1","holder_requester":{"KEY":"s1"},"holder_title":"Train","stage":"awaiting_restart","acquired_at":1,"stage_updated_at":1,"slot_kind":"train","train_leader":{"KEY":"s2"},"participant_requesters":[{"KEY":"s3"}]}"#
    let snapshot = ProjectVerificationSnapshot(status: try trainStatus("awaiting_restart", slot: slot.replacingOccurrences(of: "KEY", with: RestartContinuation.chatKey)))
    let holds = ["s1", "s2", "s3", "s4"].map { VerificationQueueObserver.activeQueueHold(for: Chat(id: $0, projectID: UUID(), title: $0, model: "m"), in: snapshot) != nil }
    #expect(holds == [true, true, true, false])
}

@Test @MainActor func theLeaderOrElseAParticipantContinuesTheTrain() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("verif-train-\(UUID().uuidString)"), folder = root.appendingPathComponent(".build/verification")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var profile = AgentIntegrationFactory.claudeProfile
    profile.installation = nil
    let key = try #require(profile.restartRequester?.key), names = ["leader", "first", "second"]
    let model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: PlanModelTestAgent(connection: profile.connection, models: []), home: root, generationHome: root, generationExecutable: nil)],
                               store: AppStore(file: root.appendingPathComponent("metadata.sqlite")), capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                               summaryResources: nil, summaryHome: root.appendingPathComponent("claude"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let project = Project(path: root.path), observer = model.verificationObserver
    model.state.projects = [project]
    model.state.chats = names.map { name in
        var chat = Chat(id: name, projectID: project.id, title: name, model: "fixture")
        chat.nativeSession = AgentSessionReference(connection: profile.connection, nativeID: "session-" + name)
        return chat
    }
    // A send in flight keeps a message in the queue.
    for name in names { model.runs[name] = ChatRunState(sending: true) }
    let train = #"{"id":"train-1","state":"running","base_head_sha":"b","task_ids":["a","b"],"leader_requester":{"\#(key)":"session-leader"}}"#
    let tasks = #"{"id":"a","status":"running","requester":{"\#(key)":"session-first"}},{"id":"b","status":"running","requester":{"\#(key)":"session-second"}}"#
    try Data(#"{"schemaVersion":1,"tasks":[\#(tasks)],"active_train":\#(train),"train_runs":[\#(train)]}"#.utf8).write(to: folder.appendingPathComponent("status.json"))
    observer.start(model: model)
    defer { observer.stop() }
    await observer.reconcileAllAsync()

    for (index, name) in names.enumerated() {
        model.state.queuedMessages = []
        await observer.continueTrain(project, .init(trainID: "train-1", reason: "leader_dead", batchID: nil))
        let message = try #require(model.queuedMessages.first)
        #expect(model.queuedMessages.count == 1 && message.threadID == name)
        #expect(message.text.contains("train-run --train-id train-1 ") && message.text.contains("--reclaim-reason leader_dead"))
        model.state.chats[index].archived = true
    }
    // Nobody is left.
    model.state.queuedMessages = []
    await observer.continueTrain(project, .init(trainID: "train-1", reason: "leader_dead", batchID: nil))
    #expect(model.queuedMessages.isEmpty)
}

@Test @MainActor func aContinuationRunsOnceAtATime() async {
    let observer = VerificationQueueObserver(), (gate, open) = AsyncStream<Void>.makeStream()
    var started = 0
    observer.continueTrain = { _, _ in started += 1; for await _ in gate { break } }
    let project = Project(path: "/tmp"), continuation = VerificationWakeDecision.TrainContinuation(trainID: "train-1", reason: "leader_dead", batchID: nil)
    observer.startContinuation(continuation, project); observer.startContinuation(continuation, project)
    for _ in 0..<200 where started == 0 { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(started == 1)
    open.yield()
}

// MARK: - Restart wait and the last look before a wake

private let waitEntry = "11111111-1111-1111-1111-111111111111", waitSlot = "22222222-2222-2222-2222-222222222222"
/// Chat `holder` holds the slot of batch `b` since 1000, and chat `next` waits.
private func restartWait(_ stage: String = "awaiting_restart", paused: String = "1000", batch: String = "awaiting_live", waiter: String = "next", kind: String = "live",
                         slotBatch: String = "b") throws -> VerificationStatus {
    try decodeStatus(#"""
    {"schemaVersion":1,"slot_generation":4,"tasks":[],"batches":[{"id":"b","status":"\#(batch)","created_at":1,"finished_at":3700}],
     "release_slot":{"slot_id":"\#(waitSlot)","generation":4,"holder_requester":{"claudeSession":"holder"},"holder_title":"T","batch_id":"\#(slotBatch)","stage":"\#(stage)",
                     "acquired_at":1000,"stage_updated_at":1000,"expires_at":1900,"restart_paused_at":\#(paused)},
     "waitlist":[{"id":"\#(waitEntry)","kind":"\#(kind)","requester":{"claudeSession":"\#(waiter)"},"title":"Next","queued_at":10,"attempts":0,"status":"waiting"}]}
    """#)
}

@Test func aRestartThatDoesNotComeEndsTheWaitOnce() throws {
    var state = VerificationHostProjectState()
    state.lastAppPid = 7
    let cap = 1000 + 45 * 60.0, status = try restartWait()
    // Past 15 minutes the slot still belongs to its holder.
    let early = evaluateTrain(status, state, now: cap - 1, appPid: 7)
    #expect(early.wakes.isEmpty && early.staleRestarts.isEmpty && early.updatedState.forceReleasedSlots.isEmpty)
    #expect(evaluateTrain(status, state, now: cap, executorLocked: true, appPid: 7).staleRestarts.isEmpty)
    // Also while the restart is still requested.
    let ended = evaluateTrain(status, state, now: cap, appPid: 7, restartRequested: true)
    #expect(ended.updatedState.forceReleasedSlots.map(\.reason) == ["stale_restart_wait"] && ended.directivesChanged)
    #expect(ended.staleRestarts == [.init(batchID: "b", endedAt: nil)])
    let after = try reloaded(ended.updatedState)
    #expect(evaluateTrain(status, after, now: cap + 5, appPid: 7).staleRestarts.isEmpty)
    // The queue applied it: the app has already cleaned up.
    #expect(evaluateTrain(try restartWait("reserved", paused: "null", batch: "stale_restart_wait"), after, now: cap + 9, appPid: 7).staleRestarts.isEmpty)
    // The app did restart, so nothing is stale.
    state.lastRestartAt = 1200
    #expect(evaluateTrain(status, state, now: cap, appPid: 7).staleRestarts.isEmpty)
}

@Test func aBatchThatTheQueueEndedIsCleanedUpOnceAndNeverForAnotherInstallation() throws {
    let ended = try restartWait("reserved", paused: "null", batch: "stale_restart_wait")
    let first = evaluateTrain(ended, now: 3800)
    #expect(first.staleRestarts == [.init(batchID: "b", endedAt: 3700)])
    #expect(evaluateTrain(ended, try reloaded(first.updatedState), now: 3900).staleRestarts.isEmpty)
    #expect(evaluateTrain(try restartWait(batch: "stale_restart_wait", slotBatch: "c"), now: 1100).staleRestarts.isEmpty)
}

@Test func aBundleStagedAfterTheBatchEndedStays() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pending-\(UUID().uuidString)")
    let bundle = root.appendingPathComponent("build/.pending/\(AppIdentity.bundleName)")
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date().timeIntervalSince1970
    VerificationQueueIO.removePendingBundle(projectPath: root.path, stagedBefore: now - 60)
    #expect(FileManager.default.fileExists(atPath: bundle.path))
    VerificationQueueIO.removePendingBundle(projectPath: root.path, stagedBefore: now + 60)
    #expect(!FileManager.default.fileExists(atPath: bundle.path))
}

@Test func theDirectivesNameTheRestart() throws {
    let status = try restartWait()
    var state = VerificationHostProjectState()
    state.lastAppPid = 1
    let restarted = evaluateTrain(status, state, now: 1200, appPid: 2)
    #expect(restarted.directivesChanged && restarted.updatedState.lastRestartAt == 1200)
    #expect(!evaluateTrain(status, restarted.updatedState, now: 1210, appPid: 2).directivesChanged)
    let directives = VerificationHostDirectives(appPid: 2, observerAliveAt: 1200, restartPending: false, busyChatRequesters: [], forceReleasedSlots: [],
                                                removedWaitlistIds: [], demotedWaitlistIds: [], lastRestartAt: 1200)
    let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(directives)) as? [String: Any])
    #expect(json["lastRestartAt"] as? Double == 1200)
}

@Test func theChatThatHoldsTheSlotIsNotWoken() throws {
    for kind in ["live", "non_live"] {
        #expect(evaluateTrain(try restartWait("publishing", paused: "null", waiter: "holder", kind: kind), now: 5000).wakes.isEmpty)
        #expect(evaluateTrain(try restartWait("publishing", paused: "null", kind: kind), now: 5000).wakes.map(\.chatID) == ["next"])
    }
}

@Test func aWakeIsCheckedAgainAndForgottenWhenNobodyNeedsIt() throws {
    let open = try restartWait("reserved", paused: "null"), decision = evaluateTrain(open, now: 1100), wake = try #require(decision.wakes.first)
    func needed(_ wake: VerificationWakeDecision.Action, _ status: VerificationStatus) -> Bool {
        VerificationQueuePolicy.isStillNeeded(wake, status: status, hostState: decision.updatedState, now: 1100, pidIsAlive: { $0 == 42 }, chatIDOf: { $0["claudeSession"] })
    }
    #expect(needed(wake, open))
    // Another chat took the slot, the chat itself took it, or the entry is gone.
    #expect(try !needed(wake, restartWait("building", paused: "null")) && !needed(wake, restartWait()))
    #expect(try !needed(wake, decodeStatus(#"{"schemaVersion":1,"tasks":[]}"#)))
    var state = decision.updatedState
    #expect(state.reservedWaitlist != nil && state.deliveredWakes.count == 1)
    VerificationQueuePolicy.forget(wake, projectID: "p", in: &state)
    #expect(state.reservedWaitlist == nil && state.deliveredWakes.isEmpty && state.lastWakeByChat.isEmpty)
    #expect(evaluateTrain(open, state, now: 1110).wakes == [wake])

    func slot(_ stage: String) -> String {
        #"{"slot_id":"s","generation":1,"batch_id":"batch-1","holder_title":"Train","stage":"\#(stage)","acquired_at":900,"stage_updated_at":1000,"slot_kind":"train","train_id":"train-1"}"#
    }
    func action(_ kind: String, _ entry: String, _ key: String) -> VerificationWakeDecision.Action {
        .init(chatID: "s1", entryID: entry, kind: kind, localID: "verification-wake:p:" + key, message: "")
    }
    let confirm = action("train_live_confirm", "train-1", "train:train-1:x:live_confirm")
    #expect(try needed(confirm, trainStatus("awaiting_restart", slot: slot("awaiting_restart"))) && !needed(confirm, trainStatus("publishing", slot: slot("publishing"))))
    #expect(try !needed(confirm, trainStatus("published")))
    let resume = action("train_continuation", "train-1", "train:train-1:continue:1")
    #expect(try needed(resume, trainStatus("running", leader: 7)) && !needed(resume, trainStatus("running", leader: 42)) && !needed(resume, trainStatus("published")))
    let outcome = action("train_outcome", "a", "train:train-1:a:failed")
    #expect(try needed(outcome, trainStatus("running", tasks: #"[{"id":"a","status":"failed"}]"#)) && !needed(outcome, trainStatus("running", tasks: #"[{"id":"a","status":"queued"}]"#)))
    var told = VerificationHostProjectState(deliveredWakes: ["train:train-1:a:failed": 1])
    VerificationQueuePolicy.forget(outcome, projectID: "p", in: &told)
    #expect(told.deliveredWakes.isEmpty)
}

@Test func theLiveCheckOfATrainHasItsFullTimeAfterALateRestart() throws {
    let slot = #"{"slot_id":"s","generation":1,"batch_id":"batch-1","holder_title":"Train","stage":"awaiting_restart","acquired_at":900,"stage_updated_at":1000,"expires_at":1900,"restart_paused_at":1000,"slot_kind":"train","train_id":"train-1","participant_requesters":[{"claudeSession":"s1"}]}"#
    let status = try trainStatus("awaiting_restart", slot: slot)
    #expect(evaluateTrain(status, now: 2210, appPid: 2, startedAt: 2200).wakes.map(\.kind) == ["train_live_confirm"])
    #expect(evaluateTrain(status, now: 3100, appPid: 2, startedAt: 2200).wakes.map(\.kind) == ["train_live_ttl"])
}

// MARK: - Orphans

private let orphanAge = #","updated_at":1000"#

@Test(arguments: ["collecting", "running", "awaiting_install", "awaiting_restart", "verified", "levitating"]) func aTrainWithoutAnOwnerIsCancelledOnce(_ state: String) throws {
    let status = try trainStatus(state, leader: 7, extra: orphanAge)
    #expect(evaluateTrain(status, now: 1900, owned: []).updatedState.cancelledOrphanTrains.isEmpty)
    let first = evaluateTrain(status, now: 1901, owned: [])
    #expect(first.updatedState.cancelledOrphanTrains == [.init(train_id: "train-1", reason: "no_owner", at: 1901)] && first.directivesChanged)
    // Nobody is asked to continue it.
    #expect(first.trainContinuations.isEmpty && first.updatedState.cancelledOrphanBatches.isEmpty)
    let again = evaluateTrain(status, try reloaded(first.updatedState), now: 2000, owned: [])
    #expect(again.updatedState.cancelledOrphanTrains == first.updatedState.cancelledOrphanTrains && !again.directivesChanged)
}

@Test func aTrainWithAnOwnerStays() throws {
    let slot = #"{"slot_id":"s","generation":1,"holder_title":"T","stage":"preparing","acquired_at":1,"stage_updated_at":1}"#, late = 1000 + 48 * 3600.0
    func cancelled(_ status: VerificationStatus, owned: Set<String>? = [], restartRequested: Bool = false) -> Bool {
        !evaluateTrain(status, now: late, restartRequested: restartRequested, owned: owned).updatedState.cancelledOrphanTrains.isEmpty
    }
    let waiting = try trainStatus("awaiting_install", extra: orphanAge)
    #expect(cancelled(waiting))
    // The pool keeps its staged build for as long as it waits for a quiet moment.
    #expect(!cancelled(waiting, owned: ["batch-1"]))
    // Right after the start the app does not know its own batches.
    #expect(!cancelled(waiting, owned: nil) && !cancelled(waiting, restartRequested: true))
    #expect(try !cancelled(trainStatus("awaiting_install", leader: 42, extra: orphanAge)) && !cancelled(trainStatus("awaiting_install", extra: orphanAge, slot: slot)))
    #expect(try !cancelled(trainStatus("awaiting_install")))
    for state in ["published", "failed", "base_broken", "reverted", "escalated", "cancelled"] { #expect(try !cancelled(trainStatus(state, extra: orphanAge)), "\(state)") }
    let train = #"{"id":"train-1","state":"awaiting_install","base_head_sha":"b","batch_id":"batch-1","task_ids":["a"],"created_at":1000}"#
    #expect(try cancelled(decodeStatus(#"{"schemaVersion":1,"tasks":[],"active_train":\#(train)}"#)))
    #expect(try !cancelled(decodeStatus(#"{"schemaVersion":1,"tasks":[],"active_train":\#(train),"install_lease":{"batch_id":"batch-1"}}"#)))
}

@Test func aCancelledTrainIsForgottenWhenItEndsOrGoesOn() throws {
    let marked = VerificationHostProjectState(cancelledOrphanTrains: [.init(train_id: "train-1", reason: "no_owner", at: 2000)])
    func kept(_ status: VerificationStatus, owned: Set<String>? = nil) -> Bool {
        let decision = evaluateTrain(status, marked, now: 2010, owned: owned), isKept = !decision.updatedState.cancelledOrphanTrains.isEmpty
        #expect(decision.directivesChanged == !isKept)
        return isKept
    }
    let slot = #"{"slot_id":"s","generation":1,"holder_title":"T","stage":"preparing","acquired_at":1,"stage_updated_at":1,"train_id":"another"}"#
    #expect(try kept(trainStatus("running", extra: orphanAge)) && kept(trainStatus("running", extra: orphanAge, slot: slot)))
    #expect(try !kept(trainStatus("cancelled", extra: orphanAge)) && !kept(decodeStatus(#"{"schemaVersion":1,"tasks":[]}"#)))
    #expect(try !kept(trainStatus("running", leader: 42, extra: orphanAge)) && !kept(trainStatus("running", extra: #","updated_at":2005"#)))
    #expect(try !kept(trainStatus("running", extra: orphanAge, slot: slot.replacingOccurrences(of: "another", with: "train-1"))))
    #expect(try !kept(trainStatus("running", extra: orphanAge), owned: ["batch-1"]))
}

@Test func aBatchWithoutATrainOrAnOwnerIsCancelled() throws {
    func status(_ state: String = "awaiting_live", _ fields: String = "") throws -> VerificationStatus {
        try decodeStatus(#"{"schemaVersion":1,"tasks":[],"batches":[{"id":"b","status":"\#(state)","created_at":1,"started_at":2,"finished_at":1000}]\#(fields)}"#)
    }
    func cancelled(_ status: VerificationStatus, now: TimeInterval = 1901, owned: Set<String>? = []) -> [String] {
        evaluateTrain(status, now: now, owned: owned).updatedState.cancelledOrphanBatches.map(\.batch_id)
    }
    #expect(try cancelled(status()) == ["b"] && cancelled(status(), now: 1900).isEmpty)
    #expect(try cancelled(status(), owned: ["b"]).isEmpty && cancelled(status(), owned: nil).isEmpty)
    #expect(try cancelled(status("verified")).isEmpty && cancelled(status("running")).isEmpty)
    #expect(try cancelled(status("awaiting_live", #","install_lease":{"batch_id":"b"}"#)).isEmpty)
    #expect(try cancelled(status("awaiting_live", #","install_lease":{"batch_id":"another"}"#)) == ["b"])
    #expect(try cancelled(status("awaiting_live", #","train_runs":[{"id":"t","state":"running","base_head_sha":"x","batch_id":"b","task_ids":[],"updated_at":1890}]"#)).isEmpty)
    #expect(try cancelled(status("awaiting_live", #","release_slot":{"slot_id":"s","generation":1,"holder_title":"T","stage":"preparing","acquired_at":1,"stage_updated_at":1}"#)).isEmpty)
    let marked = evaluateTrain(try status(), now: 1901, owned: []).updatedState
    #expect(try evaluateTrain(status(), reloaded(marked), now: 1950, owned: []).updatedState.cancelledOrphanBatches == marked.cancelledOrphanBatches)
    #expect(try evaluateTrain(status("cancelled"), marked, now: 1950, owned: []).updatedState.cancelledOrphanBatches.isEmpty)
}

@Test func theDirectivesNameTheOrphans() throws {
    let directives = VerificationHostDirectives(appPid: 2, observerAliveAt: 1, restartPending: false, busyChatRequesters: [], forceReleasedSlots: [], removedWaitlistIds: [], demotedWaitlistIds: [],
                                                cancelledOrphanTrains: [.init(train_id: "t", reason: "r", at: 3)], cancelledOrphanBatches: [.init(batch_id: "b", reason: "r", at: 4)])
    let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(directives)) as? [String: Any])
    #expect(json["cancelledOrphanTrains"] as? [NSDictionary] == [["train_id": "t", "reason": "r", "at": 3.0]])
    #expect(json["cancelledOrphanBatches"] as? [NSDictionary] == [["batch_id": "b", "reason": "r", "at": 4.0]])
}
