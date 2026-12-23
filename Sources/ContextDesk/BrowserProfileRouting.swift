import AppKit
import Foundation
import ContextCore

extension DeskModel {
    /// Polls which chats have a live browser so the sidebar and the Browsers menu can name its owner.
    /// Every 10 s: skips all work when the browser is disabled or the app is inactive with no running browsers,
    /// and hashes session keys only when at least one browser process is actually running.
    func startBrowserActivityMonitor() {
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if state.browserEnabled != true {
                    if !runningBrowserChats.isEmpty { runningBrowserChats = [:] }
                } else if NSApplication.shared.isActive || !runningBrowserChats.isEmpty || browserAssist.routineCheckDue {
                    browserAssist.routineCheckDue = false
                    let running = await Task.detached(priority: .utility) { BrowserProfileStore().runningBrowsers() }.value
                    let chats: [String: Int32]
                    if running.isEmpty {
                        chats = [:]
                    } else {
                        let keys = Dictionary(state.chats.compactMap { chat in chat.nativeSession.map { (BrowserProfileStore.key($0), chat.id) } },
                                              uniquingKeysWith: { first, _ in first })
                        chats = Dictionary(running.compactMap { key, pid in keys[key].map { ($0, pid) } }, uniquingKeysWith: { first, _ in first })
                    }
                    if chats != runningBrowserChats { runningBrowserChats = chats }
                    browserAssist.limitRoutines(chats)
                }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }
    /// Brings the chat's own Chrome for Testing to the front; false if it is not running.
    @discardableResult
    func showBrowser(chatID: String) -> Bool {
        guard let pid = runningBrowserChats[chatID], let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == "com.google.chrome.for.testing" else { return false }
        app.unhide()
        return app.activate(options: [])
    }
    /// Resolved on demand: toolbars re-render on every keystroke, so they must not hash all chats up front.
    func browserProfileOwnerName(_ key: String) -> String? {
        state.chats.first { chat in chat.nativeSession.map { BrowserProfileStore.key($0) == key } ?? false }?.title
    }
    func changeBrowserProfile(chatID: String, action: BrowserProfileAction) async throws {
        guard !isBusy(threadID: chatID), !isChangingChat(chatID),
              !pending.contains(where: { $0.threadID == chatID }),
              let chat = state.chats.first(where: { $0.id == chatID }),
              let session = chat.nativeSession, let client = client(session.connection),
              let project = state.projects.first(where: { $0.id == chat.projectID }),
              let runtime = Bundle.main.resourceURL?.appendingPathComponent("BrowserRuntime"),
              state.browserEnabled == true else { throw BrowserProfileError.busy }
        configuringBrowserChats.insert(chatID)
        defer { configuringBrowserChats.remove(chatID) }
        let store = BrowserProfileStore()
        let folder = chat.workingDirectory(in: project)
        let permissions = chat.resolvedRole(in: project, catalog: roleCatalog).profile(for: project, addOns: chat.resolvedAddOns(in: project), sharedRoots: sharedRoots)
        if try store.current(session: session) == nil {
            try await client.resume(session, projectPath: folder, permissions: permissions, route: chat.route ?? .direct)
        }
        try await Task.detached {
            switch action {
            case .rename(let name): try store.rename(session: session, name: name)
            case .release:
                try store.release(session: session) { try BrowserProfileControl.verifyClosed(environment: $0, runtime: runtime) }
            case .select(let id):
                try store.select(id, session: session, project: folder) { try BrowserProfileControl.verifyClosed(environment: $0, runtime: runtime) }
            case .takeControl: try store.humanControl(session: session, take: true)
            case .returnControl: try store.humanControl(session: session, take: false)
            }
        }.value
        switch action {
        case .select, .returnControl:
            try await client.resume(session, projectPath: folder, permissions: permissions, route: chat.route ?? .direct)
        default: break
        }
    }
}
