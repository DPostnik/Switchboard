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
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 520),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = L10n.text("Проверки проекта", "Project verification")
        let content = ProjectVerificationView(path: path, model: model, observer: model.verificationObserver)
            .buttonStyle(PointerButtonStyle(base: .automatic))
            .modifier(InterfaceZoomed())
            .tint(DeskPalette.accent)
            .preferredColorScheme(AppThemeStore.shared.theme.colorScheme)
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

    private var snapshot: ProjectVerificationSnapshot {
        observer.snapshots[path] ?? ProjectVerificationSnapshot()
    }
    private var status: VerificationStatus? { snapshot.status }
    private var issue: String? { snapshot.issue }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.text("Общая очередь проверок", "Shared verification queue")).font(.ui(.headline)).foregroundStyle(DeskPalette.ink)
                Spacer()
                Button(L10n.text("Обновить", "Refresh")) { observer.refresh(projectPath: path) }
                    .buttonStyle(DeskButtonStyle(compact: true))
            }
            Text(URL(fileURLWithPath: path).lastPathComponent).foregroundStyle(DeskPalette.muted)
            if let issue { Text(issue).foregroundStyle(DeskPalette.muted) }

            if let status {
                releaseSlotCard(status: status)
                waitlistSection(status: status)

                if status.tasks.isEmpty {
                    Text(L10n.text("Задач в очереди пока нет.", "No tasks in the queue yet.")).foregroundStyle(DeskPalette.muted)
                } else {
                    Text(L10n.text("Задачи проверки", "Verification tasks")).font(.ui(.subheadline).weight(.medium)).foregroundStyle(DeskPalette.ink)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(status.tasks.reversed()) { task in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(task.title ?? task.id).fontWeight(.medium).foregroundStyle(DeskPalette.ink)
                                    Text(VerificationStatus.title(task.status)).font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
                                    if let blocker = task.blocker {
                                        Text(blocker).font(.ui(.caption)).foregroundStyle(DeskPalette.attentionInk).textSelection(.enabled)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.border))
                            }
                        }
                    }
                }
                if let batch = status.batches?.last {
                    HStack {
                        Text(L10n.text("Последняя партия: ", "Latest batch: ") + VerificationStatus.title(batch.status))
                        Spacer()
                        Text(L10n.text("Ожидание: \(batch.waitingSeconds) с", "Waiting: \(batch.waitingSeconds)s"))
                        if let seconds = batch.runningSeconds {
                            Text(L10n.text("Проверка: \(seconds) с", "Verification: \(seconds)s"))
                        }
                    }.font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
                }
            }
            Spacer(minLength: 0)
            Text(L10n.text("Результат проверки относится к зафиксированным изменениям. Слот релиза сериализует сборку, перезапуск и публикацию.",
                           "Verification applies to fixed changes. The release slot serializes builds, restarts, and publication."))
                .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
        }
        .padding(20)
        .frame(minWidth: 500, minHeight: 380)
        .background(DeskPalette.canvas)
        .background(DeskWindowBackground())
        .onAppear { observer.refresh(projectPath: path) }
    }

    @ViewBuilder
    private func releaseSlotCard(status: VerificationStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.text("Слот релиза", "Release slot")).font(.ui(.subheadline).weight(.semibold)).foregroundStyle(DeskPalette.ink)
                Spacer()
                if let slot = status.release_slot, !snapshot.forceReleasedSlotIDs.contains(slot.slot_id) {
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
            if let slot = status.release_slot, !snapshot.forceReleasedSlotIDs.contains(slot.slot_id) {
                let chatLabel = chatDisplayName(for: slot.holder_requester)
                Text(slot.holder_title).fontWeight(.medium).foregroundStyle(DeskPalette.ink)
                HStack(spacing: 8) {
                    Text(VerificationStatus.stageTitle(slot.stage))
                    if let chatLabel { Text("· \(chatLabel)") }
                    if let remaining = slot.remainingSeconds() {
                        Text("· " + formatRemaining(remaining))
                    }
                }
                .font(.ui(.caption))
                .foregroundStyle(slot.isExpired() ? DeskPalette.attentionInk : DeskPalette.muted)
                if isArchivedHolder(slot.holder_requester) {
                    Text(L10n.text("Чат-владелец находится в архиве. Слот можно освободить вручную.",
                                   "The holder chat is archived. You can release the slot manually."))
                        .font(.ui(.caption)).foregroundStyle(DeskPalette.attentionInk)
                }
            } else {
                Text(L10n.text("Свободен — следующий чат может сразу запускать сборку.",
                               "Free — the next chat can start verification immediately."))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.border))
    }

    @ViewBuilder
    private func waitlistSection(status: VerificationStatus) -> some View {
        let entries = (status.waitlist ?? []).filter { !snapshot.removedWaitlistIDs.contains($0.id) }
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("Очередь ожидания (\(entries.count))", "Waitlist (\(entries.count))"))
                    .font(.ui(.subheadline).weight(.semibold)).foregroundStyle(DeskPalette.ink)
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            let chatName = chatDisplayName(for: entry.requester) ?? entry.title
                            Text("\(index + 1). \(entry.title)").fontWeight(.medium).foregroundStyle(DeskPalette.ink)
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
                            .foregroundStyle(entry.status == "missed" ? DeskPalette.attentionInk : DeskPalette.muted)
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
                    .padding(8)
                    .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.border))
                }
            }
        }
    }

    private func chatDisplayName(for requester: [String: String]?) -> String? {
        guard let requester,
              let id = RestartContinuation.chatID(requestedBy: requester, in: model.state.chats),
              let chat = model.state.chats.first(where: { $0.id == id }) else { return nil }
        return chat.title
    }

    private func isArchivedHolder(_ requester: [String: String]?) -> Bool {
        guard let requester, !requester.isEmpty else { return false }
        // Check if requester matches an archived chat.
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
