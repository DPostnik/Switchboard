import AppKit
import AppCore
import SwiftUI
import Testing
@testable import AppUI

@Suite(.serialized) @MainActor
struct ToolbarBreadcrumbLayoutTests {
    private func widths(_ project: CGFloat?, _ title: CGFloat, _ available: CGFloat) -> (project: CGFloat?, title: CGFloat) {
        ToolbarBreadcrumbLayout.widths(project: project, title: title, separators: 40, available: available)
    }

    @Test func theTitleHasPriorityOverTheProject() {
        #expect(widths(100, 300, 440) == (100, 300)) // Both fit.
        #expect(widths(nil, 900, 400) == (nil, 400))
        let long = widths(500, 900, 540)
        #expect(long.title >= 500 * 0.62 && long.project.map { $0 + long.title == 500 } == true)
        #expect(widths(60, 900, 540) == (60, 440)) // A short project leaves its room to the title.
        #expect(widths(500, 100, 540) == (400, 100)) // And a short title to the project.
        #expect(widths(500, 900, 150) == (nil, 150)) // Hidden instead of one letter.
        #expect(widths(20, 900, 150) == (20, 90)) // A short name is shown whole.
        #expect(widths(500, 900, -10) == (nil, 0))
    }

    @Test func theCapDoesNotCollapseUnderAMinimumProposal() {
        func size(_ text: String, cap: CGFloat, in proposal: CGSize) -> CGSize {
            NSHostingController(rootView: WidthCap(width: cap) { Text(verbatim: text).lineLimit(1) }).sizeThatFits(in: proposal)
        }
        let long = "Очень длинное название чата, которое не помещается в панель инструментов окна"
        let ideal = size("Short title", cap: 300, in: CGSize(width: 1000, height: 30)).width
        #expect(ideal > 40 && ideal < 300)
        #expect(size("Short title", cap: 300, in: .zero).width == ideal)
        let capped = size(long, cap: 200, in: .zero).width
        #expect(capped > 150 && capped <= 200)
        #expect(size(long, cap: 200, in: CGSize(width: 1000, height: 30)).width <= 200)
        #expect(size(long, cap: 200, in: CGSize(width: 90, height: 30)).width <= 90)
    }

    /// The flexible spacer once squeezed the breadcrumb to "s / M" next to empty room.
    @Test(arguments: [false, true]) func theWindowShowsTheBreadcrumbWithoutOverflow(browser: Bool) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { InterfaceZoom.shared.set(1); try? FileManager.default.removeItem(at: root) }
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        let agent = PlanModelTestAgent(connection: profile.connection, models: [])
        let model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: agent, home: root, generationHome: root, generationExecutable: nil)],
                              store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                              capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                              summaryHome: root.appendingPathComponent("claude"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        let project = Project(path: root.appendingPathComponent("switchboard").path)
        var chat = Chat(session: .init(connection: profile.connection, nativeID: "a"), projectID: project.id, title: "Mouse scroll", model: "m")
        chat.id = "a"
        model.state.browserEnabled = browser
        model.state.projects = [project]; model.state.chats = [chat]; model.projectID = project.id
        await model.openChat(chat); model.showMode(.chats)
        #expect(WorkspaceToolbarButtons.showsBrowser(model) == browser)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700), styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WorkspaceView(model: model)); host.sceneBridgingOptions = .all
        window.contentView = host
        window.orderBack(nil); defer { window.orderOut(nil) }
        // The breadcrumb stands right before the flexible spacer.
        func breadcrumb() -> CGFloat? {
            guard let items = window.toolbar?.items, let spacer = items.firstIndex(where: { $0.itemIdentifier == .flexibleSpace }), spacer > 0 else { return nil }
            return items[spacer - 1].view?.frame.width
        }
        func fits() -> Bool { window.toolbar.map { $0.items.count > 1 && $0.visibleItems?.count == $0.items.count } ?? false }
        func eventually(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<200 {
                window.contentView?.superview?.layoutSubtreeIfNeeded()
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        guard #available(macOS 26, *) else { return }
        func ideal(_ text: String, _ weight: NSFont.Weight) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: weight)]).width
        }
        let short = ideal("switchboard", .regular) + ideal("Mouse scroll", .semibold)
        for collapsed in [false, true] {
            model.documentExpanded = collapsed // Hides the sidebar.
            #expect(await eventually { fits() && (breadcrumb() ?? 0) > short }, "\(String(describing: breadcrumb())), sidebar hidden: \(collapsed)")
        }
        model.state.chats[0].title = "Исправление прокрутки мышью в полосе плана хендоффов и в шапке чата с очень длинным русским названием"
        for zoom in [1.0, 1.3] as [CGFloat] {
            InterfaceZoom.shared.set(zoom)
            for width in [1200, 900] as [CGFloat] { // Shrinks at once: a title in the overflow menu did not come back.
                window.setContentSize(NSSize(width: width, height: 700))
                for collapsed in [false, true] {
                    model.documentExpanded = collapsed
                    try await Task.sleep(for: .milliseconds(300)) // The old layout also satisfies the condition.
                    // 140 pt is the room in the smallest window at 130% with the browser button.
                    #expect(await eventually { fits() && (breadcrumb() ?? 0) >= 139 },
                            "\(String(describing: breadcrumb())) at \(Double(width)), zoom \(Double(zoom)), sidebar hidden: \(collapsed)")
                }
            }
        }
    }
}
