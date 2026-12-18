import AppKit
import SwiftUI
import ContextCore
import ContextTranscript

@MainActor enum ProjectVerificationWindow {
    private static var windows: [String: NSWindow] = [:]
    static func show(path: String, model: DeskModel) {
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
            .tint(DeskPalette.accent)
            .environment(\.locale, L10n.locale)
        window.contentView = NSHostingView(rootView: content)
        window.center()
        windows[path] = window
        window.makeKeyAndOrderFront(nil)
    }
}

private struct ProjectVerificationView: View {
    let path: String
    @ObservedObject var model: DeskModel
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
            DeskPalette.border.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    OverlayScrollers().frame(width: 0, height: 0)
                    if let issue {
                        Text(issue).font(.ui(.body)).foregroundStyle(DeskPalette.inkSoft)
                    }
                    if let status {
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
        .background(DeskPalette.sidebar)
        .background(DeskWindowBackground(color: DeskPalette.ns.sidebar))
        .preferredColorScheme(themeStore.theme.colorScheme)
        .onAppear { observer.refresh(projectPath: path) }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("Очередь проверок", "Verification queue"))
                    .font(.ui(.headline))
                    .foregroundStyle(DeskPalette.ink)
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.inkSoft)
            }
            Spacer()
            Button(L10n.text("Обновить", "Refresh")) { observer.refresh(projectPath: path) }
                .buttonStyle(DeskButtonStyle(compact: true))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(DeskPalette.surface)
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
                    .foregroundStyle(DeskPalette.ink)
                Spacer()
                if activeSlot != nil {
                    Button(L10n.text("Освободить слот", "Release slot")) {
                        observer.forceReleaseSlot(projectPath: path)
                    }
                    .buttonStyle(DeskButtonStyle(compact: true))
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
                    .foregroundStyle(DeskPalette.ink)
                HStack(spacing: 6) {
                    Text(VerificationStatus.stageTitle(slot.stage))
                    if let chatLabel { Text("· \(chatLabel)") }
                    if let remaining = slot.remainingSeconds() {
                        Text("· " + formatRemaining(remaining))
                    }
                }
                .font(.ui(.caption))
                .foregroundStyle(slot.isExpired() ? DeskPalette.attentionInk : DeskPalette.inkSoft)
                if isArchivedHolder(slot.holder_requester) {
                    Text(L10n.text("Чат-владелец находится в архиве. Слот можно освободить вручную.",
                                   "The holder chat is archived. You can release the slot manually."))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.attentionInk)
                }
            } else {
                Text(L10n.text("Свободен — следующий чат может сразу запускать сборку.",
                               "Free — the next chat can start verification immediately."))
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.inkSoft)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DeskPalette.borderStrong, lineWidth: 1))
    }

    @ViewBuilder
    private func waitlistSection(status: VerificationStatus) -> some View {
        let entries = (status.waitlist ?? []).filter { !snapshot.removedWaitlistIDs.contains($0.id) }
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text("Очередь ожидания (\(entries.count))", "Waitlist (\(entries.count))"))
                    .font(.ui(.subheadline).weight(.semibold))
                    .foregroundStyle(DeskPalette.ink)
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            let chatName = chatDisplayName(for: entry.requester) ?? entry.title
                            Text("\(index + 1). \(entry.title)")
                                .font(.ui(.body).weight(.medium))
                                .foregroundStyle(DeskPalette.ink)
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
                            .foregroundStyle(entry.status == "missed" ? DeskPalette.attentionInk : DeskPalette.inkSoft)
                        }
                        Spacer()
                        Button(L10n.text("Разбудить", "Wake")) {
                            observer.wakeWaitlistEntryNow(projectPath: path, entry: entry)
                        }
                        .buttonStyle(DeskButtonStyle(compact: true))
                        .disabled(!observer.canManualWake(projectPath: path, entry: entry))
                        Button(L10n.text("Убрать", "Remove")) {
                            observer.removeWaitlistEntry(projectPath: path, entryID: entry.id)
                        }
                        .buttonStyle(DeskButtonStyle(compact: true))
                    }
                    .padding(10)
                    .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DeskPalette.borderStrong, lineWidth: 1))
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
                .foregroundStyle(DeskPalette.ink)
            if activeTasks.isEmpty {
                Text(L10n.text("Активных сборок и проверок сейчас нет.", "No active builds or verifications right now."))
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.inkSoft)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DeskPalette.border, lineWidth: 1))
            } else {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(activeTasks) { task in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(task.title ?? task.id)
                                .font(.ui(.body).weight(.medium))
                                .foregroundStyle(DeskPalette.ink)
                            Text(VerificationStatus.title(task.status))
                                .font(.ui(.caption))
                                .foregroundStyle(DeskPalette.inkSoft)
                            if let blocker = task.blocker {
                                Text(blocker)
                                    .font(.ui(.caption))
                                    .foregroundStyle(DeskPalette.attentionInk)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DeskPalette.borderStrong, lineWidth: 1))
                    }
                }
            }
        }
    }

    private func slotDotColor(_ slot: VerificationStatus.ReleaseSlot?) -> Color {
        guard let slot else { return DeskPalette.positive }
        if slot.isExpired() { return DeskPalette.attention }
        return slot.stage == "building" ? DeskPalette.accent : DeskPalette.attention
    }

    private func chatDisplayName(for requester: [String: String]?) -> String? {
        guard let requester,
              let id = RestartContinuation.chatID(requestedBy: requester, in: model.state.chats),
              let chat = model.state.chats.first(where: { $0.id == id }) else { return nil }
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
