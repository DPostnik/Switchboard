import AgentContract
import AppCore
import Combine
import Foundation

/// An open backlog item that waits for the user: a decision, or the confirmation of a prepared one.
struct AutonomyBacklogDecisionEntry: Identifiable, Equatable, Sendable {
    let projectID: UUID
    let projectName: String
    let item: BacklogHostItem
    /// What the groomer prepared for this very content.
    let spec: AutonomyTaskSpec?
    /// The file says `[ready]`, but the app did not see the user decide it.
    let isUnconfirmedReady: Bool
    /// Protected-paths verdict for this item (`suspectedFromText` is only used for Switchboard itself).
    var protection = AutonomyBacklogGroomer.ProtectedPathAssessment.clear
    /// Normalized predicted files that matched `protected-paths.json` (or universal/project protected patterns).
    var protectedFiles: [String] = []
    /// Grooming left the item without a question, so the user may have it prepared again.
    var canRegroom = false
    var id: String { item.itemKey }
}

/// What the user's answer does with the item.
enum AutonomyDecisionOutcome: Equatable, Sendable {
    case ready, close(resolution: String?), deferItem, waitingExternal

    /// An option settles the item only when it speaks about the item itself: "Close", "Close as duplicate" or "Defer: later", but not
    /// "Close the panel on Escape", which describes work.
    init(option: String, resolution: String? = nil) {
        let text = option.lowercased().replacing(/[*_`"«»“”]/, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        // After the verb: the end, punctuation, or words that can only mean the item.
        let end = #"(?=\s*(?:$|[.,;:!(→—–]|-\s))"#
        let item = #"(?:\s+(?:the|this|эту|этот|данную))?\s+(?:backlog\s+item|item|task|задачу|пункт)"#
        func says(_ pattern: String) -> Bool { text.range(of: "^(?:" + pattern + ")", options: .regularExpression) != nil }
        let close = "(?:close|закрыть|закрой)"
        if says(close + end) || says(close + item + #"(?:\s+(?:as|как)\b|"# + end + ")") || says(close + #"(?:\s+(?:it|this|её|ее|его))?\s+(?:as|как)\s+(?:an?\s+)?(?:duplicate|done|completed|obsolete|outdated|resolved|fixed|not\s+planned|won.?t\s*(?:do|fix)|дубл|выполнен|сделан|готов|решён|решен|устарев|неактуальн|ненужн)"#)
            || says("(?:duplicate|дубликат|дубль)" + end) {
            self = .close(resolution: resolution)
        } else if says("(?:defer|postpone|отложить|отложи)(?:" + item + #")?(?:\s+(?:it|её|ее|его))?(?:\s+(?:for\s+(?:now|later)|until|till|на\s+потом|на\s+будущее|пока|до)\b|"# + end + ")") {
            self = .deferItem
        } else if says(#"(?:waiting\s+external|wait\s+for\s+others|ждёт\s+других|ждет\s+других|ждать\s+других)"# + end) {
            self = .waitingExternal
        } else {
            self = .ready
        }
    }

    /// Closing wins over the other answers, and any stop wins over starting. `note` becomes the resolution of a closed item.
    init(_ questions: [AutonomyDecisionQuestion], answers: [Int: Int], note: String?) {
        let outcomes = questions.enumerated().compactMap { index, question in
            AutonomyDecisionsModalView.selectedOption(question, answer: answers[index]).map { AutonomyDecisionOutcome(option: question.options[$0], resolution: note) }
        }
        self = outcomes.first { if case .close = $0 { true } else { false } } ?? outcomes.first { $0 != .ready } ?? .ready
    }

    /// For the web, which names its button after it.
    var code: String {
        switch self {
        case .ready: "ready"
        case .close: "close"
        case .deferItem: "defer"
        case .waitingExternal: "waiting"
        }
    }
}

/// Open items that share a title, so neither can be told apart.
struct AutonomyBacklogDuplicateWarning: Identifiable, Equatable, Sendable {
    let projectID: UUID
    let projectName: String
    let itemKey: String
    let title: String
    /// Section and file, whichever is known.
    let place: String
    let count: Int
    var id: String { itemKey }
}

/// One rollout-safe auto-ready `light` item shown in the Overview "Auto-ready" section (Mac + Web).
struct AutonomyAutoReadyEntry: Identifiable, Equatable, Sendable {
    enum Phase: String, Equatable, Sendable { case queued, running, finished }
    let id: String
    let projectID: UUID
    let projectName: String
    let title: String
    let summary: String?
    let phase: Phase
    let branch: String?
    let chatID: String?
    let canCancel: Bool
    let updatedAt: Date
}

/// Running preparation of raw backlog items and what Overview shows of the backlogs. What must survive a restart is in
/// `AutonomyLedger` and `SavedState.autonomyGroomingBudget`.
@MainActor final class AutonomyBacklogGroomingRuntime: ObservableObject {
    /// Prepared items that one look at the backlogs may prepare again, or as many as run at once when that is more.
    static let maximumRegroomsPerPass = 2

    @Published fileprivate(set) var decisions: [AutonomyBacklogDecisionEntry] = []
    /// Nothing is left to decide but the start itself.
    @Published fileprivate(set) var groomerReady: [AutonomyBacklogDecisionEntry] = []
    /// Rollout-safe auto-promoted `light` items waiting in the queue or running.
    @Published fileprivate(set) var autoReadyLight: [AutonomyBacklogDecisionEntry] = []
    @Published fileprivate(set) var duplicateWarnings: [AutonomyBacklogDuplicateWarning] = []
    /// Why the last web action on a card failed, by `RemoteBacklogCard.id`.
    @Published var remoteActionErrors: [String: String] = [:]
    /// Cards whose web action is under way; a second click must not start it again.
    @Published var remoteActionsUnderWay: Set<String> = []

    var pollInterval: Duration = .seconds(300)
    var script = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/backlog.py")
    /// Tests answer themselves, list a backlog without Python, and have no app bundle with the list of protected paths.
    var generationOverride: (@MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> AutonomyBacklogGroomer.Outcome)?
    var listOverride: (@MainActor (Project) async throws -> BacklogHostSnapshot)?
    var protectedPathsOverride: (@Sendable () throws -> AutonomyProtectedPaths)?

    fileprivate struct Run {
        let projectID: UUID
        var task: Task<Void, Never>?
        var runner: AgentGenerationRunner?
        /// The budget has not counted it yet.
        var isUncounted = true
    }
    fileprivate var runs: [UUID: Run] = [:]
    var runningCount: Int { runs.count }

    fileprivate var pollTask: Task<Void, Never>?
    fileprivate var scanTask: Task<Void, Never>?
    fileprivate var needsAnotherScan = false
    /// The backlogs as the last look saw them, by project.
    fileprivate var snapshots: [UUID: (hash: String, items: [BacklogHostItem])] = [:]
    /// Raw items that may be prepared, by project.
    fileprivate var candidates: [UUID: [BacklogHostItem]] = [:]
    /// Prepared items of Switchboard whose spec cannot tell whether they change protected files. Raw items go first.
    fileprivate var regroomCandidates: [UUID: [BacklogHostItem]] = [:]
    fileprivate var regroomed: Set<String> = []
    /// Taken since the last look, so a failed item waits for the next one.
    fileprivate var attempted: Set<String> = []
    /// Projects without a provider that may be asked; the next look tries them again.
    fileprivate var blocked: Set<UUID> = []
    /// Only the latest read of a backlog, and the latest list built from all of them, count.
    fileprivate var readings: [UUID: UUID] = [:]
    fileprivate var listing = UUID()

    /// Nothing is being read or prepared.
    var isSettled: Bool { scanTask == nil && runs.isEmpty }

    /// For the coordinator's next user turn.
    func coordinatorDecisionSummaries() -> [CoordinatorDigestContext.BacklogDecisionSummary] {
        func summary(_ entry: AutonomyBacklogDecisionEntry, isReady: Bool) -> CoordinatorDigestContext.BacklogDecisionSummary {
            .init(project: entry.projectName, title: entry.item.title, summary: entry.spec?.summary ?? entry.item.details ?? "",
                  questionCount: entry.spec?.decisionQuestions.count ?? 0, isGroomerReady: isReady)
        }
        return decisions.map { summary($0, isReady: false) } + groomerReady.map { summary($0, isReady: true) }
    }

    func start(model: WorkspaceModel) {
        guard pollTask == nil else { return }
        model.ensureAutoReadyLightEnabledAt()
        // Items whose preparation ended with the app.
        model.autonomyIntake.returnGrooming()
        pollTask = Task { [weak self, weak model] in
            while !Task.isCancelled, let interval = self?.pollInterval {
                model?.reconcileAutonomyBacklogGrooming()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }
}

/// Read-only preparation of raw backlog items: an isolated model without tools proposes, the app checks the proposal, and the
/// ledger keeps it. It never changes a file, and a backlog of a project without autonomy is not even read.
@MainActor extension WorkspaceModel {
    // MARK: Schedule

    private func groomableProject(_ id: UUID) -> Project? {
        project(id).flatMap { !$0.isRemoved && $0.resolvedAutonomyMode != .off ? $0 : nil }
    }
    private var mayGroomBacklog: Bool {
        !shuttingDown && !restartRequested && state.isCoordinatorAutonomyEnabled && state.autonomyCircuitBreaker?.isOpen != true
    }

    /// Reads the backlogs, and prepares raw items if autonomy may work now. Safe to call at any event.
    func reconcileAutonomyBacklogGrooming() {
        let runtime = autonomyBacklogGrooming
        guard !shuttingDown, !restartRequested else { return }
        guard runtime.scanTask == nil else { runtime.needsAnotherScan = true; return }
        runtime.scanTask = Task { [weak self] in
            await self?.scanBacklogs()
            // Whoever cancels this task also cleans up after it.
            guard !Task.isCancelled else { return }
            runtime.scanTask = nil
            if runtime.needsAnotherScan { runtime.needsAnotherScan = false; self?.reconcileAutonomyBacklogGrooming() }
        }
    }

    private func scanBacklogs() async {
        let runtime = autonomyBacklogGrooming
        runtime.attempted = []; runtime.blocked = []; runtime.regroomed = []
        for project in state.projects where groomableProject(project.id) != nil {
            await readBacklog(project.id)
            guard !Task.isCancelled else { return }
        }
        await refreshBacklogDecisions()
        guard !Task.isCancelled else { return }
        startBacklogGrooming()
    }

    /// Reads one backlog again and brings the ledger up to date if it changed. A backlog that cannot be read stays as it was.
    private func readBacklog(_ id: UUID, script: URL? = nil) async {
        guard let project = groomableProject(id) else { return }
        let runtime = autonomyBacklogGrooming, reading = UUID()
        runtime.readings[id] = reading
        do {
            let snapshot: BacklogHostSnapshot
            if let list = runtime.listOverride { snapshot = try await list(project) }
            else if let script = script ?? runtime.script { snapshot = try await BacklogHostReader(script: script).list(project: project, hub: backlogHub) }
            else { return }
            // The project may have withdrawn its consent meanwhile.
            guard !Task.isCancelled, runtime.readings[id] == reading, groomableProject(id) != nil else { return }
            let hash = snapshot.hash
            guard runtime.snapshots[id]?.hash != hash else { return }
            let stored: Bool? = await autonomyIntake.commit { ledger in
                for source in snapshot.sources {
                    let entries = snapshot.items.filter { $0.source == source }.map {
                        AutonomyBacklogSnapshotEntry(itemKey: $0.itemKey, section: $0.section, title: $0.title, contentHash: $0.contentHash, fileTag: $0.fileTag)
                    }
                    try await ledger.reconcileBacklogSnapshot(projectID: id, source: source, items: entries)
                }
                return true
            }
            guard stored == true, runtime.readings[id] == reading, groomableProject(id) != nil else { return }
            runtime.snapshots[id] = (hash, snapshot.items)
        } catch {
            AutonomyDiagnostics.log.warning("Backlog not read: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// After a change that the app made itself, so Overview does not show the old state until the next look.
    func refreshBacklog(_ projectID: UUID, script: URL?) async {
        guard groomableProject(projectID) != nil else { return }
        await readBacklog(projectID, script: script)
        await refreshBacklogDecisions()
    }

    /// Reconciles backlog decision cards against the latest files, ledger, active chats, and runs,
    /// removing any card whose backlog item is no longer waiting for a decision.
    func reconcileBacklogDecisionCards(projectID: UUID? = nil) async {
        guard !shuttingDown, !restartRequested else { return }
        if let projectID {
            if groomableProject(projectID) != nil {
                await readBacklog(projectID)
                guard !Task.isCancelled else { return }
            }
        } else {
            for project in state.projects where groomableProject(project.id) != nil {
                await readBacklog(project.id)
                guard !Task.isCancelled else { return }
            }
        }
        await refreshBacklogDecisions()
    }

    /// Sets the rollout cutoff once on first run with auto-ready light enabled so pre-existing groomed items never auto-promote.
    func ensureAutoReadyLightEnabledAt(now: Date? = nil) {
        guard state.isBacklogAutoReadyLightEnabled, state.autoReadyLightEnabledAt == nil else { return }
        state.autoReadyLightEnabledAt = now ?? coordinatorAutomation.clock()
        persist()
    }

    /// Unified "Auto-ready" entries for Mac & Web Overview: queued `.groomerReadyLight` items plus active/finished auto-ready runs
    /// (excluding branches already cancelled into manual review).
    func autoReadyOverviewItems(projectID: UUID? = nil) -> [AutonomyAutoReadyEntry] {
        var result: [AutonomyAutoReadyEntry] = []
        var seen: Set<String> = []
        let activeRuns = autonomyBacklogExecutor.runs.filter { $0.isAutoReadyLight == true && $0.autoReadyManualReview != true }
        for run in activeRuns {
            guard projectID == nil || run.projectID == projectID,
                  let project = project(run.projectID), !project.isRemoved else { continue }
            let phase: AutonomyAutoReadyEntry.Phase
            switch run.state {
            case .queued, .queuedConflict, .queuedQuotaWait, .queuedCapacityWait: phase = .queued
            case .preparing, .running, .queuedForVerify, .verifying, .queuedForEvaluation, .evaluating, .awaitingWindow: phase = .running
            case .branchReady, .branchReadyUnverified: phase = .finished
            default: continue
            }
            seen.insert(run.itemKey)
            let decisionEntry = autonomyBacklogGrooming.autoReadyLight.first { $0.item.itemKey == run.itemKey }
            result.append(AutonomyAutoReadyEntry(
                id: run.itemKey, projectID: run.projectID, projectName: project.name,
                title: autonomyBacklogExecutor.title(of: run), summary: decisionEntry?.spec?.summary ?? decisionEntry?.item.details,
                phase: phase, branch: run.branch, chatID: run.chatID,
                canCancel: !run.state.isPastPointOfNoReturn, updatedAt: run.updatedAt
            ))
        }
        let allRunKeys = Set(autonomyBacklogExecutor.runs.map(\.itemKey))
        for entry in autonomyBacklogGrooming.autoReadyLight where !seen.contains(entry.item.itemKey) && !allRunKeys.contains(entry.item.itemKey) {
            guard projectID == nil || entry.projectID == projectID else { continue }
            result.append(AutonomyAutoReadyEntry(
                id: entry.item.itemKey, projectID: entry.projectID, projectName: entry.projectName,
                title: entry.item.title, summary: entry.spec?.summary ?? entry.item.details,
                phase: .queued, branch: nil, chatID: nil, canCancel: true, updatedAt: Date()
            ))
        }
        return result.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
    }

    /// Sorts every open item by the status that counts. Only what waits for the user is shown.
    func refreshBacklogDecisions() async {
        let runtime = autonomyBacklogGrooming, listing = UUID()
        runtime.listing = listing
        var rows: [String: AutonomyBacklogWorkItem] = [:]
        for id in runtime.snapshots.keys {
            for row in (try? await autonomyIntake.ledger.backlogWorkItems(projectID: id)) ?? [] { rows[row.itemKey] = row }
        }
        // A run that still holds its item, or a chat that works on it, already answers what to do with it.
        let resolvingKeys = Set(autonomyBacklogExecutor.runs.filter { !$0.state.releasesItem }.map(\.itemKey) + activeChats.compactMap(\.autonomyBacklogItemKey))
        var protectedLists: [UUID: (list: AutonomyProtectedPaths?, isHost: Bool)] = [:]
        for project in state.projects where groomableProject(project.id) != nil {
            let isHost = autonomyBacklogExecutor.isSwitchboard(project)
            let list = await backlogProtectedPaths(project)
            protectedLists[project.id] = (list, isHost)
            guard let list else { continue }
            for row in rows.values where row.projectID == project.id && !resolvingKeys.contains(row.itemKey) {
                guard let old = row.spec, let new = AutonomyBacklogGroomer.reassessed(old, protectedPaths: list) else { continue }
                let key = row.itemKey, hash = row.contentHash
                if await autonomyIntake.commit({ try await $0.updateBacklogSpec(itemKey: key, expectedContentHash: hash, from: old, to: new) }) == true {
                    rows[key] = (try? await autonomyIntake.ledger.backlogWorkItem(key: key)) ?? row
                }
            }
        }
        guard runtime.listing == listing else { return }
        var decisions: [AutonomyBacklogDecisionEntry] = [], ready: [AutonomyBacklogDecisionEntry] = [], autoReady: [AutonomyBacklogDecisionEntry] = [], warnings: [AutonomyBacklogDuplicateWarning] = []
        runtime.candidates = [:]; runtime.regroomCandidates = [:]
        for project in state.projects where groomableProject(project.id) != nil {
            let chatTitles = Set(activeChats.filter { $0.projectID == project.id && !$0.isCoordinator && !$0.isWakeupAudit }.map { Self.backlogTitleKey($0.title) })
            let protectedInfo = protectedLists[project.id]
            for (key, items) in runtime.snapshots[project.id]?.items.groupedByKey() ?? [] {
                let item = items[0]
                if items.count > 1 || item.duplicateTitle {
                    guard items.contains(where: { [.raw, .needsDecision, .ready].contains($0.fileTag) }) else { continue }
                    warnings.append(.init(projectID: project.id, projectName: project.name, itemKey: key, title: item.title,
                                          place: [item.section, item.file].compactMap(\.self).joined(separator: " · "), count: items.count))
                    continue
                }
                // A note already asks to close it.
                guard !item.pendingClose else { continue }
                let row = rows[key].flatMap { $0.covers(item.contentHash) ? $0 : nil }
                guard row?.routedToCoordinatorAt == nil else { continue }
                let protection = protectedInfo.map {
                    AutonomyBacklogGroomer.protectedPathAssessment(item: (item.title, item.details), spec: row?.spec, protectedPaths: $0.list, isHost: $0.isHost)
                } ?? .clear
                let matchedProtected = AutonomyBacklogGroomer.matchedProtectedFiles(row?.spec?.predictedFiles ?? [], protectedPaths: protectedInfo?.list)
                let titleKey = Self.backlogTitleKey(item.title)
                let isBeingResolved = resolvingKeys.contains(key) || (titleKey.count >= Self.minimumMatchedTitleLength && chatTitles.contains(titleKey))
                let hasQuestions = !(row?.spec?.decisionQuestions.isEmpty ?? true)
                if protectedInfo?.isHost == true, !isBeingResolved, item.fileTag == .raw, let row, let spec = row.spec, row.phase == .groomed, row.statusProvenance == .fileTag,
                   row.attemptCount < AutonomyLedger.maximumGroomingAttempts, spec.isOutdated && spec.predictedFiles.isEmpty || protection == .suspectedFromText {
                    runtime.regroomCandidates[project.id, default: []].append(item)
                }
                switch AutonomyBacklogWorkItem.effectiveStatus(fileTag: item.fileTag, fileChecked: false, currentContentHash: item.contentHash, ledgerItem: row) {
                case .raw:
                    // `effectiveStatus` of an item without a tag comes from the ledger alone.
                    if !isBeingResolved, item.fileTag == .raw, let row, row.phase == .pending, row.attemptCount < AutonomyLedger.maximumGroomingAttempts {
                        runtime.candidates[project.id, default: []].append(item)
                    }
                case .ready where row?.statusProvenance == .groomerReadyLight:
                    if protection == .confirmedProtected {
                        decisions.append(AutonomyBacklogDecisionEntry(projectID: project.id, projectName: project.name, item: item, spec: row?.spec,
                                                                      isUnconfirmedReady: false, protection: protection, protectedFiles: matchedProtected))
                    } else {
                        autoReady.append(AutonomyBacklogDecisionEntry(projectID: project.id, projectName: project.name, item: item, spec: row?.spec, isUnconfirmedReady: false))
                    }
                case .needsDecision where item.fileTag != nil && !isBeingResolved:
                    var entry = AutonomyBacklogDecisionEntry(projectID: project.id, projectName: project.name, item: item, spec: row?.spec,
                                                             isUnconfirmedReady: item.fileTag == .ready, protection: protection, protectedFiles: matchedProtected)
                    switch item.fileTag {
                    case .needsDecision: decisions.append(entry)
                    // Hidden here unless it has questions or hits protected paths: the executor asks `effectiveStatus` itself.
                    case .ready where hasQuestions || protection == .confirmedProtected: decisions.append(entry)
                    // An item that is prepared again stays visible meanwhile.
                    case .raw where row?.phase == .groomed || row?.phase == .grooming:
                        if row?.statusProvenance == .groomerReady && protection != .confirmedProtected { ready.append(entry) }
                        // Also without a question: nothing else would ever move the item on.
                        else {
                            entry.canRegroom = !hasQuestions && protection != .confirmedProtected && row?.phase == .groomed && row?.statusProvenance == .fileTag
                            decisions.append(entry)
                        }
                    default: break
                    }
                default: break
                }
            }
        }
        var changed = false
        if runtime.decisions != decisions { runtime.decisions = decisions; changed = true }
        if runtime.groomerReady != ready { runtime.groomerReady = ready; changed = true }
        if runtime.autoReadyLight != autoReady { runtime.autoReadyLight = autoReady; changed = true }
        if runtime.duplicateWarnings != warnings { runtime.duplicateWarnings = warnings; changed = true }
        if changed { overviewChanges.send() }
        // The ledger now knows what the files say.
        autonomyBacklogExecutor.reconcile()
    }

    /// Shorter titles, such as "Fix tests", say too little to match a chat to an item.
    private static let minimumMatchedTitleLength = 12
    private static func backlogTitleKey(_ title: String) -> String { title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// Forgets the backlog of a project whose autonomy was switched off, and stops what runs. The other projects go on.
    func dropBacklogGrooming(of projectID: UUID) {
        let runtime = autonomyBacklogGrooming
        runtime.snapshots[projectID] = nil; runtime.candidates[projectID] = nil; runtime.regroomCandidates[projectID] = nil; runtime.readings[projectID] = nil
        runtime.listing = UUID()
        runtime.decisions.removeAll { $0.projectID == projectID }
        runtime.groomerReady.removeAll { $0.projectID == projectID }
        runtime.autoReadyLight.removeAll { $0.projectID == projectID }
        runtime.duplicateWarnings.removeAll { $0.projectID == projectID }
        if runtime.runs.values.contains(where: { $0.projectID == projectID }) { cancelAutonomyBacklogGrooming() }
        reconcileAutonomyBacklogGrooming()
    }

    /// Stops at once; the items wait again as if they had not been looked at.
    func cancelAutonomyBacklogGrooming() {
        let runtime = autonomyBacklogGrooming, runs = runtime.runs.values
        guard !runs.isEmpty else { return }
        runtime.runs = [:]
        for run in runs {
            run.task?.cancel()
            if let runner = run.runner { Task { await runner.stop() } }
        }
        autonomyIntake.returnGrooming()
    }

    func stopAutonomyBacklogGrooming() async {
        let runtime = autonomyBacklogGrooming, runners = runtime.runs.values.compactMap(\.runner)
        runtime.pollTask?.cancel(); runtime.pollTask = nil
        runtime.scanTask?.cancel(); runtime.scanTask = nil; runtime.needsAnotherScan = false
        cancelAutonomyBacklogGrooming()
        for runner in runners { await runner.stop() }
        await autonomyIntake.settle()
    }

    // MARK: Preparation

    /// Fills the free places. The project that waited longest comes first, also counting what runs now.
    private func startBacklogGrooming() {
        let runtime = autonomyBacklogGrooming
        if mayGroomBacklog { offerBacklogToAssistant() }
        while mayGroomBacklog, runtime.runs.count < hostResources.backlogGroomingConcurrency {
            var budget = state.autonomyGroomingBudget ?? .init()
            let now = Date()
            for run in runtime.runs.values where run.isUncounted { _ = budget.consume(run.projectID, now: now) }
            guard budget.allows(now: now) else { return }
            func next(_ id: UUID) -> (item: BacklogHostItem, again: Bool)? {
                func first(_ items: [BacklogHostItem]?) -> BacklogHostItem? { items?.first { !runtime.attempted.contains($0.itemKey) } }
                if let item = first(runtime.candidates[id]) { return (item, false) }
                guard runtime.regroomed.count < max(AutonomyBacklogGroomingRuntime.maximumRegroomsPerPass, hostResources.backlogGroomingConcurrency) else { return nil }
                return first(runtime.regroomCandidates[id]).map { ($0, true) }
            }
            let waiting = state.projects.map(\.id).filter { groomableProject($0) != nil && !assistantOwnsProject($0) && !runtime.blocked.contains($0) && next($0) != nil }
            guard let projectID = budget.orderedProjects(waiting).first, let (item, again) = next(projectID) else { return }
            runtime.attempted.insert(item.itemKey)
            if again { runtime.regroomed.insert(item.itemKey) }
            let id = UUID()
            runtime.runs[id] = .init(projectID: projectID)
            runtime.runs[id]?.task = Task { [weak self] in
                await self?.groom(item, projectID: projectID, run: id, again: again)
                await self?.refreshBacklogDecisions()
                // Whoever cancels this task also cleans up after it.
                guard !Task.isCancelled else { return }
                runtime.runs[id] = nil
                self?.startBacklogGrooming()
            }
        }
    }

    /// The live assistant prepares the raw items of its projects itself; in the shadow mode it only looks at them.
    private func offerBacklogToAssistant() {
        for project in state.projects where groomableProject(project.id) != nil && assistantObservesProject(project.id) {
            for item in autonomyBacklogGrooming.candidates[project.id] ?? [] {
                assistantEngine.offer(.init(episodeKey: AssistantEpisodeKey.backlogItem(itemKey: item.itemKey, contentHash: item.contentHash), projectID: project.id, trigger: .backlogItem,
                                            occurredAt: coordinatorAutomation.clock(), title: item.title, details: item.details, itemKey: item.itemKey))
            }
        }
    }

    /// The list that applies to the project; nil when it cannot be read.
    func backlogProtectedPaths(_ project: Project) async -> AutonomyProtectedPaths? {
        let isHost = autonomyBacklogExecutor.isSwitchboard(project), extra = project.autonomyProtectedPaths ?? []
        let load = autonomyBacklogGrooming.protectedPathsOverride ?? { isHost ? try AutonomyProtectedPaths() : try AutonomyProtectedPaths.universal(extraPatterns: extra) }
        return await Task.detached(priority: .utility) { try? load() }.value
    }

    private func groom(_ item: BacklogHostItem, projectID: UUID, run: UUID, again: Bool) async {
        let runtime = autonomyBacklogGrooming
        guard let project = groomableProject(projectID), let evidence = backlogEvidence(item, projectID) else { return }
        // The coordinator belongs to no project, so its agent says nothing about this one.
        let used = Set(state.chats.filter { $0.projectID == projectID && !$0.isCoordinator && !$0.isWakeupAudit }.compactMap { $0.nativeSession?.connection.agent })
        let allowed = AutonomyBacklogGroomer.allowedProviders(for: project, chatAgents: used)
        guard !allowed.isEmpty else { runtime.blocked.insert(projectID); return }
        let targets = await autonomyTargets(now: Date()).filter { allowed.contains($0.connection.agent) }
        guard !Task.isCancelled else { return }
        // Without the list nothing could be judged, so nothing is asked either.
        let protectedPaths = await backlogProtectedPaths(project)
        guard !Task.isCancelled, let protectedPaths, !targets.isEmpty else { runtime.blocked.insert(projectID); return }
        // Asking for the limits takes time; the switches or the project may have changed.
        guard mayGroomBacklog, groomableProject(projectID) != nil, !assistantOwnsProject(projectID) else { return }
        let key = item.itemKey, hash = item.contentHash
        guard await claimEpisodeForLegacy(AssistantEpisodeKey.backlogItem(itemKey: key, contentHash: hash)), !Task.isCancelled else { return }
        guard await autonomyIntake.commit({ try await $0.beginBacklogGrooming(itemKey: key, expectedContentHash: hash, again: again) }) == true, !Task.isCancelled else { return }
        var budget = state.autonomyGroomingBudget ?? .init()
        guard budget.consume(projectID, now: Date()) else { return cancelAutonomyBacklogGrooming() }
        state.autonomyGroomingBudget = budget
        runtime.runs[run]?.isUncounted = false
        persist()

        var asked = targets[0]
        do {
            let (outcome, files) = try await proposal(for: item, evidence, project: project, targets: targets, run: run) { asked = $0 }
            try Task.checkCancellation()
            // A project that withdrew its consent meanwhile gets nothing stored either.
            guard let current = groomableProject(projectID) else {
                await recordBacklogGrooming(item, projectID, asked, status: nil, .cancelled)
                return Task.isCancelled ? () : cancelAutonomyBacklogGrooming()
            }
            let evaluation = await Task.detached(priority: .utility) {
                AutonomyBacklogGroomer.evaluate(outcome: outcome, project: current, title: item.title, details: item.details, files: files, protectedPaths: protectedPaths)
            }.value
            try Task.checkCancellation()
            let now = coordinatorAutomation.clock()
            let allowAutoReady = state.isCoordinatorAutonomyEnabled && state.isBacklogAutoReadyLightEnabled
            let enabledAt = state.autoReadyLightEnabledAt
            let storedProvenance = await autonomyIntake.commit {
                try await $0.finishBacklogGrooming(itemKey: key, expectedContentHash: hash, projectID: projectID, evaluation: evaluation,
                                                   allowAutoReadyLight: allowAutoReady, enabledAt: enabledAt, now: now)
            }
            await recordBacklogGrooming(item, projectID, asked, status: storedProvenance != nil ? evaluation.status : nil, .succeeded,
                                        promotedAutoReady: storedProvenance == .groomerReadyLight)
        } catch {
            guard !Task.isCancelled else { return await recordBacklogGrooming(item, projectID, asked, status: nil, .cancelled) }
            AutonomyDiagnostics.log.warning("Backlog grooming failed: \(error.localizedDescription, privacy: .private)")
            _ = await autonomyIntake.commit { try await $0.failBacklogGrooming(itemKey: key, expectedContentHash: hash) }
            // The decisions stay the same, but the backlog cards show the failure.
            runtime.objectWillChange.send()
            await recordBacklogGrooming(item, projectID, asked, status: nil, .failed)
        }
    }

    /// Nil when the project does not allow autonomy now, or the item is not a raw one.
    private func backlogEvidence(_ item: BacklogHostItem, _ projectID: UUID, files: [AutonomyCodeContext.File]? = nil) -> AutonomyBacklogGroomer.Evidence? {
        groomableProject(projectID).flatMap {
            .init(project: $0, title: item.title, section: item.section, details: item.details, status: item.fileTag, duplicateTitle: item.duplicateTitle, files: files)
        }
    }

    /// One request, and one more with the named files when the first asks for them. The second goes to the same model or not at all.
    private func proposal(for item: BacklogHostItem, _ evidence: AutonomyBacklogGroomer.Evidence, project: Project, targets: [TurnTriageTarget], run: UUID,
                          asked: (TurnTriageTarget) -> Void) async throws -> (AutonomyBacklogGroomer.Outcome, [AutonomyCodeContext.File]) {
        var used = targets[0]
        let first = try await requestProposal(evidence, targets: targets, run: run) { used = $0; asked($0) }
        guard first.action == .needsCodeContext else { return (first, []) }
        let paths = first.requestedFiles, root = project.path
        let files = await Task.detached(priority: .utility) { AutonomyCodeContext.read(paths, root: root) }.value
        try Task.checkCancellation()
        guard files.contains(where: { $0.content != nil }), let more = backlogEvidence(item, project.id, files: files),
              coordinatorQuota(used.connection, model: used.model, now: Date()) == .allowed else { return (first, files) }
        do { return (try await requestProposal(more, targets: [used], run: run) { _ in }, files) }
        catch {
            try Task.checkCancellation()
            return (first, files)
        }
    }

    private func requestProposal(_ evidence: AutonomyBacklogGroomer.Evidence, targets: [TurnTriageTarget], run: UUID,
                                 asked: (TurnTriageTarget) -> Void) async throws -> AutonomyBacklogGroomer.Outcome {
        let input = try AutonomyBacklogGroomer.encode(evidence), runtime = autonomyBacklogGrooming
        return try await runCoordinatorGeneration(targets) { target in
            try Task.checkCancellation()
            asked(target)
            if let answer = runtime.generationOverride { return try await answer(target, input) }
            guard let client = client(target.connection) else { return nil }
            let runner = AgentGenerationRunner(integration: client.integration)
            runtime.runs[run]?.runner = runner
            return try await runner.autonomyBacklogGroom(input: input, model: target.model, route: target.route,
                                                         environment: generationEnvironment(connection: target.connection, workspace: ".backlog-groom-workspace"),
                                                         language: AutonomyBacklogGroomer.decisionLanguage).outcome
        }
    }

    private func recordBacklogGrooming(_ item: BacklogHostItem, _ projectID: UUID, _ target: TurnTriageTarget, status: AutonomyBacklogStatus?,
                                       _ outcome: AgentCapabilityRecord.Outcome, promotedAutoReady: Bool = false) async {
        let title = CodingWorkerRedaction.redact(String(item.title.prefix(160)))
        let reason = promotedAutoReady ? AgentCapabilityRecord.Reason.autonomyBacklogAutoReadyPromoted : AgentCapabilityRecord.Reason.autonomyBacklogGroomed
        let record = AgentCapabilityRecord(tool: "autonomy_backlog_groom", capability: .read, target: [status?.rawValue, target.model, title].compactMap(\.self).joined(separator: " "),
                                           decision: .allowed, requestID: UUID().uuidString, source: "autonomy", stage: .completed, outcome: outcome, reason: reason)
        await capabilityLedger.record(CapabilityDecision(chatID: nil, runID: nil, projectID: projectID, roleID: AgentRoleID.reader,
                                                         agent: profile(target.connection)?.engine.rawValue ?? target.connection.agent.rawValue, record: record, audit: false))
    }

    // MARK: Decisions of the user

    /// One click in Overview. `detailsAppend` is the answer that the user picked; it goes into the item only with `ready`.
    func decideBacklogItem(_ entry: AutonomyBacklogDecisionEntry, _ status: AutonomyBacklogStatus, detailsAppend: String? = nil) async throws {
        try await updateBacklogItem(.init(projectID: entry.projectID, item: entry.item.title, status: status, detailsAppend: status == .ready ? detailsAppend : nil, expectedContentHash: entry.item.contentHash, source: entry.item.source),
                                    origin: .userUI, script: autonomyBacklogGrooming.script)
    }

    /// Carries out what the chosen options mean; only `ready` lets work start.
    func applyBacklogDecision(_ entry: AutonomyBacklogDecisionEntry, _ outcome: AutonomyDecisionOutcome, detailsAppend: String? = nil) async throws {
        switch outcome {
        case .ready: try await decideBacklogItem(entry, .ready, detailsAppend: detailsAppend)
        case .close(let resolution): try await closeBacklogItem(entry, resolution: resolution)
        case .deferItem: try await decideBacklogItem(entry, .deferred)
        case .waitingExternal: try await decideBacklogItem(entry, .waitingExternal)
        }
    }

    /// Prepares a raw item again with new attempts, after its grooming failed or ended without a question. `expectedContentHash` is the content the user saw.
    func retryBacklogGrooming(projectID: UUID, itemKey: String, expectedContentHash: String) async throws {
        let runtime = autonomyBacklogGrooming
        await readBacklog(projectID)
        let items = runtime.snapshots[projectID]?.items.filter { $0.itemKey == itemKey } ?? []
        guard groomableProject(projectID) != nil, items.count == 1, let item = items.first, item.contentHash == expectedContentHash,
              item.fileTag == .raw, !item.duplicateTitle, !item.pendingClose,
              await autonomyIntake.commit({ try await $0.resetBacklogGrooming(itemKey: itemKey, expectedContentHash: expectedContentHash) }) == true else {
            throw ClientFailure(L10n.text("Задача изменилась или уже разбирается. Обнови список.", "The item changed or is already being prepared. Refresh the list."))
        }
        await assistantEngine.forget(AssistantEpisodeKey.backlogItem(itemKey: itemKey, contentHash: expectedContentHash))
        await refreshBacklogDecisions()
        reconcileAutonomyBacklogGrooming()
        await backlogStore.refresh(projectID: projectID, model: self, script: runtime.script)
        overviewChanges.send()
        mobileRemote.requestPublication(immediate: true)
    }

    /// The click on "Run via Coordinator". The item is marked first, so neither a second click nor the executor starts it as well.
    /// True when the coordinator is busy and gets the request after its turn.
    func runBacklogItemViaCoordinator(_ entry: AutonomyBacklogDecisionEntry, note: String? = nil) async throws -> Bool {
        let key = entry.item.itemKey, hash = entry.item.contentHash
        guard await autonomyIntake.commit({ try await $0.routeBacklogItemToCoordinator(itemKey: key, expectedContentHash: hash) }) == true else {
            reconcileAutonomyBacklogGrooming()
            throw ClientFailure(L10n.text("Задача изменилась или уже передана в работу.", "The item changed or is already being worked on."))
        }
        guard let message = await coordinator.sendProtectedBacklogItem(entry, note: note) else {
            await autonomyIntake.commit { try await $0.returnBacklogItemFromCoordinator(itemKey: key) }
            throw ClientFailure(L10n.text("Задача не передана: координатор сейчас недоступен.", "The item was not handed over: the coordinator is unavailable now."))
        }
        await refreshBacklogDecisions()
        return queuedMessages.contains { $0.id == message }
    }
}

private extension [BacklogHostItem] {
    /// In the order of the file.
    func groupedByKey() -> [(key: String, items: [BacklogHostItem])] {
        let groups = Dictionary(grouping: self, by: \.itemKey)
        var seen: Set<String> = []
        return compactMap { seen.insert($0.itemKey).inserted ? ($0.itemKey, groups[$0.itemKey] ?? []) : nil }
    }
}
