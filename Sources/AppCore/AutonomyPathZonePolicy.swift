import Foundation

/// How far autonomous work may go with a file: never (`red`), up to a branch that waits for the user (`yellow`), or all the way (`green`).
public enum AutonomyPathZone: String, Codable, Hashable, Sendable, CaseIterable { case red, yellow, green }

/// The listed files among the paths of a task, normalized and without duplicates in their original order.
public struct AutonomyPathZoneSummary: Equatable, Sendable {
    public var redFiles: [String] = [], yellowFiles: [String] = []
    public var highestZone: AutonomyPathZone { !redFiles.isEmpty ? .red : !yellowFiles.isEmpty ? .yellow : .green }
}

/// The rules of the three zones. Pure: the callers store the results. A list of version 1 has one zone and keeps its own rules.
public enum AutonomyPathZonePolicy {
    public static let maxPendingYellowBranches = 6
    /// Every return to the worker in one epoch, whatever its reason.
    public static let maxEpochRetries = 2

    public struct ViolationBreakdown: Equatable, Sendable {
        /// Links, submodules, mode changes and unreadable names, which stop a run in every version of the list.
        public var structural: [AutonomyProtectedPaths.Violation] = []
        /// Empty without three zones: files on a list of version 1 do not stop a backlog run.
        public var redListed: [AutonomyProtectedPaths.Violation] = [], yellowListed: [AutonomyProtectedPaths.Violation] = []
        public init() {}
    }
    public enum RedAction: Equatable, Sendable { case retry, quarantine }

    // MARK: Files

    public static func classify(_ paths: [String], protectedPaths: AutonomyProtectedPaths) -> AutonomyPathZoneSummary {
        var summary = AutonomyPathZoneSummary()
        for path in paths {
            let normalized = OverviewModule.components(path)?.joined(separator: "/") ?? path
            switch protectedPaths.zone(for: normalized) {
            case .red: if !summary.redFiles.contains(normalized) { summary.redFiles.append(normalized) }
            case .yellow: if !summary.yellowFiles.contains(normalized) { summary.yellowFiles.append(normalized) }
            case .green: break
            }
        }
        return summary
    }
    public static func classifyViolations(_ violations: [AutonomyProtectedPaths.Violation], isThreeZone: Bool) -> ViolationBreakdown {
        var result = ViolationBreakdown()
        result.structural = violations.filter { !$0.isListed }
        guard isThreeZone else { return result }
        result.redListed = violations.filter { $0.isListed && $0.zone == .red }
        result.yellowListed = violations.filter { $0.isListed && $0.zone == .yellow }
        return result
    }

    // MARK: Before a turn

    /// Whether the prediction alone keeps the task from a worker. Without a readable list only the stored verdict counts.
    public static func shouldBlockPreFlight(_ spec: AutonomyTaskSpec, protectedPaths: AutonomyProtectedPaths?) -> Bool {
        guard let protectedPaths else { return spec.touchesProtectedPaths }
        let isRed = classify(spec.predictedFiles, protectedPaths: protectedPaths).highestZone == .red
        return isRed || spec.touchesProtectedPaths && !isJudgedWithoutZones(spec, protectedPaths)
    }
    /// The verdict of a list with one zone also covers files that are yellow now, so three zones judge the files again.
    static func isJudgedWithoutZones(_ spec: AutonomyTaskSpec, _ protectedPaths: AutonomyProtectedPaths) -> Bool {
        protectedPaths.isThreeZone && !spec.predictedFiles.isEmpty && (spec.specVersion ?? 1) < AutonomyTaskSpec.threeZoneSpecVersion
    }
    public static func shouldWaitForYellowBranchCap(_ predicted: AutonomyPathZoneSummary, pendingYellowBranches: Int) -> Bool {
        predicted.highestZone == .yellow && pendingYellowBranches >= maxPendingYellowBranches
    }
    /// Waits for the user; one that the user accepted goes out by itself.
    public static func isPendingYellowBranch(_ run: AutonomyBacklogRun) -> Bool {
        (run.state == .branchReady || run.state == .branchReadyUnverified) && run.isYellowBranch && run.deliveryMode == .branchOnly
    }
    /// Finished yellow branches have a limit of their own, so they never hold back green work.
    public static func countsTowardUnreviewedLimit(_ run: AutonomyBacklogRun) -> Bool {
        !(run.isYellowBranch && (run.state == .branchReady || run.state == .branchReadyUnverified))
    }
    /// The rule for the worker; nil for a list with one zone.
    public static func redPromptSection(protectedPaths: AutonomyProtectedPaths) -> String? {
        guard protectedPaths.isThreeZone else { return nil }
        return """
        - Never create, change, move or delete a file that matches one of these patterns; the app takes such changes back and may end the task. \
        If the task cannot be finished without them, do the rest and name the missing part in your summary: \(protectedPaths.redPatterns.map { "`\($0)`" }.joined(separator: ", "))
        """
    }

    // MARK: After a turn

    public static func allowsRetry(epochRetries: Int?) -> Bool { (epochRetries ?? 0) < maxEpochRetries }
    /// One return to the worker per epoch, beside the counted attempts. Nil `attempts`: the ledger could not be read, so nothing goes on.
    public static func postTurnRedAction(_ run: AutonomyBacklogRun, attempts: Int?) -> RedAction {
        guard let attempts, attempts <= AutonomyAntiSpinPolicy.maxRealAttempts, run.redPathRetried != true, allowsRetry(epochRetries: run.epochRetries) else { return .quarantine }
        return .retry
    }
    /// The next turn is that one return. The start of the turn clears `redProtectedFiles`, so it is granted once, also over a restart.
    public static func awaitsRedRetry(_ run: AutonomyBacklogRun) -> Bool { run.redPathRetried == true && !(run.redProtectedFiles ?? []).isEmpty }
}
