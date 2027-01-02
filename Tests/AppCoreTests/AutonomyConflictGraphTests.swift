import Foundation
import Testing
@testable import AppCore

struct AutonomyConflictGraphTests {
    private static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let project = UUID()
    private let switchboard: AutonomyHotspotPolicy, other: AutonomyHotspotPolicy
    init() throws {
        let list = try AutonomyProtectedPaths(url: Self.repository.appendingPathComponent(AutonomyProtectedPaths.repositoryPath))
        switchboard = try AutonomyHotspotPolicy(isSwitchboard: true, protectedPaths: list)
        other = try AutonomyHotspotPolicy(isSwitchboard: false, protectedPaths: .universal(), extraPatterns: ["config/"])
    }

    private func spec(_ files: [String] = [], modules: [String] = []) -> AutonomyTaskSpec { .init(summary: "S", predictedFiles: files, touchedModules: modules) }
    private func item(_ key: String, _ spec: AutonomyTaskSpec?, at offset: Double = 0) -> AutonomyConflictGraph.Candidate {
        .init(itemKey: key, spec: spec, queuedAt: now.addingTimeInterval(offset))
    }
    private func run(_ key: String, _ state: AutonomyBacklogExecutionState, files: [String]? = nil, clone: String? = "/tmp/clone", at offset: Double = 0) -> AutonomyBacklogRun {
        var run = AutonomyBacklogRun(itemKey: key, projectID: project, contentHash: "h", state: state, baseBranch: "main", baseSHA: "base", createdAt: now.addingTimeInterval(offset))
        run.actualChangedFiles = files; run.clonePath = clone
        return run
    }
    private func schedule(_ items: [AutonomyConflictGraph.Candidate], claims: [AutonomyConflictGraph.Claim] = [], otherWork: Bool = false, policy: AutonomyHotspotPolicy? = nil,
                          slots: Int = 3) -> AutonomyConflictGraph.Schedule {
        AutonomyConflictGraph.schedule([.init(projectID: project, policy: policy ?? other, candidates: items, claims: claims, hasOtherWork: otherWork)], freeSlots: slots)
    }
    private func conflict(_ first: AutonomyTaskSpec?, _ second: AutonomyTaskSpec?, _ policy: AutonomyHotspotPolicy? = nil) -> Bool {
        let policy = policy ?? other
        let locks = [first, second].enumerated().map { AutonomyConflictGraph.locks(predictedBy: $0.element, itemKey: "item-\($0.offset)", policy: policy) }
        #expect(locks[0].conflicts(with: locks[1]) == locks[1].conflicts(with: locks[0]))
        return locks[0].conflicts(with: locks[1])
    }

    @Test func onlyProvenDisjointItemsRunTogether() {
        #expect(!conflict(spec(["src/a.ts"]), spec(["src/b.ts"])))
        #expect(!conflict(spec(modules: ["Sidebar"]), spec(modules: ["Search"])))
        #expect(conflict(spec(["src/a.ts"], modules: ["Sidebar"]), spec(["src/b.ts"], modules: ["sidebar "])))
        // APFS keeps one file under all of these names.
        for same in ["./src/a.ts", "SRC/A.ts", "src//./a.ts", "src", "src/"] { #expect(conflict(spec(["src/a.ts"]), spec([same])), "\(same)") }
        #expect(conflict(spec(["caf\u{e9}/a"]), spec(["CAFE\u{301}/a"])))
        #expect(!conflict(spec(["src/a.ts"]), spec(["src/a.tsx"])))
        // Nothing to compare, or no usable prediction.
        #expect(conflict(spec(["src/a.ts"]), spec(modules: ["Search"])))
        for unknown in [nil, spec(), spec(["/etc/hosts"]), spec(["../x"]), spec(["src/**"]), spec([""])] { #expect(conflict(spec(["src/a.ts"]), unknown)) }
    }

    @Test func hotspotsLockEvenDifferentFiles() throws {
        #expect(conflict(spec(["a/Models.swift"]), spec(["b/Models.swift"])))
        #expect(conflict(spec(["App.xcodeproj/project.pbxproj"]), spec(["ios/B.xcodeproj/project.pbxproj"])))
        for path in ["package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb", "Cargo.lock", "poetry.lock", "uv.lock", "go.sum", "Package.resolved", "docs/backlog.md", "todo.md"] {
            for policy in [switchboard, other] { #expect(!policy.hotspots(covering: path).isEmpty, "\(path)") }
        }
        // The project's own additions, and the files that no autonomous task may change.
        #expect(conflict(spec(["config/a.yml"]), spec(["Config/b.yml"])) && !conflict(spec(["conf/a.yml"]), spec(["conf/b.yml"])))
        #expect(conflict(spec([".github/workflows/a.yml"]), spec([".github/workflows/b.yml"])))
        #expect(conflict(spec(["scripts/a.sh"]), spec(["scripts/b.sh"]), switchboard) && !conflict(spec(["scripts/a.sh"]), spec(["scripts/b.sh"])))
        for path in ["PERMISSIONS.md", "Sources/AppCore/AutonomyLedger.swift"] { #expect(!switchboard.hotspots(covering: path).isEmpty && other.hotspots(covering: path).isEmpty) }
        for pattern in ["", " ", "../x", "./"] {
            #expect(throws: AutonomyProtectedPaths.Failure.listInvalid) { try AutonomyHotspotPolicy(isSwitchboard: false, protectedPaths: .universal(), extraPatterns: [pattern]) }
        }
    }

    @Test func onlyTheOwnChangelogFragmentIsNotShared() {
        #expect(!other.hotspots(covering: "changelog.md").isEmpty && switchboard.hotspots(covering: "CHANGELOG.md").isEmpty)
        #expect(conflict(spec(["a.ts", "CHANGELOG.md"]), spec(["b.ts", "changelog.md"])))
        let own = AutonomyConflictGraph.changelogFragment(itemKey: "0123456789abcdef")
        #expect(own == "changelog.d/e4-01234567.md")
        func files(_ key: String, _ policy: AutonomyHotspotPolicy) -> Set<String> {
            AutonomyConflictGraph.locks(predictedBy: spec(["a.ts", own]), itemKey: key, policy: policy).files
        }
        #expect(files("0123456789abcdef", switchboard) == ["A.TS"])
        #expect(files("ffffffffffffffff", switchboard).count == 2 && files("0123456789abcdef", other).count == 2)
        // A branch that holds nothing else blocks nobody.
        #expect(AutonomyConflictGraph.locks(of: .init(run: run("0123456789abcdef", .branchReady, files: [own]), spec: nil), policy: switchboard) == nil)
    }

    @Test func everyStateHoldsWhatThePlanSays() {
        let predicted = spec(["predicted.ts"])
        func held(_ run: AutonomyBacklogRun, _ spec: AutonomyTaskSpec?, alive: Bool = true) -> Set<String>? {
            AutonomyConflictGraph.locks(of: .init(run: run, spec: spec, isWorkerAlive: alive), policy: other).map { $0.projectWide ? ["*"] : $0.files }
        }
        let free: Set<AutonomyBacklogExecutionState> = [.handedOffToUser, .queued, .queuedConflict, .queuedQuotaWait, .queuedCapacityWait, .published, .publishedClosePending, .mergedByUser, .dismissed, .superseded]
        let waiting: Set<AutonomyBacklogExecutionState> = [.branchReady, .branchReadyUnverified, .installedUnpublished, .quarantined, .cancelled]
        for state in AutonomyBacklogExecutionState.allCases {
            let expected: Set<String>? = free.contains(state) ? nil : waiting.contains(state) ? ["REAL.TS"] : ["REAL.TS", "PREDICTED.TS"]
            #expect(held(run("a", state, files: ["real.ts"]), predicted) == expected, "\(state)")
            #expect(held(run("a", state), nil) == (free.contains(state) ? nil : ["*"]), "\(state)")
        }
        // Stopped without a checkout or without changes: nothing to protect. What a newer build stored may have one.
        for state in [AutonomyBacklogExecutionState.quarantined, .cancelled] {
            #expect(held(run("a", state, clone: nil), predicted) == nil && held(run("a", state, files: []), predicted) == nil)
        }
        var unreadable = run("a", .quarantined, clone: nil); unreadable.quarantineReason = .unknown
        #expect(held(unreadable, predicted) == ["*"])
        // Whatever stopped a run, it holds its files only while its worker may still write.
        for reason in [AutonomyBacklogQuarantineReason.testsFailed, .uncertainOutcome, .pendingAction, .userTookOver, .protectedPathViolation, .cloneTampered, .unsafeFiles] {
            for files in [["x.ts"], nil] {
                var stopped = run("p", .quarantined, files: files)
                stopped.quarantineReason = reason
                #expect(held(stopped, predicted) == (files == nil ? ["*"] : ["X.TS"]) && held(stopped, predicted, alive: false) == nil, "\(reason)")
                #expect(schedule([item("next", spec(["x.ts"]))], claims: [.init(run: stopped, spec: nil, isWorkerAlive: true)]).blocked == ["next": .run(stopped.runID)], "\(reason)")
                #expect(schedule([item("next", spec(["x.ts"]))], claims: [.init(run: stopped, spec: nil)]).launches == ["next"], "\(reason)")
            }
        }
        #expect(held(run("a", .cancelled, files: ["real.ts"]), predicted, alive: false) == nil)
        #expect(held(run("a", .branchReady, files: ["real.ts"]), predicted, alive: false) == ["REAL.TS"])
    }

    @Test func itemsWaitForTheirBlockersInAFixedOrder() {
        let a = item("a", spec(["x.ts"]), at: 1), b = item("b", spec(["x.ts", "y.ts"]), at: 2), c = item("c", spec(["y.ts"]), at: 3), d = item("d", spec(["z.ts"]), at: 4)
        // `c` waits behind `b` although `b` itself waits, so nobody overtakes.
        #expect(schedule([d, c, b, a]) == .init(launches: ["a", "d"], blocked: ["b": .item("a"), "c": .item("b")]))
        #expect(schedule([a, d], slots: 1) == .init(launches: ["a"], waitingForSlot: ["d"]) && schedule([a, d], slots: 0).launches.isEmpty)
        #expect(schedule([a, d], otherWork: true).blocked == ["a": .otherWork, "d": .otherWork])
        // Two items of one moment: the key decides.
        #expect(schedule([item("n", spec(["x.ts"])), item("m", spec(["x.ts"]))]).launches == ["m"])
        #expect(schedule([item("m", nil), item("n", spec(["x.ts"]), at: 1)]) == .init(launches: ["m"], blocked: ["n": .item("m")]))

        let working = run("w", .running), ready = run("r", .branchReady, files: ["x.ts"])
        #expect(schedule([a, b, c, d], claims: [.init(run: working, spec: spec(["x.ts"]))])
            == .init(launches: ["d"], blocked: ["a": .run(working.runID), "b": .run(working.runID), "c": .item("b")]))
        // A branch that waits for the user may wait for days, so what it blocks does not block others.
        #expect(schedule([a, b, c, d], claims: [.init(run: ready, spec: nil)]) == .init(launches: ["c", "d"], blocked: ["a": .run(ready.runID), "b": .run(ready.runID)]))
        // An unpredicted or module-only candidate is not deadlocked by a finished branch waiting for the user, while an active run still serializes it.
        let unverified = run("u", .branchReadyUnverified, files: ["design/inventory.md"])
        let unpredicted = item("unpred", nil, at: 1), modOnly = item("mod", spec(modules: ["AppUI"]), at: 2)
        #expect(schedule([unpredicted], claims: [.init(run: unverified, spec: nil)]) == .init(launches: ["unpred"]))
        #expect(schedule([modOnly], claims: [.init(run: unverified, spec: nil)]) == .init(launches: ["mod"]))
        #expect(schedule([unpredicted], claims: [.init(run: working, spec: spec(["x.ts"]))]) == .init(blocked: ["unpred": .run(working.runID)]))
    }

    @Test func projectsTakeTurns() {
        let ids = (1...3).map { UUID(uuidString: "00000000-0000-0000-0000-00000000000\($0)")! }
        let queues = zip(ids, ["p", "q", "r"]).map { id, name in
            AutonomyConflictGraph.ProjectQueue(projectID: id, policy: other, candidates: (0..<(name == "r" ? 1 : 3)).map { item("\(name)\($0)", spec(["\($0).ts"]), at: Double($0)) },
                                               claims: [], hasOtherWork: false)
        }
        func launches(_ slots: Int, after last: UUID? = nil) -> [String] { AutonomyConflictGraph.schedule(queues.reversed(), freeSlots: slots, after: last).launches }
        #expect(launches(9) == ["p0", "q0", "r0", "p1", "q1", "p2", "q2"])
        #expect(launches(2, after: ids[0]) == ["q0", "r0"] && launches(2, after: ids[2]) == ["p0", "q0"])
    }

    @Test func theEarlierClaimKeepsAFileThatTwoRunsChanged() {
        let first = run("b", .running, files: ["src/a.ts"]), second = run("a", .evaluating, files: ["SRC/a.ts", "c.ts"], at: 1), third = run("c", .running, files: ["d.ts"], at: 2)
        #expect(AutonomyConflictGraph.realDiffLosers([third, second, first], policy: other) == [second.runID])
        let twin = run("a", .running, files: ["src/a.ts"])
        #expect(AutonomyConflictGraph.realDiffLosers([first, twin], policy: other) == [first.runID] && AutonomyConflictGraph.realDiffLosers([twin, first], policy: other) == [first.runID])
        // A build that is being installed is not taken back, and a run that stopped does not stop again.
        let installing = run("z", .installing, files: ["src/a.ts"], at: 9), stopped = run("y", .quarantined, files: ["src/a.ts"], at: 10)
        #expect(AutonomyConflictGraph.realDiffLosers([first, installing, stopped], policy: other) == [first.runID])
        // Predictions and hotspots alone are no real conflict.
        #expect(AutonomyConflictGraph.realDiffLosers([run("a", .running, files: ["x/Models.swift"]), run("b", .running, files: ["y/Models.swift"]), run("c", .running)], policy: other).isEmpty)
    }

    @Test func theStatesHoldSlotsAsPlannedAndUnknownOnesWaitForTheUser() throws {
        let states = AutonomyBacklogExecutionState.allCases
        #expect(states.count == 26)
        #expect(Set(states.filter(\.holdsLiveSlot)) == [.preparing, .running, .verifying, .evaluating])
        #expect(Set(states.filter(\.releasesItem)) == [.published, .mergedByUser, .dismissed, .superseded, .handedOffToUser])
        #expect(Set(states.filter(\.completesContent)) == [.published, .publishedClosePending, .mergedByUser, .dismissed, .handedOffToUser])
        #expect(try JSONDecoder().decode([AutonomyBacklogExecutionState].self, from: Data(#"["mergedByRefinery"]"#.utf8)) == [.quarantined])
        for reason in AutonomyBacklogQuarantineReason.allCases { #expect(reason.localizedDescription(language: .russian) != reason.localizedDescription(language: .english)) }
        for mode in AutonomyBacklogDeliveryMode.allCases { #expect(mode.localizedDescription(language: .russian) != mode.localizedDescription(language: .english)) }
    }
}
