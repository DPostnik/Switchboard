import AppKit
import SwiftUI
import ContextCore
import ContextTranscript

/// Copy for the branch chips and the branch-change banner.
enum GitBranchText {
    static let symbol = "arrow.triangle.branch"

    /// "↑2 ↓1", only the non-zero parts; empty when level with the upstream.
    static func aheadBehind(_ status: GitStatus) -> String {
        [status.ahead > 0 ? "↑\(status.ahead)" : nil, status.behind > 0 ? "↓\(status.behind)" : nil]
            .compactMap { $0 }.joined(separator: " ")
    }

    /// Full branch, upstream with ahead/behind, and uncommitted changes, one per line.
    static func summary(_ status: GitStatus, language: AppLanguage = L10n.language) -> String {
        var lines = [status.branch.map { L10n.text("Ветка: \($0)", "Branch: \($0)", language: language) }
            ?? L10n.text("HEAD отсоединён: \(status.displayName)", "Detached HEAD at \(status.displayName)", language: language)]
        if let upstream = status.upstream {
            lines.append(L10n.text("Вышестоящая ветка: \(upstream) · впереди \(status.ahead), позади \(status.behind)",
                                   "Upstream: \(upstream) · ahead \(status.ahead), behind \(status.behind)", language: language))
        } else if status.branch != nil {
            lines.append(L10n.text("Без вышестоящей ветки", "No upstream", language: language))
        }
        lines.append(status.hasChanges
            ? L10n.text("Незакоммиченных файлов: \(status.changedFiles)", "Uncommitted files: \(status.changedFiles)", language: language)
            : L10n.text("Нет незакоммиченных изменений", "No uncommitted changes", language: language))
        return lines.joined(separator: "\n")
    }

    static func changed(_ change: GitBranchChange, language: AppLanguage = L10n.language) -> String {
        L10n.text("Ветка сменилась: чат работал в \(change.from), сейчас \(change.to)",
                  "Branch changed: this chat worked on \(change.from), now \(change.to)", language: language)
    }

    static func switchBack(_ branch: String, language: AppLanguage = L10n.language) -> String {
        L10n.text("Вернуть \(branch)", "Switch back to \(branch)", language: language)
    }
}

/// Above the composer: the chat's last turn started on another branch than the project is on now.
struct BranchChangeBanner: View {
    @ObservedObject var model: DeskModel
    let width: CGFloat
    @State private var failure: (key: String, text: String)?

    var body: some View {
        if let chat = model.selectedChat, !chat.isArchived, !model.isBusy(threadID: chat.id),
           let path = model.workingDirectory(forChat: chat.id),
           let change = model.gitStatus.branchChange(for: chat, projectPath: path) {
            let key = GitStatusStore.bannerKey(chatID: chat.id, change: change)
            if !model.gitStatus.dismissedBanners.contains(key) {
                banner(chat: chat, path: path, change: change, key: key)
            }
        }
    }

    private func banner(chat: Chat, path: String, change: GitBranchChange, key: String) -> some View {
        let switching = model.gitStatus.switching.contains(path)
        // Switching under a running agent would move its files mid-turn.
        let projectBusy = model.state.chats.contains {
            $0.projectID == chat.projectID && (model.isBusy(threadID: $0.id) || model.isSending(threadID: $0.id))
        }
        return VStack(alignment: .leading, spacing: .ui(6)) {
            HStack(alignment: .firstTextBaseline, spacing: .ui(12)) {
                Label(GitBranchText.changed(change), systemImage: GitBranchText.symbol).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if switching { ProgressView().uiSmallSpinner() }
                Button {
                    Task {
                        let error = await model.gitStatus.switchBranch(path, to: change.from)
                        failure = error.map { (key, $0) }
                    }
                } label: {
                    Text(GitBranchText.switchBack(change.from)).lineLimit(1).truncationMode(.middle)
                }
                .controlSize(.small).frame(maxWidth: .ui(240))
                .disabled(switching || projectBusy)
                .help(projectBusy
                      ? L10n.text("Дождись, пока чаты этого проекта закончат работу", "Wait until the chats in this project are idle")
                      : L10n.text("Выполнить git switch \(change.from) в папке проекта. Без принудительного переключения и stash: если git откажет, будет показана его ошибка.",
                                  "Run git switch \(change.from) in the project folder. No force and no stash: if git refuses, its error is shown."))
                Button { model.gitStatus.dismissBanner(key) } label: { Image(systemName: "xmark") }
                    .buttonStyle(PointerButtonStyle(base: .plain))
                    .help(L10n.text("Скрыть", "Dismiss"))
                    .accessibilityLabel(L10n.text("Скрыть уведомление о ветке", "Dismiss the branch notice"))
            }
            if let failure, failure.key == key {
                // Accepts the proposed height: fixedSize(vertical: true) inside ChatView's VStack
                // wraps at NavigationSplitView's zero-width probe and inflates the window.
                Text(failure.text).font(.ui(.caption)).foregroundStyle(DeskPalette.problemInk)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
        }
        .font(.ui(.callout))
        .frame(maxWidth: width, alignment: .leading).padding(.horizontal, .ui(24)).padding(.vertical, .ui(8))
    }
}

/// When to read git status: the sidebar's projects and their chats' worktrees are tracked (and watched), the selected project is read
/// again on selection, and every tracked folder when the app becomes active.
struct GitStatusTracking: ViewModifier {
    @ObservedObject var model: DeskModel

    func body(content: Content) -> some View {
        content
            .onChange(of: model.trackedGitPaths, initial: true) { _, paths in model.gitStatus.track(paths) }
            .onChange(of: model.projectID) { _, _ in model.gitStatus.refresh(model.selectedProject?.path) }
            .onChange(of: model.chatID) { _, chatID in model.gitStatus.refresh(chatID.flatMap(model.workingDirectory(forChat:))) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                model.gitStatus.refreshAll()
            }
    }
}
