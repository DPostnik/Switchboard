import AppCore
import Combine
import CryptoKit
import Foundation

/// One open backlog item with everything the app knows about it: its file, the ledger, its latest run and its place in the release pool.
struct BacklogCard: Identifiable, Equatable, Sendable {
    /// The item's key; a repeated key gets `#2`, `#3` and so on.
    let id: String
    let projectID: UUID
    let projectName: String
    let item: BacklogHostItem
    /// `AutonomyBacklogWorkItem.effectiveStatus`; nil for an item without a status.
    let effectiveStatus: AutonomyBacklogStatus?
    /// `yyyy-MM-dd` from the file.
    let added: String?
    /// `AutonomyPathZone` of the predicted files; nil when nothing is predicted.
    let zoneCode: String?
    let effortCode: String?
    /// `BatchPoolStatus` while the branch is in the release pool, else `AutonomyBacklogExecutionState` of the latest run.
    let executionPhase: String?
    /// `AutonomyBacklogProvenance` of the status; nil when the ledger knows nothing about this content.
    let originCode: String?
    /// An inbox note waits for the hub: it closes the item or applies the user's decision.
    var pendingInbox: Bool
    let summary: String?
    /// The groomer has questions with options, and nobody has answered them: the item is approved in Decisions.
    var needsAnswer = false
    /// Every attempt to prepare the item failed, and only the user can start again.
    var groomingFailed = false

    var isHub: Bool { item.source == "hub" }
    /// What a click may do now, the main action first.
    var actions: [RemoteBacklogCardEntry.Action] {
        // The writer cannot tell items with the same title apart, and a run or a note that waits already decides about this one.
        let isHeld = executionPhase.map { AutonomyBacklogExecutionState(rawValue: $0)?.releasesItem != true } ?? false
        guard !pendingInbox, !item.duplicateTitle, !isHeld else { return [.askCoordinator] }
        var actions: [RemoteBacklogCardEntry.Action] = []
        // The autonomous queue never runs an item with red files.
        if effectiveStatus != .ready, zoneCode != AutonomyPathZone.red.rawValue, !needsAnswer { actions.append(.approveReady) }
        if effectiveStatus != .deferred { actions.append(.defer) }
        if effectiveStatus != .waitingExternal { actions.append(.waitingExternal) }
        return actions + [.closeDuplicate, .askCoordinator]
    }
}

/// The filters of the Backlog page, on the Mac and on the web. The raw values are what the web sends.
struct BacklogCardsFilter: Equatable, Sendable {
    enum Status: String, CaseIterable, Sendable {
        /// Everything but deferred items.
        case active
        case all, raw, needsDecision = "needs_decision", waitingExternal = "waiting_external", ready, deferred, untagged
    }
    enum Zone: String, CaseIterable, Sendable { case all, green, yellow, red }
    enum Effort: String, CaseIterable, Sendable { case all, light, medium, heavy }
    enum Origin: String, CaseIterable, Sendable { case all, hub, local }
    enum Sort: String, CaseIterable, Sendable {
        /// What the user can move on first: decisions, then work that can start, then the rest.
        case priority
        case addedDesc = "added_desc"
        /// The order of the projects and of their files.
        case file
    }
    var status = Status.active
    /// Nil: every project.
    var projectID: UUID?
    var zone = Zone.all
    var effort = Effort.all
    var origin = Origin.all
    var query = ""
    var sort = Sort.priority

    func apply(_ cards: [BacklogCard]) -> [BacklogCard] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = cards.filter { card in
            let hasStatus = switch status {
            case .all: true
            case .active: card.effectiveStatus != .deferred
            case .untagged: card.effectiveStatus == nil
            case .raw, .needsDecision, .waitingExternal, .ready, .deferred: card.effectiveStatus?.rawValue == status.rawValue
            }
            return hasStatus && (projectID == nil || card.projectID == projectID) && (zone == .all || card.zoneCode == zone.rawValue)
                && (effort == .all || card.effortCode == effort.rawValue) && (origin == .all || card.isHub == (origin == .hub))
                && (query.isEmpty || [card.item.title, card.summary, card.item.section, card.item.file, card.projectName].contains { $0?.localizedCaseInsensitiveContains(query) == true })
        }
        func ordered<Key: Comparable>(_ key: (BacklogCard) -> Key, _ precedes: (Key, Key) -> Bool) -> [BacklogCard] {
            // Equal cards stay in the order of the files.
            matching.enumerated().map { (key($0.element), $0.offset, $0.element) }
                .sorted { $0.0 == $1.0 ? $0.1 < $1.1 : precedes($0.0, $1.0) }.map(\.2)
        }
        switch sort {
        case .file: return matching
        case .addedDesc: return ordered({ $0.added ?? "" }, >)
        case .priority: return ordered(Self.rank, <)
        }
    }
    private static func rank(_ card: BacklogCard) -> Int {
        switch card.effectiveStatus {
        case .needsDecision: 0
        case .ready: 1
        case .raw: 2
        case nil: 3
        case .waitingExternal: 4
        case .deferred: 5
        }
    }
}

/// The answer of `backlog_inbox_reconciler.py`. It applied what it could; every other note still lies in the inbox.
struct BacklogInboxReconcileReport: Decodable, Equatable, Sendable {
    struct Applied: Decodable, Equatable, Sendable { var file: String }
    struct Problem: Decodable, Equatable, Sendable {
        var file: String
        /// A code of the script, for example `unmatched`.
        var reason: String
        var title: String?
        var detail: String?
        /// The start of the note's text, already redacted by the script.
        var preview: String?
    }
    var applied: [Applied] = []
    var unprocessable: [Problem] = []
    var promotionRequested: [Problem] = []
    var lintRan = false
    var lintOK = true
    var lintError: String?
    var changed = false
    var backlogMtimeNs: Int64?
    var backlogSHA256: String?
    enum CodingKeys: String, CodingKey {
        case applied, unprocessable, promotionRequested = "promotion_requested", lintRan = "lint_ran", lintOK = "lint_ok", lintError = "lint_error", changed
        case backlogMtimeNs = "backlog_mtime_ns", backlogSHA256 = "backlog_sha256"
    }

    var problems: [Problem] { promotionRequested + unprocessable }
    var needsAttention: Bool { !problems.isEmpty || !lintOK }

    static var attentionTitle: String { L10n.text("Записки во входящих бэклога ждут тебя", "Backlog inbox notes need you") }
    /// Counts and file names only: agents write the notes, so their text is not shown.
    var attentionDetail: String {
        var counts = Dictionary(grouping: unprocessable, by: \.reason).mapValues(\.count)
        func take(_ reasons: String...) -> Int { reasons.reduce(0) { $0 + (counts.removeValue(forKey: $1) ?? 0) } }
        let unmatched = take("unmatched", "ambiguous"), unsupported = take("unsupported_mode", "unstructured"), outdated = take("hash_conflict"), unchecked = take("lint_failed")
        let closed = take("target_already_closed")
        let refused = counts.values.reduce(0, +)
        let groups: [(Int, String)] = [
            (promotionRequested.count, L10n.text("просят статус ready", "ask for the ready status")),
            (unmatched, L10n.text("нет однозначной задачи или раздела", "no single matching item or section")),
            (unsupported, L10n.text("старый или неизвестный формат", "legacy or unknown format")),
            (closed, L10n.text("меняют уже закрытую задачу", "change an already closed item")),
            (outdated, L10n.text("задача изменилась после записки", "item changed after the note")),
            (unchecked, L10n.text("отменены проверкой хаба", "rolled back by the hub check")),
            (refused, L10n.text("отклонены правилами безопасности", "refused by the safety rules")),
        ]
        var lines = groups.filter { $0.0 > 0 }.map { "\($0.1): \($0.0)" }
        if !lintOK { lines.append(L10n.text("Проверка хаба не прошла, файл бэклога возвращён как был", "The hub check failed; the backlog file was restored")) }
        let names = problems.prefix(5).map { Self.safeName($0.file) }, more = problems.count - names.count
        if !names.isEmpty { lines.append(L10n.text("Файлы", "Files") + ": " + names.joined(separator: ", ") + (more > 0 ? L10n.text(" и ещё \(more)", " and \(more) more") : "")) }
        return lines.joined(separator: "\n")
    }
    private static func safeName(_ name: String) -> String {
        String(name.prefix(100).map { $0.isLetter || $0.isNumber || "-_. ".contains($0) ? $0 : "_" })
    }
}

/// A `ready` that the user decided in the app, with the content before and after it. Only with it the script lets a note make an item ready.
private struct BacklogInboxApproval: Encodable {
    var section: String
    var title: String
    var contentHash: String
    /// Nil when the decision adds no text.
    var appliedHash: String?
    enum CodingKeys: String, CodingKey { case section, title, contentHash = "content_hash", appliedHash = "applied_hash" }

    init?(_ row: AutonomyBacklogWorkItem) {
        guard row.source == "hub", row.backlogStatus == .ready, row.statusProvenance.isUserConfirmed, let section = row.section else { return nil }
        self.section = section; title = row.title; contentHash = row.contentHash; appliedHash = row.userDecision?.pendingAppliedContentHash
    }
}

/// Runs `ChatDirectoryRuntime/backlog_inbox_reconciler.py`, outside of any chat.
private struct BacklogInboxReconciler {
    var script: URL

    func run(_ hub: BacklogHubConfig, inboxFolder: String, approvals: [BacklogInboxApproval]) async throws -> BacklogInboxReconcileReport {
        try JSONDecoder().decode(BacklogInboxReconcileReport.self,
                                 from: try await output(hub, inboxFolder, ["--approvals-stdin"], input: try JSONEncoder().encode(approvals)))
    }
    func archive(_ file: String, _ hub: BacklogHubConfig, inboxFolder: String) async throws {
        _ = try await output(hub, inboxFolder, ["--archive-note=" + file])
    }
    private func output(_ hub: BacklogHubConfig, _ inboxFolder: String, _ more: [String] = [], input: Data? = nil) async throws -> Data {
        // Longer than the time that the script gives the check of the hub, so the script can still roll back.
        let runner = GitRunner(executable: SwitchboardMCPServers.pythonExecutable, timeout: 120, passesDirectoryFlag: false)
        let output = try await runner.run(["-I", "-B", script.path, "--hub-dir", hub.hubPath, "--hub-file=" + hub.backlogFile, "--hub-inbox=" + inboxFolder] + more,
                                          in: script.deletingLastPathComponent().path, input: input)
        guard output.succeeded else { throw ClientFailure(String(output.errors.suffix(300))) }
        return output.output
    }
}

/// Open backlog items of every project, also of those without autonomy. It follows the files and polls only what it cannot follow.
/// A cache for the interface: whoever starts or publishes work reads the files again (`AutonomyBacklogExecutor`).
@MainActor final class BacklogStore: ObservableObject {
    @Published private(set) var snapshots: [UUID: BacklogHostSnapshot] = [:]
    @Published private(set) var cards: [BacklogCard] = []
    /// Every project and the hub are followed, so nothing is polled.
    @Published private(set) var watcherActive = false
    /// The last answer about the hub inbox; nil before the first one.
    @Published private(set) var inboxReconcileReport: BacklogInboxReconcileReport?

    /// Cards whose action runs now.
    @Published private(set) var acting: Set<String> = []

    /// Changes within this time after the first one are read together.
    var debounceInterval: Duration = .seconds(2)
    var fallbackPollInterval: Duration = .seconds(60)
    var script = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/backlog.py")
    var listOverride: (@MainActor (Project) async throws -> BacklogHostSnapshot)?

    static let inboxEpisodeKey = "backlog-inbox-reconciler"
    /// An agent often writes several notes in a row.
    var inboxDebounceInterval: Duration = .seconds(5)
    var reconcilerScript = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/backlog_inbox_reconciler.py")
    var reconcileOverride: (@MainActor (BacklogHubConfig) async throws -> BacklogInboxReconcileReport)?
    var archiveOverride: (@MainActor (BacklogHubConfig, String) async throws -> Void)?

    /// The user's change of a hub item that lies in the inbox as a note. It counts while the note is there and the item is as it was.
    private struct InboxMark { var contentHash: String; var readiness: String?; var note: URL? }
    private var inboxMarks: [String: InboxMark] = [:]

    private enum Target: Hashable { case project(UUID), hub, inbox }
    /// The hub file as the reconciler left it.
    private struct SuppressionToken: Equatable { var mtimeSec: Int; var mtimeNsec: Int; var sha256: String }
    /// What is followed; a difference means that a project or the hub changed in the settings.
    private struct Scope: Equatable { var projects: [UUID: String] = [:]; var hub: BacklogHubConfig? }

    private var pollTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var joinedChanges: AnyCancellable?
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var scope = Scope()
    private var dirty: Set<Target> = []
    private var unwatched: Set<UUID> = []
    /// Their last read failed, and no file may report a change that would repeat it.
    private var failed: Set<UUID> = []
    /// What the files of a target looked like when they were last read: a folder also reports changes of its other files.
    private var fingerprints: [Target: [String]] = [:]
    private var readings: [UUID: UUID] = [:]
    private var joins: [UUID: UUID] = [:]
    private var cardsByProject: [UUID: [BacklogCard]] = [:]
    private var inboxTask: Task<Void, Never>?
    private var isReconciling = false
    /// A note came while the script ran.
    private var needsReconcile = false
    /// The hub whose inbox is followed now.
    private var followedInboxHub: BacklogHubConfig?
    private var suppression: SuppressionToken?

    func start(model: WorkspaceModel) {
        guard pollTask == nil else { return }
        attach(model)
        joinedChanges = model.autonomyBacklogGrooming.objectWillChange.merge(with: model.autonomyBacklogExecutor.objectWillChange)
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self, weak model] _ in
                MainActor.assumeIsolated {
                    guard let self, let model else { return }
                    Task { for id in self.snapshots.keys { await self.join(id, model) } }
                }
            }
        pollTask = Task { [weak self, weak model] in
            if let model { await self?.refreshAll(model: model) }
            while !Task.isCancelled, let interval = self?.fallbackPollInterval {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, let model else { return }
                await self.poll(model)
            }
        }
    }

    func stop() {
        pollTask?.cancel(); pollTask = nil
        debounceTask?.cancel(); debounceTask = nil
        inboxTask?.cancel(); inboxTask = nil
        needsReconcile = false; followedInboxHub = nil; suppression = nil
        joinedChanges = nil
        detach()
        scope = Scope(); dirty = []; unwatched = []; failed = []; fingerprints = [:]
        watcherActive = false
    }

    func refreshAll(model: WorkspaceModel) async {
        let active = Self.projects(model), ids = Set(active.map(\.id))
        let pruned = snapshots.filter { ids.contains($0.key) }
        if pruned != snapshots { snapshots = pruned }
        if cardsByProject.keys.contains(where: { !ids.contains($0) }) {
            cardsByProject = cardsByProject.filter { ids.contains($0.key) }
            publishCards(model)
        }
        for project in active {
            await refresh(projectID: project.id, model: model)
            guard !Task.isCancelled else { return }
        }
    }

    func refresh(projectID: UUID, model: WorkspaceModel, script overrideScript: URL? = nil) async {
        guard let project = model.project(projectID), !project.isRemoved else {
            snapshots[projectID] = nil; cardsByProject[projectID] = nil
            return publishCards(model)
        }
        let reading = UUID()
        readings[projectID] = reading
        do {
            let snapshot: BacklogHostSnapshot
            if let listOverride {
                snapshot = try await listOverride(project)
            } else if let script = overrideScript ?? script {
                snapshot = try await BacklogHostReader(script: script).list(project: project, hub: model.backlogHub)
            } else {
                return
            }
            guard !Task.isCancelled, readings[projectID] == reading, model.project(projectID)?.isRemoved == false else { return }
            failed.remove(projectID)
            if snapshots[projectID]?.hash != snapshot.hash { snapshots[projectID] = snapshot }
            await join(projectID, model)
        } catch {
            if !Task.isCancelled { failed.insert(projectID) }
            AppLog.remote.debug("Backlog read skipped for \(project.name, privacy: .private): \(error.localizedDescription, privacy: .private)")
        }
    }

    // MARK: Following the files

    private static func projects(_ model: WorkspaceModel) -> [Project] { model.state.projects.filter { !$0.isRemoved } }
    private static func currentScope(_ model: WorkspaceModel) -> Scope {
        Scope(projects: Dictionary(projects(model).map { ($0.id, $0.path) }) { first, _ in first }, hub: model.backlogHub)
    }

    /// Reads what nothing reports, and follows a project or a hub that is new or back again.
    private func poll(_ model: WorkspaceModel) async {
        let isNewScope = scope != Self.currentScope(model), missed = unwatched.union(failed)
        guard isNewScope || !missed.isEmpty else { return }
        attach(model)
        if isNewScope { await refreshAll(model: model) } else { await refreshChanged(missed.union(unwatched), model) }
    }

    private func refreshChanged(_ ids: Set<UUID>, _ model: WorkspaceModel) async {
        var isChanged = false
        for project in Self.projects(model) where ids.contains(project.id) {
            let known = snapshots[project.id]?.hash
            await refresh(projectID: project.id, model: model)
            guard !Task.isCancelled else { return }
            if snapshots[project.id]?.hash != known, project.resolvedAutonomyMode != .off { isChanged = true }
        }
        // Grooming reads for itself, and only projects with autonomy.
        if isChanged { model.reconcileAutonomyBacklogGrooming() }
    }

    private func detach() {
        for watcher in watchers { watcher.cancel() }
        watchers = []
    }

    /// Opens every file and folder again: a replaced file is another file for the system.
    private func attach(_ model: WorkspaceModel) {
        detach()
        scope = Self.currentScope(model)
        unwatched = []
        for (id, path) in scope.projects {
            let root = URL(fileURLWithPath: path)
            if !watch(root, .project(id), model) { unwatched.insert(id) }
            watch(root.appendingPathComponent("docs"), .project(id), model)
            for file in Self.files(in: root) { watch(file, .project(id), model) }
        }
        if let hub = scope.hub {
            let file = Self.hubFile(hub)
            watch(file.deletingLastPathComponent(), .hub, model)
            if !watch(file, .hub, model) { unwatched = Set(scope.projects.keys) }
        }
        followInbox(model)
        for target in targets where fingerprints[target] == nil { fingerprints[target] = fingerprint(target) }
        if watcherActive != unwatched.isEmpty { watcherActive = unwatched.isEmpty }
    }

    private var targets: [Target] { scope.projects.keys.map(Target.project) + (scope.hub == nil ? [] : [.hub, .inbox]) }
    private static func files(in root: URL) -> [URL] { BacklogHub.localCandidates.map(root.appendingPathComponent) }
    private static func hubFile(_ hub: BacklogHubConfig) -> URL { URL(fileURLWithPath: hub.hubPath).appendingPathComponent(hub.backlogFile) }
    /// `backlog.py` writes its notes into a folder with the hub's own name.
    private static func inboxFolders(_ hub: BacklogHubConfig) -> [URL] {
        let root = URL(fileURLWithPath: hub.hubPath)
        return hub.inboxFolder.map { [root.appendingPathComponent($0), root.appendingPathComponent($0).appendingPathComponent(root.lastPathComponent)] } ?? []
    }

    private func fingerprint(_ target: Target) -> [String] {
        let urls: [URL] = switch target {
        case .project(let id): scope.projects[id].map { Self.files(in: URL(fileURLWithPath: $0)) } ?? []
        case .hub: scope.hub.map { [Self.hubFile($0)] } ?? []
        case .inbox: scope.hub.map(Self.inboxFolders) ?? []
        }
        return urls.map {
            var info = stat()
            guard stat($0.path, &info) == 0 else { return "" }
            return "\(info.st_ino) \(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }
    }

    @discardableResult private func watch(_ url: URL, _ target: Target, _ model: WorkspaceModel) -> Bool {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return false }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend, .rename, .delete, .revoke], queue: .main)
        source.setCancelHandler { close(descriptor) }
        source.setEventHandler { [weak self, weak model] in
            MainActor.assumeIsolated {
                guard let self, let model else { return }
                self.noteChange(target, model)
            }
        }
        source.resume()
        watchers.append(source)
        return true
    }

    private func noteChange(_ target: Target, _ model: WorkspaceModel) {
        guard pollTask != nil else { return }
        dirty.insert(target)
        if target == .inbox { scheduleInboxReconcile(model) }
        // The first event sets the time, so a folder that changes all the time cannot hold the read back.
        guard debounceTask == nil else { return }
        debounceTask = Task { [weak self, weak model] in
            guard let interval = self?.debounceInterval else { return }
            do { try await Task.sleep(for: interval) } catch { return }
            guard let self, let model else { return }
            self.debounceTask = nil
            await self.readDirty(model)
        }
    }

    private func readDirty(_ model: WorkspaceModel) async {
        // The running script writes the hub file; what it wrote is known only when it ends.
        let waiting: Set<Target> = isReconciling ? dirty.intersection([.hub]) : []
        let reported = dirty.subtracting(waiting)
        dirty = waiting
        // Followed again before the read, so a change during the read is reported too.
        attach(model)
        var ids: Set<UUID> = []
        for target in reported {
            let current = fingerprint(target)
            guard fingerprints[target] != current else { continue }
            fingerprints[target] = current
            switch target {
            case .project(let id): ids.insert(id)
            case .hub:
                // The reconciler's own change was read right after it.
                if let suppression, suppression == hubFileToken() { continue }
                suppression = nil
                ids.formUnion(scope.projects.keys)
                // The edit may have made a refused note applicable.
                if inboxReconcileReport?.needsAttention == true { scheduleInboxReconcile(model) }
            case .inbox: ids.formUnion(scope.projects.keys)
            }
        }
        await refreshChanged(ids, model)
    }

    // MARK: The hub inbox

    /// Watches the inbox folders; notes that already lie there are checked once.
    private func followInbox(_ model: WorkspaceModel) {
        var followed: BacklogHubConfig?
        if let hub = scope.hub {
            for folder in Self.inboxFolders(hub) where watch(folder, .inbox, model) { followed = hub }
        }
        if let followed, followed != followedInboxHub { scheduleInboxReconcile(model) }
        followedInboxHub = followed
        if scope.hub?.inboxFolder == nil, inboxReconcileReport != nil {
            inboxReconcileReport = nil
            model.autonomyIntake.resolveOverviewEvent(episodeKey: Self.inboxEpisodeKey)
        }
    }

    /// The note lies in the inbox before the ledger knows the decision, so a run in between has refused it. None of the cases loses this
    /// call: a waiting run (`inboxTask`) reads the ledger only when it starts, and a run in progress is followed by another (`needsReconcile`).
    func inboxDecisionWasStored(_ model: WorkspaceModel) {
        guard pollTask != nil else { return }
        scheduleInboxReconcile(model)
    }

    /// A ledger that cannot be read confirms nothing.
    private func inboxApprovals(_ model: WorkspaceModel) async -> [BacklogInboxApproval] {
        var approvals: [BacklogInboxApproval] = []
        for project in Self.projects(model) {
            approvals += ((try? await model.autonomyIntake.ledger.backlogWorkItems(projectID: project.id)) ?? []).compactMap(BacklogInboxApproval.init)
        }
        return approvals
    }

    private func scheduleInboxReconcile(_ model: WorkspaceModel) {
        guard inboxTask == nil else { return }
        inboxTask = Task { [weak self, weak model] in
            guard let interval = self?.inboxDebounceInterval else { return }
            do { try await Task.sleep(for: interval) } catch { return }
            guard let self, let model else { return }
            // From here on `stop` does not cancel it: a killed script could leave its work half done.
            self.inboxTask = nil
            await self.reconcileInbox(model)
        }
    }

    /// The user's decision that a note needs nothing more. The inbox is checked again at once, so the card shows what is left.
    /// A `ClientFailure` means that the note was not moved.
    func archiveInboxNote(file: String, model: WorkspaceModel) async throws {
        guard RemoteControl.isInboxNoteFile(file), let hub = model.backlogHub, let inboxFolder = hub.inboxFolder else { throw ClientFailure("No such inbox note") }
        if let archiveOverride {
            try await archiveOverride(hub, file)
        } else if let reconcilerScript, FileManager.default.fileExists(atPath: reconcilerScript.path) {
            try await BacklogInboxReconciler(script: reconcilerScript).archive(file, hub, inboxFolder: inboxFolder)
        } else {
            throw ClientFailure("The inbox script is missing")
        }
        await reconcileInbox(model)
    }

    private func reconcileInbox(_ model: WorkspaceModel) async {
        guard !isReconciling else { needsReconcile = true; return }
        guard let hub = model.backlogHub, let inboxFolder = hub.inboxFolder else { return }
        isReconciling = true
        defer {
            isReconciling = false
            if pollTask != nil, needsReconcile { scheduleInboxReconcile(model) }
            needsReconcile = false
            if dirty.contains(.hub) { noteChange(.hub, model) }
        }
        let report: BacklogInboxReconcileReport
        do {
            if let reconcileOverride {
                report = try await reconcileOverride(hub)
            } else if let reconcilerScript, FileManager.default.fileExists(atPath: reconcilerScript.path) {
                report = try await BacklogInboxReconciler(script: reconcilerScript).run(hub, inboxFolder: inboxFolder, approvals: await inboxApprovals(model))
            } else {
                return
            }
        } catch {
            return AppLog.remote.error("Backlog inbox was not reconciled: \(error.localizedDescription, privacy: .private)")
        }
        // Another hub was chosen meanwhile, or the store was stopped.
        guard pollTask != nil, scope.hub == hub else { return }
        await showInboxReport(report, model)
        // A failed check also rewrites the file, with its old content.
        guard report.changed || report.lintRan else { return }
        if let time = report.backlogMtimeNs, let sha256 = report.backlogSHA256 {
            suppression = SuppressionToken(mtimeSec: Int(time / 1_000_000_000), mtimeNsec: Int(time % 1_000_000_000), sha256: sha256)
        } else {
            suppression = hubFileToken()
        }
        // Re-bind the file descriptor to the atomically replaced hub file so subsequent in-place edits are observed.
        attach(model)
        if let suppression, suppression == hubFileToken() {
            fingerprints[.hub] = fingerprint(.hub)
            dirty.remove(.hub)
        }
        await refreshChanged(Set(scope.projects.keys), model)
    }

    private func hubFileToken() -> SuppressionToken? {
        guard let file = scope.hub.map(Self.hubFile) else { return nil }
        var info = stat()
        guard stat(file.path, &info) == 0, let data = try? Data(contentsOf: file) else { return nil }
        return SuppressionToken(mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec,
                                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    /// One card for the whole inbox. The same problems do not count as a new occurrence, also after a restart.
    private func showInboxReport(_ report: BacklogInboxReconcileReport, _ model: WorkspaceModel) async {
        let previous = inboxReconcileReport
        if previous != report { inboxReconcileReport = report }
        guard report.needsAttention else { return model.autonomyIntake.resolveOverviewEvent(episodeKey: Self.inboxEpisodeKey) }
        if let previous, previous.problems == report.problems, previous.lintOK == report.lintOK { return }
        let event = OverviewAutonomyEvent(episodeKey: Self.inboxEpisodeKey, kind: .userDecision, tone: .warning, title: BacklogInboxReconcileReport.attentionTitle,
                                          detail: report.attentionDetail, projectID: nil, needsAttention: true)
        if let stored = try? await model.autonomyIntake.ledger.overviewEvent(episodeKey: Self.inboxEpisodeKey),
           stored.resolvedAt == nil, stored.title == event.title, stored.detail == event.detail { return }
        await model.autonomyIntake.recordOverviewEvent(event)
    }

    // MARK: Cards

    /// False while another action on this card runs.
    func beginAction(_ card: BacklogCard) -> Bool { acting.insert(card.item.itemKey).inserted }
    func endAction(_ card: BacklogCard) { acting.remove(card.item.itemKey) }

    /// Shows at once that a note waits for the hub: the ledger does not know it for every kind of change, and the files are read later.
    func markPendingInbox(_ card: BacklogCard, noteFile: String?, model: WorkspaceModel) {
        let note = noteFile.flatMap { file in model.backlogHub.map { URL(fileURLWithPath: $0.hubPath).appendingPathComponent(file) } }
        inboxMarks[card.item.itemKey] = InboxMark(contentHash: card.item.contentHash, readiness: card.item.readiness, note: note)
        guard let cards = cardsByProject[card.projectID] else { return }
        cardsByProject[card.projectID] = cards.map { known in
            var known = known
            if known.item.itemKey == card.item.itemKey, isMarked(known.item) { known.pendingInbox = true }
            return known
        }
        publishCards(model)
    }
    private func isMarked(_ item: BacklogHostItem) -> Bool {
        guard let mark = inboxMarks[item.itemKey] else { return false }
        guard mark.contentHash == item.contentHash, mark.readiness == item.readiness, mark.note.map({ FileManager.default.fileExists(atPath: $0.path) }) ?? true else {
            inboxMarks[item.itemKey] = nil
            return false
        }
        return true
    }

    private func join(_ projectID: UUID, _ model: WorkspaceModel) async {
        let join = UUID()
        joins[projectID] = join
        guard let project = model.project(projectID), !project.isRemoved else { return }
        let ledger = model.autonomyIntake.ledger
        let rows = Dictionary(((try? await ledger.backlogWorkItems(projectID: projectID)) ?? []).map { ($0.itemKey, $0) }) { first, _ in first }
        let pool = ((try? await ledger.batchPoolEntries(projectID: projectID)) ?? []).filter { !$0.status.isTerminal }
        let hasFiles = rows.values.contains { $0.spec?.predictedFiles.isEmpty == false }
        let protectedPaths = hasFiles ? await model.backlogProtectedPaths(project) : nil
        guard joins[projectID] == join, let items = snapshots[projectID]?.items else { return }
        let runs = Dictionary(grouping: model.autonomyBacklogExecutor.runs.filter { $0.projectID == projectID && !$0.source.isIncident }, by: \.itemKey)
            .compactMapValues { $0.max { $0.updatedAt < $1.updatedAt } }
        var seen: [String: Int] = [:]
        cardsByProject[projectID] = items.map { item in
            let count = (seen[item.itemKey] ?? 0) + 1
            seen[item.itemKey] = count
            let row = rows[item.itemKey].flatMap { $0.covers(item.contentHash) ? $0 : nil }
            let run = runs[item.itemKey]
            let parked = run.flatMap { run in pool.last { SlotOwnerID.backlogRunID(of: $0.ownerID) == run.runID } }
            let predicted = row?.spec?.predictedFiles ?? []
            return BacklogCard(
                id: count == 1 ? item.itemKey : "\(item.itemKey)#\(count)", projectID: projectID, projectName: project.name, item: item,
                effectiveStatus: AutonomyBacklogWorkItem.effectiveStatus(fileTag: item.fileTag, fileChecked: false, currentContentHash: item.contentHash, ledgerItem: row),
                added: item.added,
                zoneCode: predicted.isEmpty ? nil : protectedPaths.map { AutonomyPathZonePolicy.classify(predicted, protectedPaths: $0).highestZone.rawValue },
                effortCode: item.effort ?? row?.spec?.effort, executionPhase: parked?.status.rawValue ?? run?.state.rawValue,
                originCode: row?.statusProvenance.rawValue,
                pendingInbox: item.pendingClose || row?.userDecision?.pendingAppliedContentHash.map { $0 != item.contentHash } == true || isMarked(item),
                summary: row?.spec?.summary ?? item.details,
                needsAnswer: row?.userDecision?.status != .ready && row?.spec?.decisionQuestions.contains { !$0.options.isEmpty } == true,
                groomingFailed: row?.phase == .failed && item.fileTag == .raw && !item.duplicateTitle && !item.pendingClose && project.resolvedAutonomyMode != .off
            )
        }
        publishCards(model)
    }

    private func publishCards(_ model: WorkspaceModel) {
        let joined = model.state.projects.flatMap { cardsByProject[$0.id] ?? [] }
        if joined != cards { cards = joined }
    }
}
