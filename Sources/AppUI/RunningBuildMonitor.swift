import AgentContract
import Combine
import AppCore
import Foundation

enum RunningBuildWake {
    /// Fixed app-owned text; the commit identifier is the only variable part.
    static func message(commit: String) -> String {
        let commit = String(commit.prefix(8))
        return L10n.text(
            "Работающая сборка Switchboard не содержит твой коммит `\(commit)` из `main`. Один раз установи проверенную сборку (`python3 scripts/verify-project.py install BATCH_ID`) или собери приложение из `main` (`zsh scripts/build-app.sh`), затем один раз вызови `request_app_restart`. Если этот коммит сделал не ты, ничего не собирай и сообщи об этом.",
            "The running Switchboard build does not contain your commit `\(commit)` from `main`. Once, install the verified build (`python3 scripts/verify-project.py install BATCH_ID`) or build the app from `main` (`zsh scripts/build-app.sh`), then call `request_app_restart` once. If you did not make this commit, do not build anything and say so."
        )
    }
}

/// Compares the running build with `main` in the project that builds the running app. It shows the result and names the
/// chats to wake; `VerificationQueueObserver` calls it, saves its memory and delivers the messages.
@MainActor final class RunningBuildMonitor: ObservableObject {
    private struct RefFingerprints: Equatable {
        let looseMain: VerificationQueueIO.FileFingerprint?
        let packedRefs: VerificationQueueIO.FileFingerprint?
        var isEmpty: Bool { looseMain == nil && packedRefs == nil }
    }

    private enum NewerBuild {
        case unreadable
        case clean(RunningBuild.Comparison)
        case dirty(builtAt: Date?)

        func mayContain(_ owner: RunningBuildMemory.Owner) -> Bool {
            switch self {
            case .unreadable: return true
            case .clean(.current), .clean(.unknown): return true
            case .clean(.behind(let commits)): return !commits.contains(owner.commit)
            case .dirty(let builtAt):
                guard let observedAt = owner.observedAt else { return true }
                guard let builtAt else { return false }
                return builtAt >= observedAt
            }
        }
    }

    /// Nil until the first comparison, and always nil when no project contains the running bundle.
    @Published private(set) var comparison: RunningBuild.Comparison?
    private let running: AppVersion
    private let now: () -> Date
    private let git = GitRunner()
    private var host: (paths: [String], project: Project?)?
    private var gitDirectory: String?
    private var tip: String?
    private var tipFiles: RefFingerprints?
    /// Comparisons with the current tip, by build commit.
    private var compared: [String: RunningBuild.Comparison] = [:]
    /// Chats that worked since `main` was last read.
    private(set) var activeChats: Set<String> = []
    private var stoppedChats: Set<String> = []

    init(running: AppVersion = .current, now: @escaping () -> Date = Date.init) {
        self.running = running
        self.now = now
    }

    /// The project whose build output is the running app: the condition of `request_app_restart`.
    func hostProject(in model: WorkspaceModel) -> Project? {
        let paths = model.state.projects.map(\.path)
        if let host, host.paths == paths { return host.project }
        let projects = model.state.projects.filter {
            ChatDirectory.hostApplication(bundle: model.hostBundle.bundle, executable: model.hostBundle.executable, project: $0.path) != nil
        }
        let project = projects.first { ChatDirectory.worktreeMainRoot(for: $0.path) == nil } ?? projects.first
        if host?.project?.path != project?.path { gitDirectory = nil; tip = nil; tipFiles = nil; comparison = nil }
        host = (paths, project)
        return project
    }

    /// Whether a chat's working folder (main checkout or linked worktree) builds the running app.
    func isHostAppChat(_ chatID: String, in model: WorkspaceModel) -> Bool {
        guard let folder = model.workingDirectory(forChat: chatID) else { return false }
        return ChatDirectory.hostApplication(bundle: model.hostBundle.bundle, executable: model.hostBundle.executable, project: folder) != nil
    }

    func turnEnded(in chatID: String, stopped: Bool) {
        activeChats.insert(chatID)
        if stopped { stoppedChats.insert(chatID) } else { stoppedChats.remove(chatID) }
    }

    /// One pass: reads `main` when its ref changed, updates the shown state and returns the chats to wake.
    func check(_ project: Project, status: VerificationStatus?, memory: inout RunningBuildMemory, in model: WorkspaceModel) async -> [VerificationWakeDecision.Action] {
        let witnesses = activeChats.union(model.busyChatIDs).union(model.backgroundWorkChatIDs)
        activeChats = []
        do { try await refresh(project, witnesses: witnesses, memory: &memory, in: model) }
        catch {
            AppLog.lifecycle.error("Running build check failed: \(String(describing: error), privacy: .public)")
            tip = nil
            activeChats.formUnion(witnesses)
            show(.unknown)
            return []
        }
        activeChats.formUnion(model.busyChatIDs)
        activeChats.formUnion(model.backgroundWorkChatIDs)
        guard let tip, case .behind = comparison else { return [] }

        if memory.hasMoves {
            let path = project.path
            // The lock first: a publication writes its record before it frees the lock.
            let queue = await Task.detached(priority: .utility) {
                let locked = VerificationQueueIO.probeExecutorLocked(projectPath: path)
                let exists = VerificationQueueIO.verificationDirectory(projectPath: path) != nil
                let status = VerificationQueueIO.readStatus(projectPath: path).status
                return (settled: !locked && (status != nil || !exists), tasks: status?.tasks ?? [])
            }.value
            let uncertain = memory.attribute(queueSettled: queue.settled) { commit in
                guard let task = queue.tasks.first(where: { $0.commit == commit }) else { return .none }
                // Agents can write the status file, so a record reaches only chats of this repository (including linked worktrees).
                guard let id = RestartContinuation.chatID(requestedBy: task.requester, in: model.state.chats),
                      isHostAppChat(id, in: model) else { return .unknownChat }
                return .chat(id)
            }
            for commit in uncertain {
                AppLog.lifecycle.notice("Running build lacks \(commit, privacy: .public); no certain chat to wake")
            }
        }
        guard !memory.owners.isEmpty else { return [] }

        let newer = await newerBuilds(tip: tip, project: project, bundle: model.hostBundle.bundle)
        let background = model.backgroundWorkChatIDs
        let canWake = !model.isBootstrapping && !model.isLaunchConnecting && !model.restartRequested
        let wakes = memory.takeWakes(tip: tip, canWake: canWake) { owner in
            let id = owner.chatID
            var facts = RunningBuildMemory.ChatFacts()
            facts.isAvailable = model.chat(id)?.isArchived == false && model.chatIsAvailable(id)
            facts.isWorking = model.isChatBusy(id) || background.contains(id) || model.isCodingWorkerActive(chatID: id)
                || model.isCrossReviewActive(chatID: id) || model.queuedMessages.contains { $0.threadID == id }
                || model.pending.contains { $0.threadID == id }
            facts.isInQueue = status.map { Self.isInQueue(id, status: $0, chats: model.state.chats) } ?? false
            facts.isStopped = stoppedChats.contains(id)
            facts.requestedRestart = model.restartWaitingChatIDs.contains(id)
            facts.hasNewerBuild = newer.contains { $0.mayContain(owner) }
            return facts
        }
        return wakes.map {
            .init(chatID: $0.chatID, entryID: $0.commit, kind: "running_build",
                  localID: "running-build-wake:\(tip):\($0.chatID)", message: RunningBuildWake.message(commit: $0.commit))
        }
    }

    static func isInQueue(_ chatID: String, status: VerificationStatus, chats: [Chat], now: Date = Date()) -> Bool {
        var requesters = (status.waitlist ?? []).map(\.requester)
        if let slot = status.release_slot, !slot.isExpired(at: now), let holder = slot.holder_requester { requesters.append(holder) }
        requesters += status.tasks.filter { VerificationStatus.isActiveTaskStatus($0.status) }.compactMap(\.requester)
        return requesters.contains { RestartContinuation.chatID(requestedBy: $0, in: chats) == chatID }
    }

    private func refresh(_ project: Project, witnesses: Set<String>, memory: inout RunningBuildMemory, in model: WorkspaceModel) async throws {
        if gitDirectory == nil { gitDirectory = try await RunningBuild.gitCommonDirectory(repository: project.path, runner: git) }
        guard let gitDirectory else { show(.unknown); return }
        // Stat both the loose ref and `packed-refs` in the common git dir so packing refs never blinds the monitor.
        let commonDir = URL(fileURLWithPath: gitDirectory)
        let files = RefFingerprints(
            looseMain: VerificationQueueIO.fileFingerprint(at: commonDir.appendingPathComponent("refs/heads/main")),
            packedRefs: VerificationQueueIO.fileFingerprint(at: commonDir.appendingPathComponent("packed-refs"))
        )
        if tip != nil, !files.isEmpty, files == tipFiles { return }
        guard let current = try await RunningBuild.mainTip(repository: project.path, runner: git) else { show(.unknown); return }
        if current != tip { compared = [:] }
        let result = try await compare(running, tip: current, project: project)
        var behind: [String] = [], moved: Set<String> = []
        if case .behind(let commits) = result {
            behind = commits
            if let previous = memory.previousTip(before: current) {
                moved = try await RunningBuild.commits(from: previous, to: current, repository: project.path, runner: git)
            }
        }
        memory.note(tip: current, moved: moved, behind: behind, activeChats: witnesses.filter { canLand($0, in: model) }, observedAt: now())
        tip = current
        tipFiles = files
        show(result)
    }

    /// Only a chat that may run commands in this repository can commit here.
    private func canLand(_ id: String, in model: WorkspaceModel) -> Bool {
        guard let chat = model.chat(id), let project = model.project(chat.projectID),
              chat.resolvedRole(in: project, catalog: model.roleCatalog).profile(for: project, catalog: model.roleCatalog).shell != .off else { return false }
        return isHostAppChat(id, in: model)
    }

    /// The installed and the staged bundle, when they are not the running build.
    private func newerBuilds(tip: String, project: Project, bundle: URL) async -> [NewerBuild] {
        let builds = await Task.detached(priority: .utility) {
            [AppVersion(appBundle: bundle)] + (AppRestartController.hasPendingBundle(for: bundle) ? [AppVersion.pending(for: bundle)] : [])
        }.value
        var result: [NewerBuild] = []
        for build in builds {
            // An unreadable bundle is being replaced right now.
            guard let build else { result.append(.unreadable); continue }
            if build.commit == running.commit, build.builtAt == running.builtAt, build.dirty == running.dirty { continue }
            if build.dirty {
                result.append(.dirty(builtAt: build.builtAt))
            } else {
                result.append(.clean((try? await compare(build, tip: tip, project: project)) ?? .unknown))
            }
        }
        return result
    }

    private func compare(_ build: AppVersion, tip: String, project: Project) async throws -> RunningBuild.Comparison {
        guard let commit = build.commit, !build.dirty else { return .unknown }
        if let known = compared[commit] { return known }
        let result = try await RunningBuild.compare(commit: commit, dirty: build.dirty, tip: tip, repository: project.path, runner: git)
        compared[commit] = result
        return result
    }

    private func show(_ value: RunningBuild.Comparison) {
        guard comparison != value else { return }
        comparison = value
        AppLog.lifecycle.notice("Running build compared with main: \(String(describing: value), privacy: .public)")
    }
}
