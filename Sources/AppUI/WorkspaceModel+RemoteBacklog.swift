import AppCore
import AppTranscript
import Combine
import Foundation

/// Read-only cache of open structured backlog items across all projects (including projects with autonomy off)
/// so Web Overview can display backlog tasks as cards via the remote snapshot.
@MainActor final class BacklogOverviewStore: ObservableObject {
    @Published private(set) var snapshots: [UUID: BacklogHostSnapshot] = [:]

    var pollInterval: Duration = .seconds(300)
    var script = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/backlog.py")
    var listOverride: (@MainActor (Project) async throws -> BacklogHostSnapshot)?

    private var pollTask: Task<Void, Never>?
    private var readings: [UUID: UUID] = [:]

    func start(model: WorkspaceModel) {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self, weak model] in
            while !Task.isCancelled, let interval = self?.pollInterval {
                if let model { await self?.refreshAll(model: model) }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refreshAll(model: WorkspaceModel) async {
        let activeProjects = model.state.projects.filter { !$0.isRemoved }
        let activeIDs = Set(activeProjects.map(\.id))
        let pruned = snapshots.filter { activeIDs.contains($0.key) }
        if pruned != snapshots { snapshots = pruned }
        for project in activeProjects {
            await refresh(projectID: project.id, model: model)
            guard !Task.isCancelled else { return }
        }
    }

    func refresh(projectID: UUID, model: WorkspaceModel, script overrideScript: URL? = nil) async {
        guard let project = model.project(projectID), !project.isRemoved else {
            snapshots[projectID] = nil
            return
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
            guard !Task.isCancelled, readings[projectID] == reading,
                  model.project(projectID)?.isRemoved == false else { return }
            if snapshots[projectID]?.hash != snapshot.hash {
                snapshots[projectID] = snapshot
            }
        } catch {
            AppLog.remote.debug("Backlog overview read skipped for \(project.name, privacy: .private): \(error.localizedDescription, privacy: .private)")
        }
    }
}

/// The backlog autonomy on the web's Overview: the same cards as on the Mac, and the clicks that come back.
/// Reverting a build, full-access launches, pushing a local merge, and delivering an unverified branch stay on the Mac.
extension WorkspaceModel {
    /// Open structured backlog items for Web Overview cards, enriched with groomed effort/summary when available.
    func remoteBacklogItems(projectID: UUID) -> [RemoteBacklogItem] {
        guard let items = backlogOverview.snapshots[projectID]?.items, !items.isEmpty else { return [] }
        let groomingEntries = (autonomyBacklogGrooming.decisions + autonomyBacklogGrooming.groomerReady + autonomyBacklogGrooming.autoReadyLight)
            .filter { $0.projectID == projectID }
        var groomedByKey: [String: AutonomyBacklogDecisionEntry] = [:]
        for entry in groomingEntries { groomedByKey[entry.item.itemKey] = entry }
        var seenCounts: [String: Int] = [:]
        return items.map { item in
            let count = (seenCounts[item.itemKey] ?? 0) + 1
            seenCounts[item.itemKey] = count
            let uniqueID = count == 1 ? item.itemKey : "\(item.itemKey)#\(count)"
            let groomed = groomedByKey[item.itemKey].flatMap { $0.item.contentHash == item.contentHash ? $0 : nil }
            let summary = groomed?.spec?.summary ?? item.details
            let effort = item.effort ?? groomed?.spec?.effort
            return RemoteBacklogItem(
                id: uniqueID,
                title: item.title,
                details: summary,
                section: item.section,
                source: item.source.isEmpty ? "local" : item.source,
                readiness: item.readiness,
                effort: effort,
                file: item.file,
                pendingClose: item.pendingClose ? true : nil
            )
        }
    }
    func remoteBacklogCards(projectID: UUID) -> [RemoteBacklogCard] {
        let runtime = autonomyBacklogGrooming, language = L10n.language, other: AppLanguage = language == .russian ? .english : .russian
        let decisions = AutonomyDecisionItem.decisionItems(grooming: runtime, intake: autonomyIntake, projectID: projectID)
        let runs = AutonomyBacklogRunsView.items(model: self, executor: autonomyBacklogExecutor, projectID: projectID)
        func cards(_ language: AppLanguage) -> [RemoteBacklogCard] {
            decisions.map { remoteDecisionCard($0, language) } + runs.map { remoteRunCard($0, language) } + runtime.duplicateWarnings.filter { $0.projectID == projectID }.map {
                RemoteBacklogCard(id: "duplicate:" + $0.id, category: OverviewCategory.attention.rawValue, tag: L10n.text("Одинаковые названия", "Same titles", language: language),
                                  title: $0.title, detail: AutonomyDecisionsView.duplicateTitle(language: language),
                                  chips: $0.place.isEmpty ? [] : [$0.place], digest: "\($0.count)")
            }
        }
        return zip(cards(language), cards(other)).map { card, translation in
            var card = card
            card.translate(from: translation, other)
            card.error = runtime.remoteActionErrors[card.id].map { String($0.prefix(RemoteBacklogCard.textLimit)) }
            if runtime.remoteActionsUnderWay.contains(card.id) { card.busy = true }
            if card.chatID.flatMap(chat).flatMap({ remoteCanRestore($0, in: projectID) }) == true { card.canRestoreChat = true } else { card.chatID = nil }
            return card
        }
    }

    func remoteDecisionCard(_ item: AutonomyDecisionItem, _ language: AppLanguage) -> RemoteBacklogCard {
        let category = OverviewCategory.decisions.rawValue
        switch item {
        case .incident(let incident):
            let canResume = AutonomyIncidentsView.resumablePlanID(incident, in: self) != nil
            return RemoteBacklogCard(id: item.id, category: category, tag: AutonomyIncidentsView.tag(incident, language: language).title, title: AutonomyIncidentsView.title(incident.kind, language: language),
                                     detail: incident.detail ?? incident.code, digest: incident.state.rawValue, actions: canResume ? [.resume, .dismiss] : [.dismiss], chatID: incident.chatID)
        case .backlog(let entry, let isReady):
            let isProtected = entry.protection == .confirmedProtected
            let questions = (entry.spec?.decisionQuestions ?? []).map {
                let recommended = AutonomyDecisionsModalView.recommendedOption($0)
                return RemoteBacklogCard.Question(question: $0.question, options: $0.options, recommended: recommended, recommendation: recommended == nil ? $0.recommendation : nil)
            }
            let effort = entry.spec?.effort.map { [AutonomyDecisionsView.effortTitle($0, language: language)] } ?? []
            return RemoteBacklogCard(id: item.id, category: category, tag: isReady ? L10n.text("Готово к запуску", "Ready to start", language: language) : L10n.text("Нужно решение", "Needs a decision", language: language),
                                     title: entry.item.title, detail: entry.spec?.summary ?? entry.item.details, chips: AutonomyDecisionsView.badges(entry, language: language) + effort,
                                     questions: questions, digest: entry.item.contentHash, actions: [isProtected ? .coordinator : .approve, .postpone],
                                     batch: entry.protection == .clear && !questions.isEmpty && questions.allSatisfy { $0.recommended != nil } ? true : nil,
                                     reasonCode: isProtected ? AutonomyBacklogQuarantineReason.protectedPathsPredicted.rawValue : nil,
                                     matchedFiles: isProtected ? entry.protectedFiles : nil)
        }
    }

    func remoteRunCard(_ item: AutonomyBacklogRunsView.Item, _ language: AppLanguage) -> RemoteBacklogCard {
        typealias View = AutonomyBacklogRunsView
        let executor = autonomyBacklogExecutor, category = OverviewCategory(item).rawValue
        switch item {
        case .blocked(_, _, let blockers):
            return RemoteBacklogCard(id: item.id, category: category, tag: L10n.text("Автономия", "Autonomy", language: language), warns: true,
                                     title: AutonomyBlockerBanner.title(language: language),
                                     detail: blockers.map { $0.localizedDescription(language: language) }.joined(separator: "\n"), digest: "")
        case .notice(_, _, let notice):
            return RemoteBacklogCard(id: item.id, category: category, tag: L10n.text("Автономия", "Autonomy", language: language), warns: true,
                                     title: L10n.text("Готовые ветки ждут тебя", "Finished branches wait for you", language: language),
                                     detail: notice.localizedDescription(language: language), digest: "")
        case .active(let entry):
            // Without the hash the Mac could not tell which version the user confirms.
            let hash = entry.run == nil && entry.reason?.waitsForConfirmation == true ? executor.waiting.first { $0.itemKey == entry.id }?.contentHash : nil
            let run = entry.run
            let canStop = run.map { !$0.state.isPastPointOfNoReturn } ?? false
            let chips = [run?.branch, run?.deliveryMode == .fullCycle ? View.automaticDeliveryTitle(
                isSwitchboard: project(entry.projectID).map { $0.path == Bundle.main.bundlePath || ChatDirectory.supportsVerifyBuild(projectPath: $0.path) } ?? false,
                language: language) : nil].compactMap(\.self)
            let detail = Self.remoteActiveDetail(entry, language: language)
            return RemoteBacklogCard(id: item.id, category: category,
                                     tag: hash == nil ? View.stateTitle(run?.state ?? .queued, language: language) : L10n.text("Ждёт подтверждения", "Needs confirmation", language: language),
                                     warns: hash != nil ? true : nil, title: entry.title, detail: detail, chips: chips,
                                     digest: hash ?? run?.state.rawValue ?? "", actions: hash == nil ? [] : [.confirm],
                                     secondaryActions: canStop ? [.stop] : [],
                                     busy: run.map { executor.acting.contains($0.runID) } == true ? true : nil, chatID: run?.chatID,
                                     reasonCode: entry.reason == .yellowBranchesWaitForUser ? "yellowBranchesWaitForUser" : nil, sourceCode: run.flatMap(Self.remoteSourceCode))
        case .ready(let branch):
            let tree = branch.run.candidateTree, canDeliver = branch.canDeliver && branch.isVerified && tree != nil
            let chips = [
                branch.run.deliveryMode == .fullCycle ? View.automaticDeliveryTitle(isSwitchboard: branch.isSwitchboard, isWebOnly: branch.isWebOnly, language: language) : nil,
                branch.run.branch,
                branch.isStaleBase ? View.staleBaseTitle(language: language) : nil,
                branch.skippedReview ? View.skippedReviewTitle(language: language) : nil,
            ].compactMap(\.self)
            let detail = Self.remoteReadyDetail(branch, language: language)
            let isYellow = branch.run.isYellowBranch
            return RemoteBacklogCard(id: item.id, category: category, tag: View.verificationTitle(branch.isVerified, language: language),
                                     warns: !branch.isVerified || branch.run.source.isIncident && branch.run.awaitsYellowApproval ? true : nil, title: branch.title, detail: detail, chips: chips,
                                     digest: tree ?? branch.run.state.rawValue, actions: canDeliver ? [.deliver] : [],
                                     secondaryActions: [.discard],
                                     confirmation: canDeliver ? .init(title: View.confirmTitle(branch, language: language), message: View.confirmMessage(branch, language: language), button: View.confirmButton(branch, language: language)) : nil,
                                     busy: executor.acting.contains(branch.id) ? true : nil, chatID: branch.run.chatID,
                                     reasonCode: isYellow ? "yellowProtectedPaths" : branch.fastLaneDeferral?.reasonCode, matchedFiles: isYellow ? branch.run.yellowProtectedFiles : nil,
                                     diffURL: isYellow ? project(branch.run.projectID).flatMap { Self.remoteDiffURL(branch.run, repository: $0.path) } : nil,
                                     sourceCode: Self.remoteSourceCode(branch.run))
        case .unpushed(let merge):
            return RemoteBacklogCard(id: item.id, category: category, tag: L10n.text("Слито локально", "Merged locally", language: language), title: merge.title,
                                     detail: L10n.text("Ветка есть только на этом Mac. Отправь её там.", "The branch is only on this Mac. Push it there.", language: language), chips: [merge.branch], digest: merge.commit)
        case .stopped(let run):
            let (actions, secondary) = Self.remoteStoppedActions(run)
            let chips = Self.remoteStoppedChips(run, language: language)
            return RemoteBacklogCard(id: item.id, category: category, tag: View.stateTitle(run.state, language: language),
                                     warns: run.state == .quarantined && !run.source.isIncident ? nil : true, title: executor.title(of: run),
                                     detail: Self.remoteStoppedDetail(run, language: language), chips: chips,
                                     digest: Self.remoteStoppedDigest(run), actions: actions, secondaryActions: secondary,
                                     busy: executor.acting.contains(run.runID) ? true : nil, chatID: run.chatID,
                                     reasonCode: View.goesToCoordinator(run) ? run.quarantineReason?.rawValue : nil,
                                     matchedFiles: View.goesToCoordinator(run) ? executor.protectedFiles(of: run) : nil, sourceCode: Self.remoteSourceCode(run))
        }
    }

    private static func remoteSourceCode(_ run: AutonomyBacklogRun) -> String? { run.source.isIncident ? "self_healing" : nil }

    /// The change on GitHub, only when `origin` already has the branch: the app itself keeps unaccepted branches on this Mac.
    /// Reads files instead of running git, because every snapshot asks. A packed ref only means no link.
    static func remoteDiffURL(_ run: AutonomyBacklogRun, repository: String) -> String? {
        guard let branch = run.branch, [run.baseBranch, branch].allSatisfy({ $0.wholeMatch(of: /[A-Za-z0-9._\/-]+/) != nil && !$0.contains("..") }) else { return nil }
        let git = URL(fileURLWithPath: repository).appendingPathComponent(".git")
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: git.appendingPathComponent("refs/remotes/origin/" + branch).path, isDirectory: &isFolder), !isFolder.boolValue,
              let config = try? String(contentsOf: git.appendingPathComponent("config"), encoding: .utf8),
              // Only the owner and the name are taken, so a sign-in inside the address never leaves the Mac.
              let origin = config.firstMatch(of: /\[remote "origin"\][^\[]*?\n\s*url\s*=\s*(?:https:\/\/(?:[^\s\/@]+@)?github\.com\/|git@github\.com:|ssh:\/\/git@github\.com\/)([A-Za-z0-9-]+)\/([A-Za-z0-9._-]+)\s*(?:\n|$)/)
        else { return nil }
        let name = origin.2.hasSuffix(".git") ? origin.2.dropLast(4) : origin.2
        return "https://github.com/\(origin.1)/\(name)/compare/\(run.baseBranch)...\(branch)"
    }

    /// Plain-language status for an active or queued autonomous backlog run.
    private static func remoteActiveDetail(_ entry: AutonomyBacklogRunsView.ActiveEntry, language: AppLanguage) -> String? {
        typealias View = AutonomyBacklogRunsView
        var parts: [String] = []
        if let reason = entry.reason {
            parts.append(reason.localizedDescription(language: language))
        } else if let state = entry.run?.state {
            switch state {
            case .preparing:
                parts.append(L10n.text("Готовится изолированная рабочая копия и ветка.", "Preparing an isolated checkout and branch.", language: language))
            case .running:
                parts.append(L10n.text("Агент пишет код и запускает локальные проверки.", "The agent is writing code and running local checks.", language: language))
            case .queuedForVerify:
                parts.append(L10n.text("Код написан. Задача ждёт очереди на автоматическую проверку.", "Code is written. Waiting for its turn in automatic checks.", language: language))
            case .verifying:
                parts.append(L10n.text("Код написан. Идут сборка и тесты.", "Code is written. Running build and tests.", language: language))
            case .queuedForEvaluation:
                parts.append(L10n.text("Проверки прошли. Ждёт независимой проверки изменений.", "Checks passed. Waiting for independent review of the changes.", language: language))
            case .evaluating:
                parts.append(L10n.text("Проверки прошли. Идёт независимая проверка изменений.", "Checks passed. Running independent review of the changes.", language: language))
            case .awaitingWindow:
                parts.append(View.drainNote(language: language))
            case .installing:
                parts.append(L10n.text("Код проверен. Устанавливается новая сборка для наблюдения.", "Code verified. Installing the new build for observation.", language: language))
            case .restartIssued:
                parts.append(L10n.text("Перезапуск приложения в новую сборку.", "Restarting the app into the new build.", language: language))
            case .postRestartSoak:
                parts.append(L10n.text("Новая сборка запущена. Идёт наблюдение перед автоматической публикацией.", "The new build is running. Observing before automatic publication.", language: language))
            case .publishing:
                parts.append(L10n.text("Проверки пройдены. Изменения публикуются в main автоматически.", "Checks passed. Publishing changes to main automatically.", language: language))
            case .queued, .queuedCapacityWait:
                parts.append(L10n.text("Задача в очереди и начнётся автоматически, когда освободится слот.", "Queued and starts automatically when a slot is free.", language: language))
            case .queuedConflict:
                parts.append(L10n.text("Задача ждёт завершения другой задачи, которая меняет те же файлы.", "Waiting for another task that changes the same files.", language: language))
            case .queuedQuotaWait:
                parts.append(L10n.text("Задача ждёт восстановления лимита и продолжится автоматически.", "Waiting for quota to reset; it will continue automatically.", language: language))
            default:
                break
            }
        }
        if entry.run?.suppressHostClose == true {
            parts.append(View.keepsItemNote(language: language))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Plain-language status for a finished branch: whether code is verified, auto-merging, or why it waits.
    private static func remoteReadyDetail(_ branch: AutonomyBacklogExecutor.ReadyBranch, language: AppLanguage) -> String {
        typealias View = AutonomyBacklogRunsView
        var parts: [String] = []
        if !branch.canDeliver {
            parts.append(View.supersededTitle(language: language))
        } else if !branch.isVerified {
            parts.append(L10n.text("Код написан, но проверки не прошли или не закончились. Прими ветку на Mac или удали её.",
                                   "Code is written, but checks did not pass or finish. Deliver on the Mac or discard it.", language: language))
        } else if let reason = branch.run.unpublishedReason {
            parts.append(View.unpublishedReason(reason, language: language))
        } else if let wait = branch.mergeWait {
            parts.append(View.mergeWaitNote(wait, language: language))
        } else if let deferral = branch.fastLaneDeferral {
            parts.append(AutonomyBacklogExecutor.WaitReason.fastLaneDeferred(deferral).localizedDescription(language: language))
        } else if branch.run.deliveryMode == .fullCycle {
            parts.append(L10n.text("Код написан и проверен. Ветка сольётся и опубликуется автоматически.",
                                   "Code is written and verified. This branch merges and publishes automatically.", language: language))
        } else {
            parts.append(L10n.text("Код написан и проверен; ветка готова к слиянию.",
                                   "Code is written and verified; the branch is ready to merge.", language: language))
        }
        if branch.canDeliver, branch.isVerified, let summary = branch.run.evaluationSummary, !summary.isEmpty {
            parts.append(View.reviewNote(summary, language: language))
        }
        if let detail = branch.run.lastFailureDetail, !detail.isEmpty {
            parts.append(View.failureNote(detail, language: language))
        }
        return parts.joined(separator: "\n")
    }

    private static let policyBlockedPublishReasons: Set<AutonomyBacklogQuarantineReason> = [
        .protectedPathsPredicted, .protectedPathViolation, .cloneTampered, .unsafeFiles, .directChangelogEdit,
    ]

    private static func remoteStoppedActions(_ run: AutonomyBacklogRun) -> (primary: [RemoteBacklogCard.Action], secondary: [RemoteBacklogCard.Action]) {
        switch run.state {
        case .publishedClosePending:
            return ([.closePending], [])
        case .installedUnpublished:
            return run.revertNonce == nil ? ([.retryPublish], [.discard]) : ([], [])
        case .quarantined:
            if AutonomyBacklogRunsView.goesToCoordinator(run) {
                return ([.coordinator], [.discard])
            }
            return ([AutonomyBacklogRunsView.isFixAndMerge(run) ? .fixMerge : .retry], [.discard])
        case .cancelled:
            return ([.retry], [.discard])
        default:
            return ([], [])
        }
    }

    private static func remoteStoppedChips(_ run: AutonomyBacklogRun, language: AppLanguage) -> [String] {
        var chips: [String] = []
        if run.state == .quarantined {
            chips.append(run.clonePath != nil
                ? L10n.text("Код в рабочей копии", "Code in checkout", language: language)
                : L10n.text("Код не написан", "No code written", language: language))
        }
        if let branch = run.branch, !branch.isEmpty { chips.append(branch) }
        if run.isSupersededContent { chips.append(AutonomyBacklogRunsView.supersededTitle(language: language)) }
        return chips
    }

    /// Plain-language status for a stopped run: why it failed or cannot be published, plus error/review details.
    private static func remoteStoppedDetail(_ run: AutonomyBacklogRun, language: AppLanguage) -> String {
        typealias View = AutonomyBacklogRunsView
        var parts = [View.stopReason(run, language: language)]
        if run.state == .quarantined, let reason = run.quarantineReason, policyBlockedPublishReasons.contains(reason) {
            parts.append(L10n.text("Изменения нельзя опубликовать автоматически.", "These changes cannot be published automatically.", language: language))
        }
        if let detail = run.lastFailureDetail, !detail.isEmpty {
            parts.append(View.failureNote(detail, language: language))
        }
        if run.state == .quarantined, let summary = run.evaluationSummary, !summary.isEmpty {
            parts.append(View.reviewNote(summary, language: language))
        }
        if run.state == .installedUnpublished, run.suppressHostClose {
            parts.append(View.keepsItemNote(language: language))
        }
        return parts.joined(separator: "\n")
    }

    private static func remoteStoppedDigest(_ run: AutonomyBacklogRun) -> String {
        [run.state.rawValue, run.quarantineReason?.rawValue ?? run.unpublishedReason ?? "", run.revertNonce == nil ? "" : "reverting"]
            .filter { !$0.isEmpty }.joined(separator: ":")
    }

    /// A click counts only for a card that the Mac would show now, in the version that the user saw, with an action that it offers.
    func runRemoteBacklogAction(_ command: RemoteCommand, _ control: RemoteControl) async throws -> String {
        let runtime = autonomyBacklogGrooming
        if await isIncidentAlreadyDismissed(command, control) { return "submitted" }
        guard let id = control.card, !id.isEmpty, command.chat == RemoteControl.backlogChatPrefix + id, let action = control.cardAction.flatMap(RemoteBacklogCard.Action.init),
              let project = state.projects.first(where: { $0.id.uuidString == command.project && !$0.isRemoved }), state.remoteProjectIDs.contains(command.project),
              let card = remoteBacklogCards(projectID: project.id).first(where: { $0.id == id }), card.digest == control.digest,
              (card.actions + (card.secondaryActions ?? [])).contains(action.rawValue), card.busy != true else { throw RemoteFailure.invalidCommand }
        let work = try remoteBacklogWork(id, action, control, project: project.id)
        runtime.remoteActionErrors[id] = nil
        runtime.remoteActionsUnderWay.insert(id)
        let finish = { @MainActor (error: Error?) in
            runtime.remoteActionsUnderWay.remove(id)
            runtime.remoteActionErrors[id] = error?.localizedDescription
        }
        AppLog.remote.notice("Remote client acts on a backlog card: \(action.rawValue, privacy: .public)")
        // A delivery or publish builds and checks for minutes; the card reports its end.
        if action == .deliver || action == .retryPublish {
            Task { do { try await work(); finish(nil) } catch { finish(error) } }
            return "submitted"
        }
        do { try await work(); finish(nil) } catch {
            finish(error)
            // Most likely the file has changed, so the web shows an old state.
            reconcileAutonomyBacklogGrooming()
            throw RemoteFailure.invalidCommand
        }
        return "submitted"
    }

    /// A repeated dismissal: the card is gone because the user already hid this incident.
    private func isIncidentAlreadyDismissed(_ command: RemoteCommand, _ control: RemoteControl) async -> Bool {
        guard control.cardAction == RemoteBacklogCard.Action.dismiss.rawValue, let card = control.card, command.chat == RemoteControl.backlogChatPrefix + card,
              card.hasPrefix("incident:"), let id = UUID(uuidString: String(card.dropFirst("incident:".count))),
              state.remoteProjectIDs.contains(command.project), state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }) else { return false }
        await autonomyIntake.settle()
        guard !autonomyIntake.incidents.contains(where: { $0.id == id }), let incident = try? await autonomyIntake.ledger.incident(id) else { return false }
        return incident.projectID?.uuidString == command.project && incident.state == .ignored
    }

    /// The source of a decision that waits in `project`, for the web client that opens it. `item` is the item's key or its card's ID.
    func remoteBacklogDetail(project: UUID, item: String) -> RemoteBacklogDetail {
        let entries = autonomyBacklogGrooming.decisions + autonomyBacklogGrooming.groomerReady
        guard let entry = entries.first(where: { $0.projectID == project && [$0.id, AutonomyDecisionItem.backlog($0, isReady: false).id].contains(item) }) else { return RemoteBacklogDetail(project: project.uuidString, item: item) }
        return RemoteBacklogDetail(project: project.uuidString, item: item, summary: entry.spec?.summary, sourceText: entry.item.details, section: entry.item.section,
                                   file: entry.item.file.map(Self.remoteUnsentText), predictedFiles: entry.spec?.predictedFiles ?? [], protectedFiles: entry.protectedFiles)
    }

    private func remoteBacklogWork(_ id: String, _ action: RemoteBacklogCard.Action, _ control: RemoteControl, project: UUID) throws -> @MainActor () async throws -> Void {
        let executor = autonomyBacklogExecutor
        if let decision = AutonomyDecisionItem.decisionItems(grooming: autonomyBacklogGrooming, intake: autonomyIntake, projectID: project).first(where: { $0.id == id }) {
            switch (decision, action) {
            case (.backlog(let entry, _), .approve), (.backlog(let entry, _), .coordinator):
                let note = try Self.remoteDecisionNote(entry.spec?.decisionQuestions ?? [], answers: control.answers, input: control.input)
                if action == .approve { return { try await self.decideBacklogItem(entry, .ready, detailsAppend: note) } }
                return { _ = try await self.runBacklogItemViaCoordinator(entry, note: note) }
            case (.backlog(let entry, _), .postpone): return { try await self.decideBacklogItem(entry, .deferred) }
            case (.incident(let incident), .resume):
                guard let plan = AutonomyIncidentsView.resumablePlanID(incident, in: self) else { throw RemoteFailure.invalidCommand }
                return { try AutonomyIncidentsView.resumePlan(plan, in: self) }
            case (.incident(let incident), .dismiss):
                return {
                    self.autonomyIntake.dismiss(incident.id)
                    await self.autonomyIntake.settle()
                    guard !self.autonomyIntake.incidents.contains(where: { $0.id == incident.id }) else {
                        throw ClientFailure(L10n.text("Не удалось скрыть сбой. Попробуй ещё раз.", "Could not dismiss the incident. Try again."))
                    }
                }
            default: throw RemoteFailure.invalidCommand
            }
        }
        switch (AutonomyBacklogRunsView.items(model: self, executor: executor, projectID: project).first { $0.id == id }, action) {
        case (.active(let entry)?, .confirm): return { try await executor.confirmWaitingItem(entry.id) }
        case (.active(let entry)?, .stop):
            guard let run = entry.run, !run.state.isPastPointOfNoReturn else { throw RemoteFailure.invalidCommand }
            return { await executor.stopRun(run.runID) }
        case (.ready(let branch)?, .deliver): return { try await AutonomyBacklogRunsView.deliver(branch, confirmed: true, executor: executor) }
        case (.ready(let branch)?, .discard): return { try await executor.discardRun(branch.id) }
        case (.stopped(let run)?, .retry): return { try await executor.retryRun(run.runID) }
        case (.stopped(let run)?, .fixMerge): return { _ = try await executor.fixAndMergeWithAgent(run.runID, openChat: false) }
        case (.stopped(let run)?, .coordinator): return { _ = try await executor.routeQuarantinedRunToCoordinator(run.runID) }
        case (.stopped(let run)?, .closePending): return { try await executor.closeBacklogItemPending(run.runID) }
        case (.stopped(let run)?, .retryPublish): return { try await executor.retryUnpublishedPublish(run.runID) }
        case (.stopped(let run)?, .discard): return { try await executor.discardRun(run.runID) }
        default: throw RemoteFailure.invalidCommand
        }
    }

    /// The English marker that the Mac's review writes too, with the user's own words at the end. Nothing is filled in for the user:
    /// a question with options that has neither a choice nor an answer in words is refused.
    static func remoteDecisionNote(_ questions: [AutonomyDecisionQuestion], answers: [Int]?, input: String?) throws -> String? {
        let answers = answers ?? [], own = (input ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard answers.count <= questions.count, own.count <= RemoteBacklogCard.answerLimit else { throw RemoteFailure.invalidCommand }
        var chosen: [Int: Int] = [:]
        for (index, question) in questions.enumerated() where !question.options.isEmpty {
            let answer = answers.indices.contains(index) ? answers[index] : -1
            guard question.options.indices.contains(answer) || (answer == -1 && !own.isEmpty) else { throw RemoteFailure.invalidCommand }
            if answer != -1 { chosen[index] = answer }
        }
        let unrecommended = questions.map { AutonomyDecisionQuestion(question: $0.question, options: $0.options) }
        let note = AutonomyDecisionsModalView.decisionNote(unrecommended, answers: chosen, language: .english)
        return own.isEmpty ? note : (note.map { $0 + "; " } ?? "Decision: ") + own
    }
}
