import Foundation

/// Files that only one autonomous task of a project may touch at a time, whatever part of them it changes.
public struct AutonomyHotspotPolicy: Sendable {
    /// Shared declarations, manifests and lock files that most changes meet in.
    static let commonPatterns = [
        "**/Models.swift", "**/WorkspaceModel.swift", "Package.swift", "Package.resolved", "guides/FEATURE_MAP.md", "Web/src/protocol/types.ts",
        "Sources/AgentContract/AgentRuntimeEvents.swift", "package.json", "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock", "bun.lockb",
        "Cargo.toml", "Cargo.lock", "pyproject.toml", "poetry.lock", "uv.lock", "go.mod", "go.sum", "**/*.xcodeproj/project.pbxproj",
    ] + BacklogHub.localCandidates

    /// Switchboard gives each task its own changelog fragment; elsewhere every task edits the same file.
    public let isSwitchboard: Bool
    private let list: AutonomyProtectedPaths

    /// - Parameters:
    ///   - protectedPaths: the list that applies to the project; its red and yellow files are hotspots too.
    ///   - extraPatterns: `Project.autonomyHotspots`; one that could never match throws, because the user expects it to hold.
    public init(isSwitchboard: Bool, protectedPaths: AutonomyProtectedPaths, extraPatterns: [String] = []) throws(AutonomyProtectedPaths.Failure) {
        self.isSwitchboard = isSwitchboard
        list = try AutonomyProtectedPaths(patterns: Self.commonPatterns + (isSwitchboard ? [] : ["CHANGELOG.md"]) + protectedPaths.patterns, extraPatterns: extraPatterns)
    }
    func hotspots(covering path: String) -> [String] { list.patterns(covering: path) }
}

/// Decides which backlog items may run at the same time. Pure: the caller stores the result and asks again when something ends.
public enum AutonomyConflictGraph {
    /// What one task holds in its project.
    public struct Locks: Equatable, Sendable {
        /// Nothing proves which files the task touches, so no other one runs beside it.
        public var projectWide = false
        public var files: Set<String> = []
        public var modules: Set<String> = []
        public var hotspots: Set<String> = []

        public func conflicts(with other: Self) -> Bool {
            if projectWide || other.projectWide { return true }
            if !modules.isDisjoint(with: other.modules) || !hotspots.isDisjoint(with: other.hotspots) || AutonomyConflictGraph.overlap(files, other.files) { return true }
            // Only files of one and only modules of the other cannot be compared.
            return (files.isEmpty || other.files.isEmpty) && (modules.isEmpty || other.modules.isEmpty)
        }

        /// Concrete overlap only: used against branches that wait for the user, so an unpredicted item is not deadlocked by an unrelated finished branch.
        func overlapsExplicitly(with other: Self) -> Bool {
            if projectWide { return true }
            if other.projectWide { return false }
            return !modules.isDisjoint(with: other.modules) || !hotspots.isDisjoint(with: other.hotspots) || AutonomyConflictGraph.overlap(files, other.files)
        }
    }

    /// A run of the project with the prediction for its item, if that is still known.
    public struct Claim: Sendable {
        public let run: AutonomyBacklogRun
        public let spec: AutonomyTaskSpec?
        /// The worker of a stopped run may still write to its checkout.
        public let isWorkerAlive: Bool
        public init(run: AutonomyBacklogRun, spec: AutonomyTaskSpec?, isWorkerAlive: Bool = false) { self.run = run; self.spec = spec; self.isWorkerAlive = isWorkerAlive }
    }
    /// An item that waits for its launch.
    public struct Candidate: Sendable {
        public let itemKey: String
        public let spec: AutonomyTaskSpec?
        public let queuedAt: Date
        public init(itemKey: String, spec: AutonomyTaskSpec?, queuedAt: Date) { self.itemKey = itemKey; self.spec = spec; self.queuedAt = queuedAt }
    }
    public struct ProjectQueue: Sendable {
        public let projectID: UUID
        public let policy: AutonomyHotspotPolicy
        public let candidates: [Candidate]
        public let claims: [Claim]
        /// A self-repair or a handoff plan works in the project.
        public let hasOtherWork: Bool
        public init(projectID: UUID, policy: AutonomyHotspotPolicy, candidates: [Candidate], claims: [Claim], hasOtherWork: Bool) {
            self.projectID = projectID; self.policy = policy; self.candidates = candidates; self.claims = claims; self.hasOtherWork = hasOtherWork
        }
    }
    public enum Blocker: Equatable, Sendable {
        case otherWork, run(UUID)
        /// An earlier item that waits too.
        case item(String)
    }
    public struct Schedule: Equatable, Sendable {
        /// Item keys in the order of their launch.
        public var launches: [String] = []
        /// Free of conflicts, but without a slot now.
        public var waitingForSlot: [String] = []
        public var blocked: [String: Blocker] = [:]
    }

    /// The changelog fragment that the app gives to a task in Switchboard, the only file it does not share with other tasks.
    public static func changelogFragment(itemKey: String) -> String { "changelog.d/e4-\(AutonomyBacklogRun.shortKey(itemKey)).md" }

    // MARK: Locks

    /// What an item will hold according to its prediction.
    public static func locks(predictedBy spec: AutonomyTaskSpec?, itemKey: String, policy: AutonomyHotspotPolicy) -> Locks {
        guard let spec, !spec.predictedFiles.isEmpty || !spec.touchedModules.isEmpty else { return Locks(projectWide: true) }
        return locks(files: spec.predictedFiles, modules: spec.touchedModules, fragment: changelogFragment(itemKey: itemKey), policy: policy)
    }
    /// What a run holds: its prediction and its real changes while it works, and only the real changes once its branch waits for the
    /// user. Nil when it holds nothing.
    public static func locks(of claim: Claim, policy: AutonomyHotspotPolicy) -> Locks? {
        let run = claim.run
        /// Nil when the run changed nothing that another task may touch.
        func actual() -> Locks? {
            guard let files = run.actualChangedFiles else { return Locks(projectWide: true) }
            let held = locks(files: files, modules: run.actualTouchedModules ?? [], fragment: run.changelogFragmentPath ?? changelogFragment(itemKey: run.itemKey), policy: policy)
            return held == Locks() ? nil : held
        }
        switch run.state {
        case .queued, .queuedConflict, .queuedQuotaWait, .queuedCapacityWait, .published, .publishedClosePending, .mergedByUser, .dismissed, .superseded, .handedOffToUser:
            return nil
        case .cancelled, .quarantined:
            // A stopped branch may wait for the user for days, so it holds nothing once its worker has ended.
            // Without a checkout there is nothing to hold either; an unreadable run may have one.
            return claim.isWorkerAlive && (run.clonePath != nil || run.quarantineReason == .unknown) ? actual() : nil
        case .branchReady, .branchReadyUnverified, .installedUnpublished:
            return actual()
        case .preparing, .running, .queuedForVerify, .verifying, .queuedForEvaluation, .evaluating, .awaitingWindow, .installing, .restartIssued, .postRestartSoak, .publishing:
            var held = locks(predictedBy: claim.spec, itemKey: run.itemKey, policy: policy)
            if run.actualChangedFiles != nil, let real = actual() {
                held.projectWide = held.projectWide || real.projectWide
                held.files.formUnion(real.files); held.modules.formUnion(real.modules); held.hotspots.formUnion(real.hotspots)
            }
            return held
        }
    }

    private static func locks(files: [String], modules: [String], fragment: String, policy: AutonomyHotspotPolicy) -> Locks {
        let own = policy.isSwitchboard ? AutonomyProtectedPaths.key(fragment) : nil
        var result = Locks()
        for file in files {
            guard let path = normalizedPath(file) else { return Locks(projectWide: true) }
            guard path != own else { continue }
            result.files.insert(path)
            result.hotspots.formUnion(policy.hotspots(covering: path).map(AutonomyProtectedPaths.key))
        }
        result.modules = Set(modules.map { AutonomyProtectedPaths.key($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.filter { !$0.isEmpty })
        return result
    }

    /// One spelling per file as APFS sees it; nil for a path that does not name a file or folder inside the project.
    static func normalizedPath(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = AutonomyProtectedPaths.key(trimmed).split(separator: "/").filter { $0 != "." }
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~"), !trimmed.contains("*"), !parts.isEmpty, !parts.contains("..") else { return nil }
        return parts.joined(separator: "/")
    }
    /// The same path in both, or a folder in one that holds a path of the other.
    private static func overlap(_ first: Set<String>, _ second: Set<String>) -> Bool {
        func covers(_ paths: Set<String>, _ others: Set<String>) -> Bool {
            others.contains { path in
                paths.contains(path) || path.indices.contains { path[$0] == "/" && paths.contains(String(path[..<$0])) }
            }
        }
        return covers(first, second) || covers(second, first)
    }

    // MARK: Decisions

    /// Runs of one project whose real changes meet those of an earlier run. The earlier claim wins (`createdAt`, then `itemKey`), but a
    /// repair goes before the backlog, and a run that is already being installed or published always wins.
    public static func realDiffLosers(_ runs: [AutonomyBacklogRun], policy: AutonomyHotspotPolicy) -> [UUID] {
        let changed = runs.compactMap { run -> (run: AutonomyBacklogRun, files: Set<String>)? in
            guard run.actualChangedFiles?.isEmpty == false, let held = locks(of: Claim(run: run, spec: nil), policy: policy) else { return nil }
            return (run, held.files)
        }.sorted {
            func rank(_ run: AutonomyBacklogRun) -> Int { run.state.isPastPointOfNoReturn ? 0 : run.source.isIncident ? 1 : 2 }
            return (rank($0.run), $0.run.createdAt, $0.run.itemKey) < (rank($1.run), $1.run.createdAt, $1.run.itemKey)
        }
        return changed.indices.filter { index in
            let run = changed[index].run
            guard !run.state.isPastPointOfNoReturn, run.state != .quarantined, run.state != .cancelled else { return false }
            return changed[..<index].contains { overlap($0.files, changed[index].files) }
        }.map { changed[$0].run.runID }
    }

    /// Which items start now. Inside a project the item that waited longest comes first, and a later one that conflicts with it waits
    /// behind it. An item blocked by a branch that waits for the user keeps nobody else waiting. Projects take turns, beginning after the
    /// one that started an item last.
    public static func schedule(_ queues: [ProjectQueue], freeSlots: Int, after lastProjectID: UUID? = nil) -> Schedule {
        var result = Schedule(), ready: [[String]] = []
        let ordered = queues.sorted { $0.projectID.uuidString < $1.projectID.uuidString }
        let start = lastProjectID.flatMap { last in ordered.firstIndex { $0.projectID.uuidString > last.uuidString } } ?? 0
        for queue in ordered[start...] + ordered[..<start] {
            let held = queue.claims.compactMap { claim in locks(of: claim, policy: queue.policy).map { (claim: claim, locks: $0) } }
            var earlier: [(itemKey: String, locks: Locks)] = [], free: [String] = []
            for candidate in queue.candidates.sorted(by: { ($0.queuedAt, $0.itemKey) < ($1.queuedAt, $1.itemKey) }) {
                let wanted = locks(predictedBy: candidate.spec, itemKey: candidate.itemKey, policy: queue.policy)
                let conflicts = held.filter { $0.claim.run.state.waitsForUser ? $0.locks.overlapsExplicitly(with: wanted) : $0.locks.conflicts(with: wanted) }.map(\.claim.run)
                if queue.hasOtherWork {
                    result.blocked[candidate.itemKey] = .otherWork
                } else if let run = conflicts.first(where: \.state.waitsForUser) {
                    result.blocked[candidate.itemKey] = .run(run.runID)
                    continue
                } else if let run = conflicts.first {
                    result.blocked[candidate.itemKey] = .run(run.runID)
                } else if let other = earlier.first(where: { $0.locks.conflicts(with: wanted) }) {
                    result.blocked[candidate.itemKey] = .item(other.itemKey)
                } else {
                    free.append(candidate.itemKey)
                }
                earlier.append((candidate.itemKey, wanted))
            }
            ready.append(free)
        }
        let turns = (0..<(ready.map(\.count).max() ?? 0)).flatMap { turn in ready.compactMap { $0.indices.contains(turn) ? $0[turn] : nil } }
        result.launches = Array(turns.prefix(max(0, freeSlots)))
        result.waitingForSlot = Array(turns.dropFirst(max(0, freeSlots)))
        return result
    }
}

extension AutonomyBacklogExecutionState {
    /// Nothing moves the run on until the user acts.
    var waitsForUser: Bool { isRetryable || self == .installedUnpublished }
}
