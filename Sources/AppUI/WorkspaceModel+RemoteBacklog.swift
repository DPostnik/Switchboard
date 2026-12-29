import AppCore
import AppTranscript
import Foundation

/// The backlog autonomy on the web's Overview: the same cards as on the Mac, and the clicks that come back.
/// Discarding, reverting, full-access launches and the delivery of a branch nobody checked stay on the Mac.
extension WorkspaceModel {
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

    private func remoteDecisionCard(_ item: AutonomyDecisionItem, _ language: AppLanguage) -> RemoteBacklogCard {
        let category = OverviewCategory.decisions.rawValue
        switch item {
        case .incident(let incident):
            let canResume = AutonomyIncidentsView.resumablePlanID(incident, in: self) != nil
            return RemoteBacklogCard(id: item.id, category: category, tag: AutonomyIncidentsView.tag(incident, language: language).title, title: AutonomyIncidentsView.title(incident.kind, language: language),
                                     detail: incident.detail ?? incident.code, digest: incident.state.rawValue, actions: canResume ? [.resume] : [], chatID: incident.chatID)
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
                                     batch: entry.protection == .clear && !questions.isEmpty && questions.allSatisfy { $0.recommended != nil } ? true : nil)
        }
    }

    private func remoteRunCard(_ item: AutonomyBacklogRunsView.Item, _ language: AppLanguage) -> RemoteBacklogCard {
        typealias View = AutonomyBacklogRunsView
        let executor = autonomyBacklogExecutor, category = OverviewCategory(item).rawValue
        switch item {
        case .blocked(_, _, let blockers):
            return RemoteBacklogCard(id: item.id, category: category, tag: L10n.text("Автономия", "Autonomy", language: language), title: AutonomyBlockerBanner.title(language: language),
                                     detail: blockers.map { $0.localizedDescription(language: language) }.joined(separator: "\n"), digest: "")
        case .notice(_, _, let notice):
            return RemoteBacklogCard(id: item.id, category: category, tag: L10n.text("Автономия", "Autonomy", language: language),
                                     title: L10n.text("Готовые ветки ждут тебя", "Finished branches wait for you", language: language), detail: notice.localizedDescription(language: language), digest: "")
        case .active(let entry):
            // Without the hash the Mac could not tell which version the user confirms.
            let hash = entry.run == nil && entry.reason?.waitsForConfirmation == true ? executor.waiting.first { $0.itemKey == entry.id }?.contentHash : nil
            return RemoteBacklogCard(id: item.id, category: category, tag: hash == nil ? View.stateTitle(entry.run?.state ?? .queued, language: language) : L10n.text("Ждёт подтверждения", "Needs confirmation", language: language),
                                     title: entry.title, detail: entry.reason?.localizedDescription(language: language), digest: hash ?? "", actions: hash == nil ? [] : [.confirm],
                                     busy: entry.run.map { executor.acting.contains($0.runID) } == true ? true : nil, chatID: entry.run?.chatID)
        case .ready(let branch):
            let tree = branch.run.candidateTree, canDeliver = branch.canDeliver && branch.isVerified && tree != nil
            let chips = [branch.run.branch, branch.isStaleBase ? View.staleBaseTitle(language: language) : nil, branch.skippedReview ? View.skippedReviewTitle(language: language) : nil].compactMap(\.self)
            let detail = !branch.canDeliver ? View.supersededTitle(language: language) : branch.run.unpublishedReason.map { View.unpublishedReason($0, language: language) }
                ?? (canDeliver ? branch.run.evaluationSummary : L10n.text("Проверки не прошли или не закончились. Прими ветку на Mac.", "The checks did not pass or did not finish. Deliver the branch on the Mac.", language: language))
            return RemoteBacklogCard(id: item.id, category: category, tag: View.verificationTitle(branch.isVerified, language: language),
                                     warns: branch.isVerified ? nil : true, title: branch.title, detail: detail, chips: chips,
                                     digest: tree ?? "", actions: canDeliver ? [.deliver] : [],
                                     confirmation: canDeliver ? .init(title: View.confirmTitle(branch, language: language), message: View.confirmMessage(branch, language: language), button: View.confirmButton(branch, language: language)) : nil,
                                     busy: executor.acting.contains(branch.id) ? true : nil, chatID: branch.run.chatID)
        case .unpushed(let merge):
            return RemoteBacklogCard(id: item.id, category: category, tag: L10n.text("Слито локально", "Merged locally", language: language), title: merge.title,
                                     detail: L10n.text("Ветка есть только на этом Mac. Отправь её там.", "The branch is only on this Mac. Push it there.", language: language), chips: [merge.branch], digest: merge.commit)
        case .stopped(let run):
            let actions: [RemoteBacklogCard.Action] = run.state == .quarantined
                && (run.quarantineReason == .protectedPathsPredicted || run.quarantineReason == .protectedPathViolation)
                ? [.coordinator] : (run.state.isRetryable ? [.retry] : [])
            return RemoteBacklogCard(id: item.id, category: category, tag: View.stateTitle(run.state, language: language), title: executor.title(of: run), detail: View.stopReason(run, language: language),
                                     chips: run.isSupersededContent ? [View.supersededTitle(language: language)] : [], digest: run.state.rawValue, actions: actions,
                                     busy: executor.acting.contains(run.runID) ? true : nil, chatID: run.chatID)
        }
    }

    /// A click counts only for a card that the Mac would show now, in the version that the user saw, with an action that it offers.
    func runRemoteBacklogAction(_ command: RemoteCommand, _ control: RemoteControl) async throws -> String {
        let runtime = autonomyBacklogGrooming
        guard let id = control.card, !id.isEmpty, command.chat == RemoteControl.backlogChatPrefix + id, let action = control.cardAction.flatMap(RemoteBacklogCard.Action.init),
              let project = state.projects.first(where: { $0.id.uuidString == command.project && !$0.isRemoved }), state.remoteProjectIDs.contains(command.project),
              let card = remoteBacklogCards(projectID: project.id).first(where: { $0.id == id }), card.digest == control.digest,
              card.actions.contains(action.rawValue), card.busy != true else { throw RemoteFailure.invalidCommand }
        let work = try remoteBacklogWork(id, action, control, project: project.id)
        runtime.remoteActionErrors[id] = nil
        runtime.remoteActionsUnderWay.insert(id)
        let finish = { @MainActor (error: Error?) in
            runtime.remoteActionsUnderWay.remove(id)
            runtime.remoteActionErrors[id] = error?.localizedDescription
        }
        AppLog.remote.notice("Remote client acts on a backlog card: \(action.rawValue, privacy: .public)")
        // A delivery builds and checks for minutes; the card reports its end.
        if action == .deliver {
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
            default: throw RemoteFailure.invalidCommand
            }
        }
        switch (AutonomyBacklogRunsView.items(model: self, executor: executor, projectID: project).first { $0.id == id }, action) {
        case (.active(let entry)?, .confirm): return { try await executor.confirmWaitingItem(entry.id) }
        case (.ready(let branch)?, .deliver): return { try await AutonomyBacklogRunsView.deliver(branch, confirmed: true, executor: executor) }
        case (.stopped(let run)?, .retry): return { try await executor.retryRun(run.runID) }
        case (.stopped(let run)?, .coordinator): return { _ = try await executor.routeQuarantinedRunToCoordinator(run.runID) }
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
