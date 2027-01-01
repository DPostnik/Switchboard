import AppKit
import SwiftUI
import AppCore
import AppTranscript

@MainActor enum ProjectVerificationWindow {
    private static var windows: [String: NSWindow] = [:]
    static func show(path: String, model: WorkspaceModel) {
        if let window = windows[path] {
            model.verificationObserver.refresh(projectPath: path)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 420),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = L10n.text("Проверки проекта", "Project verification")
        let content = ProjectVerificationView(path: path, model: model, observer: model.verificationObserver)
            .buttonStyle(PointerButtonStyle(base: .automatic))
            .modifier(InterfaceZoomed())
            .tint(AppPalette.accent)
            .environment(\.locale, L10n.locale)
        window.contentView = NSHostingView(rootView: content)
        window.center()
        windows[path] = window
        window.makeKeyAndOrderFront(nil)
    }
}

private struct ProjectVerificationView: View {
    let path: String
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var observer: VerificationQueueObserver
    @State private var themeStore = AppThemeStore.shared

    private var snapshot: ProjectVerificationSnapshot {
        observer.snapshots[path] ?? ProjectVerificationSnapshot()
    }
    private var status: VerificationStatus? { snapshot.status }
    private var issue: String? { snapshot.issue }

    var body: some View {
        let _ = themeStore.theme
        VStack(alignment: .leading, spacing: 0) {
            header
            AppPalette.border.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    OverlayScrollers().frame(width: 0, height: 0)
                    if let project = model.state.projects.first(where: { $0.path == path }) { ReleasePoolStrip(model: model, projectID: project.id) }
                    if let issue {
                        Text(issue).font(.ui(.body)).foregroundStyle(AppPalette.inkSoft)
                    }
                    if let status {
                        trainStatusCard(status: status)
                        releaseSlotCard(status: status)
                        waitlistSection(status: status)
                        activeTasksSection(status: status)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 460, minHeight: 300)
        .background(AppPalette.sidebar)
        .background(AppWindowBackground(color: AppPalette.ns.sidebar))
        .preferredColorScheme(themeStore.theme.colorScheme)
        .onAppear { observer.refresh(projectPath: path) }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("Очередь проверок", "Verification queue"))
                    .font(.ui(.headline))
                    .foregroundStyle(AppPalette.ink)
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.inkSoft)
            }
            Spacer()
            Button(L10n.text("Обновить", "Refresh")) { observer.refresh(projectPath: path) }
                .buttonStyle(AppButtonStyle(compact: true))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(AppPalette.surface)
    }

    @ViewBuilder
    private func trainStatusCard(status: VerificationStatus) -> some View {
        let train = status.active_train
        let baseBroken = status.base_health?.status == "base_broken"
        if train != nil || baseBroken {
            VStack(alignment: .leading, spacing: 6) {
                if let train {
                    Text(VerificationStatus.trainSummaryLine(train))
                        .font(.ui(.subheadline).weight(.semibold))
                        .foregroundStyle(AppPalette.ink)
                    let counts = trainCounts(train)
                    if !counts.isEmpty {
                        Text(counts)
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.inkSoft)
                    }
                }
                if baseBroken {
                    Text(L10n.text("Текущий HEAD не проходит собственные проверки (base_broken).",
                                   "The current HEAD fails its own checks (base_broken)."))
                        .font(.ui(.caption).weight(.semibold))
                        .foregroundStyle(AppPalette.attentionInk)
                }
                if let detail = train?.detail ?? (baseBroken ? status.base_health?.detail : nil), !detail.isEmpty {
                    Text(detail)
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.inkSoft)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AppPalette.borderStrong, lineWidth: 1))
        }
    }

    private func trainCounts(_ train: VerificationStatus.TrainRun) -> String {
        [(train.survivor_task_ids, L10n.text("Остались в пачке", "Still in the batch")),
         (train.culprit_task_ids, L10n.text("С ошибкой", "Failing")),
         (train.conflict_task_ids, L10n.text("Конфликты", "Conflicts"))]
            .compactMap { ids, label in ids.flatMap { $0.isEmpty ? nil : "\(label): \($0.count)" } }
            .joined(separator: " · ")
    }

    private func participantCount(_ slot: VerificationStatus.ReleaseSlot) -> String? {
        guard slot.slot_kind == "train", let count = slot.participant_requesters?.count, count > 1 else { return nil }
        let tens = count % 100, ones = count % 10
        let russian = (11...14).contains(tens) ? "чатов" : ones == 1 ? "чат" : (2...4).contains(ones) ? "чата" : "чатов"
        return L10n.text("\(count) \(russian)", "\(count) chats")
    }

    @ViewBuilder
    private func releaseSlotCard(status: VerificationStatus) -> some View {
        let activeSlot: VerificationStatus.ReleaseSlot? = {
            guard let slot = status.release_slot, !snapshot.forceReleasedSlotIDs.contains(slot.slot_id) else { return nil }
            return slot
        }()
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(slotDotColor(activeSlot))
                    .frame(width: 8, height: 8)
                Text(L10n.text("Слот релиза", "Release slot"))
                    .font(.ui(.subheadline).weight(.semibold))
                    .foregroundStyle(AppPalette.ink)
                Spacer()
                if activeSlot != nil {
                    Button(L10n.text("Освободить слот", "Release slot")) {
                        observer.forceReleaseSlot(projectPath: path)
                    }
                    .buttonStyle(AppButtonStyle(compact: true))
                    .disabled(snapshot.executorActive)
                    .help(snapshot.executorActive
                          ? L10n.text("Дождитесь завершения активной сборки или остановите её в чате.",
                                      "Wait for the active build to finish or stop it in its chat.")
                          : L10n.text("Снять текущий слот релиза и передать очередь следующему чату.",
                                      "Release the current slot and hand the queue to the next waiting chat."))
                }
            }
            if let slot = activeSlot {
                let chatLabel = chatDisplayName(for: slot.holder_requester)
                Text(slot.holder_title)
                    .font(.ui(.body).weight(.medium))
                    .foregroundStyle(AppPalette.ink)
                HStack(spacing: 6) {
                    Text(VerificationStatus.stageTitle(slot.stage))
                    if let chatLabel { Text("· \(chatLabel)") }
                    if let participants = participantCount(slot) { Text("· \(participants)") }
                    if let remaining = slot.remainingSeconds() {
                        Text("· " + formatRemaining(remaining))
                    }
                }
                .font(.ui(.caption))
                .foregroundStyle(slot.isExpired() ? AppPalette.attentionInk : AppPalette.inkSoft)
                if isArchivedHolder(slot.holder_requester) {
                    Text(L10n.text("Чат-владелец находится в архиве. Слот можно освободить вручную.",
                                   "The holder chat is archived. You can release the slot manually."))
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.attentionInk)
                }
            } else {
                Text(L10n.text("Свободен — следующий чат может сразу запускать сборку.",
                               "Free — the next chat can start verification immediately."))
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.inkSoft)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AppPalette.borderStrong, lineWidth: 1))
    }

    @ViewBuilder
    private func waitlistSection(status: VerificationStatus) -> some View {
        let entries = (status.waitlist ?? []).filter { !snapshot.removedWaitlistIDs.contains($0.id) }
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text("Очередь ожидания (\(entries.count))", "Waitlist (\(entries.count))"))
                    .font(.ui(.subheadline).weight(.semibold))
                    .foregroundStyle(AppPalette.ink)
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            let chatName = chatDisplayName(for: entry.requester) ?? entry.title
                            Text("\(index + 1). \(entry.title)")
                                .font(.ui(.body).weight(.medium))
                                .foregroundStyle(AppPalette.ink)
                            HStack(spacing: 6) {
                                Text(chatName)
                                Text("·")
                                Text(entry.kind == "non_live"
                                     ? L10n.text("без перезапуска", "non-live")
                                     : L10n.text("релиз", "release"))
                                Text("·")
                                Text(VerificationStatus.waitlistStatusTitle(entry.status))
                            }
                            .font(.ui(.caption))
                            .foregroundStyle(entry.status == "missed" ? AppPalette.attentionInk : AppPalette.inkSoft)
                        }
                        Spacer()
                        Button(L10n.text("Разбудить", "Wake")) {
                            observer.wakeWaitlistEntryNow(projectPath: path, entry: entry)
                        }
                        .buttonStyle(AppButtonStyle(compact: true))
                        .disabled(!observer.canManualWake(projectPath: path, entry: entry))
                        Button(L10n.text("Убрать", "Remove")) {
                            observer.removeWaitlistEntry(projectPath: path, entryID: entry.id)
                        }
                        .buttonStyle(AppButtonStyle(compact: true))
                    }
                    .padding(10)
                    .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AppPalette.borderStrong, lineWidth: 1))
                }
            }
        }
    }

    @ViewBuilder
    private func activeTasksSection(status: VerificationStatus) -> some View {
        let activeTasks = status.activeQueueTasks(forceReleasedSlotIDs: snapshot.forceReleasedSlotIDs, limit: 10)
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("Активные задачи (\(activeTasks.count))", "Active tasks (\(activeTasks.count))"))
                .font(.ui(.subheadline).weight(.semibold))
                .foregroundStyle(AppPalette.ink)
            if activeTasks.isEmpty {
                Text(L10n.text("Активных сборок и проверок сейчас нет.", "No active builds or verifications right now."))
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.inkSoft)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AppPalette.border, lineWidth: 1))
            } else {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(activeTasks) { task in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(task.title ?? task.id)
                                .font(.ui(.body).weight(.medium))
                                .foregroundStyle(AppPalette.ink)
                            Text(VerificationStatus.title(task.status))
                                .font(.ui(.caption))
                                .foregroundStyle(AppPalette.inkSoft)
                            if let blocker = task.blocker {
                                Text(blocker)
                                    .font(.ui(.caption))
                                    .foregroundStyle(AppPalette.attentionInk)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(AppPalette.borderStrong, lineWidth: 1))
                    }
                }
            }
        }
    }

    private func slotDotColor(_ slot: VerificationStatus.ReleaseSlot?) -> Color {
        guard let slot else { return AppPalette.positive }
        if slot.isExpired() { return AppPalette.attention }
        return slot.stage == "building" ? AppPalette.accent : AppPalette.attention
    }

    private func chatDisplayName(for requester: [String: String]?) -> String? {
        guard let requester,
              let id = RestartContinuation.chatID(requestedBy: requester, in: model.state.chats),
              let chat = model.chat(id) else { return nil }
        return chat.title
    }

    private func isArchivedHolder(_ requester: [String: String]?) -> Bool {
        guard let requester, !requester.isEmpty else { return false }
        for profile in AgentIntegrationFactory.profiles.reversed() {
            guard let key = profile.restartRequester?.key, let nativeID = requester[key] else { continue }
            let session = AgentSessionReference(connection: profile.connection, nativeID: nativeID)
            if let chat = model.state.chats.first(where: { $0.nativeSession == session }) {
                return chat.isArchived
            }
        }
        return false
    }

    private func formatRemaining(_ seconds: Int) -> String {
        if seconds <= 0 { return L10n.text("таймаут истёк", "expired") }
        let mins = seconds / 60
        let secs = seconds % 60
        if mins > 0 {
            return L10n.text("осталось \(mins) мин", "\(mins) min left")
        }
        return L10n.text("осталось \(secs) с", "\(secs)s left")
    }
}

/// The release pool in words. The Web has the same texts in `Web/src/components/HostBanners.tsx`.
enum ReleasePoolText {
    static func phase(_ status: BatchPoolStatusSnapshot) -> String {
        switch BatchPoolPhaseCode(rawValue: status.phaseCode) {
        case .idle where status.readyCount > 0 && !status.canFlush: L10n.text("В пачке: \(status.readyCount)", "Queued in batch: \(status.readyCount)")
        case .idle where status.readyCount == 0 && (status.unpublishedCount ?? 0) > 0:
            L10n.text("Изменения установлены, но не опубликованы (\(status.unpublishedCount ?? 0))", "Changes installed but not published (\(status.unpublishedCount ?? 0))")
        case .idle: L10n.text("Готово к выпуску: \(status.readyCount)", "Ready to release: \(status.readyCount)")
        case .building: L10n.text("Пачка собирается", "The batch is building")
        case .waitingForQueue: L10n.text("Пачка ждёт очереди", "The batch waits for the queue")
        case .integrating: L10n.text("Агент решает конфликт веток", "An agent resolves a branch conflict")
        case .stagedAwaitingRestart: L10n.text("Сборка готова и ждёт перезапуска", "The build is ready and waits for a restart")
        case .soak: L10n.text("Новая сборка под наблюдением", "The new build is under observation")
        case .awaitingManualLive: L10n.text("Проверь изменения в новой сборке", "Check the changes in the new build")
        case .reverted: L10n.text("Пачка отменена, возврат к прежней сборке", "The batch was rolled back to the previous build")
        case .failed: L10n.text("Пачка не выпущена", "The batch was not released")
        case nil: L10n.text("Неизвестный этап пачки", "Unknown step of the batch")
        }
    }
    static func error(_ code: String) -> String {
        switch code.hasPrefix("reverted_") ? String(code.dropFirst("reverted_".count)) : code {
        case "verification_queue_busy": L10n.text("Очередь проверок занята", "The verification queue is busy")
        case "remote_unreachable": L10n.text("Нет связи с GitHub", "GitHub is not reachable")
        case "tests_failed", "every_change_failed": L10n.text("Тесты не прошли", "The tests failed")
        case "build_failed": L10n.text("Сборка не удалась", "The build failed")
        case "merge_conflict", "build_conflict", "unresolved_conflict": L10n.text("Конфликт изменений", "The changes conflict")
        case "stale_base", "main_keeps_moving": L10n.text("Ветка main изменилась", "The main branch changed")
        case "slot_displaced": L10n.text("Очередь выпуска заняла другая сборка", "Another build took the release slot")
        case BatchReleaseCoordinator.slotDisplacedExhaustedCode: L10n.text("Другие сборки трижды занимали очередь выпуска. Передай ветку ещё раз", "Other builds took the release slot three times. Park the branch again")
        case "restart_failed": L10n.text("Перезапуск не удался", "The restart failed")
        case "not_working": L10n.text("Новая сборка не работает", "The new build does not work")
        case "live_check_timed_out": L10n.text("Проверка в приложении не выполнена вовремя", "The check in the app was not done in time")
        case "push_uncertain": L10n.text("Неизвестно, дошла ли публикация", "The result of the publication is unknown")
        case "restart_pending": L10n.text("Сначала приложение перезапустится", "The app restarts first")
        case "starting_up": L10n.text("Приложение ещё запускается", "The app is still starting")
        case "autonomy_paused": L10n.text("Автономная работа на паузе", "Autonomous work is paused")
        case "missing_release_access": L10n.text("Проекту нужны доступы GitHub и Apple Signing", "The project needs GitHub and Apple Signing access")
        case "not_published": L10n.text("Публикация не удалась, её можно повторить", "The publication failed and can be tried again")
        case "timed_out": L10n.text("Время вышло", "The time ran out")
        default: L10n.text("Код: \(code)", "Code: \(code)")
        }
    }
    /// Nothing for a start: the phase shows it.
    static func refusal(_ result: BatchReleaseCoordinator.FlushResult) -> String? {
        switch result {
        case .started: nil
        case .stalePoolDigest: L10n.text("Пачка изменилась. Проверь её и нажми ещё раз.", "The batch changed. Check it and try again.")
        case .alreadyRunning: L10n.text("Пачка уже выпускается.", "The batch is already on its way.")
        case .empty: L10n.text("В пачке ничего нет.", "The batch is empty.")
        case .unavailable: L10n.text("Сейчас выпуск недоступен.", "A release is not available now.")
        }
    }

    static var publishChecked: String { L10n.text("Проверено, опубликовать", "Checked, publish") }
    static var staleCheck: String { L10n.text("Изменения уже другие. Проверь их и нажми ещё раз.", "The changes are different now. Check them and try again.") }
    private static var publishUnavailable: String { L10n.text("Сейчас публикация недоступна. Повтори позже.", "Publishing is not available now. Try again later.") }
    static func outcome(_ result: BatchReleaseCoordinator.ManualLiveConfirmResult) -> String {
        switch result {
        case .confirmed: L10n.text("Проверка принята, изменения публикуются.", "The check is accepted, the changes are being published.")
        case .staleDigest: staleCheck
        case .unavailable: publishUnavailable
        case .rolledBack(let code): L10n.text("Сборка не опубликована, идёт откат. ", "The build is not published and is rolled back. ") + error(code)
        }
    }
    static func outcome(_ result: BatchReleaseCoordinator.PublishUnpublishedResult) -> String {
        switch result {
        case .published(let count): L10n.text("Опубликовано: \(count)", "Published: \(count)")
        case .reparked(let count, _): L10n.text("Уже работает другая сборка. Вернулись в пачку: \(count)", "Another build runs already. Returned to the batch: \(count)")
        case .staleTarget: staleCheck
        case .unavailable: publishUnavailable
        case .failed(let code): L10n.text("Не опубликовано. ", "Not published. ") + error(code)
        }
    }
}

/// The release pool of the project that this app is built from; nothing in other projects and while the pool is idle and empty.
struct ReleasePoolStrip: View {
    let model: WorkspaceModel
    let projectID: UUID

    var body: some View {
        let store = model.batchReleases.statusStore
        if store.projectID == projectID, store.status.isVisible {
            ReleasePoolCard(status: store.status) { digest in
                guard let project = model.project(projectID) else { return .unavailable }
                return await model.flushBatchPool(projectPath: project.path, expectedPoolDigest: digest)
            } confirmLive: { await model.batchReleases.confirmManualLive(expectedDigest: $0) } publishUnpublished: {
                await model.batchReleases.publishUnpublished(expectedDigest: $0)
            } dismiss: { model.batchReleases.dismissFailure($0) }
        }
    }
}

/// Every text has a line limit: the sidebar measures its rows at zero width too.
struct ReleasePoolCard: View {
    let status: BatchPoolStatusSnapshot
    let flush: (String) async -> BatchReleaseCoordinator.FlushResult
    let confirmLive: (String) async -> BatchReleaseCoordinator.ManualLiveConfirmResult
    let publishUnpublished: (String) async -> BatchReleaseCoordinator.PublishUnpublishedResult
    let dismiss: (String) -> Void
    /// The pool that the user saw when they pressed the button.
    private struct Offer { let digest: String, title: String }
    @State private var offer: Offer?
    private enum Action { case build, restart, confirmLive }
    @State private var sending: Action?
    @State private var refusal: String?

    private var phase: BatchPoolPhaseCode? { BatchPoolPhaseCode(rawValue: status.phaseCode) }
    private var isTrouble: Bool { phase == .failed || phase == .reverted || phase == .awaitingManualLive || (status.unpublishedCount ?? 0) > 0 }
    private var isFlushing: Bool { sending == .build || sending == .restart }
    private var flushTitle: String? {
        if isFlushing { return sending == .restart ? L10n.text("Перезапуск…", "Restarting…") : L10n.text("Сборка пачки…", "Building batch…") }
        guard status.canFlush, status.poolDigest != nil else { return nil }
        if phase == .stagedAwaitingRestart { return L10n.text("Перезапустить сейчас", "Restart now") }
        return status.readyCount > 0 ? L10n.text("Собрать пачку (\(status.readyCount))", "Build batch (\(status.readyCount))") : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                Text(ReleasePoolText.phase(status)).font(.ui(.callout).weight(.medium)).lineLimit(2)
                    .foregroundStyle(isTrouble ? AppPalette.attentionInk : AppPalette.ink)
                if let failureID = status.failureID {
                    Spacer(minLength: 0)
                    Button { dismiss(failureID) } label: {
                        Image(systemName: "xmark").font(.ui(.caption).weight(.semibold)).foregroundStyle(AppPalette.muted).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.text("Скрыть", "Dismiss")).accessibilityLabel(L10n.text("Скрыть", "Dismiss"))
                }
            }
            if let code = status.errorCode { note(ReleasePoolText.error(code)).help(code) }
            if let title = status.blockingChatTitle { note(L10n.text("Ждёт чат: \(title)", "Waits for the chat: \(title)")) }
            if let refusal { note(refusal) }
            if phase == .idle, status.readyCount > 0, !status.canFlush, sending == nil, status.errorCode == nil, refusal == nil {
                note(L10n.text("Выпуск сейчас недоступен", "Release is currently unavailable"))
            }
            if let digest = status.manualLiveConfirmDigest {
                publishButton { ReleasePoolText.outcome(await confirmLive(digest)) }
            } else if let digest = status.unpublishedConfirmDigest {
                publishButton { ReleasePoolText.outcome(await publishUnpublished(digest)) }
            }
            if let flushTitle {
                button(flushTitle, isBusy: isFlushing) {
                    guard let digest = status.poolDigest else { return }
                    refusal = nil
                    offer = Offer(digest: digest, title: flushTitle)
                }.disabled(sending != nil)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.ui(10))
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(isTrouble ? AppPalette.attentionBorder : AppPalette.borderStrong, lineWidth: 1))
        .alert(offer?.title ?? "", isPresented: Binding(get: { offer != nil }, set: { if !$0 { offer = nil } }), presenting: offer) { offer in
            Button(offer.title) { run(phase == .stagedAwaitingRestart ? .restart : .build) { refusal = ReleasePoolText.refusal(await flush(offer.digest)) } }
            Button(L10n.text("Отмена", "Cancel"), role: .cancel) {}
        } message: { _ in
            Text(L10n.text("Switchboard перезапустится, когда чаты закончат текущую работу. Веб-версия ненадолго отключится и подключится снова.",
                           "Switchboard restarts when the chats finish their current work. The web version disconnects for a short time and connects again."))
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft).lineLimit(2).help(text)
    }
    private func button(_ title: String, isBusy: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: .ui(6)) {
                if isBusy { ProgressView().controlSize(.small) }
                Text(title).lineLimit(1)
            }
        }.buttonStyle(AppButtonStyle(compact: true))
    }
    private func publishButton(_ action: @escaping () async -> String) -> some View {
        button(ReleasePoolText.publishChecked, isBusy: sending == .confirmLive) {
            run(.confirmLive) {
                refusal = nil
                refusal = await action()
            }
        }.disabled(sending != nil)
    }
    private func run(_ kind: Action, _ action: @escaping () async -> Void) {
        guard sending == nil else { return }
        sending = kind
        Task { await action(); sending = nil }
    }
}
