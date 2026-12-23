import AgentContract
import ContextCore
import Foundation

/// Runs the actions the user starts on project cards, from the Mac and from the web (PERMISSIONS.md section 4).
/// Each request is saved before anything runs and is never repeated by itself. A project's scripts run one at a time, and so
/// do the actions of its handler chat: the chat's own queue would join several messages into one turn.
@MainActor final class OverviewActionCenter {
    typealias ScriptRunner = @Sendable (Project, AgentPermissionProfile, OverviewActionScript.Request) async -> OverviewActionScript.Outcome
    private struct Lane: Hashable { let project: UUID, handler: Bool }
    private struct Failure: Error { let message: String }
    /// The browser profile that a project's handler chats pass on.
    nonisolated static let profileName = "Overview handler"

    private unowned let model: DeskModel
    private var lanes: Set<Lane> = []
    /// Replaced by tests.
    var runScript: ScriptRunner = OverviewActionCenter.runInsideBoundary
    var poll: Duration = .seconds(1)

    init(model: DeskModel) { self.model = model }

    var records: [OverviewActionRecord] { model.state.overviewActions ?? [] }
    var isWorking: Bool { records.contains { $0.state.isActive } }
    func record(of card: String, in project: UUID) -> OverviewActionRecord? { records.first { $0.projectID == project && $0.cardID == card } }

    // MARK: Requests

    /// Returns when the request is saved; the card's record shows what happens next.
    func submit(_ request: OverviewActionRequest, remote: Bool, bodyVisible: Bool) async throws(OverviewActionRequest.Refusal) {
        // The decision needs the newest data, not the data the page was drawn from.
        await model.projectOverviews.reread()
        guard !model.shuttingDown, let project = model.overviewModuleProjects.first(where: { $0.id == request.projectID }),
              let snapshot = model.projectOverviews.snapshots[project.id] else { throw .unavailable }
        let (_, action) = try request.resolve(cards: snapshot.cards, records: records, hasScript: project.overview?.actionScript != "",
                                              remote: remote, bodyVisible: bodyVisible)
        let previous = records
        let record = OverviewActionRecord(request, action: action, remote: remote)
        store(records.filter { $0.projectID != project.id || $0.cardID != request.cardID } + [record])
        do { try await model.store.save(model.state) } catch {
            store(records.filter { $0.id != record.id } + previous.filter { $0.projectID == project.id && $0.cardID == request.cardID })
            throw .notSaved
        }
        drain(Lane(project: project.id, handler: record.usesHandler))
    }

    /// The user checked an unconfirmed action, or takes back one that has not started.
    @discardableResult func unlock(_ id: String) -> Bool {
        guard let record = records.first(where: { $0.id == id }), record.state != .running else { return false }
        store(records.filter { $0.id != id })
        model.persist()
        return true
    }

    /// Drops finished actions whose card is gone or has changed: the project's data now shows the result.
    func reconcile() {
        let kept = records.filter { record in
            guard !record.state.isActive else { return true }
            guard model.project(record.projectID) != nil else { return false }
            guard let snapshot = model.projectOverviews.snapshots[record.projectID], snapshot.overview != nil else { return true }
            return snapshot.cards.contains { $0.id == record.cardID && $0.digest == record.digest }
        }
        guard kept != records else { return }
        store(kept)
        model.persist()
    }

    /// Once at launch, before the project data is read.
    func recoverAfterRestart() {
        guard isWorking else { return }
        store(records.map { var record = $0; record.recoverAfterRestart(); return record })
        model.persist()
    }

    private func store(_ records: [OverviewActionRecord]) {
        model.state.overviewActions = records.isEmpty ? nil : records
        model.refreshDockBadge()
    }
    private func update(_ id: String, _ change: (inout OverviewActionRecord) -> Void) {
        store(records.map { record in
            var record = record
            if record.id == id { change(&record) }
            return record
        })
    }
    private func finish(_ id: String, _ state: OverviewActionRecord.State, _ message: String) {
        update(id) { $0.state = state; $0.message = String(message.prefix(600)) }
        model.persist()
        reconcile()
    }

    // MARK: Running

    private func drain(_ lane: Lane) {
        guard lanes.insert(lane).inserted else { return }
        // The action must not outlive the model it reports to.
        Task { [model] in
            while !model.shuttingDown, let next = records.first(where: { $0.projectID == lane.project && $0.usesHandler == lane.handler && $0.state == .waiting }) {
                await perform(next.id)
            }
            lanes.remove(lane)
        }
    }

    private func perform(_ id: String) async {
        do {
            guard let project = records.first(where: { $0.id == id }).flatMap({ model.project($0.projectID) }) else { return store(records.filter { $0.id != id }) }
            let usesHandler = records.first { $0.id == id }?.usesHandler == true
            // Creating the chat or waiting for it may take long, so the card is compared again right before the start.
            let chat = usesHandler ? try await readyHandler(project) : nil
            if usesHandler { await model.projectOverviews.reread() }
            guard !model.shuttingDown, let (record, card, action) = try current(id) else { return }
            update(id) { $0.state = .running; $0.chatID = chat?.id }
            do { try await model.store.save(model.state) } catch { throw Failure(message: OverviewActionRequest.Refusal.notSaved.message) }
            guard !model.shuttingDown else { return }
            let problem = if let chat { try await deliver(record, card, action, project, chat) } else { try await run(record, project) }
            // A quit during the action leaves it running; the next launch reports it as not confirmed.
            guard !model.shuttingDown else { return }
            await model.projectOverviews.reread()
            // A changed or missing card is the confirmation; `reconcile` then drops the record.
            finish(id, .notConfirmed, problem)
        } catch {
            finish(id, .failed, (error as? Failure)?.message ?? error.localizedDescription)
        }
    }

    /// Nil when the request was taken back or its card is gone.
    private func current(_ id: String) throws -> (OverviewActionRecord, ProjectOverview.Card, ProjectOverview.Action)? {
        guard let record = records.first(where: { $0.id == id && $0.state == .waiting }) else { return nil }
        guard model.overviewModuleProjects.contains(where: { $0.id == record.projectID }) else { throw Failure(message: OverviewActionRequest.Refusal.unavailable.message) }
        guard let card = model.projectOverviews.snapshots[record.projectID]?.cards.first(where: { $0.id == record.cardID }) else {
            store(records.filter { $0.id != id }); model.persist()
            return nil
        }
        guard card.digest == record.digest, let action = card.actions.first(where: { $0.id == record.actionID }) else {
            // The refusal belongs to the card the user sees now, or `reconcile` would hide it at once.
            update(id) { $0.digest = card.digest }
            throw Failure(message: OverviewActionRequest.Refusal.cardChanged.message)
        }
        return (record, card, action)
    }

    /// Returns what to tell the user if the card stays the same.
    private func run(_ record: OverviewActionRecord, _ project: Project) async throws -> String {
        let role = project.jobRole(model.roleCatalog)
        let outcome = await runScript(project, role.profile(for: project, sharedRoots: model.sharedRoots),
                                      .init(requestID: record.id, cardID: record.cardID, actionID: record.actionID, input: record.input))
        await log(record, project, role, outcome)
        switch outcome {
        case .succeeded: return L10n.text("Скрипт завершился без ошибки, но карточка не изменилась. Проверь результат.",
                                          "The script finished without an error, but the card did not change. Check the result.")
        case .unknown(let message): return message + " " + L10n.text("Проверь результат: Switchboard его не повторит.", "Check the result: Switchboard will not repeat it.")
        case .failed(let message), .notStarted(let message): throw Failure(message: message)
        }
    }

    private func log(_ record: OverviewActionRecord, _ project: Project, _ role: AgentRole, _ outcome: OverviewActionScript.Outcome) async {
        let started: Bool, result: AgentCapabilityRecord.Outcome?
        switch outcome {
        case .succeeded: (started, result) = (true, .succeeded)
        case .failed: (started, result) = (true, .failed)
        case .unknown: (started, result) = (true, .unknown)
        case .notStarted: (started, result) = (false, nil)
        }
        let entry = AgentCapabilityRecord(tool: "overview_action", capability: .shell,
                                          target: (project.overview?.actionScript ?? OverviewModule.defaultActionScript) + " " + record.actionID,
                                          decision: started ? .allowed : .denied, requestID: record.id,
                                          source: record.remote == true ? "overviewWeb" : "overviewMac", stage: started ? .completed : .requested,
                                          outcome: result, reason: started ? "overviewAction" : "overviewActionRefused")
        await model.capabilityLedger.record(CapabilityDecision(chatID: nil, runID: nil, projectID: project.id, roleID: role.id, agent: "switchboard",
                                                               record: entry, audit: false))
    }

    private nonisolated static func runInsideBoundary(_ project: Project, _ profile: AgentPermissionProfile,
                                                      _ request: OverviewActionScript.Request) async -> OverviewActionScript.Outcome {
        switch OverviewActionScript.prepare(project: project, profile: profile, helper: ExternalSandboxHelper.bundled(), resources: Bundle.main.resourceURL) {
        case .failure(let refusal): .notStarted(refusal.message)
        case .success(let script): await script.run(request)
        }
    }

    // MARK: Handler chat

    func handlerChat(of project: UUID) -> Chat? {
        model.state.chats.filter { $0.projectID == project && $0.isOverviewHandler && !$0.isArchived }.max { $0.updated < $1.updated }
    }

    private func deliver(_ record: OverviewActionRecord, _ card: ProjectOverview.Card, _ action: ProjectOverview.Action,
                         _ project: Project, _ chat: Chat) async throws -> String {
        let text = OverviewHandlerMessage.text(record, card: card, action: action, dataFile: project.overview?.resolvedDataFile ?? "")
        let choice = try selection(project, chat.nativeSession?.connection ?? .unregistered)
        let outcome = await model.deliver(text: text, project: project, threadID: chat.id, localID: "local-user:overview:" + record.id,
                                          selectedModel: choice.model, selectedEffort: choice.effort)
        AppLog.delivery.notice("Overview action \(record.id, privacy: .public) to handler chat \(chat.id, privacy: .public): \(String(describing: outcome), privacy: .public)")
        switch outcome {
        case .rejected:
            throw Failure(message: L10n.text("Сообщение обработчику не отправлено. Ничего не сделано.", "The message was not sent to the handler. Nothing was done.")
                          + (model.error.map { " " + $0 } ?? ""))
        case .unknown:
            return L10n.text("Неизвестно, получил ли обработчик сообщение. Открой чат и проверь: Switchboard его не повторит.",
                             "It is unknown whether the handler got the message. Open the chat and check: Switchboard will not repeat it.")
        case .accepted, .queued: await untilIdle(chat.id)
        }
        let after = model.chat(chat.id)
        let summary = after?.recap.map { " " + $0 } ?? ""
        return (after?.lastTurnFailed == true
            ? L10n.text("Ход обработчика завершился с ошибкой.", "The handler's turn ended with an error.")
            : L10n.text("Обработчик закончил, но карточка не изменилась.", "The handler finished, but the card did not change.")) + summary
    }

    /// The turn, its background work, its approvals and its parked tabs are over. Two looks in a row, because "Done" on a
    /// parked tab starts the next turn a moment after the tab leaves the list.
    private func untilIdle(_ id: String) async {
        var quiet = 0
        while quiet < 2, !model.shuttingDown {
            quiet = isIdle(id) ? quiet + 1 : 0
            if quiet < 2 { try? await Task.sleep(for: poll) }
        }
    }
    private func isIdle(_ id: String) -> Bool {
        let run = model.runs[id] ?? ChatRunState()
        return !run.running && !run.sending && !model.pending.contains { $0.threadID == id } && !model.backgroundWorkChatIDs.contains(id)
            && (run.queuePaused || !model.queuedMessages.contains { $0.threadID == id }) && model.chat(id)?.limitResume?.isArmed != true
            && !model.browserAssist.items.contains { $0.chatID == id && $0.tab.state == ParkedTab.waiting }
    }

    /// The project's idle handler chat; a new one when there is none, it was archived, or the settings now name another agent.
    private func readyHandler(_ project: Project) async throws -> Chat {
        let existing = handlerChat(of: project.id)
        let agent = try agent(project, existing)
        if !model.agentState(agent).connected, !model.traits(agent).contains(.connectsAtLaunch) { await model.connect(agent) }
        guard model.agentState(agent).connected, model.agentState(agent).authenticated else {
            throw Failure(message: L10n.text("Агент \(model.agentName(agent)) не подключён или не выполнен вход. Ничего не сделано.",
                                             "\(model.agentName(agent)) is not connected or not signed in. Nothing was done."))
        }
        if let existing, existing.nativeSession?.connection == agent {
            await untilIdle(existing.id)
            if let chat = model.chat(existing.id), !chat.isArchived { return chat }
        }
        let created = try await createHandler(project, agent)
        if let existing, model.canDeleteChat(existing.id), model.chat(existing.id)?.isArchived == false { await model.archiveChats([existing.id]) }
        return created
    }

    private func agent(_ project: Project, _ existing: Chat?) throws -> AgentConnectionID {
        let chosen: AgentConnectionID? = if let name = project.overview?.handlerAgent { model.agentIDs.first { $0.agent.rawValue == name } }
            else if let current = existing?.nativeSession?.connection, model.isRegistered(current) { current }
            else if let standard = model.state.defaultConnection, model.isRegistered(standard) { standard }
            else { model.agentIDs.first { model.agentState($0).installed } ?? model.agentIDs.first }
        guard let chosen else { throw Failure(message: L10n.text("Агент обработчика не найден.", "The handler's agent was not found.")) }
        return chosen
    }

    private func selection(_ project: Project, _ agent: AgentConnectionID) throws -> (model: String, effort: String) {
        let choice = project.overview?.handlerAgent == agent.agent.rawValue ? project.overview?.handler : nil
        if case .invalid(let failure) = model.validateHandoffModelSelection(agent: agent, model: choice?.model, effort: choice?.effort, project: project.id,
                                                                            allowDeferredSessionDiscovery: true) {
            throw Failure(message: failure.localizedDescription)
        }
        return model.resolveValidatedHandoffModelAndEffort(agent: agent, model: choice?.model, effort: choice?.effort, project: project.id)
    }

    /// The chat follows the project's chat role and add-ons like any new chat of the project; it gets nothing more.
    private func createHandler(_ project: Project, _ agent: AgentConnectionID) async throws -> Chat {
        guard let client = model.client(agent) else { throw ConversationIdentity.unavailable }
        let choice = try selection(project, agent), role = project.chatRole(model.roleCatalog)
        let permissions = role.profile(for: project, addOns: DeskModel.projectAddOns(project), sharedRoots: model.sharedRoots)
        let descriptor = model.agentState(agent).descriptor
        if let support = descriptor?.permissions, !support.unmet(permissions).isEmpty {
            throw Failure(message: L10n.text("Агент \(model.agentName(agent)) не поддерживает роль чатов проекта.", "\(model.agentName(agent)) does not support the project's chat role."))
        }
        let usesBrowser = model.state.browserEnabled == true && descriptor?.capabilities.contains(.browserProfiles) == true
        let profile = usesBrowser ? try await inheritedProfile(project, agent) : nil
        let id = UUID().uuidString
        let chrome = try await UserChromeControl.shared.grant(chat: id, projectRoot: project.path,
            allowed: model.state.userChromeEnabled != false && permissions.effective.browser == .appAndUserChrome)
        let mail = try await MailBroker.shared.grant(chat: id, connectors: permissions.effective.connectors, scheduled: false)
        let session = try await client.createSession(projectPath: project.path, permissions: permissions, model: choice.model, route: .direct,
                                                     browserProfile: profile, userChromeGrant: chrome, mailGrant: mail,
                                                     chatDirectory: model.initialChatDirectoryArguments(id: id, agent: agent, projectPath: project.path, projectName: project.name, permissions: permissions, roleID: role.id))
        guard ConversationIdentity.appID(for: session.nativeID, in: model.state, connection: session.connection) == nil else { throw ConversationIdentity.invalidStorage }
        var chat = Chat(session: session, projectID: project.id, title: L10n.text("Обработчик карточек", "Card handler"), model: choice.model)
        chat.id = id; chat.effort = choice.effort; chat.route = .direct; chat.inheritsProjectAccess = true; chat.overviewHandler = true
        model.state.chats.append(chat)
        model.tokenTotals[id] = .zero
        try await model.store.save(model.state)
        model.loadedThreads.insert(id)
        if usesBrowser, profile == nil {
            // Without the name the next handler chat starts with an empty browser; this chat still works.
            do { try await Task.detached { try BrowserProfileStore().rename(session: session, name: Self.profileName) }.value }
            catch { AppLog.browser.error("Handler browser profile was not named: \(error.localizedDescription, privacy: .public)") }
        }
        return chat
    }

    private func inheritedProfile(_ project: Project, _ agent: AgentConnectionID) async throws -> AgentBrowserProfile? {
        let earlier = model.state.chats.filter { $0.projectID == project.id && $0.isOverviewHandler }.compactMap(\.nativeSession)
        let path = project.path, runtime = Bundle.main.resourceURL?.appendingPathComponent("BrowserRuntime")
        return try await Task.detached {
            try BrowserProfileStore().handOver(name: Self.profileName, project: path, connection: agent, owners: earlier) {
                guard let runtime else { throw BrowserProfileError.closeFirst }
                try BrowserProfileControl.verifyClosed(environment: $0, runtime: runtime)
            }
        }.value
    }
}
