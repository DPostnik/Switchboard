import Foundation
import Testing
@testable import AppCore

struct AutonomyPathZonePolicyTests {
    private typealias Policy = AutonomyPathZonePolicy
    private typealias Groomer = AutonomyBacklogGroomer
    private let one: AutonomyProtectedPaths, three: AutonomyProtectedPaths
    private let red = "AGENTS.md", yellow = "Sources/AppCore/AutonomyQuotaRouter.swift", green = "Sources/AppCore/Models.swift"
    init() throws { one = try .universal(extraPatterns: ["Sources/AppCore"]); three = try AutonomyProtectedPathsTests.zoned() }

    private func run(_ state: AutonomyBacklogExecutionState = .running, change: (inout AutonomyBacklogRun) -> Void = { _ in }) -> AutonomyBacklogRun {
        var run = AutonomyBacklogRun(itemKey: "k", projectID: UUID(), contentHash: "h", state: state, baseBranch: "main", baseSHA: "s", createdAt: Date(timeIntervalSince1970: 0))
        change(&run)
        return run
    }

    @Test func filesAreSortedByZone() {
        let summary = Policy.classify([green, "./" + yellow, yellow, red, red], protectedPaths: three)
        #expect(summary == .init(redFiles: [red], yellowFiles: [yellow]) && summary.highestZone == .red)
        #expect(Policy.classify([yellow, green], protectedPaths: three).highestZone == .yellow && Policy.classify([green], protectedPaths: three).highestZone == .green)
        #expect(Policy.classify([green, yellow], protectedPaths: one).redFiles == [green, yellow])

        let violations = [AutonomyProtectedPaths.Violation(path: red, reason: .protected(pattern: red)), .init(path: yellow, reason: .protected(pattern: "y"), zone: .yellow), .init(path: "link", reason: .symlink)]
        let zoned = Policy.classifyViolations(violations, isThreeZone: true), legacy = Policy.classifyViolations(violations, isThreeZone: false)
        #expect(zoned.structural.map(\.path) == ["link"] && zoned.redListed.map(\.path) == [red] && zoned.yellowListed.map(\.path) == [yellow])
        #expect(legacy.structural.map(\.path) == ["link"] && legacy.redListed.isEmpty && legacy.yellowListed.isEmpty)
    }

    @Test func onlyAListWithZonesTellsTheWorkerItsRedPatterns() throws {
        #expect(Policy.redPromptSection(protectedPaths: one) == nil)
        let text = try #require(Policy.redPromptSection(protectedPaths: three))
        #expect(three.redPatterns.allSatisfy { text.contains("`\($0)`") } && !text.contains("`**/Autonomy*.swift`") && !text.contains("\n"))
    }

    @Test func redFilesComeBackOnceAndRetriesAreLimited() {
        #expect(Policy.postTurnRedAction(run(), attempts: 1) == .retry)
        // Another correction before it does not take the return away, not even with every counted attempt used.
        #expect(Policy.postTurnRedAction(run { $0.epochRetries = 1 }, attempts: 2) == .retry)
        #expect(Policy.postTurnRedAction(run { $0.redPathRetried = true; $0.epochRetries = 1 }, attempts: 1) == .quarantine)
        #expect(Policy.postTurnRedAction(run { $0.epochRetries = 2 }, attempts: 1) == .quarantine)
        #expect(Policy.postTurnRedAction(run(), attempts: nil) == .quarantine && Policy.postTurnRedAction(run(), attempts: 3) == .quarantine)
        #expect(Policy.allowsRetry(epochRetries: nil) && Policy.allowsRetry(epochRetries: 1) && !Policy.allowsRetry(epochRetries: 2))
        #expect(Policy.awaitsRedRetry(run { $0.redPathRetried = true; $0.redProtectedFiles = ["a"] }))
        #expect(!Policy.awaitsRedRetry(run { $0.redPathRetried = true }) && !Policy.awaitsRedRetry(run { $0.redProtectedFiles = ["a"] }))
    }

    @Test func yellowBranchesHaveALimitOfTheirOwn() {
        let yellowTask = Policy.classify([yellow, green], protectedPaths: three)
        #expect(!Policy.shouldWaitForYellowBranchCap(yellowTask, pendingYellowBranches: 5) && Policy.shouldWaitForYellowBranchCap(yellowTask, pendingYellowBranches: 6))
        for files in [[green], ["Web/src/a.ts"], [red, yellow], []] {
            #expect(!Policy.shouldWaitForYellowBranchCap(Policy.classify(files, protectedPaths: three), pendingYellowBranches: 99), "\(files)")
        }
        let waiting = run(.branchReady) { $0.yellowProtectedFiles = [yellow] }
        #expect(Policy.isPendingYellowBranch(waiting) && !Policy.countsTowardUnreviewedLimit(waiting) && waiting.awaitsYellowApproval)
        #expect(!Policy.isPendingYellowBranch(run(.branchReady) { $0.yellowProtectedFiles = [yellow]; $0.userApprovedYellowDelivery = true; $0.deliveryMode = .fullCycle }))
        #expect(!Policy.isPendingYellowBranch(run(.branchReady)) && Policy.countsTowardUnreviewedLimit(run(.branchReady)))
        #expect(Policy.countsTowardUnreviewedLimit(run(.quarantined) { $0.yellowProtectedFiles = [yellow] }))
    }

    @Test func aRunOfAnOlderBuildStillReads() throws {
        let plain = run()
        var changed = plain
        changed.redPathRetried = true; changed.epochRetries = 1
        #expect(try JSONDecoder().decode(AutonomyBacklogRun.self, from: JSONEncoder().encode(changed)) == changed)
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(changed)) as? [String: Any])
        for key in ["redPathRetried", "epochRetries"] { #expect(object.removeValue(forKey: key) != nil) }
        #expect(try JSONDecoder().decode(AutonomyBacklogRun.self, from: JSONSerialization.data(withJSONObject: object)) == plain)
    }

    // MARK: Grooming

    @Test func onlyRedFilesOfAPredictionNeedAPerson() throws {
        func assess(_ files: [String], touches: Bool = false, version: Int? = 2, _ list: AutonomyProtectedPaths?) -> Groomer.ProtectedPathAssessment {
            Groomer.protectedPathAssessment(item: ("T", nil), spec: .init(summary: "S", predictedFiles: files, touchesProtectedPaths: touches, specVersion: version), protectedPaths: list, isHost: true)
        }
        #expect(assess([yellow], three) == .clear && assess([red, yellow], three) == .confirmedProtected && assess([yellow], one) == .confirmedProtected)
        // The verdict of the old list counts only where nothing better is known.
        #expect(assess([yellow], touches: true, three) == .clear && assess([], touches: true, three) == .confirmedProtected && assess([yellow], touches: true, nil) == .confirmedProtected)
        #expect(assess([green], touches: true, version: 3, three) == .confirmedProtected && assess(["README.md"], touches: true, one) == .confirmedProtected)
        #expect(Groomer.matchedProtectedFiles([yellow, red], protectedPaths: three) == [red])

        let old = AutonomyTaskSpec(summary: "S", predictedFiles: [yellow], touchesProtectedPaths: true, specVersion: 2)
        let new = try #require(Groomer.reassessed(old, protectedPaths: three))
        #expect(!new.touchesProtectedPaths && !new.isOutdated && Groomer.reassessed(new, protectedPaths: three) == nil && Groomer.reassessed(old, protectedPaths: one) == nil)
        // Back on the old list the same files are protected again.
        #expect(Groomer.reassessed(new, protectedPaths: one)?.touchesProtectedPaths == true)
    }

    @Test func aYellowTaskIsReadyForTheUserButNeverStartsByItself() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/AppCore"), withIntermediateDirectories: true)
        func evaluate(_ file: String, _ list: AutonomyProtectedPaths) -> Groomer.Evaluation {
            Groomer.evaluate(outcome: .init(action: .groomed, summary: "S", predictedFiles: [file], touchedModules: [], requestedFiles: [], decisionQuestions: [], requiresDevEnvFiles: false, effort: "light"),
                             project: Project(path: root.path), title: "T", details: nil, files: [], protectedPaths: list)
        }
        let yellowTask = evaluate(yellow, three), greenTask = evaluate(green, three), redTask = evaluate(red, three)
        #expect(yellowTask.status == .ready && yellowTask.provenance == .groomerReady && !yellowTask.isAutoReadyLightEligible && !yellowTask.spec.touchesProtectedPaths)
        #expect(greenTask.isAutoReadyLightEligible && redTask.status == .needsDecision && redTask.spec.touchesProtectedPaths)
        #expect(evaluate(yellow, one).status == .needsDecision)
    }
}
