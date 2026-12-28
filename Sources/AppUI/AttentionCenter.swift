import AppKit
import Foundation
import UserNotifications
import AppCore

@MainActor extension WorkspaceModel {
    var openAttentionCount: Int { attentionState.openAttentionCount }

    func loadAttention() async {
        do { attention = try await attentionStore.load() }
        catch { self.error = L10n.text("Не удалось открыть важные сообщения: ", "Could not open important messages: ") + error.localizedDescription }
        refreshDockBadge()
    }

    /// Collects explicit blockers and failed outcomes of a finished scheduled run.
    func recordAttention(_ run: JobRun, status: JobRunStatus, output: String) async {
        var text = output
        // App chats keep the final answer in the engine's history; a print-run record already passed it as output.
        if let thread = run.threadID, chat(thread)?.isScheduledRecord != true,
           let answer = await finalAnswer(threadID: thread, turnID: run.turnID) {
            text = answer + "\n" + output
        }
        let source = AttentionSource(jobID: run.jobID, jobName: run.name, runID: run.id, threadID: run.threadID)
        let finished = run.finished ?? Date(), report = text
        do {
            let (ledger, created) = try await attentionStore.update { $0.record(source, status: status, output: report, now: finished) }
            let closed = attention.open.filter { old in !ledger.open.contains { $0.id == old.id } }.map(\.id)
            attention = ledger
            if let thread = run.threadID { attentionState.followUpAttentionClearance[thread] = nil }
            removeAttentionNotifications(closed)
            created.forEach(postAttentionNotification)
        } catch {
            self.error = L10n.text("Не удалось сохранить важное сообщение: ", "Could not save an important message: ") + error.localizedDescription
        }
        refreshDockBadge()
        await linkAttentionToCards()
    }

    /// Runs after a finished run and after every read of the projects' data files.
    func linkAttentionToCards() async {
        let changes = attention.open.compactMap { item -> (id: UUID, card: String?)? in
            guard item.kind == .blocker, let project = projectID(of: item), let snapshot = projectOverviews.snapshots[project],
                  snapshot.failure == nil, snapshot.overview != nil else { return nil }
            let card = snapshot.cards.first { item.isAbout(card: $0.id, title: $0.title) }?.id
            return card == item.cardID ? nil : (item.id, card)
        }
        guard !changes.isEmpty else { return }
        await changeAttention { ledger in for change in changes { ledger.setCard(change.card, for: change.id) } }
        removeAttentionNotifications(changes.filter { $0.card == nil }.map(\.id))
    }

    /// Uses persisted run state only; a preflight wait may have no chat or agent history.
    func reconcileQuotaAttention() async {
        let sources = jobLedger.runs.filter { $0.status == .waitingForQuota }.map {
            let nextCheck = $0.quotaWait.map {
                L10n.text("Следующая проверка: ", "Next check: ") + LimitResume.timeText($0.nextCheckAt, now: Date())
            } ?? ""
            let noChat = $0.threadID == nil
                ? L10n.text("Агент ещё не запущен; чат появится после восстановления лимита.",
                            "The agent has not started; a chat will appear after quota becomes available.") : ""
            return (AttentionSource(jobID: $0.jobID, jobName: $0.name, runID: $0.id, threadID: $0.threadID),
                    [nextCheck, noChat].filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        do {
            let (ledger, created) = try await attentionStore.update { $0.reconcileQuotaWaits(sources) }
            let closed = attention.open.filter { old in !ledger.open.contains { $0.id == old.id } }.map(\.id)
            attention = ledger
            removeAttentionNotifications(closed)
            created.forEach(postAttentionNotification)
            refreshDockBadge()
        } catch {
            self.error = L10n.text("Не удалось сохранить важные сообщения: ", "Could not save important messages: ") + error.localizedDescription
        }
    }

    private func finalAnswer(threadID: String, turnID: String?) async -> String? {
        guard let turns = try? await clientForChat(threadID).history(sessionForChat(threadID)) else { return nil }
        let turn = turns.last { turnID != nil && $0.id == turnID } ?? turns.last
        return turn?.items.last { $0.kind == "assistant" }?.text
    }

    /// A notification opens all projects, so the item it is about is on the page.
    /// Without `tab` the page keeps the category the user left, but a project's category does not carry over to the common page. The plan archive belongs to the project's page and stays with it by default.
    func openAttention(keepingProject: Bool = false, keepingPlanArchive: Bool? = nil, tab: OverviewTab? = nil) {
        if !keepingProject {
            if attentionState.overviewProjectID != nil { attentionState.overviewTab = .home }
            attentionState.overviewProjectID = nil
        }
        if !keepingProject || keepingPlanArchive == false { attentionState.overviewShowingPlanArchive = false }
        showingArchive = false; archiveViewingChat = false; showingJobs = false
        if let tab { attentionState.overviewTab = tab }
        showingAttention = true
    }
    func openOverviewProject(_ id: UUID, tab: OverviewTab = .home) {
        attentionState.overviewProjectID = id
        openAttention(keepingProject: true, keepingPlanArchive: false, tab: tab)
    }
    func openOverviewPlanArchive(for id: UUID) {
        attentionState.overviewProjectID = id; attentionState.overviewShowingPlanArchive = true
        openAttention(keepingProject: true, tab: .home)
    }
    /// The coordinator never opens as an ordinary chat: Overview shows its open panel, on the page the user is on.
    func openCoordinator() {
        openAttention(keepingProject: mode == .overview, tab: mode == .overview ? nil : .home)
        coordinator.open()
    }
    @discardableResult
    func resolveAttention(_ id: UUID) async -> Bool {
        let item = attention.open.first { $0.id == id }
        guard let resolved = await changeAttention({ $0.resolve(id) }) else { return false }
        if resolved {
            recordUIAction(elementID: UIElementID.overviewAttentionResolve, action: .dismiss, category: .card,
                           projectID: item?.threadID.flatMap { chat($0)?.projectID }, chatID: item?.threadID, targetID: id.uuidString.lowercased())
            // The same failure is an event too (`overviewAutonomyDecisions`).
            if item?.kind == .runProblem, let job = item?.jobID { autonomyIntake.resolveOverviewEvent(episodeKey: Self.routineEpisodeKey(job)) }
            removeAttentionNotifications([id])
            _ = await runAutoArchivePass()
        }
        return resolved
    }
    func reopenAttention(_ id: UUID) async {
        let reopened = await changeAttention { $0.reopen(id) }
        if reopened == false {
            error = L10n.text("Это сообщение уже снова открыто после нового запуска.", "This message is already open again after a newer run.")
        }
    }

    /// Clears open non-quota attention items of a user-joined chat after a clean follow-up turn finishes and is read.
    func reconcileReviewedChatAttention(_ threadID: String) async {
        guard canClearReviewedChatAttention(threadID) else { return }
        let openItems = overviewAttention.filter { $0.threadID == threadID && $0.kind != .quotaWait }
        guard !openItems.isEmpty else { return }
        switch attentionState.followUpAttentionClearance[threadID] {
        case .blocked:
            return
        case .clean:
            break
        case nil:
            guard let chat = chat(threadID),
                  let latestItemDate = openItems.map(\.lastSeen).max(),
                  chat.updated > latestItemDate else { return }
            let answer: String?
            if chatID == threadID, let text = items.last(where: { $0.kind == "assistant" })?.text {
                answer = text
            } else if let text = await finalAnswer(threadID: threadID, turnID: nil) {
                answer = text
            } else if let stored = try? await store.recentMessages(conversationID: threadID, limit: 20),
                      let text = stored.last(where: { $0.kind == "assistant" })?.text {
                answer = text
            } else {
                answer = nil
            }
            guard let answer, AttentionMarkers.blockers(in: answer).isEmpty else { return }
            guard canClearReviewedChatAttention(threadID) else { return }
        }
        _ = await resolveAttentionItems(openItems, resolvedAutomatically: true)
        attentionState.followUpAttentionClearance[threadID] = nil
    }

    private func canClearReviewedChatAttention(_ threadID: String) -> Bool {
        guard let chat = chat(threadID), !chat.isArchived, chat.userJoined == true, !chat.hasUnreadResponse,
              !isChatWorking(threadID), !isCodingWorkerActive(chatID: threadID), !isCrossReviewActive(chatID: threadID),
              chat.lastTurnOutcome == .completed, chat.lastTurnFailed != true, chat.currentTurnCheck?.waits != true,
              !chatHasBlockingCard(threadID), handoffProposalsByChat[threadID] == nil,
              !jobLedger.runs.contains(where: { $0.threadID == threadID && $0.status.active }) else { return false }
        return true
    }

    /// Manually resolves all open non-quota Overview attention items belonging to `threadID`.
    @discardableResult
    func resolveChatAttention(_ threadID: String) async -> Bool {
        let openItems = overviewAttention.filter { $0.threadID == threadID && $0.kind != .quotaWait }
        guard !openItems.isEmpty else { return false }
        let resolved = await resolveAttentionItems(openItems, resolvedAutomatically: false)
        if resolved {
            attentionState.followUpAttentionClearance[threadID] = nil
            _ = await runAutoArchivePass()
        }
        return resolved
    }

    @discardableResult
    private func resolveAttentionItems(_ items: [AttentionItem], resolvedAutomatically: Bool) async -> Bool {
        let ids = Set(items.map(\.id))
        guard !ids.isEmpty,
              let closed = await changeAttention({ $0.resolve(ids: ids, resolvedAutomatically: resolvedAutomatically) }),
              !closed.isEmpty else { return false }
        let closedSet = Set(closed)
        for item in items where closedSet.contains(item.id) && item.kind == .runProblem {
            if let job = item.jobID { autonomyIntake.resolveOverviewEvent(episodeKey: Self.routineEpisodeKey(job)) }
        }
        removeAttentionNotifications(closed)
        return true
    }

    @discardableResult
    private func changeAttention<T: Sendable>(_ change: @escaping @Sendable (inout AttentionLedger) -> T) async -> T? {
        do {
            let (ledger, result) = try await attentionStore.update(change)
            attention = ledger; refreshDockBadge()
            return result
        } catch {
            self.error = L10n.text("Не удалось сохранить важные сообщения: ", "Could not save important messages: ") + error.localizedDescription
            return nil
        }
    }

    /// The Dock shows the same number as the Overview | Chats switch. Every source of that number calls this after a change,
    /// so web sync follows it too.
    func refreshDockBadge() {
        overviewChanges.send()
        let count = needsYouCount
        NSApplication.shared.dockTile.badgeLabel = count == 0 ? nil : String(count)
    }

    private func postAttentionNotification(_ item: AttentionItem) {
        if let thread = item.threadID {
            let subject: PushSubject = switch item.kind {
            case .blocker: .blocker(job: item.jobName)
            case .runProblem: .taskProblem(job: item.jobName)
            case .quotaWait: .quotaWait(job: item.jobName)
            }
            mobileRemote.postPush(thread: thread, id: PushEvent.attentionID(item.id), subject: subject, text: item.text)
        }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        switch item.kind {
        case .blocker: content.title = L10n.text("Блокер: \(item.jobName)", "Blocker: \(item.jobName)")
        case .runProblem: content.title = L10n.text("Проблема с заданием: \(item.jobName)", "Task problem: \(item.jobName)")
        case .quotaWait: content.title = L10n.text("Ожидание лимита: \(item.jobName)", "Waiting for quota: \(item.jobName)")
        }
        content.body = item.kind == .blocker ? item.text : [item.text, item.detail].compactMap { $0 }.joined(separator: " — ")
        content.sound = .default
        content.userInfo = ["attentionID": item.id.uuidString]
        if item.kind == .quotaWait, let jobID = item.jobID { content.userInfo["jobID"] = jobID.uuidString }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "attention:" + item.id.uuidString, content: content, trigger: nil), withCompletionHandler: nil)
    }
    private func removeAttentionNotifications(_ ids: [UUID]) {
        mobileRemote.push.withdraw(events: Set(ids.map(PushEvent.attentionID)))
        guard Bundle.main.bundleIdentifier != nil else { return }
        let identifiers = ids.map { "attention:" + $0.uuidString }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}
