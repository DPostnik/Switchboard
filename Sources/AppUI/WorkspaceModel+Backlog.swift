import AgentContract
import AppCore
import Foundation

/// Where a status change comes from, as the caller in the app claims it.
enum BacklogStatusUpdateOrigin: Hashable, Sendable {
    /// The user clicked.
    case userUI
    /// A message of the coordinator chat; `WorkspaceModel.backlogProvenance` checks that the user wrote it.
    case userCoordinatorTurn(chatID: String, messageID: String)
    case background
}

struct BacklogUpdateRequest: Sendable {
    var projectID: UUID
    /// Title of the open item.
    var item: String
    var status: AutonomyBacklogStatus?
    var detailsAppend: String?
    /// `content_hash` of the item that the decision was made about.
    var expectedContentHash: String?
    /// `auto`, `local` or `hub`.
    var source = "auto"
    /// Another section of the hub: the name of its project.
    var targetProject: String?
}

/// The answer of `backlog.py --host-update`. The keys are missing for a note about an item that is not in the hub file yet.
struct BacklogUpdateResult: Codable, Hashable, Sendable {
    var source: String
    /// `direct`, or `inbox` when a note asks the hub to change its file.
    var mode: String
    var title: String
    var section: String?
    var status: AutonomyBacklogStatus?
    var file: String?
    var noteFile: String?
    var itemKey: String?
    var contentHash: String?
    var previousContentHash: String?
    /// The content after the hub applies the note; nil when that does not change it.
    var expectedAppliedContentHash: String?
    enum CodingKeys: String, CodingKey {
        case source, mode, title, section, status, file, noteFile = "note_file", itemKey = "item_key"
        case contentHash = "content_hash", previousContentHash = "previous_content_hash", expectedAppliedContentHash = "expected_applied_content_hash"
    }

    /// The ledger row after this update; nil when there is nothing to store.
    /// A new status belongs to whoever set it. Without one, the user's earlier decision stays only if the user wrote the text too.
    func workItem(existing: AutonomyBacklogWorkItem?, projectID: UUID, newStatus: AutonomyBacklogStatus?, note: String?,
                  provenance: AutonomyBacklogProvenance, now: Date) -> AutonomyBacklogWorkItem? {
        guard let itemKey, let contentHash else { return nil }
        var item = existing ?? AutonomyBacklogWorkItem(itemKey: itemKey, projectID: projectID, source: source, section: section, title: title, contentHash: contentHash,
                                                       backlogStatus: .raw, statusProvenance: .fileTag, updatedAt: now)
        item.projectID = projectID; item.section = section; item.title = title; item.updatedAt = now
        // Text that somebody else changed since then is not what the coordinator got.
        if item.contentHash != contentHash, item.contentHash != previousContentHash { item.routedToCoordinatorAt = nil }
        if let newStatus {
            item.backlogStatus = newStatus; item.statusProvenance = provenance
            if provenance.isUserConfirmed { item.userDecision = .init(status: newStatus, note: note, decidedAt: now, provenance: provenance, pendingAppliedContentHash: expectedAppliedContentHash) }
        } else if let existing, existing.contentHash == contentHash || (provenance.isUserConfirmed && existing.contentHash == previousContentHash) {
            // The decision is still about this content.
            if provenance.isUserConfirmed { item.userDecision?.pendingAppliedContentHash = expectedAppliedContentHash }
        } else {
            guard let status else { return nil }
            item.backlogStatus = status; item.statusProvenance = .fileTag
        }
        item.contentHash = contentHash
        return item
    }
}

/// One open item of `backlog.py --host-list`.
struct BacklogHostItem: Decodable, Hashable, Sendable {
    /// `local` or `hub`; the script groups the items by it.
    var source = ""
    var title: String
    var details: String?
    var readiness: String?
    var effort: String?
    /// `yyyy-MM-dd` when the item was written down; nil when the file does not say.
    var added: String? = nil
    var section: String?
    var file: String?
    var itemKey: String
    var contentHash: String
    var duplicateTitle = false
    /// An inbox note already asks the hub to close it.
    var pendingClose = false
    /// The `[tag]` of its status; nil without one.
    var fileTag: AutonomyBacklogStatus? { readiness.flatMap(AutonomyBacklogStatus.init(rawValue:)) }

    init(source: String, title: String, details: String? = nil, readiness: String?, effort: String? = nil, section: String? = nil, file: String? = nil,
         itemKey: String, contentHash: String, duplicateTitle: Bool = false, added: String? = nil) {
        self.source = source; self.title = title; self.details = details; self.readiness = readiness; self.effort = effort; self.section = section
        self.file = file; self.itemKey = itemKey; self.contentHash = contentHash; self.duplicateTitle = duplicateTitle; self.added = added
    }
    private enum CodingKeys: String, CodingKey {
        case title, details, readiness, effort, added, section, file, itemKey = "item_key", contentHash = "content_hash"
        case duplicateTitle = "duplicate_title", pendingClose = "pending_close"
    }
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        details = try values.decodeIfPresent(String.self, forKey: .details)
        readiness = try values.decodeIfPresent(String.self, forKey: .readiness)
        effort = try values.decodeIfPresent(String.self, forKey: .effort)
        added = try values.decodeIfPresent(String.self, forKey: .added)
        section = try values.decodeIfPresent(String.self, forKey: .section)
        file = try values.decodeIfPresent(String.self, forKey: .file)
        itemKey = try values.decode(String.self, forKey: .itemKey)
        contentHash = try values.decode(String.self, forKey: .contentHash)
        duplicateTitle = try values.decodeIfPresent(Bool.self, forKey: .duplicateTitle) ?? false
        pendingClose = try values.decodeIfPresent(Bool.self, forKey: .pendingClose) ?? false
    }
}

/// Every open item of one project. `sources` names the backlogs that were really read: a hub that is missing now has not lost its items.
struct BacklogHostSnapshot: Equatable, Sendable {
    var items: [BacklogHostItem] = []
    var sources: Set<String> = ["local"]
    /// Changes with any item, its status or its place.
    var hash: String {
        AutonomyBacklogKey.lengthPrefixedSHA256(sources.sorted() + items.flatMap {
            [$0.source, $0.itemKey, $0.contentHash, $0.title, $0.readiness ?? "", $0.effort ?? "", $0.added ?? "", $0.file ?? "", "\($0.duplicateTitle) \($0.pendingClose)"]
        })
    }
}

/// Reads the backlog of one project through `ChatDirectoryRuntime/backlog.py`, outside of any chat. It changes nothing.
struct BacklogHostReader: Sendable {
    static let pageSize = 200, maximumPages = 50
    var script: URL
    var timeout: TimeInterval = 20

    private struct Page: Decodable {
        struct Local: Decodable { var items: [BacklogHostItem] }
        /// `items` is missing when the hub is not set up or not available.
        struct Hub: Decodable { var items: [BacklogHostItem]? }
        var local: Local
        var hub: Hub?
        var nextOffset: Int?
        enum CodingKeys: String, CodingKey { case local, hub, nextOffset = "next_offset" }
    }
    private struct Request: Encodable { var source = "all", status = "all", view = "full", limit = BacklogHostReader.pageSize, offset: Int }

    static func arguments(script: URL, project: Project, hub: BacklogHubConfig?) -> [String] {
        BacklogHostWriter.arguments(script: script, project: project, ownerID: project.id, hub: hub, allowPromotion: false, action: "--host-list")
    }

    func list(project: Project, hub: BacklogHubConfig?) async throws -> BacklogHostSnapshot {
        let runner = GitRunner(executable: SwitchboardMCPServers.pythonExecutable, timeout: timeout, passesDirectoryFlag: false)
        let failure = ClientFailure(L10n.text("Не удалось прочитать бэклог", "Could not read the backlog"))
        var snapshot = BacklogHostSnapshot(), offset = 0
        for _ in 0..<Self.maximumPages {
            let output = try await runner.run(Self.arguments(script: script, project: project, hub: hub), in: script.deletingLastPathComponent().path,
                                              input: JSONEncoder().encode(Request(offset: offset)))
            try Task.checkCancellation()
            guard output.succeeded else { throw failure }
            let page = try JSONDecoder().decode(Page.self, from: output.output)
            func add(_ items: [BacklogHostItem], _ source: String) { snapshot.items += items.map { var item = $0; item.source = source; return item } }
            // The hub's own project also finds the hub file as a local one, with the items of every other project in it.
            add(page.local.items.filter { !(hub?.hubPath == project.path && hub?.backlogFile == $0.file) }, "local")
            if let items = page.hub?.items { snapshot.sources.insert("hub"); add(items, "hub") }
            guard let next = page.nextOffset else { return snapshot }
            guard next > offset else { throw failure }
            offset = next
        }
        // A cut list would look as if the other items were gone.
        throw failure
    }
}

/// Runs the only writer of backlog files, `ChatDirectoryRuntime/backlog.py`, outside of any chat.
struct BacklogHostWriter: Sendable {
    static let tool = "autonomy_backlog"
    var script: URL
    var timeout: TimeInterval = 20
    private struct Refusal: Decodable { var error: String; var code: String }

    static func arguments(script: URL, project: Project, ownerID: UUID, hub: BacklogHubConfig?, allowPromotion: Bool,
                          action: String = "--host-update") -> [String] {
        var arguments = ["-I", "-B", script.path, action, "--project-dir", project.path, "--project-name=" + project.name,
                         "--project-id", ownerID.uuidString.lowercased()]
        if let hub {
            arguments += ["--hub-dir", hub.hubPath, "--hub-file=" + hub.backlogFile]
            if let inbox = hub.inboxFolder { arguments.append("--hub-inbox=" + inbox) }
        }
        return allowPromotion ? arguments + ["--allow-promotion"] : arguments
    }
    static func input(_ request: BacklogUpdateRequest) throws -> Data {
        var values = ["item": request.item, "source": request.source]
        values["status"] = request.status?.rawValue
        values["details_append"] = request.detailsAppend
        values["expected_content_hash"] = request.expectedContentHash
        values["project"] = request.targetProject
        return try JSONEncoder().encode(values)
    }

    func update(_ request: BacklogUpdateRequest, project: Project, ownerID: UUID, hub: BacklogHubConfig?, allowPromotion: Bool) async throws -> BacklogUpdateResult {
        try await run(Self.arguments(script: script, project: project, ownerID: ownerID, hub: hub, allowPromotion: allowPromotion), input: Self.input(request))
    }

    /// One attempt; a timeout leaves it open whether the file changed.
    fileprivate func run<Answer: Decodable>(_ arguments: [String], input: Data) async throws -> Answer {
        let runner = GitRunner(executable: SwitchboardMCPServers.pythonExecutable, timeout: timeout, passesDirectoryFlag: false)
        let output: GitRunner.Result
        do {
            output = try await runner.run(arguments, in: script.deletingLastPathComponent().path, input: input)
        } catch GitRunner.Failure.launch(let reason) {
            throw Self.failure(reason)
        } catch {
            throw ClientFailure(L10n.text("Не удалось подтвердить изменение бэклога. Проверь файл перед повтором.",
                                          "The backlog change could not be confirmed. Check the file before you try again."))
        }
        guard output.succeeded else {
            let refusal = try? JSONDecoder().decode(Refusal.self, from: Data(output.errors.utf8))
            throw Self.message(code: refusal?.code, detail: refusal?.error ?? String(output.errors.suffix(300)))
        }
        guard let result = try? JSONDecoder().decode(Answer.self, from: output.output) else {
            throw ClientFailure(L10n.text("Бэклог, вероятно, изменён, но ответ не прочитан. Проверь файл.", "The backlog was probably changed, but the reply could not be read. Check the file."))
        }
        return result
    }

    static func message(code: String?, detail: String) -> ClientFailure {
        switch code {
        case "conflict":
            ClientFailure(L10n.text("Задача в бэклоге изменилась. Обнови список и реши ещё раз.", "The backlog item changed. Refresh the list and decide again."))
        case "ambiguous":
            ClientFailure(L10n.text("В бэклоге несколько таких задач. Переименуй их, чтобы заголовки различались.",
                                    "Several backlog items match. Rename them so that their titles differ."))
        case "not_found":
            ClientFailure(L10n.text("Открытая задача в бэклоге не найдена.", "No such open backlog item was found."))
        case "promotion_refused": promotionRefused
        default: failure(detail)
        }
    }
    static var promotionRefused: ClientFailure {
        ClientFailure(L10n.text("Перевести задачу бэклога в `ready` может только пользователь.", "Only the user can move a backlog item to `ready`."))
    }
    private static func failure(_ detail: String) -> ClientFailure {
        ClientFailure(L10n.text("Не удалось обновить бэклог: \(detail)", "Could not update the backlog: \(detail)"))
    }
}

struct BacklogCloseRequest: Sendable {
    /// Exact title of the open item.
    var item: String
    /// What was done; it goes into the closed line or into the note for the hub.
    var resolution: String?
    /// `content_hash` of the item that the work was done for. Another content refuses the close.
    var expectedContentHash: String?
    /// `auto`, `local` or `hub`.
    var source = "auto"
    /// Another section of the hub: the name of its project.
    var targetProject: String?
}

/// The answer of `backlog.py --host-close`.
struct BacklogCloseResult: Codable, Hashable, Sendable {
    var source: String
    /// `direct`, or `inbox` when a note asks the hub to close the item.
    var mode: String
    var title: String
    var section: String?
    var file: String?
    var noteFile: String?
    var itemKey: String
    var contentHash: String
    enum CodingKeys: String, CodingKey {
        case source, mode, title, section, file, noteFile = "note_file", itemKey = "item_key", contentHash = "content_hash"
    }
}

/// Closes a backlog item for the app itself, with the same script and the same refusals as `BacklogHostWriter`.
struct BacklogHostCloser: Sendable {
    var script: URL
    var timeout: TimeInterval = 20

    static func arguments(script: URL, project: Project, ownerID: UUID, hub: BacklogHubConfig?) -> [String] {
        BacklogHostWriter.arguments(script: script, project: project, ownerID: ownerID, hub: hub, allowPromotion: false, action: "--host-close")
    }
    static func input(_ request: BacklogCloseRequest) throws -> Data {
        var values = ["item": request.item, "source": request.source]
        values["resolution"] = request.resolution
        values["expected_content_hash"] = request.expectedContentHash
        values["project"] = request.targetProject
        return try JSONEncoder().encode(values)
    }

    func close(_ request: BacklogCloseRequest, project: Project, ownerID: UUID, hub: BacklogHubConfig?) async throws -> BacklogCloseResult {
        try await BacklogHostWriter(script: script, timeout: timeout)
            .run(Self.arguments(script: script, project: project, ownerID: ownerID, hub: hub), input: Self.input(request))
    }
}

extension WorkspaceModel {
    /// Who makes this change, from what the app itself knows. No argument of a tool reaches this.
    func backlogProvenance(_ origin: BacklogStatusUpdateOrigin) -> AutonomyBacklogProvenance {
        switch origin {
        case .userUI: .userUI
        case .userCoordinatorTurn(let chatID, let messageID):
            chatID == coordinator.chat?.id && coordinator.trigger(for: messageID) == .user ? .userCoordinatorTurn : .fileTag
        case .background: .fileTag
        }
    }

    /// Changes one open backlog item and remembers who decided it.
    @discardableResult
    func updateBacklogItem(_ request: BacklogUpdateRequest, origin: BacklogStatusUpdateOrigin,
                           script: URL? = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/backlog.py")) async throws -> BacklogUpdateResult {
        let provenance = backlogProvenance(origin)
        guard let project = project(request.projectID), !project.isRemoved else {
            throw ClientFailure(L10n.text("Проект не найден.", "The project was not found."))
        }
        guard request.status != .ready || provenance.isUserConfirmed else {
            await recordBacklogDecision(projectID: request.projectID, action: request.status?.rawValue, title: request.item, origin: origin, allowed: false)
            throw BacklogHostWriter.promotionRefused
        }
        guard let script else { throw ClientFailure(L10n.text("В приложении нет модуля бэклога.", "The backlog module is missing from the app.")) }
        // A section of another registered project belongs to that project in the ledger.
        let target = request.targetProject.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let owner = target.flatMap { name in state.projects.first { !$0.isRemoved && $0.name.lowercased() == name } } ?? project
        let result = try await BacklogHostWriter(script: script).update(request, project: project, ownerID: owner.id, hub: backlogHub, allowPromotion: provenance.isUserConfirmed)
        await recordBacklogDecision(projectID: request.projectID, action: request.status?.rawValue, title: result.title, origin: origin, allowed: true)
        guard let key = result.itemKey else { return result }
        let stored: Bool? = await autonomyIntake.commit { ledger in
            let item = result.workItem(existing: try await ledger.backlogWorkItem(key: key), projectID: owner.id, newStatus: request.status, note: request.detailsAppend,
                                       provenance: provenance, now: Date())
            if let item { try await ledger.upsertBacklogWorkItem(item) }
            return true
        }
        guard stored == true else {
            throw ClientFailure(L10n.text("Бэклог изменён, но решение не сохранено, поэтому задача всё ещё ждёт решения.",
                                          "The backlog was changed, but the decision was not stored, so the item still waits for one."))
        }
        if result.mode == "inbox" { backlogStore.inboxDecisionWasStored(self) }
        await refreshBacklog(owner.id, script: script)
        await backlogStore.refresh(projectID: owner.id, model: self, script: script)
        return result
    }

    /// Closes the item of a decision in its file, or asks the hub to. It never gets a status, so nothing can start it.
    @discardableResult
    func closeBacklogItem(_ entry: AutonomyBacklogDecisionEntry, resolution: String? = nil) async throws -> BacklogCloseResult {
        guard let project = project(entry.projectID), !project.isRemoved else {
            throw ClientFailure(L10n.text("Проект не найден.", "The project was not found."))
        }
        guard let script = autonomyBacklogGrooming.script else { throw ClientFailure(L10n.text("В приложении нет модуля бэклога.", "The backlog module is missing from the app.")) }
        let request = BacklogCloseRequest(item: entry.item.title, resolution: resolution, expectedContentHash: entry.item.contentHash, source: entry.item.source.isEmpty ? "auto" : entry.item.source)
        let result = try await BacklogHostCloser(script: script).close(request, project: project, ownerID: project.id, hub: backlogHub)
        await recordBacklogDecision(projectID: project.id, action: "close", title: result.title, origin: .userUI, allowed: true)
        await refreshBacklog(project.id, script: script)
        await backlogStore.refresh(projectID: project.id, model: self, script: script)
        return result
    }

    /// The status that counts for an item of a backlog file. A ledger that cannot be read confirms nothing.
    func resolveEffectiveBacklogStatus(projectID: UUID, source: String, section: String?, title: String, fileTag: AutonomyBacklogStatus?,
                                       fileChecked: Bool = false, currentContentHash: String?) async -> AutonomyBacklogStatus? {
        let key = AutonomyBacklogKey.itemKey(projectID: projectID, source: source, section: section, title: title)
        let item = try? await autonomyIntake.ledger.backlogWorkItem(key: key)
        return AutonomyBacklogWorkItem.effectiveStatus(fileTag: fileTag, fileChecked: fileChecked, currentContentHash: currentContentHash, ledgerItem: item)
    }

    private func recordBacklogDecision(projectID: UUID, action: String?, title: String, origin: BacklogStatusUpdateOrigin, allowed: Bool) async {
        let chatID: String? = if case .userCoordinatorTurn(let chatID, _) = origin { chatID } else { nil }
        let target = [action, CodingWorkerRedaction.redact(String(title.prefix(160)))].compactMap { $0 }.joined(separator: " ")
        let record = AgentCapabilityRecord(tool: BacklogHostWriter.tool, capability: .writeInProject, target: target, decision: allowed ? .allowed : .denied,
                                           requestID: UUID().uuidString, source: "autonomy", stage: allowed ? .completed : .requested, outcome: allowed ? .succeeded : nil,
                                           reason: allowed ? AgentCapabilityRecord.Reason.autonomyBacklogStatusUpdated : AgentCapabilityRecord.Reason.autonomyBacklogPromotionRefused)
        await capabilityLedger.record(CapabilityDecision(chatID: chatID, runID: nil, projectID: projectID, roleID: AgentRoleID.reader,
                                                         agent: "switchboard", record: record, audit: false))
    }
}
