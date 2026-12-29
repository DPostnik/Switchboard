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
