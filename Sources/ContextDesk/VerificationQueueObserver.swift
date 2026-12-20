import Combine
import Darwin
import Foundation
import ContextCore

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
}

struct VerificationHostProjectState: Codable, Equatable, Sendable {
    var forceReleasedSlots: [VerificationHostDirectives.ForceRelease] = []
    var removedWaitlistIds: [String] = []
    var demotedWaitlistIds: [VerificationHostDirectives.DemotedEntry] = []
    var reservedWaitlist: VerificationHostDirectives.ReservedWaitlist? = nil
    /// Key: "<projectID>:<generation>:<entryID>" -> woken timestamp
    var deliveredWakes: [String: Double] = [:]
    /// Key: "<projectID>:<chatID>" -> last automatic wake timestamp (60s rate limit)
    var lastWakeByChat: [String: Double] = [:]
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
    static func writeHostDirectives(projectPath: String, directives: VerificationHostDirectives) {
        guard let dir = verificationDirectory(projectPath: projectPath) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(directives) else { return }
        let tempName = ".host-directives-\(UUID().uuidString).tmp"
        let tempPath = dir.appendingPathComponent(tempName).path
        let finalPath = dir.appendingPathComponent("host-directives.json").path
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { return }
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
        guard wrote else { _ = unlink(tempPath); return }
        if rename(tempPath, finalPath) != 0 {
            _ = unlink(tempPath)
        }
    }

    /// Removes `<project>/build/.pending/Switchboard.app` safely when the user cancels an `awaiting_restart` slot.
    static func removePendingBundle(projectPath: String) {
        let projectReal = realpathString(projectPath)
        guard !projectReal.isEmpty else { return }
        let pendingDir = URL(fileURLWithPath: projectPath).appendingPathComponent("build/.pending", isDirectory: true)
        var st = stat()
        guard lstat(pendingDir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return }
        let pendingReal = realpathString(pendingDir.path)
        guard pendingReal.hasPrefix(projectReal + "/build/") else { return }
        let app = pendingDir.appendingPathComponent("Switchboard.app")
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

/// Pure, unit-testable wake and dead-executor decision engine for one project.
struct VerificationWakeDecision: Equatable, Sendable {
    struct Action: Equatable, Sendable {
        let chatID: String
        let entryID: String
        let kind: String
        let localID: String
        let message: String
    }
    var updatedState: VerificationHostProjectState
    var wakes: [Action] = []
    var directivesChanged: Bool = false
}

enum VerificationQueuePolicy {
    static let idleClaimTimeoutSeconds: TimeInterval = 3 * 60
    static let busyClaimTimeoutSeconds: TimeInterval = 5 * 60
    static let perChatRateLimitSeconds: TimeInterval = 60
    static let crashedBuildingGraceSeconds: TimeInterval = 10
    static let wakeRetentionSeconds: TimeInterval = 24 * 3600

    static func evaluate(
        projectID: String,
        status: VerificationStatus,
        hostState: VerificationHostProjectState,
        now: TimeInterval,
        restartRequested: Bool,
        executorLocked: Bool,
        buildingFreeSince: TimeInterval?,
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
        state.deliveredWakes = state.deliveredWakes.filter { key, wokenAt in
            let parts = key.split(separator: ":")
            let entryID = parts.last.map(String.init) ?? ""
            return activeWaitlistIDs.contains(entryID) || (now - wokenAt) <= wakeRetentionSeconds
        }
        state.lastWakeByChat = state.lastWakeByChat.filter { (_, ts) in (now - ts) <= perChatRateLimitSeconds * 2 }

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

        // Never wake any chat while a restart is pending.
        guard !restartRequested else {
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

        // 2. Check whether the live release slot is open (free, reserved, expired, or force-released).
        let slotForceReleased = status.release_slot.map { slot in
            state.forceReleasedSlots.contains(where: { $0.slot_id == slot.slot_id })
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
                    // Still within claim window; wait for this head chat and do not wake anyone behind it.
                    break
                }
                // Head chat did not claim the slot in time -> demote and advance to next candidate.
                state.demotedWaitlistIds.append(.init(id: entry.id, generation: effectiveGen, at: now))
                decision.directivesChanged = true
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
    @Published private(set) var snapshots: [String: ProjectVerificationSnapshot] = [:]
    private weak var model: DeskModel?
    private var hostState: VerificationHostState = .load()
    private var watchers: [String: (inode: UInt64, source: DispatchSourceFileSystemObject)] = [:]
    private var buildingFreeSince: [String: TimeInterval] = [:]
    private var lastHeartbeatAt: [String: TimeInterval] = [:]
    private var loopTask: Task<Void, Never>?
    private var reconciling = false
    private var pendingReconcile = false
    var onCancelPendingRestart: (() -> Void)?

    func start(model: DeskModel) {
        self.model = model
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.reconcileAll()
                let active = self.hasAnyActiveQueue || (self.model?.restartRequested ?? false)
                let delay: Duration = active ? .seconds(2) : .seconds(10)
                try? await Task.sleep(for: delay)
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        for (_, entry) in watchers { entry.source.cancel() }
        watchers.removeAll()
    }

    var hasAnyActiveQueue: Bool {
        snapshots.values.contains { snap in
            snap.executorActive || snap.status?.release_slot != nil || !(snap.status?.waitlist ?? []).isEmpty
        }
    }

    /// Names of projects currently holding `.build/verification/executor.lock` (blocks app restart).
    func activeExecutorProjects(in projects: [Project]) -> [String] {
        projects.compactMap { project in
            VerificationQueueIO.probeExecutorLocked(projectPath: project.path) ? project.name : nil
        }
    }

    func refresh(projectPath: String) {
        reconcileAll(forceWritePaths: [projectPath])
    }

    func reconcileAll(forceWritePaths: Set<String> = []) {
        guard let model else { return }
        if reconciling { pendingReconcile = true; return }
        reconciling = true
        defer {
            reconciling = false
            if pendingReconcile {
                pendingReconcile = false
                reconcileAll()
            }
        }
        let now = Date().timeIntervalSince1970
        let canWake = !model.isBootstrapping && !model.isLaunchConnecting && !model.restartRequested
        let busyRequesters = activeBusyRequesters(in: model)
        var stateDirty = false

        let validPaths = Set(model.state.projects.map(\.path))
        for path in Array(watchers.keys) where !validPaths.contains(path) {
            watchers.removeValue(forKey: path)?.source.cancel()
        }

        for project in model.state.projects {
            let path = project.path
            syncWatcher(for: path)
            guard VerificationQueueIO.verificationDirectory(projectPath: path) != nil else {
                snapshots[path] = ProjectVerificationSnapshot(
                    status: nil, executorActive: false,
                    issue: L10n.text("Очередь ещё не создана. Она появится после первой заявки агента.",
                                     "The queue has not been created yet. It appears after the first agent submission.")
                )
                continue
            }
            let (status, issue) = VerificationQueueIO.readStatus(projectPath: path)
            let executorLocked = VerificationQueueIO.probeExecutorLocked(projectPath: path)
            if status?.release_slot?.stage == "building" && !executorLocked {
                if buildingFreeSince[path] == nil { buildingFreeSince[path] = now }
            } else {
                buildingFreeSince.removeValue(forKey: path)
            }

            let projectKey = project.id.uuidString
            var projectState = hostState.projects[projectKey] ?? VerificationHostProjectState()
            var directivesChanged = forceWritePaths.contains(path) || (now - (lastHeartbeatAt[path] ?? 0)) >= 30
            var wakesToDeliver: [VerificationWakeDecision.Action] = []

            if let status {
                let decision = VerificationQueuePolicy.evaluate(
                    projectID: projectKey,
                    status: status,
                    hostState: projectState,
                    now: now,
                    restartRequested: !canWake,
                    executorLocked: executorLocked,
                    buildingFreeSince: buildingFreeSince[path],
                    resolveChat: { requester in
                        guard let chatID = RestartContinuation.chatID(requestedBy: requester, in: model.state.chats),
                              let chat = model.state.chats.first(where: { $0.id == chatID }),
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
            }

            if stateDirty {
                // Persist-before-send: commit wake tokens to private host state before waking chats.
                hostState.save()
                stateDirty = false
            }

            if directivesChanged || !wakesToDeliver.isEmpty {
                let directives = VerificationHostDirectives(
                    appPid: ProcessInfo.processInfo.processIdentifier,
                    supportsQueueWake: true,
                    observerAliveAt: now,
                    restartPending: model.restartRequested,
                    busyChatRequesters: busyRequesters,
                    forceReleasedSlots: projectState.forceReleasedSlots,
                    removedWaitlistIds: projectState.removedWaitlistIds,
                    demotedWaitlistIds: projectState.demotedWaitlistIds,
                    reservedWaitlist: projectState.reservedWaitlist
                )
                VerificationQueueIO.writeHostDirectives(projectPath: path, directives: directives)
                lastHeartbeatAt[path] = now
            }

            for wake in wakesToDeliver {
                deliverWake(wake, in: model)
            }

            snapshots[path] = ProjectVerificationSnapshot(
                status: status,
                executorActive: executorLocked,
                forceReleasedSlotIDs: Set(projectState.forceReleasedSlots.map { $0.slot_id }),
                removedWaitlistIDs: Set(projectState.removedWaitlistIds),
                deliveredWakeTokens: Set(projectState.deliveredWakes.keys),
                issue: issue
            )
        }
    }

    // MARK: - User-initiated UI controls

    func forceReleaseSlot(projectPath: String) {
        guard let model, let project = model.state.projects.first(where: { $0.path == projectPath }) else { return }
        guard !VerificationQueueIO.probeExecutorLocked(projectPath: projectPath) else { return }
        guard let slot = snapshots[projectPath]?.status?.release_slot,
              VerificationStatus.isValidUUID(slot.slot_id) else { return }
        let now = Date().timeIntervalSince1970
        let projectKey = project.id.uuidString
        var projectState = hostState.projects[projectKey] ?? VerificationHostProjectState()
        if !projectState.forceReleasedSlots.contains(where: { $0.slot_id == slot.slot_id }) {
            projectState.forceReleasedSlots.append(.init(slot_id: slot.slot_id, reason: "user_ui", at: now))
        }
        hostState.projects[projectKey] = projectState
        hostState.save()
        if slot.stage == "awaiting_restart" {
            if model.restartRequested { onCancelPendingRestart?() }
            VerificationQueueIO.removePendingBundle(projectPath: projectPath)
        }
        reconcileAll(forceWritePaths: [projectPath])
    }

    func removeWaitlistEntry(projectPath: String, entryID: String) {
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
        hostState.save()
        reconcileAll(forceWritePaths: [projectPath])
    }

    func canManualWake(projectPath: String, entry: VerificationStatus.WaitlistEntry) -> Bool {
        guard let model, !model.restartRequested,
              let project = model.state.projects.first(where: { $0.path == projectPath }),
              VerificationStatus.isValidUUID(entry.id),
              let chatID = RestartContinuation.chatID(requestedBy: entry.requester, in: model.state.chats),
              let chat = model.state.chats.first(where: { $0.id == chatID }),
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
        guard canManualWake(projectPath: projectPath, entry: entry),
              let model, let project = model.state.projects.first(where: { $0.path == projectPath }) else { return }
        let now = Date().timeIntervalSince1970
        let gen = (snapshots[projectPath]?.status?.slot_generation ?? 1)
        let projectKey = project.id.uuidString
        var projectState = hostState.projects[projectKey] ?? VerificationHostProjectState()
        projectState.deliveredWakes = projectState.deliveredWakes.filter { !$0.key.hasSuffix(":\(entry.id)") }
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
        hostState.save()
        reconcileAll(forceWritePaths: [projectPath])
    }

    // MARK: - Internals

    private func deliverWake(_ wake: VerificationWakeDecision.Action, in model: DeskModel) {
        if let chat = model.state.chats.first(where: { $0.id == wake.chatID }),
           !model.chatConnected(wake.chatID),
           let connection = chat.nativeSession?.connection {
            Task { [weak model] in await model?.connectForContinuation(connection) }
        }
        let queued = model.queueContinuation(wake.chatID, text: wake.message, localID: wake.localID)
        if queued {
            AppLog.lifecycle.notice("Verification queue wake queued for chat \(wake.chatID, privacy: .public) (\(wake.kind, privacy: .public))")
        }
    }

    private func activeBusyRequesters(in model: DeskModel) -> [[String: String]] {
        var result: [[String: String]] = []
        for chatID in model.busyChatIDs {
            guard let session = model.state.chats.first(where: { $0.id == chatID })?.nativeSession else { continue }
            for profile in AgentIntegrationFactory.profiles where profile.connection == session.connection {
                if let req = profile.restartRequester {
                    result.append([req.key: session.nativeID])
                }
            }
        }
        return result
    }

    private func syncWatcher(for projectPath: String) {
        guard let dir = VerificationQueueIO.verificationDirectory(projectPath: projectPath),
              let inode = VerificationQueueIO.directoryInode(dir) else {
            watchers.removeValue(forKey: projectPath)?.source.cancel()
            return
        }
        if let existing = watchers[projectPath], existing.inode == inode { return }
        watchers.removeValue(forKey: projectPath)?.source.cancel()
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.reconcileAll() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watchers[projectPath] = (inode, source)
    }
}
