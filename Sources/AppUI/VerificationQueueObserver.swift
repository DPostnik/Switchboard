import Combine
import CryptoKit
import Darwin
import Foundation
import AppCore

enum VerificationWake {
    static var liveMessage: String {
        L10n.text(
            "Очередь релиза проекта свободна, слот зарезервирован за этим чатом. Вызови `python3 scripts/verify-project.py wait --title \"...\"`, проверь текущий `HEAD`, при необходимости перебазируй патч и запусти проверку.",
            "The project release queue is free and the slot is reserved for this chat. Run `python3 scripts/verify-project.py wait --title \"...\"`, check the current `HEAD`, rebase your patch if needed, and run verification."
        )
    }
    static var nonLiveMessage: String {
        L10n.text(
            "Перезапуск завершён, исполнитель проверок свободен. Запусти проверку через `python3 scripts/verify-project.py run`.",
            "The restart is complete and the verification executor is free. Run verification via `python3 scripts/verify-project.py run`."
        )
    }

    // Instructions for the agent of a train, so English only.
    static func trainContinuationMessage(_ continuation: VerificationWakeDecision.TrainContinuation) -> String {
        "Verification train \(continuation.trainID) stopped without a leader. Continue it: run `python3 scripts/verify-project.py train-run --train-id \(continuation.trainID) --no-debounce "
            + "--reclaim-reason \(continuation.reason)` and follow its result. If it says that the train is active or not resumable, end the turn."
    }
    /// Without a train the task was refused before one existed.
    static func trainOutcomeMessage(trainID: String?, taskID: String, outcome: String) -> String {
        let task = "Your task \(taskID)" + (trainID.map { " in verification train \($0)" } ?? "")
        return switch outcome {
        case "published": task + " is published. Finish what remains of your work; do not submit it again."
        case "conflict", "stale": task + " did not board (\(outcome)). Rebase your change on the current `HEAD` and submit it again."
        case "failed": task + " failed its checks. Read its detail with `python3 scripts/verify-project.py status`, fix the change and submit it again."
        case "base_broken": task + " waits, because the base branch fails its own checks. It returns to the queue after a new commit on the base branch; do not submit it again."
        case "reverted": task + " was taken back: the previous build was restored. Find the cause before you submit it again."
        default: task + " needs the user's decision (\(outcome)). Report this to the user and do not submit it again."
        }
    }
    static func trainConfirmationMessage(trainID: String, batchID: String) -> String {
        "The app restarted into the build of verification train \(trainID), which contains your change. Check your change in the running app, then run "
            + "`python3 scripts/verify-project.py confirm-live \(batchID) --check \"...\"`. If it does not work, run `python3 scripts/verify-project.py fail-live \(batchID) --reason \"...\"`."
    }
    static func trainConfirmationExpiredMessage(trainID: String, batchID: String) -> String {
        "Not every participant of verification train \(trainID) confirmed the running build in time. As its leader, check the build and run "
            + "`python3 scripts/verify-project.py confirm-live \(batchID) --all-participants --check \"...\"`, then publish. If it does not work, run "
            + "`python3 scripts/verify-project.py fail-live \(batchID) --reason \"...\"`."
    }
}

struct VerificationHostDirectives: Codable, Equatable, Sendable {
    struct ForceRelease: Codable, Equatable, Sendable {
        let slot_id: String
        let reason: String
        let at: Double
    }
    struct DemotedEntry: Codable, Equatable, Sendable {
        let id: String
        let generation: Int
        let at: Double
    }
    struct ReservedWaitlist: Codable, Equatable, Sendable {
        let entry_id: String
        let generation: Int
        let expires_at: Double
    }
    /// A build that the app took back, or never started, after the queue handed it over.
    struct RolledBackBatch: Codable, Equatable, Sendable {
        let batch_id: String
        let reason: String
        let at: Double
    }
    /// An unfinished train that nobody leads or owns any more; the queue ends it with its batch and its tasks.
    struct CancelledOrphanTrain: Codable, Equatable, Sendable {
        let train_id: String
        let reason: String
        let at: Double
    }
    /// The same for a batch without a train that still waits for its live check.
    struct CancelledOrphanBatch: Codable, Equatable, Sendable {
        let batch_id: String
        let reason: String
        let at: Double
    }
    var schemaVersion: Int = 1
    var appPid: Int32
    var supportsQueueWake: Bool = true
    var observerAliveAt: Double
    var restartPending: Bool
    var busyChatRequesters: [[String: String]]
    var forceReleasedSlots: [ForceRelease]
    var removedWaitlistIds: [String]
    var demotedWaitlistIds: [DemotedEntry]
    var reservedWaitlist: ReservedWaitlist?
    /// Heavy jobs on this Mac, sampled at or after `observerAliveAt`. The queue cannot run `ps` under the external boundary.
    var heavyJobCount: Int?
    /// The two parts of `heavyJobCount`: slots in use, and jobs that take none.
    var weightedHeavySlotsUsed: Int?
    var externalHeavyJobCount: Int?
    /// `HostMemoryPressure`.
    var memoryPressure: String?
    var rolledBackBatches: [RolledBackBatch] = []
    var cancelledOrphanTrains: [CancelledOrphanTrain] = []
    var cancelledOrphanBatches: [CancelledOrphanBatch] = []
    /// When this app first ran with a new PID. The queue starts the time for the live check from it.
    var lastRestartAt: Double?
}

struct VerificationHostProjectState: Codable, Equatable, Sendable {
    var forceReleasedSlots: [VerificationHostDirectives.ForceRelease] = []
    var removedWaitlistIds: [String] = []
    var demotedWaitlistIds: [VerificationHostDirectives.DemotedEntry] = []
    var reservedWaitlist: VerificationHostDirectives.ReservedWaitlist? = nil
    /// Key: "<projectID>:<generation>:<entryID>" -> woken timestamp
    var deliveredWakes: [String: Double] = [:]
    /// Key: "<projectID>:<generation>:<entryID>" -> grace-window re-wake timestamp
    var graceRewakes: [String: Double] = [:]
    /// Key: "<projectID>:<chatID>" -> last automatic wake timestamp (60s rate limit)
    var lastWakeByChat: [String: Double] = [:]
    /// App PID that last evaluated this project; a change indicates an app restart.
    var lastAppPid: Int32? = nil
    /// When this app first ran with a new PID.
    var lastRestartAt: Double? = nil
    /// Key: train ID -> last time the app asked for its continuation
    var lastTrainContinuationAt: [String: Double] = [:]
    var runningBuild: RunningBuildMemory?
    var rolledBackBatches: [VerificationHostDirectives.RolledBackBatch] = []
    /// Batches that waited too long for a restart and whose staged build was already taken away.
    var staleRestartBatches: [String] = []
    var cancelledOrphanTrains: [VerificationHostDirectives.CancelledOrphanTrain] = []
    var cancelledOrphanBatches: [VerificationHostDirectives.CancelledOrphanBatch] = []
}
extension VerificationHostProjectState {
    /// A file of another build may lack a field; one missing field must not lose the state of every project.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(forceReleasedSlots: try values.decodeIfPresent([VerificationHostDirectives.ForceRelease].self, forKey: .forceReleasedSlots) ?? [],
                  removedWaitlistIds: try values.decodeIfPresent([String].self, forKey: .removedWaitlistIds) ?? [],
                  demotedWaitlistIds: try values.decodeIfPresent([VerificationHostDirectives.DemotedEntry].self, forKey: .demotedWaitlistIds) ?? [],
                  reservedWaitlist: try values.decodeIfPresent(VerificationHostDirectives.ReservedWaitlist.self, forKey: .reservedWaitlist),
                  deliveredWakes: try values.decodeIfPresent([String: Double].self, forKey: .deliveredWakes) ?? [:],
                  graceRewakes: try values.decodeIfPresent([String: Double].self, forKey: .graceRewakes) ?? [:],
                  lastWakeByChat: try values.decodeIfPresent([String: Double].self, forKey: .lastWakeByChat) ?? [:],
                  lastAppPid: try values.decodeIfPresent(Int32.self, forKey: .lastAppPid),
                  lastRestartAt: try values.decodeIfPresent(Double.self, forKey: .lastRestartAt),
                  lastTrainContinuationAt: try values.decodeIfPresent([String: Double].self, forKey: .lastTrainContinuationAt) ?? [:],
                  runningBuild: try values.decodeIfPresent(RunningBuildMemory.self, forKey: .runningBuild),
                  rolledBackBatches: try values.decodeIfPresent([VerificationHostDirectives.RolledBackBatch].self, forKey: .rolledBackBatches) ?? [],
                  staleRestartBatches: try values.decodeIfPresent([String].self, forKey: .staleRestartBatches) ?? [],
                  cancelledOrphanTrains: try values.decodeIfPresent([VerificationHostDirectives.CancelledOrphanTrain].self, forKey: .cancelledOrphanTrains) ?? [],
                  cancelledOrphanBatches: try values.decodeIfPresent([VerificationHostDirectives.CancelledOrphanBatch].self, forKey: .cancelledOrphanBatches) ?? [])
    }
}

struct VerificationHostState: Codable, Equatable, Sendable {
    var projects: [String: VerificationHostProjectState] = [:]
    static var file: URL { Locations.root.appendingPathComponent("verification-host-state.json") }
    static func load(from url: URL = file) -> Self {
        Perf.recordMainThreadIO("VerificationHostState.load")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return decoded
    }
    func save(to url: URL = file) {
        Perf.recordMainThreadIO("VerificationHostState.save")
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

struct ProjectVerificationSnapshot: Equatable, Sendable {
    var status: VerificationStatus?
    var executorActive: Bool = false
    var forceReleasedSlotIDs: Set<String> = []
    var removedWaitlistIDs: Set<String> = []
    var deliveredWakeTokens: Set<String> = []
    /// Trains that the app gave up; the queue has not ended them yet.
    var cancelledOrphanTrainIDs: Set<String> = []
    var issue: String?
}

/// Safe filesystem helpers for `.build/verification/` (never opens SQLite, never executes project scripts).
enum VerificationQueueIO {
    static let maxStatusBytes = 4_000_000

    struct FileFingerprint: Equatable, Sendable {
        let inode: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
    }

    struct DirectivesWriteSignature: Equatable, Sendable {
        let inode: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let contentDigest: Data
    }

    static func verificationDirectory(projectPath: String) -> URL? {
        let projectReal = realpathString(projectPath)
        guard !projectReal.isEmpty else { return nil }
        let dir = URL(fileURLWithPath: projectPath).appendingPathComponent(".build/verification", isDirectory: true)
        var st = stat()
        guard lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let dirReal = realpathString(dir.path)
        guard dirReal.hasPrefix(projectReal + "/") else { return nil }
        return dir
    }

    static func directoryInode(_ url: URL) -> UInt64? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return UInt64(st.st_ino)
    }

    static func fileFingerprint(at url: URL) -> FileFingerprint? {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileFingerprint(
            inode: UInt64(st.st_ino),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: Int64(st.st_size)
        )
    }

    static func readStatus(projectPath: String) -> (status: VerificationStatus?, issue: String?) {
        Perf.recordMainThreadIO("VerificationQueueIO.readStatus")
        guard let dir = verificationDirectory(projectPath: projectPath) else {
            return (nil, L10n.text("Очередь ещё не создана. Она появится после первой заявки агента.",
                                   "The queue has not been created yet. It appears after the first agent submission."))
        }
        let file = dir.appendingPathComponent("status.json")
        var st = stat()
        guard lstat(file.path, &st) == 0 else {
            return (nil, L10n.text("Очередь ещё не создана. Она появится после первой заявки агента.",
                                   "The queue has not been created yet. It appears after the first agent submission."))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return (nil, L10n.text("Не удалось прочитать состояние очереди.", "Could not read the queue status."))
        }
        guard st.st_size <= maxStatusBytes else {
            return (nil, L10n.text("Файл состояния слишком большой.", "The status file is too large."))
        }
        guard let data = try? Data(contentsOf: file), let status = try? VerificationStatus.decode(data) else {
            return (nil, L10n.text("Не удалось прочитать состояние очереди.", "Could not read the queue status."))
        }
        return (status, nil)
    }

    /// Non-blocking shared-lock probe on `.build/verification/executor.lock`.
    static func probeExecutorLocked(projectPath: String) -> Bool {
        Perf.recordMainThreadIO("VerificationQueueIO.probeExecutorLocked")
        guard let dir = verificationDirectory(projectPath: projectPath) else { return false }
        let lockPath = dir.appendingPathComponent("executor.lock").path
        let fd = open(lockPath, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    /// Writes `host-directives.json` atomically using O_CREAT|O_EXCL|O_NOFOLLOW temp file + rename.
    @discardableResult
    static func writeHostDirectives(projectPath: String, directives: VerificationHostDirectives) -> DirectivesWriteSignature? {
        Perf.recordMainThreadIO("VerificationQueueIO.writeHostDirectives")
        guard let dir = verificationDirectory(projectPath: projectPath) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(directives) else { return nil }
        let contentDigest = Data(SHA256.hash(data: data))
        let tempName = ".host-directives-\(UUID().uuidString).tmp"
        let tempPath = dir.appendingPathComponent(tempName).path
        let finalPath = dir.appendingPathComponent("host-directives.json").path
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { return nil }
        var wrote = false
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n <= 0 { return }
                offset += n
                remaining -= n
            }
            wrote = true
        }
        close(fd)
        guard wrote else { _ = unlink(tempPath); return nil }
        if rename(tempPath, finalPath) != 0 {
            _ = unlink(tempPath)
            return nil
        }
        var st = stat()
        guard lstat(finalPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return DirectivesWriteSignature(
            inode: UInt64(st.st_ino),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            contentDigest: contentDigest
        )
    }

    /// Returns true only when `host-directives.json` still matches our own write by `(inode, mtime, contentDigest)`.
    static func matchesSelfWrite(projectPath: String, signature: DirectivesWriteSignature) -> Bool {
        guard let dir = verificationDirectory(projectPath: projectPath) else { return false }
        let file = dir.appendingPathComponent("host-directives.json")
        var st = stat()
        guard lstat(file.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        guard UInt64(st.st_ino) == signature.inode,
              st.st_mtimespec.tv_sec == signature.mtimeSec,
              st.st_mtimespec.tv_nsec == signature.mtimeNsec else { return false }
        guard let data = try? Data(contentsOf: file) else { return false }
        return Data(SHA256.hash(data: data)) == signature.contentDigest
    }

    /// Removes `<project>/build/.pending/Switchboard.app` safely when an `awaiting_restart` slot ends without a restart.
    /// A build staged after `stagedBefore` belongs to a later installation and stays.
    static func removePendingBundle(projectPath: String, stagedBefore: TimeInterval? = nil) {
        Perf.recordMainThreadIO("VerificationQueueIO.removePendingBundle")
        let projectReal = realpathString(projectPath)
        guard !projectReal.isEmpty else { return }
        let pendingDir = URL(fileURLWithPath: projectPath).appendingPathComponent("build/.pending", isDirectory: true)
        var st = stat()
        guard lstat(pendingDir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return }
        if let stagedBefore, TimeInterval(st.st_mtimespec.tv_sec) > stagedBefore { return }
        let pendingReal = realpathString(pendingDir.path)
        guard pendingReal.hasPrefix(projectReal + "/build/") else { return }
        let app = pendingDir.appendingPathComponent(AppIdentity.bundleName)
        var appStat = stat()
        guard lstat(app.path, &appStat) == 0, (appStat.st_mode & S_IFMT) == S_IFDIR else { return }
        try? FileManager.default.removeItem(at: app)
    }

    private static func realpathString(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return "" }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// Whether a chat currently owns a verification queue resource that would become orphaned if archived.
enum VerificationQueueChatHold: Equatable, Sendable {
    case releaseSlot(stage: String)
    case waitlist(position: Int, entryID: String)
}

/// Pure, unit-testable wake and dead-executor decision engine for one project.
struct VerificationWakeDecision: Equatable, Sendable {
    struct Action: Equatable, Sendable {
        let chatID: String
        let entryID: String
        let kind: String
        let localID: String
        let message: String
    }
    struct Incident: Equatable, Sendable {
        let chatID: String
        let entryID: String
        let title: String
        let generation: Int
        let waitedSeconds: Int
    }
    struct OrphanedWaitlistCleanup: Equatable, Sendable {
        let entryID: String
        let title: String
        let kind: String
    }
    /// A train whose work stopped and that somebody has to continue.
    struct TrainContinuation: Equatable, Sendable {
        let trainID: String
        let reason: String
        let batchID: String?
    }
    /// A batch that waited too long for a restart: its staged build must not load later.
    struct StaleRestart: Equatable, Sendable {
        let batchID: String?
        /// When the queue ended the batch; nil when the app ends it.
        let endedAt: TimeInterval?
    }
    var updatedState: VerificationHostProjectState
    var staleRestarts: [StaleRestart] = []
    var trainContinuations: [TrainContinuation] = []
    var wakes: [Action] = []
    var incidents: [Incident] = []
    var orphanedWaitlistCleanups: [OrphanedWaitlistCleanup] = []
    var directivesChanged: Bool = false
}

enum VerificationQueuePolicy {
    static let idleClaimTimeoutSeconds: TimeInterval = 3 * 60
    static let idleRewakeGraceSeconds: TimeInterval = 75
    static let busyClaimTimeoutSeconds: TimeInterval = 5 * 60
    static let perChatRateLimitSeconds: TimeInterval = 60
    static let crashedBuildingGraceSeconds: TimeInterval = 10
    static let wakeRetentionSeconds: TimeInterval = 24 * 3600
    static let rolledBackRetentionSeconds: TimeInterval = 24 * 3600
    static let trainContinuationIntervalSeconds: TimeInterval = 5 * 60
    /// A living leader ends the collection by itself, up to one poll after the deadline.
    static let collectingLeaderGraceSeconds: TimeInterval = 30
    /// `INSTALL_LEASE_LIMIT_SECONDS` of the queue.
    static let participantConfirmationSeconds: TimeInterval = 15 * 60
    /// How long an unfinished train or batch without an owner stays before the app ends it.
    static let orphanGraceSeconds: TimeInterval = 15 * 60
    private static let checkingTrainStates: Set<String> = ["pre_check", "running", "flake_check", "isolating", "base_health_check", "recombining", "infra_requeue"]
    /// `batch_conflict` is absent: the queue takes such a task up again by itself.
    private static let trainWakeOutcomes: Set<String> = ["conflict", "stale", "failed", "base_broken", "published", "reverted", "escalated"]
    /// `<task>:<status>` of a wake key `train:<train>:<task>:<status>`.
    private static func trainOutcome(ofWakeKey key: String) -> String? {
        let parts = key.split(separator: ":")
        return parts.count == 4 && parts[0] == "train" ? "\(parts[2]):\(parts[3])" : nil
    }

    private static func entryID(fromWakeKey key: String) -> String {
        key.split(separator: ":").last.map(String.init) ?? ""
    }

    static func pidIsAlive(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }
    /// The queue's names go into commands for an agent, and `status.json` is writable for every agent.
    private static func isPlainName(_ name: String) -> Bool { name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9_.\-]{0,127}/#) != nil }
    /// The requester as the queue writes it in `participant_confirmations`.
    static func participantKey(_ requester: [String: String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(requester)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
    private static func trains(in status: VerificationStatus) -> [VerificationStatus.TrainRun] {
        var seen: Set<String> = []
        return ([status.active_train].compactMap(\.self) + (status.train_runs ?? [])).filter { isPlainName($0.id) && seen.insert($0.id).inserted }
    }

    /// `ownedBatchIDs` are the batches that the app itself still works with.
    private static func isOwned(_ batchID: String?, _ status: VerificationStatus, _ ownedBatchIDs: Set<String>) -> Bool {
        batchID.map { ownedBatchIDs.contains($0) || status.install_lease?.batch_id == $0 } ?? false
    }
    private static func isPastOrphanGrace(_ updatedAt: TimeInterval?, now: TimeInterval) -> Bool {
        updatedAt.map { now - $0 > orphanGraceSeconds } ?? false
    }
    private static func isOrphan(_ train: VerificationStatus.TrainRun, in status: VerificationStatus, ownedBatchIDs: Set<String>, now: TimeInterval, pidIsAlive: (Int32) -> Bool) -> Bool {
        !train.isFinished && status.release_slot == nil && !(train.leader_pid.map(pidIsAlive) ?? false) && !isOwned(train.batch_id, status, ownedBatchIDs)
            && isPastOrphanGrace(train.updated_at ?? train.created_at, now: now)
    }
    static func isOrphanTrain(_ trainID: String, in status: VerificationStatus, ownedBatchIDs: Set<String>, now: TimeInterval,
                              pidIsAlive: (Int32) -> Bool = VerificationQueuePolicy.pidIsAlive) -> Bool {
        trains(in: status).contains { $0.id == trainID && isOrphan($0, in: status, ownedBatchIDs: ownedBatchIDs, now: now, pidIsAlive: pidIsAlive) }
    }
    /// Forgets what the queue ended or somebody took up again. Without `ownedBatchIDs` the app does not know its own batches yet.
    private static func pruneOrphans(in state: inout VerificationHostProjectState, status: VerificationStatus, trains: [VerificationStatus.TrainRun], ownedBatchIDs: Set<String>?,
                                     pidIsAlive: (Int32) -> Bool) {
        let slot = status.release_slot, owned = ownedBatchIDs ?? []
        state.cancelledOrphanTrains.removeAll { item in
            guard let train = trains.first(where: { $0.id == item.train_id }), !train.isFinished, (train.updated_at ?? 0) <= item.at else { return true }
            return train.leader_pid.map(pidIsAlive) == true || isOwned(train.batch_id, status, owned)
                || slot.map { $0.train_id == train.id || $0.batch_id != nil && $0.batch_id == train.batch_id } == true
        }
        state.cancelledOrphanBatches.removeAll { item in
            status.batches?.contains { $0.id == item.batch_id && $0.status == "awaiting_live" } != true || isOwned(item.batch_id, status, owned) || slot?.batch_id == item.batch_id
        }
    }
    private static func markOrphans(in state: inout VerificationHostProjectState, status: VerificationStatus, trains: [VerificationStatus.TrainRun], ownedBatchIDs: Set<String>,
                                    now: TimeInterval, pidIsAlive: (Int32) -> Bool) {
        for train in trains where isOrphan(train, in: status, ownedBatchIDs: ownedBatchIDs, now: now, pidIsAlive: pidIsAlive)
            && !state.cancelledOrphanTrains.contains(where: { $0.train_id == train.id }) {
            state.cancelledOrphanTrains.append(.init(train_id: train.id, reason: orphanReason, at: now))
        }
        guard status.release_slot == nil else { return }
        let ofTrains = Set(trains.compactMap(\.batch_id))
        for batch in status.batches ?? [] where batch.status == "awaiting_live" && isPlainName(batch.id) && !ofTrains.contains(batch.id) && !isOwned(batch.id, status, ownedBatchIDs)
            && isPastOrphanGrace(batch.finished_at ?? batch.started_at ?? batch.created_at, now: now) && !state.cancelledOrphanBatches.contains(where: { $0.batch_id == batch.id }) {
            state.cancelledOrphanBatches.append(.init(batch_id: batch.id, reason: orphanReason, at: now))
        }
    }
    static let orphanReason = "no_owner", userOrphanReason = "user_web"

    static let staleRestartWait = "stale_restart_wait"
    private static let endedBatchStates: Set<String> = ["verified", "published", "failed", "cancelled", "blocked", "conflict", "reverted", "escalated", staleRestartWait]
    private static func hasEnded(_ batchID: String?, in status: VerificationStatus) -> Bool {
        (status.batches ?? []).contains { $0.id == batchID && endedBatchStates.contains($0.status) }
    }
    /// The app already released this slot, but the queue has not applied it yet.
    private static func isReleased(_ slot: VerificationStatus.ReleaseSlot, _ state: VerificationHostProjectState) -> Bool {
        state.forceReleasedSlots.contains { $0.slot_id == slot.slot_id } || state.rolledBackBatches.contains { $0.batch_id == slot.batch_id }
    }
    private static func isOpen(_ slot: VerificationStatus.ReleaseSlot, _ state: VerificationHostProjectState, now: TimeInterval) -> Bool {
        if isReleased(slot, state) || slot.stage == "reserved" { return true }
        return slot.stage != "building" && slot.isExpired(at: Date(timeIntervalSince1970: now))
    }
    private static func holdsSlot(_ chatID: String, status: VerificationStatus, state: VerificationHostProjectState, chatIDOf: ([String: String]) -> String?) -> Bool {
        guard let slot = status.release_slot, slot.stage != "reserved", !isReleased(slot, state) else { return false }
        return slot.holder_requester.flatMap(chatIDOf) == chatID
    }

    /// Whether the queue, read again right before the send, still needs this wake.
    static func isStillNeeded(
        _ wake: VerificationWakeDecision.Action, status: VerificationStatus, hostState state: VerificationHostProjectState, now: TimeInterval,
        pidIsAlive: (Int32) -> Bool = VerificationQueuePolicy.pidIsAlive, chatIDOf: ([String: String]) -> String?
    ) -> Bool {
        switch wake.kind {
        case "live", "non_live":
            guard (status.waitlist ?? []).contains(where: { $0.id == wake.entryID && $0.kind == wake.kind && $0.status == "waiting" }),
                  !holdsSlot(wake.chatID, status: status, state: state, chatIDOf: chatIDOf) else { return false }
            return wake.kind == "non_live" || status.release_slot.map { isOpen($0, state, now: now) } ?? true
        case "train_live_confirm", "train_live_ttl":
            guard let slot = status.release_slot, slot.stage == "awaiting_restart", (slot.train_id ?? status.active_train?.id) == wake.entryID else { return false }
            return !isReleased(slot, state) && !hasEnded(slot.batch_id, in: status)
        case "train_outcome":
            return status.tasks.contains { $0.id == wake.entryID && wake.localID.hasSuffix(":\($0.id):\($0.status)") }
        case "train_continuation":
            guard let train = trains(in: status).first(where: { $0.id == wake.entryID }) else { return false }
            return !state.cancelledOrphanTrains.contains { $0.train_id == train.id } && (train.state == "collecting" || checkingTrainStates.contains(train.state)) && !(train.leader_pid.map(pidIsAlive) ?? false)
        default:
            return true
        }
    }
    /// Takes back the record of a wake that was not sent, so a later need for it is not mistaken for an ignored wake.
    static func forget(_ wake: VerificationWakeDecision.Action, projectID: String, in state: inout VerificationHostProjectState) {
        let token = String(wake.localID.dropFirst("verification-wake:".count))
        if token.hasSuffix(":retry") {
            state.graceRewakes.removeValue(forKey: String(token.dropLast(":retry".count)))
        } else {
            state.deliveredWakes.removeValue(forKey: token)
            // The keys of a train name no project.
            state.deliveredWakes.removeValue(forKey: String(token.dropFirst(projectID.count + 1)))
            if state.reservedWaitlist?.entry_id == wake.entryID { state.reservedWaitlist = nil }
        }
        state.lastWakeByChat.removeValue(forKey: "\(projectID):\(wake.chatID)")
    }

    private static func evaluateTrains(
        _ trains: [VerificationStatus.TrainRun], projectID: String, status: VerificationStatus, state: inout VerificationHostProjectState,
        decision: inout VerificationWakeDecision, now: TimeInterval, executorLocked: Bool, pidIsAlive: (Int32) -> Bool,
        resolveChat: ([String: String]) -> (chatID: String, isBusy: Bool, isAvailable: Bool)?, hasQueuedLocalID: (String) -> Bool
    ) {
        /// One wake per key, also after a restart of the app.
        func wake(_ key: String, requester: [String: String]?, entryID: String, kind: String, message: String) {
            let localID = "verification-wake:\(projectID):\(key)"
            guard state.deliveredWakes[key] == nil, !hasQueuedLocalID(localID), let requester, let chat = resolveChat(requester), chat.isAvailable else { return }
            let rateKey = "\(projectID):\(chat.chatID)"
            if let last = state.lastWakeByChat[rateKey], now - last < perChatRateLimitSeconds { return }
            state.deliveredWakes[key] = now
            state.lastWakeByChat[rateKey] = now
            decision.wakes.append(.init(chatID: chat.chatID, entryID: entryID, kind: kind, localID: localID, message: message))
        }

        for train in trains where !executorLocked {
            let hasLeader = train.leader_pid.map(pidIsAlive) ?? false
            let reason: String
            if train.state == "collecting", let deadline = train.deadline_at, deadline + (hasLeader ? collectingLeaderGraceSeconds : 0) <= now {
                reason = "collecting_deadline_expired"
            } else if checkingTrainStates.contains(train.state), !hasLeader { reason = "leader_dead" } else { continue }
            if let last = state.lastTrainContinuationAt[train.id], now - last < trainContinuationIntervalSeconds { continue }
            state.lastTrainContinuationAt[train.id] = now
            decision.trainContinuations.append(.init(trainID: train.id, reason: reason, batchID: train.batch_id))
        }

        let byID = Dictionary(trains.map { ($0.id, $0) }) { first, _ in first }
        for task in status.tasks where trainWakeOutcomes.contains(task.status) && isPlainName(task.id) {
            // A task that never boarded names no train; the train that refused it does.
            let train = task.train_id.flatMap { byID[$0] } ?? trains.first { $0.conflict_task_ids?.contains(task.id) == true || $0.culprit_task_ids?.contains(task.id) == true }
            if train == nil {
                // The queue refuses such a task before it creates a train. A train that left the list has already told its outcome.
                guard ["conflict", "stale"].contains(task.status), task.wake_sent_at != nil || task.train_eligible == true,
                      !state.deliveredWakes.keys.contains(where: { trainOutcome(ofWakeKey: $0) == "\(task.id):\(task.status)" }) else { continue }
            }
            wake("train:\(train?.id ?? "boarding"):\(task.id):\(task.status)", requester: task.requester, entryID: task.id, kind: "train_outcome",
                 message: VerificationWake.trainOutcomeMessage(trainID: train?.id, taskID: task.id, outcome: task.status))
        }

        guard let slot = status.release_slot, slot.slot_kind == "train", slot.stage == "awaiting_restart", let train = trains.first(where: { $0.id == (slot.train_id ?? status.active_train?.id) }),
              ["awaiting_install", "awaiting_restart"].contains(train.state), let batch = slot.batch_id ?? train.batch_id, isPlainName(batch),
              !isReleased(slot, state), !hasEnded(batch, in: status),
              // The app started after the installation, so it runs the new build.
              let restarted = state.lastRestartAt, restarted >= slot.stage_updated_at else { return }
        let confirmed = Set((train.participant_confirmations ?? [:]).keys.map { key in
            (try? JSONDecoder().decode([String: String].self, from: Data(key.utf8))).map(participantKey) ?? key
        })
        let missing = (slot.participant_requesters ?? []).filter { !confirmed.contains(participantKey($0)) }
        guard !missing.isEmpty else { return }
        // Until the queue has seen the restart, `expires_at` still counts from the installation.
        guard now < (slot.waitsForRestart ? restarted + participantConfirmationSeconds : slot.expires_at) ?? slot.stage_updated_at + participantConfirmationSeconds else {
            return wake("train:\(train.id):leader:live_ttl_expired", requester: slot.train_leader ?? train.leader_requester, entryID: train.id, kind: "train_live_ttl",
                        message: VerificationWake.trainConfirmationExpiredMessage(trainID: train.id, batchID: batch))
        }
        for requester in missing {
            wake("train:\(train.id):\(participantKey(requester)):live_confirm", requester: requester, entryID: train.id, kind: "train_live_confirm",
                 message: VerificationWake.trainConfirmationMessage(trainID: train.id, batchID: batch))
        }
    }

    private static func invalidatePendingWakes(in state: inout VerificationHostProjectState, activeWaitlistIDs: Set<String>) {
        guard !activeWaitlistIDs.isEmpty else { return }
        let beforeDelivered = state.deliveredWakes.count
        state.deliveredWakes = state.deliveredWakes.filter { !activeWaitlistIDs.contains(entryID(fromWakeKey: $0.key)) }
        let beforeGrace = state.graceRewakes.count
        state.graceRewakes = state.graceRewakes.filter { !activeWaitlistIDs.contains(entryID(fromWakeKey: $0.key)) }
        if state.deliveredWakes.count != beforeDelivered || state.graceRewakes.count != beforeGrace {
            state.lastWakeByChat.removeAll()
        }
    }

    static func evaluate(
        projectID: String,
        status: VerificationStatus,
        hostState: VerificationHostProjectState,
        now: TimeInterval,
        restartRequested: Bool,
        executorLocked: Bool,
        buildingFreeSince: TimeInterval?,
        appPid: Int32? = nil,
        processStartedAt: TimeInterval? = nil,
        ownedBatchIDs: Set<String>? = nil,
        mayMarkOrphans: Bool? = nil,
        pidIsAlive: (Int32) -> Bool = VerificationQueuePolicy.pidIsAlive,
        resolveChat: ([String: String]) -> (chatID: String, isBusy: Bool, isAvailable: Bool)?,
        hasQueuedLocalID: (String) -> Bool
    ) -> VerificationWakeDecision {
        var state = hostState
        var decision = VerificationWakeDecision(updatedState: state)
        let generation = status.slot_generation ?? 1
        let waitlist = (status.waitlist ?? []).filter { VerificationStatus.isValidUUID($0.id) }
        let activeWaitlistIDs = Set(waitlist.map(\.id))

        // Prune stale directives and old wake tokens for entries no longer in waitlist.
        let beforeRemoved = state.removedWaitlistIds
        state.removedWaitlistIds.removeAll { !activeWaitlistIDs.contains($0) }
        if state.removedWaitlistIds != beforeRemoved { decision.directivesChanged = true }
        let beforeDemoted = state.demotedWaitlistIds
        state.demotedWaitlistIds.removeAll { !activeWaitlistIDs.contains($0.id) }
        if state.demotedWaitlistIds != beforeDemoted { decision.directivesChanged = true }
        let activeSlotID = status.release_slot?.slot_id
        let beforeForced = state.forceReleasedSlots
        state.forceReleasedSlots.removeAll { $0.slot_id != activeSlotID && (now - $0.at) > wakeRetentionSeconds }
        if state.forceReleasedSlots != beforeForced { decision.directivesChanged = true }
        // The queue shows its result by moving the batch out of `awaiting_live`.
        let awaitingLive = Set(status.tasks.filter { $0.status == "awaiting_live" }.compactMap(\.batch_id))
        let beforeRolledBack = state.rolledBackBatches
        state.rolledBackBatches.removeAll { !awaitingLive.contains($0.batch_id) || (now - $0.at) > rolledBackRetentionSeconds }
        if state.rolledBackBatches != beforeRolledBack { decision.directivesChanged = true }
        // A wake of a train counts as long as the queue still shows the train, or the task with this outcome.
        let trains = trains(in: status), trainIDs = Set(trains.map(\.id)), outcomes = Set(status.tasks.map { "\($0.id):\($0.status)" })
        func isOfListedTrain(_ key: String) -> Bool {
            let parts = key.split(separator: ":", maxSplits: 2)
            return parts.count == 3 && parts[0] == "train" && trainIDs.contains(String(parts[1]))
        }
        pruneOrphans(in: &state, status: status, trains: trains, ownedBatchIDs: ownedBatchIDs, pidIsAlive: pidIsAlive)
        state.lastTrainContinuationAt = state.lastTrainContinuationAt.filter { trainIDs.contains($0.key) }
        state.deliveredWakes = state.deliveredWakes.filter { key, wokenAt in
            isOfListedTrain(key) || trainOutcome(ofWakeKey: key).map(outcomes.contains) == true || activeWaitlistIDs.contains(entryID(fromWakeKey: key)) || (now - wokenAt) <= wakeRetentionSeconds
        }
        state.graceRewakes = state.graceRewakes.filter { key, wokenAt in
            activeWaitlistIDs.contains(entryID(fromWakeKey: key)) || (now - wokenAt) <= wakeRetentionSeconds
        }
        state.lastWakeByChat = state.lastWakeByChat.filter { (_, ts) in (now - ts) <= perChatRateLimitSeconds * 2 }

        // A new app PID means the app restarted; any pre-restart wake for a still-waiting entry must re-fire.
        if let appPid {
            if let previousPid = state.lastAppPid {
                if previousPid != appPid {
                    invalidatePendingWakes(in: &state, activeWaitlistIDs: activeWaitlistIDs)
                    state.lastRestartAt = now
                }
            } else if let startedAt = processStartedAt ?? (restartRequested ? nil : now) {
                // A fresh or reset file. The first look at a launch comes while wakes are still held back, and the start is known even then.
                state.lastRestartAt = startedAt
            }
            state.lastAppPid = appPid
        }

        if state.lastRestartAt != hostState.lastRestartAt { decision.directivesChanged = true }

        // End a wait for a restart that did not come. The staged build goes too, once per batch: it would refuse the next installation.
        if let slot = status.release_slot, VerificationStatus.isValidUUID(slot.slot_id), !executorLocked, slot.waitsForRestart,
           slot.isExpired(at: Date(timeIntervalSince1970: now)), (state.lastRestartAt ?? 0) <= slot.stage_updated_at, !isReleased(slot, state) {
            state.forceReleasedSlots.append(.init(slot_id: slot.slot_id, reason: staleRestartWait, at: now))
            decision.directivesChanged = true
            if let batch = slot.batch_id { state.staleRestartBatches.append(batch) }
            decision.staleRestarts.append(.init(batchID: slot.batch_id, endedAt: nil))
        }
        let batches = status.batches ?? []
        state.staleRestartBatches.removeAll { id in !batches.contains { $0.id == id } }
        for batch in batches where batch.status == staleRestartWait && !state.staleRestartBatches.contains(batch.id) {
            state.staleRestartBatches.append(batch.id)
            // Another installation already waits for the restart, so the staged build and the request are not of this batch.
            if status.release_slot?.stage == "awaiting_restart" { continue }
            decision.staleRestarts.append(.init(batchID: batch.id, endedAt: batch.finished_at ?? now))
        }

        // Detect dead `building` slot when executor.lock has been free for >= 10 s.
        if let slot = status.release_slot,
           VerificationStatus.isValidUUID(slot.slot_id),
           slot.stage == "building",
           !executorLocked,
           let freeSince = buildingFreeSince,
           (now - freeSince) >= crashedBuildingGraceSeconds,
           !state.forceReleasedSlots.contains(where: { $0.slot_id == slot.slot_id }) {
            state.forceReleasedSlots.append(.init(slot_id: slot.slot_id, reason: "crashed_executor", at: now))
            decision.directivesChanged = true
        }

        // Never wake any chat while a restart is pending, and clear pre-restart wake tokens for still-waiting
        // entries so position 1 is always woken again once `restart_pending` clears.
        let maySpeak = !restartRequested
        if (mayMarkOrphans ?? maySpeak), let ownedBatchIDs { markOrphans(in: &state, status: status, trains: trains, ownedBatchIDs: ownedBatchIDs, now: now, pidIsAlive: pidIsAlive) }
        if state.cancelledOrphanTrains != hostState.cancelledOrphanTrains || state.cancelledOrphanBatches != hostState.cancelledOrphanBatches { decision.directivesChanged = true }
        guard maySpeak else {
            invalidatePendingWakes(in: &state, activeWaitlistIDs: activeWaitlistIDs)
            decision.updatedState = state
            return decision
        }

        let orphans = Set(state.cancelledOrphanTrains.map(\.train_id))
        evaluateTrains(trains.filter { !orphans.contains($0.id) }, projectID: projectID, status: status, state: &state, decision: &decision, now: now, executorLocked: executorLocked,
                       pidIsAlive: pidIsAlive, resolveChat: resolveChat, hasQueuedLocalID: hasQueuedLocalID)

        // 1. Wake non_live waiters whenever restart is not pending and executor is free.
        if !executorLocked {
            for entry in waitlist where entry.kind == "non_live" && entry.status == "waiting" {
                guard !state.removedWaitlistIds.contains(entry.id) else { continue }
                guard let resolved = resolveChat(entry.requester), resolved.isAvailable else {
                    if !state.removedWaitlistIds.contains(entry.id) {
                        state.removedWaitlistIds.append(entry.id)
                        decision.directivesChanged = true
                        decision.orphanedWaitlistCleanups.append(.init(entryID: entry.id, title: entry.title, kind: entry.kind))
                    }
                    continue
                }
                if holdsSlot(resolved.chatID, status: status, state: state, chatIDOf: { resolveChat($0)?.chatID }) { continue }
                let wakeKey = "\(projectID):nonlive:\(entry.id)"
                let localID = "verification-wake:\(projectID):nonlive:\(entry.id)"
                let rateKey = "\(projectID):\(resolved.chatID)"
                if state.deliveredWakes[wakeKey] == nil && !hasQueuedLocalID(localID) {
                    if let last = state.lastWakeByChat[rateKey], (now - last) < perChatRateLimitSeconds { continue }
                    state.deliveredWakes[wakeKey] = now
                    state.lastWakeByChat[rateKey] = now
                    decision.wakes.append(.init(
                        chatID: resolved.chatID, entryID: entry.id, kind: "non_live",
                        localID: localID, message: VerificationWake.nonLiveMessage
                    ))
                }
            }
        }

        // Prune live waitlist entries whose chat was archived or deleted even while the release slot is busy,
        // so orphaned entries are cleaned up immediately and surfaced in logs rather than dropped silently later.
        for entry in waitlist where entry.kind == "live" && entry.status == "waiting" {
            guard !state.removedWaitlistIds.contains(entry.id) else { continue }
            if let resolved = resolveChat(entry.requester), resolved.isAvailable { continue }
            state.removedWaitlistIds.append(entry.id)
            if state.reservedWaitlist?.entry_id == entry.id { state.reservedWaitlist = nil }
            decision.directivesChanged = true
            decision.orphanedWaitlistCleanups.append(.init(entryID: entry.id, title: entry.title, kind: entry.kind))
        }

        // 2. Check whether the live release slot is open (free, reserved, expired, or force-released).
        let slotForceReleased = status.release_slot.map { isReleased($0, state) } ?? false
        let slotBusyHolder: Bool = {
            guard let slot = status.release_slot,
                  slot.stage == "preparing" || slot.stage == "fixing",
                  let req = slot.holder_requester,
                  let resolved = resolveChat(req) else { return false }
            let hardCapExceeded = (now - slot.stage_updated_at) >= 30 * 60
            return resolved.isBusy && !hardCapExceeded
        }()
        let slotCanWakeLive: Bool = {
            guard let slot = status.release_slot else { return true }
            return isOpen(slot, state, now: now) && (slotForceReleased || !slotBusyHolder)
        }()

        guard slotCanWakeLive else {
            decision.updatedState = state
            return decision
        }

        let liveWaiters = waitlist.filter {
            $0.kind == "live" && $0.status == "waiting" && !state.removedWaitlistIds.contains($0.id)
        }
        guard !liveWaiters.isEmpty else {
            if state.reservedWaitlist != nil {
                state.reservedWaitlist = nil
                decision.directivesChanged = true
            }
            decision.updatedState = state
            return decision
        }

        // Effective generation increments when we force-released a slot that Python hasn't reconciled yet.
        let effectiveGen = slotForceReleased ? (generation + 1) : generation
        for entry in liveWaiters {
            if state.demotedWaitlistIds.contains(where: { $0.id == entry.id && $0.generation == effectiveGen }) {
                continue
            }
            guard let resolved = resolveChat(entry.requester), resolved.isAvailable else {
                if !state.removedWaitlistIds.contains(entry.id) {
                    state.removedWaitlistIds.append(entry.id)
                    decision.directivesChanged = true
                }
                continue
            }
            if holdsSlot(resolved.chatID, status: status, state: state, chatIDOf: { resolveChat($0)?.chatID }) { continue }
            let wakeKey = "\(projectID):\(effectiveGen):\(entry.id)"
            let localID = "verification-wake:\(projectID):\(effectiveGen):\(entry.id)"
            if let wokenAt = state.deliveredWakes[wakeKey] {
                let timeout = resolved.isBusy ? busyClaimTimeoutSeconds : idleClaimTimeoutSeconds
                if (now - wokenAt) < timeout {
                    // If the reserved holder stays idle past the short grace window without claiming, re-wake it once.
                    let retryLocalID = "\(localID):retry"
                    let rateKey = "\(projectID):\(resolved.chatID)"
                    let rateAllowed = state.lastWakeByChat[rateKey].map { (now - $0) >= perChatRateLimitSeconds } ?? true
                    if !resolved.isBusy,
                       state.graceRewakes[wakeKey] == nil,
                       (now - wokenAt) >= idleRewakeGraceSeconds,
                       !hasQueuedLocalID(localID),
                       !hasQueuedLocalID(retryLocalID),
                       rateAllowed {
                        state.graceRewakes[wakeKey] = now
                        state.lastWakeByChat[rateKey] = now
                        state.reservedWaitlist = .init(entry_id: entry.id, generation: effectiveGen, expires_at: now + idleClaimTimeoutSeconds)
                        decision.directivesChanged = true
                        decision.wakes.append(.init(
                            chatID: resolved.chatID, entryID: entry.id, kind: "live",
                            localID: retryLocalID, message: VerificationWake.liveMessage
                        ))
                    }
                    // Still within claim window; wait for this head chat and do not wake anyone behind it.
                    break
                }
                // Head chat did not claim the slot in time -> demote, report an incident, and advance to next candidate.
                state.demotedWaitlistIds.append(.init(id: entry.id, generation: effectiveGen, at: now))
                decision.directivesChanged = true
                decision.incidents.append(.init(
                    chatID: resolved.chatID,
                    entryID: entry.id,
                    title: entry.title,
                    generation: effectiveGen,
                    waitedSeconds: Int(now - wokenAt)
                ))
                continue
            }
            if hasQueuedLocalID(localID) {
                break
            }
            let rateKey = "\(projectID):\(resolved.chatID)"
            if let last = state.lastWakeByChat[rateKey], (now - last) < perChatRateLimitSeconds {
                break
            }
            let claimLimit = resolved.isBusy ? busyClaimTimeoutSeconds : idleClaimTimeoutSeconds
            state.reservedWaitlist = .init(entry_id: entry.id, generation: effectiveGen, expires_at: now + claimLimit)
            state.deliveredWakes[wakeKey] = now
            state.lastWakeByChat[rateKey] = now
            decision.directivesChanged = true
            decision.wakes.append(.init(
                chatID: resolved.chatID, entryID: entry.id, kind: "live",
                localID: localID, message: VerificationWake.liveMessage
            ))
            break
        }

        decision.updatedState = state
        return decision
    }
}

@MainActor final class VerificationQueueObserver: ObservableObject {
    struct ScanDiagnostics: Equatable, Sendable {
        var statusReadCount: Int = 0
        var filteredSelfWriteEvents: Int = 0
        var skippedStaleHostStateWrites: Int = 0
        var skippedStaleDirectiveWrites: Int = 0
    }

    private struct ScannedProject: Sendable {
        let path: String
        let dirExists: Bool
        let status: VerificationStatus?
        let issue: String?
        let executorLocked: Bool
    }

    /// Confined exclusively to `ioQueue`.
    private final class IOState: @unchecked Sendable {
        var watchers: [String: (inode: UInt64, source: DispatchSourceFileSystemObject)] = [:]
        var statusFingerprints: [String: VerificationQueueIO.FileFingerprint] = [:]
        var cachedStatus: [String: (status: VerificationStatus?, issue: String?)] = [:]
        var lastExecutorLocked: [String: Bool] = [:]
        var lastSelfWrite: [String: VerificationQueueIO.DirectivesWriteSignature] = [:]
        var lastHostStateRevision: UInt64 = 0
        var lastDirectivesRevision: [String: UInt64] = [:]
        var diagnostics = ScanDiagnostics()

        func syncWatcher(
            for projectPath: String,
            ioQueue: DispatchQueue,
            onExternalChange: @escaping @Sendable (String) -> Void
        ) {
            guard let dir = VerificationQueueIO.verificationDirectory(projectPath: projectPath),
                  let inode = VerificationQueueIO.directoryInode(dir) else {
                watchers.removeValue(forKey: projectPath)?.source.cancel()
                return
            }
            if let existing = watchers[projectPath], existing.inode == inode { return }
            watchers.removeValue(forKey: projectPath)?.source.cancel()
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else { return }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: ioQueue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if self.shouldFilterDirectoryEvent(projectPath: projectPath, expectedDirInode: inode) {
                    self.diagnostics.filteredSelfWriteEvents += 1
                    return
                }
                onExternalChange(projectPath)
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            watchers[projectPath] = (inode, source)
        }

        func shouldFilterDirectoryEvent(projectPath: String, expectedDirInode: UInt64) -> Bool {
            guard let dir = VerificationQueueIO.verificationDirectory(projectPath: projectPath),
                  let currentInode = VerificationQueueIO.directoryInode(dir),
                  currentInode == expectedDirInode else { return false }
            let statusFile = dir.appendingPathComponent("status.json")
            let currentStatusFP = VerificationQueueIO.fileFingerprint(at: statusFile)
            if currentStatusFP != statusFingerprints[projectPath] { return false }
            let currentLocked = VerificationQueueIO.probeExecutorLocked(projectPath: projectPath)
            if let prevLocked = lastExecutorLocked[projectPath], currentLocked != prevLocked { return false }
            guard let signature = lastSelfWrite[projectPath] else { return false }
            return VerificationQueueIO.matchesSelfWrite(projectPath: projectPath, signature: signature)
        }

        func scanProjects(
            paths: [String],
            ioQueue: DispatchQueue,
            onExternalChange: @escaping @Sendable (String) -> Void
        ) -> [ScannedProject] {
            let validPaths = Set(paths)
            for path in Array(watchers.keys) where !validPaths.contains(path) {
                watchers.removeValue(forKey: path)?.source.cancel()
            }
            for path in Array(statusFingerprints.keys) where !validPaths.contains(path) {
                statusFingerprints.removeValue(forKey: path)
                cachedStatus.removeValue(forKey: path)
                lastExecutorLocked.removeValue(forKey: path)
                lastSelfWrite.removeValue(forKey: path)
                lastDirectivesRevision.removeValue(forKey: path)
            }

            var results: [ScannedProject] = []
            results.reserveCapacity(paths.count)
            for path in paths {
                syncWatcher(for: path, ioQueue: ioQueue, onExternalChange: onExternalChange)
                guard let dir = VerificationQueueIO.verificationDirectory(projectPath: path) else {
                    statusFingerprints.removeValue(forKey: path)
                    cachedStatus.removeValue(forKey: path)
                    lastExecutorLocked.removeValue(forKey: path)
                    results.append(ScannedProject(
                        path: path,
                        dirExists: false,
                        status: nil,
                        issue: L10n.text("Очередь ещё не создана. Она появится после первой заявки агента.",
                                         "The queue has not been created yet. It appears after the first agent submission."),
                        executorLocked: false
                    ))
                    continue
                }
                let statusFile = dir.appendingPathComponent("status.json")
                let fingerprint = VerificationQueueIO.fileFingerprint(at: statusFile)
                let (status, issue): (VerificationStatus?, String?)
                if let fingerprint, fingerprint == statusFingerprints[path], let cached = cachedStatus[path] {
                    (status, issue) = cached
                } else {
                    let loaded = VerificationQueueIO.readStatus(projectPath: path)
                    diagnostics.statusReadCount += 1
                    if let fingerprint {
                        statusFingerprints[path] = fingerprint
                        cachedStatus[path] = loaded
                    } else {
                        statusFingerprints.removeValue(forKey: path)
                        cachedStatus.removeValue(forKey: path)
                    }
                    (status, issue) = loaded
                }
                let executorLocked = VerificationQueueIO.probeExecutorLocked(projectPath: path)
                lastExecutorLocked[path] = executorLocked
                results.append(ScannedProject(
                    path: path,
                    dirExists: true,
                    status: status,
                    issue: issue,
                    executorLocked: executorLocked
                ))
            }
            return results
        }
    }

    @Published private(set) var snapshots: [String: ProjectVerificationSnapshot] = [:] {
        didSet { model?.batchReleases.projectActivityChanged() }
    }
    let runningBuild: RunningBuildMonitor
    private weak var model: WorkspaceModel?
    private let hostStateURL: URL
    private let ioQueue = DispatchQueue(label: AppIdentity.bundleID + ".verification-queue-io", qos: .utility)
    private let ioState = IOState()
    private var hostState = VerificationHostState()
    private var hostStateLoaded = false
    private var hostStateLoadTask: Task<VerificationHostState, Never>?
    private var hostStateRevision: UInt64 = 0
    private var directivesRevision: [String: UInt64] = [:]
    private var buildingFreeSince: [String: TimeInterval] = [:]
    private var lastHeartbeatAt: [String: TimeInterval] = [:]
    private var loopTask: Task<Void, Never>?
    private var reconciling = false
    private var pendingReconcile = false
    private var pendingForceWritePaths: Set<String> = []
    private var nextPassWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingDirectiveWriteCount = 0
    var onCancelPendingRestart: (() -> Void)?
    /// Continues a train whose leader is gone.
    ///
    /// A chat runs the command inside its own boundary. The app does not run it itself: the scripts of the project and `status.json`
    /// are writable for every agent, and the stage with the signing identity may not run tests of a candidate (PERMISSIONS.md, V2).
    lazy var continueTrain: @MainActor (Project, VerificationWakeDecision.TrainContinuation) async -> Void = { [weak self] project, continuation in
        await self?.wakeTrainMember(project, continuation)
    }
    private var inFlightTrainContinuations: Set<String> = []

    init(hostStateURL: URL = VerificationHostState.file, runningBuild: RunningBuildMonitor = RunningBuildMonitor()) {
        self.hostStateURL = hostStateURL
        self.runningBuild = runningBuild
    }

    var hasPendingDirectivesWrite: Bool { pendingDirectiveWriteCount > 0 }

    func start(model: WorkspaceModel) {
        self.model = model
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.reconcileAllAsync()
                let active = self.hasAnyActiveQueue || (self.model?.restartRequested ?? false)
                let delay: Duration = active ? .seconds(2) : .seconds(10)
                try? await Task.sleep(for: delay)
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        let ioState = self.ioState
        ioQueue.async {
            for (_, entry) in ioState.watchers { entry.source.cancel() }
            ioState.watchers.removeAll()
        }
    }

    var hasAnyActiveQueue: Bool {
        snapshots.values.contains { snap in
            snap.executorActive || snap.status?.release_slot != nil || snap.status?.active_train != nil || !(snap.status?.waitlist ?? []).isEmpty
        }
    }

    /// Names of projects currently holding `.build/verification/executor.lock` (blocks app restart).
    /// Reads the cached off-main scan snapshot so `@MainActor` restart checks never block on disk I/O.
    func activeExecutorProjects(in projects: [Project]) -> [String] {
        projects.compactMap { project in
            snapshots[project.path]?.executorActive == true ? project.name : nil
        }
    }

    func refresh(projectPath: String) {
        reconcileAll(forceWritePaths: [projectPath])
    }

    func reconcileAll(forceWritePaths: Set<String> = []) {
        guard model != nil else { return }
        let tracksDirectiveWrite = !forceWritePaths.isEmpty
        if tracksDirectiveWrite { pendingDirectiveWriteCount += 1 }
        Task { [weak self] in
            guard let self else { return }
            defer {
                if tracksDirectiveWrite {
                    self.pendingDirectiveWriteCount = max(0, self.pendingDirectiveWriteCount - 1)
                }
            }
            await self.reconcileAllAsync(forceWritePaths: forceWritePaths)
        }
    }

    func reconcileAllAsync(forceWritePaths: Set<String> = []) async {
        guard model != nil else { return }
        if reconciling {
            pendingReconcile = true
            pendingForceWritePaths.formUnion(forceWritePaths)
            await withCheckedContinuation { nextPassWaiters.append($0) }
            return
        }
        reconciling = true
        var currentForcePaths = forceWritePaths
        var currentWaiters: [CheckedContinuation<Void, Never>] = []

        while true {
            await performReconcilePass(forceWritePaths: currentForcePaths)
            for waiter in currentWaiters { waiter.resume() }
            currentWaiters.removeAll(keepingCapacity: true)
            if pendingReconcile {
                pendingReconcile = false
                currentForcePaths = pendingForceWritePaths
                pendingForceWritePaths.removeAll(keepingCapacity: true)
                currentWaiters = nextPassWaiters
                nextPassWaiters.removeAll(keepingCapacity: true)
            } else {
                break
            }
        }
        reconciling = false
    }

    private func performReconcilePass(forceWritePaths: Set<String>) async {
        await ensureHostStateLoaded()
        guard let model else { return }
        let projectPaths = model.state.projects.map(\.path)
        let onExternalChange: @Sendable (String) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileAll()
            }
        }
        let scannedProjects = await onIOQueue { [ioState, ioQueue] in
            ioState.scanProjects(paths: projectPaths, ioQueue: ioQueue, onExternalChange: onExternalChange)
        }
        guard let model = self.model else { return }
        let now = Date().timeIntervalSince1970
        let canWake = !model.isBootstrapping && !model.isLaunchConnecting && !model.restartRequested
        let busyRequesters = activeBusyRequesters(in: model)

        let validPaths = Set(model.state.projects.map(\.path))
        for path in Array(snapshots.keys) where !validPaths.contains(path) {
            snapshots.removeValue(forKey: path)
        }
        var load: (slots: Int, external: Int, pressure: HostMemoryPressure)?
        let scannedByPath = Dictionary(uniqueKeysWithValues: scannedProjects.map { ($0.path, $0) })

        for project in model.state.projects {
            let path = project.path
            guard let scanned = scannedByPath[path] else { continue }
            guard scanned.dirExists else {
                let missing = ProjectVerificationSnapshot(status: nil, executorActive: false, issue: scanned.issue)
                if snapshots[path] != missing { snapshots[path] = missing }
                continue
            }

            let status = scanned.status
            let issue = scanned.issue
            let executorLocked = scanned.executorLocked
            if status?.release_slot?.stage == "building" && !executorLocked {
                if buildingFreeSince[path] == nil { buildingFreeSince[path] = now }
            } else {
                buildingFreeSince.removeValue(forKey: path)
            }

            let projectKey = project.id.uuidString
            var projectState = hostState.projects[projectKey] ?? VerificationHostProjectState()
            var stateDirty = false
            var directivesChanged = forceWritePaths.contains(path) || (now - (lastHeartbeatAt[path] ?? 0)) >= 30
            var wakesToDeliver: [VerificationWakeDecision.Action] = []
            var incidentsToReport: [VerificationWakeDecision.Incident] = []
            var orphanedCleanups: [VerificationWakeDecision.OrphanedWaitlistCleanup] = []
            var trainContinuations: [VerificationWakeDecision.TrainContinuation] = []
            var staleRestarts: [VerificationWakeDecision.StaleRestart] = []

            if let status {
                let decision = VerificationQueuePolicy.evaluate(
                    projectID: projectKey,
                    status: status,
                    hostState: projectState,
                    now: now,
                    restartRequested: !canWake,
                    executorLocked: executorLocked,
                    buildingFreeSince: buildingFreeSince[path],
                    appPid: ProcessInfo.processInfo.processIdentifier,
                    processStartedAt: model.launchedAt.timeIntervalSince1970,
                    ownedBatchIDs: model.batchReleases.ownedBatchIDs(of: project.id),
                    mayMarkOrphans: !model.restartRequested,
                    resolveChat: { requester in
                        guard let chatID = RestartContinuation.chatID(requestedBy: requester, in: model.state.chats),
                              let chat = model.chat(chatID),
                              chat.projectID == project.id, !chat.isArchived else { return nil }
                        return (chatID, model.isChatBusy(chatID), model.chatIsAvailable(chatID))
                    },
                    hasQueuedLocalID: { localID in
                        model.queuedMessages.contains(where: { $0.id == localID })
                    }
                )
                if decision.updatedState != projectState {
                    projectState = decision.updatedState
                    hostState.projects[projectKey] = projectState
                    stateDirty = true
                }
                if decision.directivesChanged { directivesChanged = true }
                wakesToDeliver = decision.wakes
                incidentsToReport = decision.incidents
                orphanedCleanups = decision.orphanedWaitlistCleanups
                trainContinuations = decision.trainContinuations
                staleRestarts = decision.staleRestarts
            }

            if stateDirty {
                // Persist-before-send: durably commit wake tokens on ioQueue with await before waking chats.
                hostStateRevision &+= 1
                await persistHostState(hostState, revision: hostStateRevision)
            }

            if directivesChanged || !wakesToDeliver.isEmpty {
                if load == nil {
                    load = await onIOQueue { [provider = model.hostResourceProvider] in
                        let probe = provider.probeHeavySlots()
                        return (probe.occupiedSlots, ProcessTable.externalHeavyJobCount(excludingTokens: probe.activeTokens, holderPIDs: probe.holderPIDs), provider.memoryPressure())
                    }
                }
                let directives = VerificationHostDirectives(
                    appPid: ProcessInfo.processInfo.processIdentifier,
                    supportsQueueWake: true,
                    observerAliveAt: now,
                    restartPending: model.restartRequested,
                    busyChatRequesters: busyRequesters,
                    forceReleasedSlots: projectState.forceReleasedSlots,
                    removedWaitlistIds: projectState.removedWaitlistIds,
                    demotedWaitlistIds: projectState.demotedWaitlistIds,
                    reservedWaitlist: projectState.reservedWaitlist,
                    heavyJobCount: load.map { $0.slots + $0.external },
                    weightedHeavySlotsUsed: load?.slots,
                    externalHeavyJobCount: load?.external,
                    memoryPressure: load?.pressure.rawValue,
                    rolledBackBatches: projectState.rolledBackBatches,
                    cancelledOrphanTrains: projectState.cancelledOrphanTrains,
                    cancelledOrphanBatches: projectState.cancelledOrphanBatches,
                    lastRestartAt: projectState.lastRestartAt
                )
                let rev = nextDirectivesRevision(for: path)
                await writeHostDirectives(projectPath: path, directives: directives, revision: rev)
                lastHeartbeatAt[path] = now
            }

            for stale in staleRestarts {
                AppLog.lifecycle.notice("Verification batch \(stale.batchID ?? "-", privacy: .public) waited too long for a restart; its staged build is removed")
                if model.restartRequested { onCancelPendingRestart?() }
                await onIOQueue { VerificationQueueIO.removePendingBundle(projectPath: path, stagedBefore: stale.endedAt) }
            }
            for cleanup in orphanedCleanups {
                AppLog.lifecycle.notice("Removed orphaned verification waitlist entry \(cleanup.entryID, privacy: .public) (\(cleanup.kind, privacy: .public), title: \(cleanup.title, privacy: .public)) for unavailable/archived chat")
            }
            if !wakesToDeliver.isEmpty {
                // The queue moved on while the state above was stored; an unreadable status sends nothing.
                let fresh = await onIOQueue { VerificationQueueIO.readStatus(projectPath: path).status }
                let needed = wakesToDeliver.filter { wake in
                    !model.restartRequested && fresh.map { isStillNeeded(wake, status: $0, hostState: projectState, in: model) } == true
                }
                for wake in needed { deliverWake(wake, in: model) }
                if needed.count < wakesToDeliver.count {
                    for wake in wakesToDeliver where !needed.contains(wake) { VerificationQueuePolicy.forget(wake, projectID: projectKey, in: &projectState) }
                    hostState.projects[projectKey] = projectState
                    hostStateRevision &+= 1
                    await persistHostState(hostState, revision: hostStateRevision)
                    // The next pass writes the directives without the reservation.
                    lastHeartbeatAt[path] = nil
                }
            }
            for incident in incidentsToReport {
                model.autonomyIntake.verificationWakeUnclaimed(
                    projectID: project.id,
                    chatID: incident.chatID,
                    entryID: incident.entryID,
                    title: incident.title,
                    waitedSeconds: incident.waitedSeconds
                )
            }

            let nextSnapshot = ProjectVerificationSnapshot(
                status: status,
                executorActive: executorLocked,
                forceReleasedSlotIDs: Set(projectState.forceReleasedSlots.map { $0.slot_id }),
                removedWaitlistIDs: Set(projectState.removedWaitlistIds),
                deliveredWakeTokens: Set(projectState.deliveredWakes.keys),
                cancelledOrphanTrainIDs: Set(projectState.cancelledOrphanTrains.map(\.train_id)),
                issue: issue
            )
            if snapshots[path] != nextSnapshot {
                model.autonomyIntake.verificationChanged(projectID: project.id, from: snapshots[path]?.status, to: status)
                snapshots[path] = nextSnapshot
            }
            // After the snapshot, which names the chats of the train.
            for continuation in trainContinuations { startContinuation(continuation, project) }
        }
        await checkRunningBuild(in: model)
    }

    private func isStillNeeded(_ wake: VerificationWakeDecision.Action, status: VerificationStatus, hostState: VerificationHostProjectState,
                               in model: WorkspaceModel) -> Bool {
        VerificationQueuePolicy.isStillNeeded(wake, status: status, hostState: hostState, now: Date().timeIntervalSince1970,
                                              chatIDOf: { RestartContinuation.chatID(requestedBy: $0, in: model.state.chats) })
    }

    func startContinuation(_ continuation: VerificationWakeDecision.TrainContinuation, _ project: Project) {
        guard inFlightTrainContinuations.insert(continuation.trainID).inserted else { return }
        AppLog.lifecycle.notice("Verification train \(continuation.trainID, privacy: .public) needs a leader: \(continuation.reason, privacy: .public)")
        Task { [weak self] in
            await self?.continueTrain(project, continuation)
            self?.inFlightTrainContinuations.remove(continuation.trainID)
        }
    }
    /// The leader's chat, or else the first available participant.
    private func wakeTrainMember(_ project: Project, _ continuation: VerificationWakeDecision.TrainContinuation) async {
        let path = project.path, fresh = await onIOQueue { VerificationQueueIO.readStatus(projectPath: path).status }
        guard let model, !model.restartRequested, let status = fresh,
              let train = (status.train_runs ?? []).first(where: { $0.id == continuation.trainID }) ?? status.active_train, train.id == continuation.trainID else { return }
        let requesters = [train.leader_requester].compactMap(\.self) + status.tasks.filter { train.task_ids.contains($0.id) }.compactMap(\.requester)
        let chatID = requesters.lazy.compactMap { RestartContinuation.chatID(requestedBy: $0, in: model.state.chats) }.first { id in
            model.chat(id).map { $0.projectID == project.id && !$0.isArchived } == true && model.chatIsAvailable(id)
        }
        guard let chatID else { return AppLog.lifecycle.error("Verification train \(train.id, privacy: .public) has no available chat to continue it") }
        let wake = VerificationWakeDecision.Action(
            chatID: chatID, entryID: train.id, kind: "train_continuation",
            localID: "verification-wake:\(project.id.uuidString):train:\(train.id):continue:\(Int(Date().timeIntervalSince1970))",
            message: VerificationWake.trainContinuationMessage(continuation))
        guard isStillNeeded(wake, status: status, hostState: hostState.projects[project.id.uuidString] ?? .init(), in: model) else { return }
        deliverWake(wake, in: model)
    }

    /// A finished turn may have moved `main` past the running build.
    func turnEnded(in chatID: String, stopped: Bool) {
        guard let model, runningBuild.hostProject(in: model) != nil, runningBuild.isHostAppChat(chatID, in: model) else { return }
        runningBuild.turnEnded(in: chatID, stopped: stopped)
        reconcileAll()
    }

    private func checkRunningBuild(in model: WorkspaceModel) async {
        guard let project = runningBuild.hostProject(in: model) else { return }
        let key = project.id.uuidString
        let stored = hostState.projects[key]?.runningBuild
        var memory = stored ?? RunningBuildMemory()
        let wakes = await runningBuild.check(project, status: snapshots[project.path]?.status, memory: &memory, in: model)
        if memory != stored {
            // Persist-before-send, as for the queue wakes above.
            hostState.projects[key, default: VerificationHostProjectState()].runningBuild = memory
            hostStateRevision &+= 1
            await persistHostState(hostState, revision: hostStateRevision)
        }
        for wake in wakes { deliverWake(wake, in: model) }
    }

    /// Tells the queue that nobody can confirm this batch any more. Stored before it is sent, and repeated until the queue ends the batch.
    func recordRolledBackBatch(projectPath: String, batchID: String, reason: String) async {
        await ensureHostStateLoaded()
        guard let project = model?.state.projects.first(where: { $0.path == projectPath }) else { return }
        let key = project.id.uuidString
        if hostState.projects[key]?.rolledBackBatches.contains(where: { $0.batch_id == batchID }) != true {
            hostState.projects[key, default: VerificationHostProjectState()].rolledBackBatches
                .append(.init(batch_id: batchID, reason: reason, at: Date().timeIntervalSince1970))
            hostStateRevision &+= 1
            await persistHostState(hostState, revision: hostStateRevision)
        }
        await reconcileAllAsync(forceWritePaths: [projectPath])
    }

    /// False also while the app does not know its own batches yet.
    func canCancelOrphanTrain(_ trainID: String, in project: Project) -> Bool {
        guard let model, let status = snapshots[project.path]?.status, let owned = model.batchReleases.ownedBatchIDs(of: project.id) else { return false }
        return VerificationQueuePolicy.isOrphanTrain(trainID, in: status, ownedBatchIDs: owned, now: Date().timeIntervalSince1970)
    }
    /// Asks the queue again to end this train, also when the app asked before. False when the train has an owner.
    func cancelOrphanTrain(_ trainID: String, in project: Project) async -> Bool {
        await ensureHostStateLoaded()
        guard canCancelOrphanTrain(trainID, in: project) else { return false }
        let key = project.id.uuidString
        hostState.projects[key, default: VerificationHostProjectState()].cancelledOrphanTrains.removeAll { $0.train_id == trainID }
        hostState.projects[key, default: VerificationHostProjectState()].cancelledOrphanTrains
            .append(.init(train_id: trainID, reason: VerificationQueuePolicy.userOrphanReason, at: Date().timeIntervalSince1970))
        hostStateRevision &+= 1
        await persistHostState(hostState, revision: hostStateRevision)
        await reconcileAllAsync(forceWritePaths: [project.path])
        return true
    }

    // MARK: - Archive guard & orphaned waitlist cleanup

    static func requester(_ info: [String: String]?, matches chat: Chat) -> Bool {
        guard let info, !info.isEmpty else { return false }
        if let id = info[RestartContinuation.chatKey], !id.isEmpty, id == chat.id { return true }
        guard let session = chat.nativeSession else { return false }
        for profile in AgentIntegrationFactory.profiles where profile.connection == session.connection {
            if let key = profile.restartRequester?.key, info[key] == session.nativeID { return true }
        }
        return false
    }

    static func activeQueueHold(for chat: Chat, in snapshot: ProjectVerificationSnapshot?) -> VerificationQueueChatHold? {
        guard let snapshot, let status = snapshot.status else { return nil }
        if let slot = status.release_slot,
           !snapshot.forceReleasedSlotIDs.contains(slot.slot_id),
           ([slot.holder_requester, slot.train_leader] + (slot.participant_requesters ?? [])).contains(where: { requester($0, matches: chat) }) {
            return .releaseSlot(stage: slot.stage)
        }
        let activeEntries = (status.waitlist ?? []).filter {
            VerificationStatus.isValidUUID($0.id) && !snapshot.removedWaitlistIDs.contains($0.id) && $0.status == "waiting"
        }
        for (index, entry) in activeEntries.enumerated() where requester(entry.requester, matches: chat) {
            return .waitlist(position: index + 1, entryID: entry.id)
        }
        return nil
    }

    func activeQueueHold(chatID: String, in model: WorkspaceModel) -> VerificationQueueChatHold? {
        guard let chat = model.chat(chatID),
              let project = model.project(chat.projectID) else { return nil }
        return Self.activeQueueHold(for: chat, in: snapshots[project.path])
    }

    func cleanupOrphanedWaitlist(for chat: Chat, projectPath: String) {
        Task { [weak self] in await self?.cleanupOrphanedWaitlistAsync(for: chat, projectPath: projectPath) }
    }

    func cleanupOrphanedWaitlistAsync(for chat: Chat, projectPath: String) async {
        await ensureHostStateLoaded()
        guard let model, let project = model.state.projects.first(where: { $0.path == projectPath }),
              let waitlist = snapshots[projectPath]?.status?.waitlist else { return }
        let matching = waitlist.filter {
            VerificationStatus.isValidUUID($0.id) && Self.requester($0.requester, matches: chat)
        }
        guard !matching.isEmpty else { return }
        let projectKey = project.id.uuidString
        var projectState = hostState.projects[projectKey] ?? VerificationHostProjectState()
        var added: [VerificationStatus.WaitlistEntry] = []
        for entry in matching where !projectState.removedWaitlistIds.contains(entry.id) {
            projectState.removedWaitlistIds.append(entry.id)
            if projectState.reservedWaitlist?.entry_id == entry.id {
                projectState.reservedWaitlist = nil
            }
            added.append(entry)
        }
        guard !added.isEmpty else { return }
        hostState.projects[projectKey] = projectState
        hostStateRevision &+= 1
        await persistHostState(hostState, revision: hostStateRevision)
        for entry in added {
            AppLog.lifecycle.notice("Cleaned up verification waitlist entry \(entry.id, privacy: .public) (title: \(entry.title, privacy: .public)) after archiving/deleting chat \(chat.id, privacy: .public)")
        }
        await reconcileAllAsync(forceWritePaths: [projectPath])
    }

    // MARK: - User-initiated UI controls

    func forceReleaseSlot(projectPath: String) {
        Task { [weak self] in await self?.forceReleaseSlotAsync(projectPath: projectPath) }
    }

    func forceReleaseSlotAsync(projectPath: String) async {
        await ensureHostStateLoaded()
        let locked = await onIOQueue { VerificationQueueIO.probeExecutorLocked(projectPath: projectPath) }
        guard !locked else { return }
        guard let model, let project = model.state.projects.first(where: { $0.path == projectPath }) else { return }
        guard let slot = snapshots[projectPath]?.status?.release_slot,
              VerificationStatus.isValidUUID(slot.slot_id) else { return }
        let now = Date().timeIntervalSince1970
        let projectKey = project.id.uuidString
        var projectState = hostState.projects[projectKey] ?? VerificationHostProjectState()
        if !projectState.forceReleasedSlots.contains(where: { $0.slot_id == slot.slot_id }) {
            projectState.forceReleasedSlots.append(.init(slot_id: slot.slot_id, reason: "user_ui", at: now))
        }
        hostState.projects[projectKey] = projectState
        hostStateRevision &+= 1
        await persistHostState(hostState, revision: hostStateRevision)
        if slot.stage == "awaiting_restart" {
            if model.restartRequested { onCancelPendingRestart?() }
            await onIOQueue { VerificationQueueIO.removePendingBundle(projectPath: projectPath) }
        }
        await reconcileAllAsync(forceWritePaths: [projectPath])
    }

    func removeWaitlistEntry(projectPath: String, entryID: String) {
        Task { [weak self] in await self?.removeWaitlistEntryAsync(projectPath: projectPath, entryID: entryID) }
    }

    func removeWaitlistEntryAsync(projectPath: String, entryID: String) async {
        await ensureHostStateLoaded()
        guard let model, let project = model.state.projects.first(where: { $0.path == projectPath }),
              VerificationStatus.isValidUUID(entryID) else { return }
        let projectKey = project.id.uuidString
        var projectState = hostState.projects[projectKey] ?? VerificationHostProjectState()
        if !projectState.removedWaitlistIds.contains(entryID) {
            projectState.removedWaitlistIds.append(entryID)
        }
        if projectState.reservedWaitlist?.entry_id == entryID {
            projectState.reservedWaitlist = nil
        }
        hostState.projects[projectKey] = projectState
        hostStateRevision &+= 1
        await persistHostState(hostState, revision: hostStateRevision)
        await reconcileAllAsync(forceWritePaths: [projectPath])
    }

    func canManualWake(projectPath: String, entry: VerificationStatus.WaitlistEntry) -> Bool {
        guard let model, !model.restartRequested,
              let project = model.state.projects.first(where: { $0.path == projectPath }),
              VerificationStatus.isValidUUID(entry.id),
              let chatID = RestartContinuation.chatID(requestedBy: entry.requester, in: model.state.chats),
              let chat = model.chat(chatID),
              chat.projectID == project.id, !chat.isArchived, model.chatIsAvailable(chatID) else { return false }
        if entry.kind == "non_live" { return !(snapshots[projectPath]?.executorActive ?? false) }
        guard let snap = snapshots[projectPath] else { return false }
        guard let slot = snap.status?.release_slot else { return true }
        if snap.forceReleasedSlotIDs.contains(slot.slot_id) { return true }
        if slot.stage == "reserved" { return true }
        if slot.stage == "building" { return false }
        return slot.isExpired()
    }

    func wakeWaitlistEntryNow(projectPath: String, entry: VerificationStatus.WaitlistEntry) {
        Task { [weak self] in await self?.wakeWaitlistEntryNowAsync(projectPath: projectPath, entry: entry) }
    }

    func wakeWaitlistEntryNowAsync(projectPath: String, entry: VerificationStatus.WaitlistEntry) async {
        await ensureHostStateLoaded()
        guard canManualWake(projectPath: projectPath, entry: entry),
              let model, let project = model.state.projects.first(where: { $0.path == projectPath }) else { return }
        let now = Date().timeIntervalSince1970
        let gen = (snapshots[projectPath]?.status?.slot_generation ?? 1)
        let projectKey = project.id.uuidString
        var projectState = hostState.projects[projectKey] ?? VerificationHostProjectState()
        projectState.deliveredWakes = projectState.deliveredWakes.filter { !$0.key.hasSuffix(":\(entry.id)") }
        projectState.graceRewakes = projectState.graceRewakes.filter { !$0.key.hasSuffix(":\(entry.id)") }
        projectState.demotedWaitlistIds.removeAll { $0.id == entry.id }
        if let chatID = RestartContinuation.chatID(requestedBy: entry.requester, in: model.state.chats) {
            projectState.lastWakeByChat.removeValue(forKey: "\(projectKey):\(chatID)")
        }
        if entry.kind == "live" {
            projectState.reservedWaitlist = VerificationHostDirectives.ReservedWaitlist(
                entry_id: entry.id, generation: gen, expires_at: now + VerificationQueuePolicy.idleClaimTimeoutSeconds
            )
        }
        hostState.projects[projectKey] = projectState
        hostStateRevision &+= 1
        await persistHostState(hostState, revision: hostStateRevision)
        await reconcileAllAsync(forceWritePaths: [projectPath])
    }

    // MARK: - Durability & Testing Helpers

    func diagnosticsSnapshot() async -> ScanDiagnostics {
        await onIOQueue { [ioState] in ioState.diagnostics }
    }

    /// Writes `hostState` with an explicit revision on `ioQueue` (stale revisions are skipped).
    func persistHostState(_ state: VerificationHostState, revision: UInt64) async {
        let url = hostStateURL
        await onIOQueue { [ioState] in
            guard revision > ioState.lastHostStateRevision else {
                ioState.diagnostics.skippedStaleHostStateWrites += 1
                return
            }
            ioState.lastHostStateRevision = revision
            state.save(to: url)
        }
    }

    /// Writes `host-directives.json` with an explicit revision on `ioQueue` (stale revisions are skipped).
    func writeHostDirectives(projectPath: String, directives: VerificationHostDirectives, revision: UInt64) async {
        await onIOQueue { [ioState] in
            let last = ioState.lastDirectivesRevision[projectPath] ?? 0
            guard revision > last else {
                ioState.diagnostics.skippedStaleDirectiveWrites += 1
                return
            }
            ioState.lastDirectivesRevision[projectPath] = revision
            if let signature = VerificationQueueIO.writeHostDirectives(projectPath: projectPath, directives: directives) {
                ioState.lastSelfWrite[projectPath] = signature
            }
        }
    }

    /// Evaluates the self-write filter on `ioQueue` for unit testing concurrent external writes.
    func shouldFilterEventForTesting(projectPath: String) async -> Bool {
        await onIOQueue { [ioState] in
            guard let dir = VerificationQueueIO.verificationDirectory(projectPath: projectPath),
                  let inode = VerificationQueueIO.directoryInode(dir) else { return false }
            return ioState.shouldFilterDirectoryEvent(projectPath: projectPath, expectedDirInode: inode)
        }
    }

    // MARK: - Internals

    private func ensureHostStateLoaded() async {
        guard !hostStateLoaded else { return }
        if let existing = hostStateLoadTask {
            let loaded = await existing.value
            if !hostStateLoaded {
                hostState = loaded
                hostStateLoaded = true
            }
            return
        }
        let url = hostStateURL
        let task = Task<VerificationHostState, Never> { [weak self] in
            guard let self else { return VerificationHostState() }
            return await self.onIOQueue {
                VerificationHostState.load(from: url)
            }
        }
        hostStateLoadTask = task
        let loaded = await task.value
        hostStateLoadTask = nil
        if !hostStateLoaded {
            hostState = loaded
            hostStateLoaded = true
        }
    }

    private func nextDirectivesRevision(for path: String) -> UInt64 {
        let next = (directivesRevision[path] ?? 0) &+ 1
        directivesRevision[path] = next
        return next
    }

    private nonisolated func onIOQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private func deliverWake(_ wake: VerificationWakeDecision.Action, in model: WorkspaceModel) {
        if let chat = model.chat(wake.chatID),
           !model.chatConnected(wake.chatID),
           let connection = chat.nativeSession?.connection {
            Task { [weak model] in await model?.connectForContinuation(connection) }
        }
        let queued = model.queueContinuation(wake.chatID, text: wake.message, localID: wake.localID)
        if queued {
            AppLog.lifecycle.notice("Verification queue wake queued for chat \(wake.chatID, privacy: .public) (\(wake.kind, privacy: .public))")
        }
    }

    private func activeBusyRequesters(in model: WorkspaceModel) -> [[String: String]] {
        var result: [[String: String]] = []
        for chatID in model.busyChatIDs {
            guard let session = model.chat(chatID)?.nativeSession else { continue }
            for profile in AgentIntegrationFactory.profiles where profile.connection == session.connection {
                if let req = profile.restartRequester {
                    result.append([req.key: session.nativeID])
                }
            }
        }
        return result
    }
}
