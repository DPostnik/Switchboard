import AppCore
import AppTranscript
import SwiftUI

/// One entry of `AutonomyBacklogExecutor` on the Overview page: why nothing starts, what works now, a branch that waits for the user or
/// what stopped. Titles come from the backlog, so they are shown as plain text.
struct AutonomyBacklogRunsView: View {
    let model: WorkspaceModel
    @ObservedObject var executor: AutonomyBacklogExecutor
    let item: Item
    /// Nil on the common page, where a row names its project.
    var projectID: UUID?
    @State private var errors: [UUID: String] = [:]
    /// The branch whose delivery the user has asked for once.
    @State private var confirming: AutonomyBacklogExecutor.ReadyBranch?
    /// Waiting items by key: the ones being confirmed now, and why the last click failed.
    @State private var confirmingItems: Set<String> = []
    @State private var itemErrors: [String: String] = [:]

    /// `OverviewCategory.init` puts each case into its category.
    enum Item: Identifiable {
        case blocked(projectID: UUID, name: String, [AutonomyBacklogExecutor.ProjectBlocker])
        case notice(projectID: UUID, name: String, AutonomyBacklogExecutor.DeliveryNotice)
        case active(ActiveEntry), ready(AutonomyBacklogExecutor.ReadyBranch), unpushed(AutonomyBacklogExecutor.UnpushedMerge), stopped(AutonomyBacklogRun)

        var id: String {
            switch self {
            case .blocked(let project, _, _): "run-blocked:\(project)"
            case .notice(let project, _, _): "run-notice:\(project)"
            case .active(let entry): "run-active:" + entry.id
            case .ready(let branch): "run-ready:\(branch.id)"
            case .unpushed(let merge): "run-unpushed:\(merge.id)"
            case .stopped(let run): "run-stopped:\(run.runID)"
            }
        }
        var projectID: UUID {
            switch self {
            case .blocked(let project, _, _), .notice(let project, _, _): project
            case .active(let entry): entry.projectID
            case .ready(let branch): branch.run.projectID
            case .unpushed(let merge): merge.projectID
            case .stopped(let run): run.projectID
            }
        }
    }
    /// A run, or an item that waits without one.
    struct ActiveEntry { let id: String, projectID: UUID, title: String, run: AutonomyBacklogRun?, reason: AutonomyBacklogExecutor.WaitReason? }

    var body: some View {
        Group {
            switch item {
            case .blocked(_, let name, let blockers): AutonomyBlockerBanner(projectName: projectID == nil ? name : nil, blockers: blockers).padding(.vertical, .ui(12))
            case .notice(_, let name, let notice):
                warning([projectID == nil ? name : nil, notice.localizedDescription()].compactMap(\.self).joined(separator: " · ")).padding(.vertical, .ui(12))
            case .active(let entry): activeRow(entry)
            case .ready(let branch): readyRow(branch)
            case .unpushed(let merge): unpushedRow(merge)
            case .stopped(let run): stoppedRow(run)
            }
        }
        .confirmationDialog(Text(verbatim: confirming.map { Self.confirmTitle($0) } ?? ""), isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { branch in
            Button(Self.confirmButton(branch)) { deliver(branch, confirmed: true) }
            Button(L10n.text("Отмена", "Cancel"), role: .cancel) {}
        } message: { Text(verbatim: $0.title + "\n" + Self.confirmMessage($0)) }
    }

    // MARK: What to show

    /// Everything there is to show, of all projects or of one.
    static func items(model: WorkspaceModel, executor: AutonomyBacklogExecutor, projectID: UUID? = nil) -> [Item] {
        func shows(_ id: UUID) -> Bool { projectID == nil || projectID == id }
        func byProject<Value>(_ values: [UUID: Value]) -> [(id: UUID, name: String, value: Value)] {
            values.compactMap { id, value in shows(id) ? model.project(id).map { (id, $0.name, value) } : nil }
                .sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
        }
        let stopped = executor.runs.filter { shows($0.projectID) && needsAttention($0) }
        return byProject(executor.blockers.filter { !$0.value.isEmpty }).map { .blocked(projectID: $0.id, name: $0.name, $0.value) }
            + byProject(executor.deliveryNotices).map { .notice(projectID: $0.id, name: $0.name, $0.value) }
            + activeEntries(executor).filter { shows($0.projectID) }.map { .active($0) }
            + executor.readyBranches.filter { shows($0.run.projectID) }.map { .ready($0) }
            + executor.unpushedMerges.filter { shows($0.projectID) }.map { .unpushed($0) }
            + stopped.map { .stopped($0) }
    }

    private static func activeEntries(_ executor: AutonomyBacklogExecutor) -> [ActiveEntry] {
        let reasons = Dictionary(executor.waiting.map { ($0.itemKey, $0.reason) }) { first, _ in first }
        let runs = executor.runs.filter { isActive($0.state) }.map { run in
            // The list of reasons is older than the state of a run that has just started.
            ActiveEntry(id: run.runID.uuidString, projectID: run.projectID, title: executor.title(of: run), run: run, reason: isQueued(run.state) ? reasons[run.itemKey] : nil)
        }
        let known = Set(executor.runs.map(\.itemKey))
        return runs + executor.waiting.filter { !known.contains($0.itemKey) }.map {
            ActiveEntry(id: $0.itemKey, projectID: $0.projectID, title: $0.title, run: nil, reason: $0.reason)
        }
    }

    static func isQueued(_ state: AutonomyBacklogExecutionState) -> Bool {
        switch state {
        case .queued, .queuedConflict, .queuedQuotaWait, .queuedCapacityWait, .queuedForVerify, .queuedForEvaluation: true
        default: false
        }
    }
    static func isActive(_ state: AutonomyBacklogExecutionState) -> Bool {
        switch state {
        case .preparing, .running, .verifying, .evaluating, .awaitingWindow, .installing, .restartIssued, .postRestartSoak, .publishing: true
        default: isQueued(state)
        }
    }
    static func needsAttention(_ run: AutonomyBacklogRun) -> Bool {
        switch run.state {
        // Without its checkout a cancelled run still blocks its item until Retry or Dismiss.
        case .quarantined, .publishedClosePending, .cancelled, .installedUnpublished: true
        default: false
        }
    }

    // MARK: Rows

    private func activeRow(_ entry: ActiveEntry) -> some View {
        let needsConfirmation = entry.run == nil && entry.reason?.waitsForConfirmation == true
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                header(needsConfirmation ? L10n.text("Ждёт подтверждения", "Needs confirmation") : Self.stateTitle(entry.run?.state ?? .queued), needsConfirmation ? .attention : .neutral,
                       entry.projectID, entry.run)
                titleText(entry.title)
                if let reason = entry.reason { note(reason.localizedDescription()) }
                if entry.run?.state == .awaitingWindow { note(Self.drainNote()) }
                if entry.run?.suppressHostClose == true { note(Self.keepsItemNote()) }
                if let id = entry.run?.runID { errorText(id) } else { errorText(itemErrors[entry.id]) }
            }
        } buttons: {
            if needsConfirmation {
                Button(entry.reason == .needsReconfirmation ? L10n.text("Подтвердить снова", "Confirm Again") : L10n.text("Подтвердить", "Confirm")) { confirmItem(entry.id) }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(confirmingItems.contains(entry.id)).fixedSize()
            }
            if let run = entry.run {
                chatButton(run)
                if !run.state.isPastPointOfNoReturn {
                    Button(L10n.text("Остановить", "Stop")) { perform(run.runID) { await executor.stopRun(run.runID) } }
                        .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).disabled(isActing(run.runID)).fixedSize()
                        .help(L10n.text("Задача не начнётся снова сама.", "The task does not start again by itself."))
                }
            }
        }
        .accessibilityLabel(Text(verbatim: entry.title))
    }

    private func readyRow(_ branch: AutonomyBacklogExecutor.ReadyBranch) -> some View {
        let id = branch.id
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                header(Self.verificationTitle(branch.isVerified), branch.isVerified ? .neutral : .attention, branch.run.projectID, branch.run)
                titleText(branch.title)
                if !branch.canDeliver { warning(Self.supersededTitle()) }
                if branch.isStaleBase || branch.skippedReview || branch.run.deliveryMode == .fullCycle {
                    WrapLayout(spacing: .ui(6)) {
                        if branch.run.deliveryMode == .fullCycle { OverviewChip(text: Self.automaticDeliveryTitle(isSwitchboard: branch.isSwitchboard, isWebOnly: branch.isWebOnly)) }
                        if branch.isStaleBase { OverviewChip(text: Self.staleBaseTitle()) }
                        if branch.skippedReview { chip(Self.skippedReviewTitle()) }
                    }
                }
                if let reason = branch.run.unpublishedReason { note(Self.unpublishedReason(reason)) }
                if let wait = branch.mergeWait { note(Self.mergeWaitNote(wait)) }
                if let deferral = branch.fastLaneDeferral { note(AutonomyBacklogExecutor.WaitReason.fastLaneDeferred(deferral).localizedDescription()) }
                if let detail = branch.run.lastFailureDetail { note(Self.failureNote(detail)).textSelection(.enabled) }
                errorText(id)
            }
        } buttons: {
            Button(Self.deliverTitle(isSwitchboard: branch.isSwitchboard)) {
                if branch.needsConfirmation { confirming = branch } else { deliver(branch, confirmed: false) }
            }
            .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(isActing(id) || !branch.canDeliver).fixedSize()
            .help(Self.deliverHelp(isSwitchboard: branch.isSwitchboard))
            chatButton(branch.run)
            moreMenu { discardButton(id, L10n.text("Удалить ветку", "Discard Branch")) }
        }
        .accessibilityLabel(Text(verbatim: branch.title))
    }

    private func unpushedRow(_ merge: AutonomyBacklogExecutor.UnpushedMerge) -> some View {
        OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: OverviewTag(title: L10n.text("Слито локально", "Merged locally"), tone: .neutral),
                                  caption: caption(merge.projectID, [merge.branch, String(merge.commit.prefix(8))]), chat: nil)
                titleText(merge.title)
                errorText(merge.id)
            }
        } buttons: {
            if model.project(merge.projectID)?.accessPresets?.contains("github") == true {
                Button(L10n.text("Отправить", "Push")) { perform(merge.id) { try await executor.pushBranch(merge.id) } }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(isActing(merge.id)).fixedSize()
                    .help(L10n.text("Отправит ветку \(merge.branch) в origin.", "Pushes the branch \(merge.branch) to origin."))
            }
        }
        .accessibilityLabel(Text(verbatim: merge.title))
    }

    private func stoppedRow(_ run: AutonomyBacklogRun) -> some View {
        let id = run.runID, title = executor.title(of: run)
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                header(Self.stateTitle(run.state), run.state == .quarantined ? .problem : .attention, run.projectID, run)
                titleText(title)
                note(Self.stopReason(run))
                if let detail = run.lastFailureDetail { note(Self.failureNote(detail)).textSelection(.enabled) }
                if run.state == .quarantined, let summary = run.evaluationSummary { note(Self.reviewNote(summary)).textSelection(.enabled) }
                if run.isSupersededContent { warning(Self.supersededTitle()) }
                if run.state == .installedUnpublished, run.suppressHostClose { note(Self.keepsItemNote()) }
                if let path = run.clonePath {
                    Text(verbatim: L10n.text("Рабочая копия: ", "Checkout: ") + path).font(.ui(.caption)).foregroundStyle(AppPalette.muted).textSelection(.enabled)
                        .lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                }
                errorText(id)
            }
        } buttons: {
            if run.state == .publishedClosePending {
                Button(L10n.text("Закрыть задачу в бэклоге", "Close Backlog Item")) { perform(id) { try await executor.closeBacklogItemPending(id) } }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(isActing(id)).fixedSize()
            }
            if run.state == .installedUnpublished {
                Button(L10n.text("Повторить публикацию", "Retry Publish")) { perform(id) { try await executor.retryUnpublishedPublish(id) } }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(isActing(id) || run.revertNonce != nil).fixedSize()
                    .help(L10n.text("Сначала проверит, не дошла ли прошлая публикация.", "First checks whether the earlier publication arrived."))
            }
            if Self.goesToCoordinator(run) {
                Button(L10n.text("Запустить через координатора", "Run via Coordinator")) { perform(id) { _ = try await executor.routeQuarantinedRunToCoordinator(id) } }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(isActing(id)).fixedSize()
                    .help(L10n.text("Задача меняет защищённые файлы, поэтому сама она не запустится. Координатор получит её и подготовит запуск.",
                                    "The item changes protected files, so it does not start by itself. The coordinator gets it and prepares the launch."))
            } else if Self.isFixAndMerge(run) {
                Button(Self.retryTitle(run)) { perform(id) { _ = try await executor.fixAndMergeWithAgent(id) } }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(isActing(id)).fixedSize()
                    .help(Self.retryHelp(run))
            } else if run.state.isRetryable {
                Button(Self.retryTitle(run)) { perform(id) { try await executor.retryRun(id) } }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(isActing(id)).fixedSize()
                    .help(Self.retryHelp(run))
            }
            chatButton(run)
            // One primary action; the rarer and riskier ones wait behind "…" (Daniil, 2026-12-28).
            if run.state.isRetryable || run.state == .installedUnpublished {
                moreMenu {
                    if run.state == .installedUnpublished {
                        Button(L10n.text("Вернуть прежнюю сборку", "Revert to Previous Build")) { perform(id) { try await executor.revertToPreviousBuild(id) } }
                            .disabled(isActing(id) || run.revertNonce != nil)
                            .help(L10n.text("Перезапустит приложение в сборку, которая работала до этой.", "Restarts the app into the build that ran before this one."))
                    }
                    if run.state.isRetryable {
                        Button(L10n.text("Запустить вручную (полный доступ)", "Launch Manually (Full Access)")) { perform(id) { try await executor.launchManuallyFullAccess(id) } }
                            .disabled(isActing(id) || !executor.canLaunchManually(run))
                            .help(Self.manualHelp(isAllowed: executor.canLaunchManually(run)))
                    }
                    discardButton(id, L10n.text("Удалить", "Dismiss / Discard"))
                }
            }
        }
        .accessibilityLabel(Text(verbatim: title))
    }

    // MARK: Pieces

    private func caption(_ project: UUID, _ parts: [String?]) -> String {
        ([projectID == nil ? model.project(project)?.name : nil] + parts).compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
    }
    private func header(_ title: String, _ tone: OverviewTag.Tone, _ project: UUID, _ run: AutonomyBacklogRun?) -> some View {
        let chat = run?.chatID.flatMap { model.chat($0) }
        return HStack(spacing: .ui(6)) {
            OverviewRowHeader(tag: OverviewTag(title: title, tone: tone), caption: caption(project, [run?.connection.map { model.agentName($0) }, modelName(chat, run?.connection), run?.branch]), chat: chat)
            if let run, isActing(run.runID) { ProgressView().controlSize(.mini).accessibilityLabel(L10n.text("Выполняется", "In progress")) }
        }
    }
    private func modelName(_ chat: Chat?, _ connection: AgentConnectionID?) -> String? {
        guard let id = chat?.model else { return nil }
        guard let connection, let catalog = model.modelCatalog(connection) else { return id }
        return catalog.title(id)
    }
    private func titleText(_ title: String) -> some View {
        Text(verbatim: title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).fixedSize(horizontal: false, vertical: true)
    }
    private func warning(_ text: String) -> some View {
        Text(verbatim: text).font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.attentionInk).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4)).background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
    }
    private func chip(_ text: String) -> some View {
        Text(verbatim: text).font(.ui(.caption).weight(.medium)).foregroundStyle(AppPalette.attentionInk).lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, .ui(8)).padding(.vertical, .ui(1)).background(AppPalette.attentionWash, in: Capsule()).help(Text(verbatim: text))
    }
    private func errorText(_ id: UUID) -> some View { errorText(errors[id] ?? executor.actionErrors[id]) }
    @ViewBuilder private func errorText(_ error: String?) -> some View {
        if let error {
            Text(verbatim: error).font(.ui(.caption)).foregroundStyle(AppPalette.problemInk).fixedSize(horizontal: false, vertical: true)
        }
    }
    @ViewBuilder private func chatButton(_ run: AutonomyBacklogRun) -> some View {
        if run.chatID != nil {
            Button(L10n.text("Открыть чат", "Open Chat")) { Task { await executor.openRunChat(run.runID) } }
                .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
        }
    }
    private func moreMenu(@ViewBuilder _ content: () -> some View) -> some View {
        Menu(content: content) { Image(systemName: "ellipsis").frame(width: .ui(24), height: .ui(24)).contentShape(Rectangle()) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor().foregroundStyle(AppPalette.muted)
            .accessibilityLabel(L10n.text("Другие действия", "More actions"))
    }
    /// Inside `moreMenu`, so it takes the menu's own style.
    private func discardButton(_ id: UUID, _ title: String) -> some View {
        Button(title, role: .destructive) { perform(id) { try await executor.discardRun(id) } }
            .disabled(isActing(id))
            .help(L10n.text("Удалит рабочую копию с изменениями. Приложение больше не возьмёт задачу в этой редакции.", "Deletes the checkout with its changes. The app does not take this version of the task again."))
    }

    // MARK: Actions

    private func isActing(_ id: UUID) -> Bool { executor.acting.contains(id) }

    private func deliver(_ branch: AutonomyBacklogExecutor.ReadyBranch, confirmed: Bool) {
        perform(branch.id) { try await Self.deliver(branch, confirmed: confirmed, executor: executor) }
    }
    static func deliver(_ branch: AutonomyBacklogExecutor.ReadyBranch, confirmed: Bool, executor: AutonomyBacklogExecutor) async throws {
        if confirmed, branch.installs { try await executor.installAndPublish(branch.id) }
        else if branch.isSwitchboard { try await executor.verifyAndPublishSwitchboard(branch.id, confirmedUnverified: confirmed) }
        else { try await executor.mergeAndClose(branch.id, confirmedUnverified: confirmed) }
    }
    /// The branches that "Deliver all" takes: those whose own button needs no question first.
    static func batchDeliverable(_ branches: [AutonomyBacklogExecutor.ReadyBranch], executor: AutonomyBacklogExecutor) -> [AutonomyBacklogExecutor.ReadyBranch] {
        branches.filter { $0.canDeliver && !$0.needsConfirmation && !executor.acting.contains($0.id) }
    }
    private func perform(_ id: UUID, _ action: @escaping @MainActor () async throws -> Void) {
        guard !isActing(id) else { return }
        errors[id] = nil
        Task { do { try await action() } catch { errors[id] = error.localizedDescription } }
    }

    private func confirmItem(_ key: String) {
        guard confirmingItems.insert(key).inserted else { return }
        itemErrors[key] = nil
        Task {
            do { try await executor.confirmWaitingItem(key) } catch { itemErrors[key] = error.localizedDescription }
            confirmingItems.remove(key)
        }
    }

    // MARK: Texts

    static func stateTitle(_ state: AutonomyBacklogExecutionState, language: AppLanguage = L10n.language) -> String {
        switch state {
        case .queued, .queuedCapacityWait: L10n.text("В очереди", "Queued", language: language)
        case .queuedConflict: L10n.text("Ждёт другую задачу", "Waits for another task", language: language)
        case .queuedQuotaWait: L10n.text("Ждёт лимит", "Waits for the limit", language: language)
        case .preparing: L10n.text("Готовится", "Preparing", language: language)
        case .running: L10n.text("Работает", "Working", language: language)
        case .queuedForVerify: L10n.text("Ждёт проверки", "Waits for checks", language: language)
        case .verifying: L10n.text("Проверяется", "Checking", language: language)
        case .queuedForEvaluation: L10n.text("Ждёт оценки", "Waits for review", language: language)
        case .evaluating: L10n.text("Оценивается", "In review", language: language)
        case .branchReady: verificationTitle(true, language: language)
        case .branchReadyUnverified: verificationTitle(false, language: language)
        case .awaitingWindow: L10n.text("Ждёт окна для перезапуска", "Waits for a restart window", language: language)
        case .installing: L10n.text("Устанавливается", "Installing", language: language)
        case .restartIssued: L10n.text("Перезапуск", "Restarting", language: language)
        case .postRestartSoak: L10n.text("Наблюдение после перезапуска", "Watched after the restart", language: language)
        case .publishing: L10n.text("Публикуется", "Publishing", language: language)
        case .published: L10n.text("Опубликовано", "Published", language: language)
        case .publishedClosePending: L10n.text("Задача не закрыта", "Item not closed", language: language)
        case .mergedByUser: L10n.text("Слито", "Merged", language: language)
        case .installedUnpublished: L10n.text("Установлено, не опубликовано", "Installed, not published", language: language)
        case .quarantined: L10n.text("Остановлено", "Stopped", language: language)
        case .cancelled: L10n.text("Отменено", "Cancelled", language: language)
        case .dismissed: L10n.text("Удалено", "Dismissed", language: language)
        case .superseded: L10n.text("Заменено", "Replaced", language: language)
        case .handedOffToUser: L10n.text("Передано человеку", "Handed off", language: language)
        }
    }
    static func verificationTitle(_ isVerified: Bool, language: AppLanguage = L10n.language) -> String {
        isVerified ? L10n.text("Проверено", "Verified", language: language) : L10n.text("Не проверено", "Unverified", language: language)
    }
    static func staleBaseTitle(language: AppLanguage = L10n.language) -> String {
        L10n.text("Основная ветка ушла вперёд", "Base branch has moved", language: language)
    }
    static func skippedReviewTitle(language: AppLanguage = L10n.language) -> String {
        L10n.text("Тесты прошли, независимой проверки не было", "Tests passed, not independently reviewed", language: language)
    }
    static func reviewNote(_ summary: String, language: AppLanguage = L10n.language) -> String {
        L10n.text("Независимая проверка: \(summary)", "Independent review: \(summary)", language: language)
    }
    /// The question before the user's own delivery says what nobody checked.
    static func confirmTitle(_ branch: AutonomyBacklogExecutor.ReadyBranch, language: AppLanguage = L10n.language) -> String {
        let isReviewed = branch.isReviewed
        guard branch.isSwitchboard else {
            return isReviewed ? L10n.text("Слить ветку?", "Merge the branch?", language: language)
                : L10n.text("Независимой проверки не было — слить ветку?", "Not independently reviewed — merge the branch?", language: language)
        }
        guard branch.installs else {
            return isReviewed ? L10n.text("Собрать и опубликовать?", "Build and publish?", language: language)
                : L10n.text("Независимой проверки не было — собрать и опубликовать?", "Not independently reviewed — build and publish?", language: language)
        }
        return isReviewed ? L10n.text("Установить и опубликовать?", "Install and publish?", language: language)
            : L10n.text("Независимой проверки не было — установить и опубликовать?", "Not independently reviewed — install and publish?", language: language)
    }
    static func confirmButton(_ branch: AutonomyBacklogExecutor.ReadyBranch, language: AppLanguage = L10n.language) -> String {
        !branch.isSwitchboard ? L10n.text("Слить ветку", "Merge branch", language: language)
            : branch.installs ? L10n.text("Установить и опубликовать", "Install and publish", language: language)
            : L10n.text("Собрать и опубликовать", "Build and publish", language: language)
    }
    static func confirmMessage(_ branch: AutonomyBacklogExecutor.ReadyBranch, language: AppLanguage = L10n.language) -> String {
        let effect = branch.installs
            ? L10n.text("Приложение соберёт ветку, перезапустится, когда ты отойдёшь, и опубликует её после наблюдения.", "The app builds the branch, restarts when you are away and publishes it after a time of observation.", language: language)
            : deliverHelp(isSwitchboard: branch.isSwitchboard, language: language)
        return branch.isVerified ? effect : L10n.text("Проверки этой ветки не выполнялись или не закончились.", "The checks of this branch did not run or did not finish.", language: language) + " " + effect
    }
    static func supersededTitle(language: AppLanguage = L10n.language) -> String {
        L10n.text("Бэклог изменён — устаревшая ветка", "Backlog edited — outdated branch", language: language)
    }
    static func deliverTitle(isSwitchboard: Bool, language: AppLanguage = L10n.language) -> String {
        isSwitchboard ? L10n.text("Проверить и опубликовать", "Verify & Publish", language: language) : L10n.text("Слить и закрыть", "Merge & Close", language: language)
    }
    static func deliverHelp(isSwitchboard: Bool, language: AppLanguage = L10n.language) -> String {
        isSwitchboard
            ? L10n.text("Соберёт и проверит ветку в очереди, затем опубликует её в main и закроет задачу.", "Builds and checks the branch in the queue, then publishes it to main and closes the item.", language: language)
            : L10n.text("Сольёт ветку в проект на этом Mac и закроет задачу. Ничего не отправит.", "Merges the branch into the project on this Mac and closes the item. Pushes nothing.", language: language)
    }
    static func manualHelp(isAllowed: Bool, language: AppLanguage = L10n.language) -> String {
        isAllowed
            ? L10n.text("Откроет новый чат с полными правами проекта в этой рабочей копии.", "Opens a new chat with the project's full rights in this checkout.", language: language)
            : L10n.text("Недоступно: рабочей копии нет, или изменены защищённые файлы либо служебные файлы Git.", "Not available: the checkout is gone, or protected files or Git's own files were changed.", language: language)
    }
    static func stopReason(_ run: AutonomyBacklogRun, language: AppLanguage = L10n.language) -> String {
        switch run.state {
        case .cancelled:
            run.clonePath == nil
                ? L10n.text("Работа остановлена до внесения изменений.", "The work was stopped before any changes were made.", language: language)
                : L10n.text("Работа остановлена до конца. Изменения сохранены в рабочей копии.", "The work was stopped before its end. The changes are kept in the checkout.", language: language)
        case .publishedClosePending: L10n.text("Изменения приняты, но задачу в бэклоге закрыть не удалось.", "The changes are in, but the backlog item could not be closed.", language: language)
        case .installedUnpublished: unpublishedReason(run.unpublishedReason, language: language)
        default: (run.quarantineReason ?? .unknown).localizedDescription(language: language)
        }
    }
    static let unpublishedReasons = ["autonomy_off", "crashed_during_soak", "quit_during_soak", "serious_incident", "remote_main_moved", "stale_base", "push_uncertain", "push_not_confirmed",
                                     "slot_displaced", "remote_unreachable", "bundle_not_running", "not_working", "node_modules_mismatch", "watchdog_timed_out", "command_failed", AutonomyBacklogExecutor.trainReverting,
                                     AutonomyBacklogExecutor.ambiguousAttribution]
    static func unpublishedReason(_ code: String?, language: AppLanguage = L10n.language) -> String {
        switch code {
        case "autonomy_off": L10n.text("Автономию выключили во время наблюдения за новой сборкой, поэтому она не опубликована.", "Autonomy was switched off while the new build was watched, so it was not published.", language: language)
        case "crashed_during_soak": L10n.text("Приложение аварийно завершилось во время наблюдения за новой сборкой. Автономия остановлена.", "The app crashed while the new build was watched. Autonomy is stopped.", language: language)
        case "quit_during_soak": L10n.text("Приложение закрыли во время наблюдения за новой сборкой, поэтому она не опубликована.", "The app was closed while the new build was watched, so it was not published.", language: language)
        case "serious_incident": L10n.text("После установки новой сборки случился серьёзный сбой. Автономия остановлена.", "A serious problem followed the installation of the new build. Autonomy is stopped.", language: language)
        case "remote_main_moved", "stale_base": L10n.text("Ветка main изменилась после сборки, поэтому публикация не выполнена.", "The main branch changed after the build, so it was not published.", language: language)
        case "push_uncertain": L10n.text("Неизвестно, дошла ли публикация до удалённого репозитория.", "It is unknown whether the publication reached the remote repository.", language: language)
        case "push_not_confirmed": L10n.text("Публикация прервалась и не дошла до удалённого репозитория.", "The publication was cut off and did not reach the remote repository.", language: language)
        case "slot_displaced": L10n.text("Очередь выпуска заняла другая сборка, поэтому публикация не выполнена. Приложение повторит её до трёх раз.", "Another build took the release slot, so this one was not published. The app tries again up to three times.", language: language)
        case "remote_unreachable": L10n.text("Удалённый репозиторий не ответил, поэтому публикация не выполнена. Приложение повторит её до трёх раз.", "The remote repository did not answer, so the build was not published. The app tries again up to three times.", language: language)
        case "bundle_not_running": L10n.text("Сейчас установлена другая сборка, поэтому публикация не выполнена.", "Another build is installed now, so this one was not published.", language: language)
        case "node_modules_mismatch": L10n.text("Зависимости Web не совпадают с установленными в Web/node_modules, поэтому проверки Web не выполнялись. Установи зависимости и прими ветку вручную.",
                                                "The Web dependencies differ from the ones installed in Web/node_modules, so the Web checks did not run. Install the dependencies and deliver the branch yourself.", language: language)
        case "command_failed": L10n.text("Команда публикации завершилась с ошибкой, поэтому сборка не опубликована.", "The publication command ended with an error, so the build was not published.", language: language)
        case "watchdog_timed_out": L10n.text("Перезапуск для установки сборки не начался вовремя. Установленное приложение не изменилось, публикация не выполнена.",
                                             "The restart that installs the build did not begin in time. The installed app did not change, and nothing was published.", language: language)
        case AutonomyBacklogExecutor.trainReverting: L10n.text("Общая сборка нескольких задач работает с ошибками. Приложение возвращает прежнюю сборку.", "The shared build of several tasks has problems. The app goes back to the previous build.", language: language)
        case AutonomyBacklogExecutor.ambiguousAttribution: L10n.text("После нескольких недавних установок случился сбой, и неясно, какая сборка его вызвала. Автономия остановлена, сборка не опубликована.",
                                                                     "A problem followed several recent installations, and it is unclear which build caused it. Autonomy is stopped, and the build was not published.", language: language)
        case "not_working": L10n.text("За время наблюдения не было ни одного хода, а проверка работы новой сборки не прошла, поэтому она не опубликована.", "No turn ran while the new build was watched, and the check that it works failed, so it was not published.", language: language)
        default: L10n.text("Сборка установлена, но публикация не выполнена (\(code ?? "unknown")).", "The build is installed, but its publication failed (\(code ?? "unknown")).", language: language)
        }
    }
    /// Protected files stopped the run, so the user hands it to the coordinator.
    static func goesToCoordinator(_ run: AutonomyBacklogRun) -> Bool {
        run.state == .quarantined && [.protectedPathsPredicted, .protectedPathViolation, .rebaseConflict].contains(run.quarantineReason)
    }
    /// An agent may repair whatever stopped the run, unless it touched files that only the user may change.
    static func isFixAndMerge(_ run: AutonomyBacklogRun) -> Bool {
        let blocked: [AutonomyBacklogQuarantineReason] = [.cloneTampered, .unsafeFiles]
        return run.state == .quarantined && !goesToCoordinator(run) && !(run.quarantineReason.map(blocked.contains) ?? false)
    }
    static func retryTitle(_ run: AutonomyBacklogRun, language: AppLanguage = L10n.language) -> String {
        isFixAndMerge(run)
            ? L10n.text("Починить и слить агентом", "Fix & Merge with Agent", language: language)
            : L10n.text("Повторить", "Retry", language: language)
    }
    static func retryHelp(_ run: AutonomyBacklogRun, language: AppLanguage = L10n.language) -> String {
        isFixAndMerge(run)
            ? L10n.text("Откроет новый чат агента в проекте с импортированной веткой и инструкциями для исправления, проверки и слияния.",
                        "Opens a new agent chat in the project with the imported branch and instructions to fix, verify, and merge it.", language: language)
            : L10n.text("Начнёт заново в новой копии от текущей основной ветки.", "Starts again in a new checkout from the current base branch.", language: language)
    }
    static func failureNote(_ detail: String, language: AppLanguage = L10n.language) -> String {
        L10n.text("Ошибка: \(detail)", "Error: \(detail)", language: language)
    }
    static func mergeWaitNote(_ failure: AutonomyBacklogExecutor.ActionFailure, language: AppLanguage = L10n.language) -> String {
        L10n.text("Слияние отложено, приложение повторит его само.", "The merge is postponed, and the app tries again by itself.", language: language) + " " + failure.localizedDescription(language: language)
    }
    static func automaticDeliveryTitle(isSwitchboard: Bool = true, isWebOnly: Bool = false, language: AppLanguage = L10n.language) -> String {
        !isSwitchboard ? L10n.text("Сольётся сама", "Merges by itself", language: language)
            : isWebOnly ? L10n.text("Опубликуется сама", "Publishes by itself", language: language)
            : L10n.text("Установится и опубликуется сама", "Installs and publishes by itself", language: language)
    }
    static func drainNote(language: AppLanguage = L10n.language) -> String {
        L10n.text("Приложение перезапустится, когда ты отойдёшь. До этого новые автономные задачи не начинаются, но не дольше 45 минут.",
                  "The app restarts when you are away. Until then no new autonomous task starts, for 45 minutes at most.", language: language)
    }
    static func keepsItemNote(language: AppLanguage = L10n.language) -> String {
        L10n.text("Задачу изменили после начала установки, поэтому приложение не закроет её в бэклоге.", "The item was edited after the installation began, so the app will not close it in the backlog.", language: language)
    }
}

/// Why no backlog item of a project starts: one banner for the whole project (user decision D2).
struct AutonomyBlockerBanner: View {
    var projectName: String?
    let blockers: [AutonomyBacklogExecutor.ProjectBlocker]

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(4)) {
            Text(verbatim: [projectName, Self.title()].compactMap(\.self).joined(separator: " · ")).font(.ui(.callout).weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            ForEach(blockers, id: \.self) { blocker in
                Text(verbatim: (blockers.count > 1 ? "• " : "") + blocker.localizedDescription()).font(.ui(.callout)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(AppPalette.attentionInk).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading).padding(.ui(10))
        .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    static func title(language: AppLanguage = L10n.language) -> String {
        L10n.text("Новые задачи бэклога не запускаются", "New backlog tasks do not start", language: language)
    }
}

/// The banner in the project settings: what the executor found, with the role, the sandbox and the switches as they are now in the window.
struct ProjectAutonomyBlockers: View {
    let model: WorkspaceModel
    @ObservedObject var executor: AutonomyBacklogExecutor
    /// The project with the choices that are not saved yet.
    let edited: Project

    var body: some View {
        let blockers = Self.blockers(edited, model: model, found: executor.blockers[edited.id] ?? [])
        if !blockers.isEmpty { AutonomyBlockerBanner(blockers: blockers) }
    }

    static func blockers(_ project: Project, model: WorkspaceModel, found: [AutonomyBacklogExecutor.ProjectBlocker]) -> [AutonomyBacklogExecutor.ProjectBlocker] {
        var result: [AutonomyBacklogExecutor.ProjectBlocker] = []
        if !model.state.isCoordinatorAutonomyEnabled { result.append(.autonomyOff) }
        if !model.state.isCoordinatorLaunchMandateEnabled { result.append(.launchMandateOff) }
        if let breaker = model.state.autonomyCircuitBreaker, breaker.isOpen { result.append(breaker.isCorrupt ? .breakerCorrupt : .breakerOpen) }
        if !project.usesCommandSandbox { result.append(.sandboxOff) }
        else if AgentRoleCatalog.internalRole(AutonomyBacklogExecutor.backlogWorkerRole(for: project))?.profile(for: project, catalog: model.roleCatalog) ?? AgentRole.unreadableProfile == AgentRole.unreadableProfile {
            result.append(.roleNotAllowed)
        }
        // The rest needs git or the disk, so only the executor knows it.
        let current: Set<AutonomyBacklogExecutor.ProjectBlocker> = [.autonomyOff, .launchMandateOff, .breakerOpen, .breakerCorrupt, .sandboxOff, .roleNotAllowed]
        return result + found.filter { !current.contains($0) }
    }
}

/// One text setting of autonomous work in the project settings.
struct AutonomySettingField: View {
    let title: String
    @Binding var text: String
    let prompt: String
    let explanation: String
    /// The text is a list of file patterns, not a command.
    var isPatternList = false

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(4)) {
            Text(title).font(.ui(.callout)).foregroundStyle(AppPalette.ink)
            TextField(title, text: $text, prompt: Text(verbatim: prompt), axis: isPatternList ? .vertical : .horizontal)
                .lineLimit(isPatternList ? 1...4 : 1...1).textFieldStyle(.roundedBorder).font(.ui(.callout).monospaced()).labelsHidden()
            if isPatternList, (try? AutonomyProtectedPaths.universal(extraPatterns: Self.patterns(text))) == nil {
                Text(L10n.text("Шаблон не может совпасть ни с одним файлом. Пока он здесь, задачи не запускаются.", "A pattern can match no file. No task starts while it is here."))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.problemInk).fixedSize(horizontal: false, vertical: true)
            }
            Text(explanation).font(.ui(.caption)).foregroundStyle(AppPalette.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    static func patterns(_ text: String) -> [String] {
        text.split { $0 == "," || $0.isNewline }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
