import AppKit
import ContextCore
import SwiftUI
import Testing
@testable import ContextDesk

@Test @MainActor func sidebarChatHeightSurvivesTitleAndStatusUpdates() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = DeskModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          pluginDirectory: root.appendingPathComponent("plugins"),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let project = Project(path: "/tmp/sidebar-layout-fixture")
    model.state.projects = [project]
    model.projectID = project.id
    model.state.chats = [Chat(id: "short", projectID: project.id, title: "Chat", model: ""),
                         Chat(id: "long", projectID: project.id, title: "Title", model: ""),
                         Chat(id: "worktree", projectID: project.id, title: "Worktree chat", model: "")]
    // A chat in its own worktree shows its branch on the same secondary line.
    model.state.chats[2].worktree = ChatWorktree(path: "/tmp/wt/sidebar/chat-abcdef", branch: "switchboard/" + String(repeating: "long-title-slug-", count: 3))
    // The short chat last worked on another branch: its branch line must not change the row height.
    model.state.chats[0].turnBranch = "feature/" + String(repeating: "long-branch-name-", count: 4)
    model.gitStatus.setStatus(GitStatus(branch: "main", commit: "abcdef1234", changedFiles: 2), for: project.path)
    #expect(model.gitStatus.branchChange(for: model.state.chats[0], projectPath: project.path) != nil)
    let host = NSHostingView(rootView: DeskView(model: model))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.orderOut(nil) }
    func rows(_ view: NSView) -> [ChatRowView] {
        (view as? ChatRowView).map { [$0] } ?? view.subviews.flatMap { rows($0) }
    }
    func settle() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        host.layoutSubtreeIfNeeded()
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    for title in [String(repeating: "Длинное название чата ", count: 8),
                  String(repeating: "Long conversation title ", count: 8)] {
        model.state.chats[1].title = title
        settle()
        let short = try #require(rows(host).first { $0.chatID == "short" })
        let long = try #require(rows(host).first { $0.chatID == "long" })
        let worktree = try #require(rows(host).first { $0.chatID == "worktree" })
        let height = long.frame.height
        // On 1x displays (e.g. headless CI) SwiftUI pixel-rounds fractional row frames to whole points (up to 1 pt);
        // keep the strict `< 1` check on Retina (backingScaleFactor > 1).
        func matchesHeight(_ actual: CGFloat) -> Bool {
            window.backingScaleFactor <= 1 ? abs(actual - height) <= 1 : abs(actual - height) < 1
        }
        #expect(height >= 40 && height <= 44)
        #expect(matchesHeight(short.frame.height))
        #expect(matchesHeight(worktree.frame.height))
        #expect(worktree.toolTip?.contains("/tmp/wt/sidebar/chat-abcdef") == true)
        for index in 0..<6 {
            model.state.chats[1].unreadCompletionID = index.isMultiple(of: 2) ? "response" : nil
            model.showingJobs = index.isMultiple(of: 2)
            window.setContentSize(NSSize(width: index.isMultiple(of: 2) ? 900 : 1100, height: 700))
            settle()
            #expect(matchesHeight(long.frame.height))
            #expect(matchesHeight(short.frame.height))
            #expect(long.accessibilityLabel() == title)
            #expect(long.hitTest(NSPoint(x: long.frame.midX, y: long.frame.midY)) === long)
        }
    }
}

@Test @MainActor func sidebarChatHeightDoesNotChangeWhenSelected() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = DeskModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          pluginDirectory: root.appendingPathComponent("plugins"),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let project = Project(path: "/tmp/sidebar-selection-layout-fixture")
    model.state.projects = [project]
    model.projectID = project.id
    // Span title lengths across the 1-line / 2-line wrap boundary using a single visible chat
    // so any font-weight or inset shift on selection triggers a line-count change.
    let base = "Проверка переноса заголовка чата в сайдбаре"
    let lengths = Array(stride(from: 18, through: 42, by: 2))
    model.state.chats = [Chat(id: "probe", projectID: project.id, title: String(base.prefix(lengths[0])), model: "")]
    model.chatID = nil
    let host = NSHostingView(rootView: DeskView(model: model))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.orderOut(nil) }
    func rows(_ view: NSView) -> [ChatRowView] {
        (view as? ChatRowView).map { [$0] } ?? view.subviews.flatMap { rows($0) }
    }
    func settle() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        host.layoutSubtreeIfNeeded()
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    var observedHeights: [CGFloat] = []
    for length in lengths {
        model.chatID = nil
        model.state.chats[0].title = String(base.prefix(length))
        settle()
        let row = try #require(rows(host).first { $0.chatID == "probe" })
        let inactiveHeight = row.frame.height
        observedHeights.append(inactiveHeight)
        model.chatID = "probe"
        settle()
        let activeRow = try #require(rows(host).first { $0.chatID == "probe" })
        #expect(abs(activeRow.frame.height - inactiveHeight) < 0.5,
                "Row height changed on selection at length \(length) from \(inactiveHeight) to \(activeRow.frame.height)")
    }
    // Sanity check: the sweep actually crosses the 1-line to 2-line wrap boundary.
    let minHeight = try #require(observedHeights.min())
    let maxHeight = try #require(observedHeights.max())
    #expect(maxHeight - minHeight > 4)
}
