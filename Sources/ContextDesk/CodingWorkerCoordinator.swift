import SwiftUI
import Foundation
import AgentContract
import ContextCore
import ContextTranscript

/// Tracks one active cross-agent coding worker execution for a chat.
@MainActor final class CodingWorkerRun {
    let id: String
    let projectID: UUID
    let runner: any CodingWorkerExecuting
    var task: Task<Void, Never>?

    init(id: String, projectID: UUID, runner: any CodingWorkerExecuting = AgentIntegrationFactory.makeCodingWorkerRunner()) {
        self.id = id
        self.projectID = projectID
        self.runner = runner
    }

    func stop() {
        task?.cancel()
        task = nil
        let activeRunner = runner
        Task { await activeRunner.cancel() }
    }
}

@MainActor extension DeskModel {
    var hasActiveCodingWorker: Bool {
        !codingWorkers.isEmpty
    }

    func isCodingWorkerActive(chatID: String) -> Bool {
        codingWorkers[chatID] != nil
    }

    /// Scans per-chat coding-worker inboxes off `@MainActor` and launches valid requests.
    func processCodingWorkerRequestsAsync() async {
        guard !shuttingDown else { return }
        let pending = await Task.detached(priority: .utility) {
            CodingWorkerInbox.load()
        }.value
        applyCodingWorkerRequests(pending)
    }

    func processCodingWorkerRequests(for chatID: String? = nil) {
        guard !shuttingDown else { return }
        let pending = CodingWorkerInbox.load(chatID: chatID)
        applyCodingWorkerRequests(pending)
    }

    func discardCodingWorkerRequests(for chatID: String) {
        let pending = CodingWorkerInbox.load(chatID: chatID)
        for item in pending {
            CodingWorkerInbox.consume(item.url)
        }
    }

    func normalizeInterruptedCodingWorkers() {
        var changed = false
        for index in state.chats.indices {
            if state.chats[index].codingWorker?.isActive == true {
                state.chats[index].codingWorker?.markInterruptedForRestart()
                CodingWorkerInbox.removeActiveMarker(chatID: state.chats[index].id)
                changed = true
            }
        }
        if changed { persist() }
    }

    private func applyCodingWorkerRequests(_ items: [(url: URL, request: CodingWorkerRequest)]) {
        guard !shuttingDown, !items.isEmpty else { return }
        var handledChats: Set<String> = []
        for item in items {
            let request = item.request
            let chatID = request.chatID
            // Consume each request file once before launching (Invariant 13).
            guard CodingWorkerInbox.consume(item.url) else { continue }
            guard handledChats.insert(chatID).inserted else { continue }
            guard codingWorkers[chatID] == nil,
                  runs[chatID]?.stopRequested != true else { continue }
            startCodingWorker(chatID: chatID, request: request)
        }
    }

    private func startCodingWorker(chatID: String, request: CodingWorkerRequest) {
        guard let chatIndex = state.chats.firstIndex(where: { $0.id == chatID }),
              !state.chats[chatIndex].isArchived,
              !state.chats[chatIndex].isScheduledRecord,
              state.chats[chatIndex].chatSearch != true,
              state.chats[chatIndex].nativeSession?.connection.agent == .antigravity,
              state.chats[chatIndex].useSubagents != false,
              let project = state.projects.first(where: { $0.id == state.chats[chatIndex].projectID }),
              let cwd = workingDirectory(forChat: chatID) else { return }

        let role = state.chats[chatIndex].resolvedRole(in: project, catalog: roleCatalog)
        guard ChatDirectory.codingWorkerAllowed(roleID: role.id) else { return }

        let settings = resolvedCodingWorker(for: project)
        guard settings.enabled else { return }

        let profile = role.profile(for: project, addOns: state.chats[chatIndex].resolvedAddOns(in: project), sharedRoots: sharedRoots)
        let maxTurns = request.resolvedMaxTurns(default: settings.maxTurns)
        let timeoutSeconds = request.resolvedTimeoutSeconds(default: settings.timeoutSeconds)

        // Minimal diagnostics-only `switchboard_chats` so the worker shares heavy-work `project_diagnostics`
        // without exposing `run_coding_worker` (prevents recursion) or cross-chat tools.
        let diagnosticsArgs: [String]? = {
            guard profile.shell != .off,
                  let script = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/server.py"),
                  FileManager.default.fileExists(atPath: script.path) else { return nil }
            return ChatDirectory.serverArguments(script: script.path, snapshot: nil, chat: chatID, diagnosticsProject: cwd)
        }()

        CodingWorkerInbox.writeActiveMarker(chatID: chatID, workerID: request.id)
        let workerState = CodingWorkerState(
            id: request.id,
            goal: request.goal,
            model: settings.model,
            effort: settings.effort,
            maxTurns: maxTurns,
            timeoutSeconds: timeoutSeconds,
            status: .running,
            activity: L10n.text("Запускаю кодера Claude…", "Starting Claude coding worker…")
        )
        state.chats[chatIndex].codingWorker = workerState
        persist()

        let run = CodingWorkerRun(id: request.id, projectID: project.id)
        codingWorkers[chatID] = run
        activity.setCodingWorkerProgress(nil, for: chatID)
        let projectID = project.id
        let roleID = role.id
        let ledger = capabilityLedger
        let input = CodingWorkerExecutionInput(
            request: request,
            model: settings.model,
            effort: settings.effort,
            maxTurns: maxTurns,
            timeoutSeconds: timeoutSeconds,
            cwd: cwd,
            profile: profile,
            diagnosticsServerArguments: diagnosticsArgs,
            chatID: chatID,
            home: Locations.claudeHome,
            resources: Bundle.main.resourceURL
        )

        AppLog.lifecycle.notice("Coding worker \(request.id, privacy: .public) started for chat \(chatID, privacy: .public) (model: \(settings.model, privacy: .public), effort: \(settings.effort, privacy: .public), maxTurns: \(maxTurns))")
        ChatEventLog.append(chat: chatID, kind: "coding-worker", text: "Started \(settings.model) (\(settings.effort)), maxTurns=\(maxTurns), timeout=\(timeoutSeconds)s")

        run.task = Task { [weak self, weak run] in
            guard let run else { return }
            let result = await run.runner.run(
                input,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.updateCodingWorkerProgress(chatID: chatID, workerID: request.id, progress: progress)
                    }
                },
                onCapability: { record in
                    let decision = CapabilityDecision(
                        chatID: chatID,
                        runID: nil,
                        projectID: projectID,
                        roleID: roleID,
                        agent: "claude",
                        record: record,
                        audit: false
                    )
                    Task { await ledger.record(decision) }
                }
            )
            await MainActor.run { [weak self] in
                self?.finishCodingWorker(chatID: chatID, workerID: request.id, result: result)
            }
        }
    }

    func updateCodingWorkerProgress(chatID: String, workerID: String, progress: CodingWorkerProgress) {
        guard codingWorkers[chatID]?.id == workerID else { return }
        activity.setCodingWorkerProgress(progress, for: chatID)
    }

    func finishCodingWorker(chatID: String, workerID: String, result: CodingWorkerResult) {
        if codingWorkers[chatID]?.id == workerID {
            codingWorkers.removeValue(forKey: chatID)
        }
        CodingWorkerInbox.removeActiveMarker(chatID: chatID)

        guard let index = state.chats.firstIndex(where: { $0.id == chatID }),
              var current = state.chats[index].codingWorker,
              current.id == workerID else { return }

        activity.setCodingWorkerProgress(nil, for: chatID)
        current.finish(result: result)
        guard !shuttingDown, !state.chats[index].isArchived else {
            state.chats[index].codingWorker = current
            persist()
            return
        }

        // Persist-before-send idempotency (Invariant 13): each worker run wakes the chat at most once.
        guard current.markWakeDelivered() else {
            state.chats[index].codingWorker = current
            persist()
            return
        }
        let localID = current.wakeLocalID
        state.chats[index].codingWorker = current
        persist()

        guard !queuedMessages.contains(where: { $0.id == localID }) else { return }
        AppLog.lifecycle.notice("Coding worker \(workerID, privacy: .public) finished for chat \(chatID, privacy: .public) with status \(result.status.rawValue, privacy: .public) (turns: \(result.turnsUsed)/\(result.maxTurns), elapsed: \(result.elapsedSeconds)s)")
        ChatEventLog.append(chat: chatID, kind: "coding-worker", text: "Finished \(result.status.rawValue) (\(result.turnsUsed)/\(result.maxTurns) turns, \(result.elapsedSeconds)s)")

        if !chatConnected(chatID), let connection = state.chats[index].nativeSession?.connection {
            Task { [weak self] in await self?.connectForContinuation(connection) }
        }
        _ = queueContinuation(
            chatID,
            text: CodingWorkerWake.message(for: result),
            localID: localID
        )
    }

    func stopCodingWorker(chatID: String) {
        if let active = codingWorkers.removeValue(forKey: chatID) {
            active.stop()
        }
        CodingWorkerInbox.removeActiveMarker(chatID: chatID)
        discardCodingWorkerRequests(for: chatID)
    }

    func stopCodingWorkers(forProject projectID: UUID) {
        let matching = codingWorkers.filter { $0.value.projectID == projectID }.map(\.key)
        for chatID in matching {
            stopCodingWorker(chatID: chatID)
        }
    }

    func stopAllCodingWorkersForShutdown() {
        for (chatID, run) in codingWorkers {
            run.stop()
            CodingWorkerInbox.removeActiveMarker(chatID: chatID)
            if let index = state.chats.firstIndex(where: { $0.id == chatID }) {
                if let progress = activity.codingWorkerProgress[chatID] {
                    state.chats[index].codingWorker?.updateProgress(turn: progress.turn, activity: progress.activity)
                }
                state.chats[index].codingWorker?.markInterruptedForRestart()
            }
        }
        codingWorkers.removeAll()
    }

    func dismissCodingWorker(chatID: String) {
        guard let index = state.chats.firstIndex(where: { $0.id == chatID }),
              state.chats[index].codingWorker?.isActive != true else { return }
        state.chats[index].codingWorker = nil
        persist()
    }

    /// Resolved target label passed into `<switchboard-current-turn-context>` when `run_coding_worker` is enabled.
    func codingWorkerTargetLabel(chatID: String, connection: AgentConnectionID?, project: Project?,
                                 roleID: String?, useSubagents: Bool?, isInteractive: Bool) -> String? {
        guard isInteractive,
              connection?.agent == .antigravity,
              useSubagents != false,
              ChatDirectory.codingWorkerAllowed(roleID: roleID) else { return nil }
        let settings = resolvedCodingWorker(for: project)
        return settings.enabled ? settings.targetLabel : nil
    }
}

/// Compact live status bar rendered above the composer while or after a Claude coding worker runs.
struct CodingWorkerBar: View {
    @ObservedObject var model: DeskModel
    let chatID: String
    let columnWidth: CGFloat

    private var worker: CodingWorkerState? {
        var worker = model.state.chats.first(where: { $0.id == chatID })?.codingWorker
        if let progress = model.activity.codingWorkerProgress[chatID] {
            worker?.updateProgress(turn: progress.turn, activity: progress.activity)
        }
        return worker
    }

    var body: some View {
        if let worker {
            TimelineView(.periodic(from: .now, by: worker.isActive ? 1 : 60)) { context in
                let elapsed = worker.elapsedSeconds(now: context.date)
                HStack(spacing: .ui(10)) {
                    statusIcon(worker.status)
                    VStack(alignment: .leading, spacing: .ui(2)) {
                        HStack(spacing: .ui(6)) {
                            Text(title(for: worker))
                                .font(.ui(.callout).weight(.medium))
                                .lineLimit(1)
                            Text("· \(worker.model) (\(worker.effort))")
                                .font(.ui(.caption))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if worker.currentTurn > 0 || worker.isActive {
                                Text("· \(L10n.text("шаг", "turn")) \(worker.currentTurn)/\(worker.maxTurns)")
                                    .font(.ui(.caption).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text("· \(Self.formatElapsed(elapsed))")
                                .font(.ui(.caption).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if let subtitle = subtitle(for: worker), !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.ui(.caption))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    Spacer(minLength: 0)
                    if worker.isActive {
                        Button {
                            model.stopCodingWorker(chatID: chatID)
                        } label: {
                            Label(L10n.text("Остановить", "Stop"), systemImage: "stop.circle")
                        }
                        .controlSize(.small)
                        .buttonStyle(DeskButtonStyle(compact: true))
                    } else {
                        Button {
                            model.dismissCodingWorker(chatID: chatID)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.ui(size: 11, weight: .semibold))
                        }
                        .buttonStyle(PointerButtonStyle(base: .plain))
                        .foregroundStyle(.secondary)
                        .help(L10n.text("Скрыть статус кодера", "Dismiss coding worker status"))
                    }
                }
                .padding(.horizontal, .ui(12))
                .padding(.vertical, .ui(8))
                .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DeskPalette.border, lineWidth: 1))
                .frame(minWidth: 0, maxWidth: columnWidth)
                .padding(.horizontal, .ui(24))
                .padding(.bottom, .ui(4))
            }
        }
    }

    @ViewBuilder
    private func statusIcon(_ status: CodingWorkerStatus) -> some View {
        switch status {
        case .running:
            ProgressView().controlSize(.small)
        case .completed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .blocked, .timedOut, .maxTurns, .rateLimited:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .cancelled:
            Image(systemName: "stop.circle.fill").foregroundStyle(.secondary)
        case .authError, .failed:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }

    private func title(for worker: CodingWorkerState) -> String {
        switch worker.status {
        case .running: return L10n.text("Кодер Claude работает", "Claude coding worker running")
        case .completed: return L10n.text("Кодер Claude завершил", "Claude coding worker completed")
        case .blocked: return L10n.text("Кодер остановился (блокер)", "Coding worker blocked")
        case .maxTurns: return L10n.text("Кодер достиг лимита шагов", "Coding worker hit max turns")
        case .timedOut: return L10n.text("Кодер остановлен по таймауту", "Coding worker timed out")
        case .cancelled: return L10n.text("Кодер остановлен", "Coding worker stopped")
        case .rateLimited: return L10n.text("Лимит подписки Claude", "Claude usage limit reached")
        case .authError: return L10n.text("Ошибка входа Claude", "Claude authentication error")
        case .failed: return L10n.text("Ошибка кодера Claude", "Claude coding worker failed")
        }
    }

    private func subtitle(for worker: CodingWorkerState) -> String? {
        if worker.isActive { return worker.activity ?? worker.goal }
        return worker.error ?? worker.summary ?? worker.goal
    }

    private static func formatElapsed(_ seconds: Int) -> String {
        let mins = seconds / 60
        let secs = seconds % 60
        return mins > 0 ? String(format: "%d:%02d", mins, secs) : "\(secs)s"
    }
}
