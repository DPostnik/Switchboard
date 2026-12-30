import AppKit
import Foundation
import AppCore

@MainActor extension WorkspaceModel {
    func moveProject(_ id: UUID, to targetID: UUID) -> Bool {
        guard state.moveProject(id, to: targetID) else { return false }
        persist()
        return true
    }

    func moveChat(_ id: String, to targetID: String) -> Bool {
        guard !isChangingChat(id), !isChangingChat(targetID), state.moveChat(id, to: targetID) else { return false }
        persist()
        return true
    }

    func toggleChatPin(_ id: String) {
        if state.toggleChatPin(id) { persist() }
    }

    func openProject() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = true; panel.prompt = L10n.text("Добавить проект", "Add project")
        panel.message = L10n.text("Выбери папку проекта. Можно выбрать несколько. Повторное добавление скрытого проекта вернёт его чаты.", "Choose a project folder. You can select more than one. Adding a hidden project again restores its chats.")
        guard panel.runModal() == .OK else { return }
        if let firstID = addProjects(paths: panel.urls.map(\.path)).first { selectProject(firstID) }
    }
    func addProjects(paths: [String]) -> [UUID] {
        let ids = paths.map { state.addProject(path: $0) }
        // A new project starts with the presets its files suggest; project settings change them.
        _ = state.migrateAccessPresets()
        persist()
        return ids
    }
    func renameProject(_ id: UUID, to name: String) {
        if state.renameProject(id, to: name) { persist() }
    }
    func hideProject(_ id: UUID) async {
        guard state.hideProject(id) else { return }
        if projectID == id {
            projectID = state.visibleProjects.first?.id
            newChat()
        }
        do { try await store.save(state) } catch { self.error = error.localizedDescription }
    }
    func showProject(_ id: UUID) {
        guard state.showProject(id) else { return }
        persist()
        selectProject(id)
    }
    /// The project's folder is gone, for example after it was renamed or moved.
    func projectFolderMissing(_ project: Project) -> Bool {
        let now = ContinuousClock.now
        if let cached = projectFolderCache[project.path] {
            // Stale entries trigger an off-main-actor refresh instead of running synchronous `fileExists` inside SwiftUI `body`.
            if cached.checkedAt.duration(to: now) >= Self.projectFolderCacheTTL,
               projectFolderRefreshScheduledAt.map({ $0.duration(to: now) >= Self.projectFolderCacheTTL }) ?? true {
                projectFolderRefreshScheduledAt = now
                refreshProjectFolderCache()
            }
            return cached.missing
        }
        var directory: ObjCBool = false
        let missing = !FileManager.default.fileExists(atPath: project.path, isDirectory: &directory) || !directory.boolValue
        projectFolderCache[project.path] = (missing, now)
        return missing
    }

    /// Re-checks project folders off `@MainActor` and publishes only if any folder's missing state changed.
    func refreshProjectFolderCache() {
        let paths = state.projects.map(\.path)
        guard !paths.isEmpty else { projectFolderCache.removeAll(); return }
        Task { [weak self] in
            let results = await Task.detached(priority: .utility) { () -> [String: Bool] in
                var map: [String: Bool] = [:]
                for path in paths {
                    var directory: ObjCBool = false
                    map[path] = !FileManager.default.fileExists(atPath: path, isDirectory: &directory) || !directory.boolValue
                }
                return map
            }.value
            guard let self else { return }
            let now = ContinuousClock.now
            var changed = false
            for (path, missing) in results {
                if self.projectFolderCache[path]?.missing != missing { changed = true }
                self.projectFolderCache[path] = (missing, now)
            }
            if changed { self.objectWillChange.send() }
        }
    }
    func chooseMovedProjectFolder(_ id: UUID) {
        guard let project = project(id) else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.prompt = L10n.text("Выбрать", "Choose")
        panel.message = L10n.text("Где теперь папка проекта «\(project.name)»? Если там уже есть проект, чаты перейдут в него.",
                                  "Where is the folder of \(project.name) now? If a project already uses it, the chats move to that project.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await relocateProject(id, to: url.path) }
    }
    /// Why the project cannot move now: one of its chats works or waits for an answer.
    func projectRelocationBlocker(_ id: UUID) -> String? {
        let waiting = Set(pending.map(\.threadID))
        guard let busy = state.chats.first(where: {
            $0.projectID == id && (isBusy(threadID: $0.id) || isChangingChat($0.id) || runs[$0.id]?.sending == true || waiting.contains($0.id))
        }) else { return nil }
        return L10n.text("Чат «\(busy.title)» сейчас работает. Дождись конца хода и попробуй снова.", "The chat \(busy.title) is working. Wait for the turn to end and try again.")
    }
    /// Points a project at its moved folder, or merges it into the project that already has that folder (`relocateProject`).
    /// Agent sessions are pointed at the new folder first, so the chats go on in it; a chat with its own worktree keeps it.
    func relocateProject(_ id: UUID, to path: String) async {
        guard let project = project(id) else { return }
        if let blocker = projectRelocationBlocker(id) {
            error = blocker
            return
        }
        let chats = state.chats.filter { $0.projectID == id }
        let directory = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        var failed: [String] = []
        for chat in chats where chat.worktree == nil && !isScheduledRecord(chat.id) {
            do { try await clientForChat(chat.id).relocate(sessionForChat(chat.id), to: directory) }
            catch { failed.append(chat.title) }
        }
        do { try BrowserProfileStore().moveProject(from: project.path, to: directory) }
        catch { failed.append(L10n.text("профили браузера", "browser profiles")) }
        guard let result = state.relocateProject(id, to: directory) else { return }
        projectFolderCache.removeValue(forKey: project.path)
        projectFolderCache.removeValue(forKey: directory)
        var target = id
        if case .merged(let into) = result {
            target = into
            for var job in jobLedger.jobs where job.projectID == id {
                job.projectID = into
                do { jobLedger = try await jobStore.save(job) } catch { failed.append(job.name) }
            }
        }
        persist()
        selectProject(target)
        if !failed.isEmpty {
            error = L10n.text("Папка проекта обновлена, но не всё удалось перенести: \(failed.joined(separator: ", ")). Эти чаты могут не продолжиться.",
                              "The project folder was updated, but some items did not move: \(failed.joined(separator: ", ")). These chats may not continue.")
        }
    }
    /// Archives the project's chats and removes it from the sidebar; the archive keeps its chats, and restoring one
    /// brings the project back. Scheduled jobs block it: they would keep running in a project that is gone.
    /// False when it stays; `error` then says why.
    @discardableResult func deleteProject(_ id: UUID) async -> Bool {
        guard state.projects.contains(where: { $0.id == id }) else { return false }
        if let blocker = projectDeletionBlocker(id) {
            error = blocker
            return false
        }
        // First: wait for any running worker of this project to exit before archiving its chats.
        stopCodingWorkers(forProject: id, reason: .permissionRevoked)
        let active = state.chats.filter { $0.projectID == id && !$0.isArchived }.map(\.id)
        for chatID in active { await stoppingWorkers[chatID]?.task.value }
        await archiveChats(active)
        guard !state.chats.contains(where: { $0.projectID == id && !$0.isArchived }) else { return false } // archiveChats reported why.
        guard state.removeProject(id) else { return false }
        if projectID == id {
            projectID = state.visibleProjects.first?.id
            newChat()
        }
        persist()
        return true
    }
    func projectDeletionBlocker(_ id: UUID) -> String? {
        guard jobLedger.jobs.contains(where: { $0.projectID == id }) else { return nil }
        return L10n.text("У проекта есть задачи по расписанию. Удали их или перенеси в другой проект, потом удали проект.",
                         "The project has scheduled jobs. Delete them or move them to another project, then delete the project.")
    }
    func openArchive() {
        showingJobs = false; showingAttention = false
        archiveViewingChat = false
        showingArchive = true
    }
    func closeArchive() {
        showingArchive = false
        archiveViewingChat = false
        if mode == .overview { openAttention(keepingProject: true) }
        else if selectedChatIsArchived { newChat() }
    }
    func selectProject(_ id: UUID) {
        showingArchive = false; showingAttention = false
        guard projectID != id || chatID != nil else { showingJobs = false; return }
        projectID = id; showingJobs = false
        newChat()
    }
}
