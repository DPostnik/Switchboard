import AgentContract
import AppCore
import Foundation
import Observation

/// Turns what the app notices about its own work into incidents of the `AutonomyLedger`. It only observes: nothing is
/// stopped or retried. `AutonomyTriageHandling` diagnoses the incidents.
///
/// Consent comes first: a signal of a project without autonomy is refused before any text of its chats or logs is read, so
/// every text argument is a closure that runs after that check.
@MainActor @Observable final class AutonomyIncidentIntake {
    /// Incidents that are not closed, latest first.
    private(set) var incidents: [AutonomyIncident] = []
    /// What Overview shows: the latest events, resolved ones too.
    private(set) var overviewEvents: [OverviewAutonomyEvent] = []
    /// Every event that waits for the user, however old it is.
    private(set) var openOverviewEvents: [OverviewAutonomyEvent] = []
    /// What waits for the user and the latest operational troubles that are not over yet.
    var unsettledOverviewEvents: [OverviewAutonomyEvent] {
        openOverviewEvents + overviewEvents.filter { $0.resolvedAt == nil && [.queueBlocked, .routineFailed, .breakerOpened].contains($0.kind) }
    }
    /// The chats that these events link to; the automatic archive leaves them alone.
    private(set) var overviewEventChatIDs: Set<String> = []
    @ObservationIgnored let ledger: AutonomyLedger
    @ObservationIgnored private weak var model: WorkspaceModel?
    @ObservationIgnored private var warnings = AutonomyWarningRingBuffer()
    /// The same refusal this often means that the agent repeats a call its role will never allow.
    @ObservationIgnored private var denials = AutonomyWarningRingBuffer(threshold: 5, window: 600)
    /// The latest write; each one waits for the one before it, so `incidents` never goes back in time.
    @ObservationIgnored private var lastWrite: Task<Void, Never>?

    init(ledger: AutonomyLedger) { self.ledger = ledger }

    func attach(to model: WorkspaceModel) { self.model = model }

    /// Launch: old closed incidents go, open ones are shown again and wait for the diagnosis a restart cut off, and the app's typed diagnostics arrive here.
    func start(diagnostics: AutonomyDiagnostics = .shared) {
        diagnostics.setHandler { [weak self] diagnostic in
            Task { @MainActor in self?.receive(diagnostic) }
        }
        let swept = write { try await $0.returnTriaging(); try await $0.sweep() }
        Task { [weak self] in
            _ = await swept.value
            await self?.model?.autonomyBacklogExecutor.sweepBackupRefs()
        }
    }
    /// Waits for every accepted signal.
    func settle() async { await lastWrite?.value }
    func flush() async {
        await settle()
        do { try await ledger.flush() } catch { log(error) }
    }

    func dismiss(_ id: UUID) { write { try await $0.transition(id, to: .ignored, reason: "dismissed by the user") } }

    /// The state of an incident follows its run in `AutonomyBacklogExecutor`. Whoever asks right after sees the new state; the ledger gets
    /// it in the order of all writes.
    func mirrorIncidentState(_ id: UUID, to state: AutonomyIncidentState, reason: String? = nil) {
        if let index = incidents.firstIndex(where: { $0.id == id }) {
            if state.isTerminal { incidents.remove(at: index) } else { incidents[index].state = state }
        }
        write { try await $0.transition(id, to: state, reason: reason) }
    }
    /// `AutonomyBacklogExecutor` repairs it, so its run shows what the user has to decide.
    func hasRepairRun(_ id: UUID) -> Bool { model?.autonomyBacklogExecutor.repairRun(id) != nil }

    // MARK: - Diagnosis

    func beginTriage(_ id: UUID) async -> Bool { await write { try await $0.beginTriage(id) }.value ?? false }
    func finishTriage(_ id: UUID, _ diagnosis: AutonomyDiagnosis?) async { _ = await write { try await $0.finishTriage(id, diagnosis) }.value }
    func returnTriaging() { write { try await $0.returnTriaging() } }
    /// Queued at once, so a claim that comes later stays.
    func returnGrooming() { write { try await $0.returnGrooming() } }

    /// A write in the order of all others, whose result the caller needs; nil when it failed.
    func commit<Result: Sendable>(_ change: @escaping @Sendable (AutonomyLedger) async throws -> Result) async -> Result? { await write(change).value }

    // MARK: - Overview events

    /// Only for texts that the app wrote itself or that the user already sees in the chat of the event; nil when the write failed.
    @discardableResult
    func recordOverviewEvent(_ event: OverviewAutonomyEvent) async -> OverviewAutonomyEvent? { await write { try await $0.recordOverviewEvent(event) }.value }
    func resolveOverviewEvent(id: UUID) { write { try await $0.resolveOverviewEvent(id: id) } }
    func resolveOverviewEvent(episodeKey: String) { write { try await $0.resolveOverviewEvent(episodeKey: episodeKey) } }
    /// In one write; unknown keys do nothing.
    func resolveOverviewEvents(episodeKeys keys: Set<String>) {
        guard !keys.isEmpty else { return }
        write { ledger in for key in keys { try await ledger.resolveOverviewEvent(episodeKey: key) } }
    }
    /// Reads the ledger again, for changes that did not come through here.
    func refresh() async { _ = await write { _ in }.value }
    func dismissOverviewEvent(id: UUID) { write { try await $0.dismissOverviewEvent(id: id) } }
    func dismissOverviewEvent(episodeKey: String) { write { try await $0.dismissOverviewEvent(episodeKey: episodeKey) } }
    func dismissDeliverablesOverviewEvents() { write { try await $0.dismissDeliverablesOverviewEvents() } }

    // MARK: - Consent

    private enum Attribution { case project(UUID), system }

    /// Nil refuses the signal. A chat decides over a passed project, and an unknown chat may belong to a project without autonomy.
    private func attribution(chatID: String?, projectID: UUID?) -> Attribution? {
        guard chatID != nil || projectID != nil else { return .system }
        // A question about a failure is not another one.
        guard chatID.flatMap({ model?.chat($0) })?.isWakeupAudit != true else { return nil }
        guard let model, let id = chatID.map({ model.chat($0)?.projectID }) ?? projectID,
              let project = model.project(id), !project.isRemoved, project.resolvedAutonomyMode != .off else { return nil }
        return .project(project.id)
    }

    /// Records one signal. Returns false when it was refused; `detail` did not run then.
    @discardableResult
    func collect(_ kind: AutonomyIncidentKind, _ severity: AutonomySeverity, code: String, chatID: String? = nil, projectID: UUID? = nil,
                 now: Date = Date(), detail: () -> String? = { nil }) -> Bool {
        guard let attribution = attribution(chatID: chatID, projectID: projectID) else { return false }
        if kind == .turnStalled, severity == .p1, let chatID { model?.autonomyDeployment.noteTurn(chatID, .stalled, now: now) }
        let signal = switch attribution {
        case .project(let id): AutonomySignal(kind: kind, severity: severity, code: code, projectID: id, chatID: chatID, detail: detail())
        case .system: AutonomySignal(kind: kind, severity: severity, code: code)
        }
        write { try await $0.record(signal, now: now) }
        return true
    }

    /// The task gives nil when the write failed.
    @discardableResult
    private func write<Result: Sendable>(_ change: @escaping @Sendable (AutonomyLedger) async throws -> Result) -> Task<Result?, Never> {
        let previous = lastWrite
        let task = Task { [weak self, ledger] () -> Result? in
            await previous?.value
            do {
                let result = try await change(ledger), open = try await ledger.open()
                let events = try await ledger.recentOverviewEvents(), waiting = try await ledger.unresolvedAttentionOverviewEvents(), linked = try await ledger.recentOverviewEventChatIDs()
                if let self {
                    let incidentsChanged = self.incidents != open, eventsChanged = self.overviewEvents != events || self.openOverviewEvents != waiting
                    if incidentsChanged { self.incidents = open }
                    if eventsChanged { self.overviewEvents = events; self.openOverviewEvents = waiting; self.overviewEventChatIDs = linked }
                    if incidentsChanged || eventsChanged {
                        self.model?.publishCoordinatorState()
                        // Sends `overviewChanges` too.
                        self.model?.refreshDockBadge()
                        self.model?.mobileRemote.requestPublication(immediate: true)
                    }
                }
                self?.model?.reconcileAutonomyTriage()
                self?.model?.autonomyEngine.reconcile()
                return result
            } catch { self?.log(error); return nil }
        }
        lastWrite = Task { _ = await task.value }
        return task
    }
    private func log(_ error: any Error) {
        AutonomyDiagnostics.log.error("Incident ledger failed: \(error.localizedDescription, privacy: .private)")
    }

    // MARK: - Sources

    /// An error is an incident at once; a warning only when it repeats.
    func receive(_ diagnostic: AutonomyDiagnostic, now: Date = Date()) {
        guard diagnostic.category != AutonomyDiagnostics.category,
              attribution(chatID: diagnostic.chatID, projectID: diagnostic.projectID) != nil else { return }
        let code = diagnostic.category + "." + diagnostic.code
        let kind: AutonomyIncidentKind, severity: AutonomySeverity
        switch diagnostic.severity {
        case .warning:
            let key = AutonomyFingerprint.make(kind: .diagnosticWarningBurst, code: code, detail: diagnostic.redactedDetail)
            guard warnings.record(key + (diagnostic.projectID?.uuidString ?? ""), at: now) else { return }
            (kind, severity) = (.diagnosticWarningBurst, .p2)
        case .error: (kind, severity) = (.diagnosticError, .p1)
        case .fault: (kind, severity) = (.diagnosticError, .p0)
        }
        collect(kind, severity, code: code, chatID: diagnostic.chatID, projectID: diagnostic.projectID, now: now) { diagnostic.redactedDetail }
    }

    func turnFinished(chatID: String, completion: AgentTurnCompletion, stopRequested: Bool) {
        guard attribution(chatID: chatID, projectID: nil) != nil else { return }
        // A stopped turn and one with an unknown end say nothing about the build that runs.
        if !stopRequested, completion.status != .cancelled, completion.status != .uncertain {
            model?.autonomyDeployment.noteTurn(chatID, completion.status == .completed && !completion.hasError ? .succeeded : .failed,
                                               isProviderDegraded: completion.usageLimit != nil || Self.isProviderDegraded(completion.error ?? ""))
        }
        guard Self.isReportableFailure(completion, stopRequested: stopRequested) else { return }
        collect(.turnFailed, .p2, code: "turn." + completion.status.rawValue, chatID: chatID) { completion.error }
    }

    func jobFinished(projectID: UUID, status: JobRunStatus, output: String) {
        guard status == .failed || status == .blocked, attribution(chatID: nil, projectID: projectID) != nil,
              !Self.isTransient(output) else { return }
        collect(.scheduledJobFailed, .p2, code: "job." + status.rawValue, projectID: projectID) { output }
    }

    func capabilityUsed(_ record: AgentCapabilityRecord, chatID: String, now: Date = Date()) {
        guard record.decision == .denied || record.decision == .hookDenied, attribution(chatID: chatID, projectID: nil) != nil else { return }
        let code = "capability." + record.capability.rawValue, detail = [record.tool, record.target].compactMap(\.self).joined(separator: ": ")
        guard denials.record(chatID + AutonomyFingerprint.make(kind: .capabilityDenialLoop, code: code, detail: detail), at: now) else { return }
        collect(.capabilityDenialLoop, .p2, code: code, chatID: chatID, now: now) { detail }
    }

    /// Reports batches that failed since the previous look; the first look after launch only shows how things stand.
    func verificationChanged(projectID: UUID, from previous: VerificationStatus?, to current: VerificationStatus?) {
        guard let previous, let current, attribution(chatID: nil, projectID: projectID) != nil else { return }
        let known = Dictionary((previous.batches ?? []).map { ($0.id, $0.status) }, uniquingKeysWith: { _, new in new })
        for batch in current.batches ?? [] where ["failed", "blocked", "conflict"].contains(batch.status) && known[batch.id] != batch.status {
            collect(.verificationFailed, .p2, code: "verification." + batch.status, projectID: projectID) {
                current.tasks.filter { $0.batch_id == batch.id }.map { [$0.title, $0.blocker].compactMap(\.self).joined(separator: ": ") }.joined(separator: "; ")
            }
        }
    }

    func verificationWakeUnclaimed(projectID: UUID, chatID: String, entryID: String, title: String, waitedSeconds: Int) {
        collect(.verificationFailed, .p2, code: "verification.wake_unclaimed", chatID: chatID, projectID: projectID) {
            "Queued chat stayed idle without claiming the reserved release slot (\(title), entry \(entryID), waited \(waitedSeconds)s)."
        }
    }

    // MARK: - Filters

    /// Stops, limits, network trouble and unconfirmed outcomes are not faults of the app or its tasks.
    static func isReportableFailure(_ completion: AgentTurnCompletion, stopRequested: Bool) -> Bool {
        switch completion.status {
        case .cancelled, .uncertain: return false
        case .completed where !completion.hasError: return false
        case .completed, .failed, .blocked: break
        }
        return !stopRequested && completion.usageLimit == nil && !isTransient(completion.error ?? "")
    }
    /// The provider itself says that it is overloaded or out of quota. A lost connection may as well be the fault of this app.
    static func isProviderDegraded(_ text: String) -> Bool {
        text.range(of: #"(?i)rate.?limit|too many requests|usage limit|(?:session|weekly|hourly) limit|\bquota\b|overloaded|\b(?:429|502|503|504|529)\b|service unavailable"#,
                   options: .regularExpression) != nil
    }
    static func isTransient(_ text: String) -> Bool {
        text.range(of: #"""
            (?ix) rate.?limit | too\ many\ requests | usage\ limit | (?:session|weekly|hourly)\ limit | \bquota\b | overloaded | \b(?:429|502|503|504|529)\b
            | time(?:d\ |-)?out | connection\ (?:was\ )?(?:reset|refused|closed|lost|error|aborted) | network | \boffline\b | socket\ hang\ up
            | \b(?:ECONNRESET|ECONNREFUSED|ETIMEDOUT|ENOTFOUND|EAI_AGAIN|EPIPE)\b | temporarily\ unavailable | service\ unavailable | stream\ disconnected
            | лимит | соединени | \bсет[ьи]\b
            """#, options: .regularExpression) != nil
    }
}
