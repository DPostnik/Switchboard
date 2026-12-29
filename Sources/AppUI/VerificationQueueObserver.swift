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
    var runningBuild: RunningBuildMemory?
    var rolledBackBatches: [VerificationHostDirectives.RolledBackBatch] = []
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
                  runningBuild: try values.decodeIfPresent(RunningBuildMemory.self, forKey: .runningBuild),
                  rolledBackBatches: try values.decodeIfPresent([VerificationHostDirectives.RolledBackBatch].self, forKey: .rolledBackBatches) ?? [])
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

    /// Removes `<project>/build/.pending/Switchboard.app` safely when the user cancels an `awaiting_restart` slot.
    static func removePendingBundle(projectPath: String) {
        Perf.recordMainThreadIO("VerificationQueueIO.removePendingBundle")
        let projectReal = realpathString(projectPath)
        guard !projectReal.isEmpty else { return }
        let pendingDir = URL(fileURLWithPath: projectPath).appendingPathComponent("build/.pending", isDirectory: true)
        var st = stat()
        guard lstat(pendingDir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return }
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
    var updatedState: VerificationHostProjectState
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

    private static func entryID(fromWakeKey key: String) -> String {
        key.split(separator: ":").last.map(String.init) ?? ""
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
        state.deliveredWakes = state.deliveredWakes.filter { key, wokenAt in
            activeWaitlistIDs.contains(entryID(fromWakeKey: key)) || (now - wokenAt) <= wakeRetentionSeconds
        }
        state.graceRewakes = state.graceRewakes.filter { key, wokenAt in
            activeWaitlistIDs.contains(entryID(fromWakeKey: key)) || (now - wokenAt) <= wakeRetentionSeconds
        }
        state.lastWakeByChat = state.lastWakeByChat.filter { (_, ts) in (now - ts) <= perChatRateLimitSeconds * 2 }

        // A new app PID means the app restarted; any pre-restart wake for a still-waiting entry must re-fire.
        if let appPid {
            if let previousPid = state.lastAppPid, previousPid != appPid {
                invalidatePendingWakes(in: &state, activeWaitlistIDs: activeWaitlistIDs)
            }
            state.lastAppPid = appPid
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
        guard !restartRequested else {
            invalidatePendingWakes(in: &state, activeWaitlistIDs: activeWaitlistIDs)
            decision.updatedState = state
            return decision
        }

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
        let slotForceReleased = status.release_slot.map { slot in
            state.forceReleasedSlots.contains(where: { $0.slot_id == slot.slot_id })
                || state.rolledBackBatches.contains(where: { $0.batch_id == slot.batch_id })
        } ?? false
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
            if slotForceReleased { return true }
            if slot.stage == "reserved" { return true }
            if slot.stage == "building" { return false }
            if slotBusyHolder { return false }
            return slot.isExpired(at: Date(timeIntervalSince1970: now))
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

    @Published private(set) var snapshots: [String: ProjectVerificationSnapshot] = [:]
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
            snap.executorActive || snap.status?.release_slot != nil || !(snap.status?.waitlist ?? []).isEmpty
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
                    rolledBackBatches: projectState.rolledBackBatches
                )
                let rev = nextDirectivesRevision(for: path)
                await writeHostDirectives(projectPath: path, directives: directives, revision: rev)
                lastHeartbeatAt[path] = now
            }

            for cleanup in orphanedCleanups {
                AppLog.lifecycle.notice("Removed orphaned verification waitlist entry \(cleanup.entryID, privacy: .public) (\(cleanup.kind, privacy: .public), title: \(cleanup.title, privacy: .public)) for unavailable/archived chat")
            }
            for wake in wakesToDeliver {
                deliverWake(wake, in: model)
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
                issue: issue
            )
            if snapshots[path] != nextSnapshot {
                model.autonomyIntake.verificationChanged(projectID: project.id, from: snapshots[path]?.status, to: status)
                snapshots[path] = nextSnapshot
            }
        }
        await checkRunningBuild(in: model)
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
           requester(slot.holder_requester, matches: chat) {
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
