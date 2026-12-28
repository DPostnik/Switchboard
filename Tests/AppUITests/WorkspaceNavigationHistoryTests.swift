import AgentContract
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AppCore
@testable import AppUI

@Suite @MainActor struct WorkspaceNavigationHistoryTests {
    private func history(_ places: [WorkspaceLocation]) -> WorkspaceNavigationHistory {
        places.reduce(into: WorkspaceNavigationHistory()) { $0.record($1) }
    }

    @Test func backAndForwardWalkTheVisitedPlacesAndANewPlaceDropsTheRest() {
        var history = history([.overview(.home), .chat("a", .overview), .archive])
        #expect(history.move(1) { _ in true } == nil)
        #expect(history.move(-1) { _ in true } == .chat("a", .overview))
        history.record(.chat("a", .overview)) // The restored place reports itself.
        #expect(history.entries.count == 3)
        #expect(history.move(-1) { _ in true } == .overview(.home))
        #expect(history.move(-1) { _ in true } == nil)
        #expect(history.move(1) { _ in true } == .chat("a", .overview))
        history.record(.schedule(nil))
        #expect(history.entries == [.overview(.home), .chat("a", .overview), .schedule(nil)])
        // The page selects its first job by itself: one place.
        history.record(.schedule("job"))
        #expect(history.entries.count == 3 && history.current == .schedule("job"))
        #expect(history.target(1) { _ in true } == nil)
    }

    @Test func missingPlacesAndRepeatsAreSkipped() {
        var history = history([.overview(.home), .chat("gone", .chats), .overview(.home), .chat("gone", .chats), .archive])
        #expect(history.move(-1) { $0 != .chat("gone", .chats) } == .overview(.home))
        // Behind the deleted chat is the same page again: nothing to go back to.
        #expect(history.target(-1) { $0 != .chat("gone", .chats) } == nil)
    }

    @Test func theHistoryIsBounded() {
        let history = history((0..<250).map { .chat("\($0)", .chats) })
        #expect(history.entries.count == WorkspaceNavigationHistory.limit && history.current == .chat("249", .chats))
        #expect(history.entries.first == .chat("150", .chats))
    }

    private func swipe(_ deltas: [(CGFloat, CGFloat)], inverted: Bool = true, taken: Bool = false) -> [Int] {
        var tracker = SmartSwipeTracker(), steps: [Int] = []
        for (index, delta) in deltas.enumerated() {
            if let step = tracker.step(phase: index == 0 ? .began : .changed, deltaX: delta.0, deltaY: delta.1, inverted: inverted, taken: { taken }) { steps.append(step) }
        }
        _ = tracker.step(phase: .ended, deltaX: 0, deltaY: 0, inverted: inverted) { taken }
        // Without a new gesture nothing more happens.
        if let late = tracker.step(phase: .changed, deltaX: 500, deltaY: 0, inverted: inverted, taken: { taken }) { steps.append(late) }
        return steps
    }

    @Test func oneSwipeIsOneStepInTheDirectionOfTheFingers() {
        let right = Array(repeating: (CGFloat(30), CGFloat(1)), count: 12), left = right.map { (-$0.0, $0.1) }
        #expect(swipe(right) == [-1] && swipe(left) == [1])
        #expect(swipe(right, inverted: false) == [1] && swipe(left, inverted: false) == [-1])
        #expect(swipe(right, taken: true).isEmpty)
        #expect(swipe([(30, 0), (30, 0)]).isEmpty) // Too short.
        #expect(swipe([(2, 30), (5, 30)] + right).isEmpty) // A vertical scroll that drifts later.
    }

    @Test func aWideTableKeepsItsOwnSwipe() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 900)), cell = NSView(frame: .zero)
        document.addSubview(cell); scroll.documentView = document
        #expect(!SmartSwipeTracker.scrollsHorizontally(cell))
        document.setFrameSize(NSSize(width: 600, height: 900))
        #expect(SmartSwipeTracker.scrollsHorizontally(cell))
        #expect(!SmartSwipeTracker.scrollsHorizontally(nil))
    }

    @Test func theWindowRecordsAndRestoresItsPlaces() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(agents: [], store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                              capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                              summaryHome: root.appendingPathComponent("codex"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        let project = Project(path: root.appendingPathComponent("first").path)
        model.state.projects = [project]
        model.state.chats = ["a", "b"].map { id in
            var chat = Chat(session: .init(connection: .appClaude, nativeID: id), projectID: project.id, title: "Chat " + id, model: "claude")
            chat.id = id
            return chat
        }
        model.projectID = project.id
        model.openAttention()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WorkspaceView(model: model))
        window.orderBack(nil); defer { window.orderOut(nil) }
        func recorded(_ place: WorkspaceLocation) async -> Bool {
            for _ in 0..<300 {
                window.contentView?.layoutSubtreeIfNeeded()
                if model.navigation.history.current == place, model.currentLocation == place { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        #expect(await recorded(.overview(.home)))
        #expect(!model.canGoBack && !model.canGoForward)
        model.openOverviewProject(project.id)
        #expect(await recorded(.overviewProject(project.id)))
        // A category page is a place of its own, on a project's page and on the common one.
        model.attentionState.overviewTab = .category(.done)
        #expect(await recorded(.overviewProject(project.id, .category(.done))))
        model.goBack()
        #expect(await recorded(.overviewProject(project.id)))
        model.goForward()
        #expect(await recorded(.overviewProject(project.id, .category(.done))))
        model.openAttention()
        #expect(await recorded(.overview(.home)))
        model.openAttention(tab: .category(.merge))
        #expect(await recorded(.overview(.category(.merge))))
        model.goBack()
        #expect(await recorded(.overview(.home)))
        model.openOverviewProject(project.id)
        #expect(await recorded(.overviewProject(project.id)))
        await model.openChat(model.state.chats[0])
        #expect(await recorded(.chat("a", .overview)))
        model.showMode(.chats)
        #expect(await recorded(.chat("a", .chats)))
        await model.openChat(model.state.chats[1])
        #expect(await recorded(.chat("b", .chats)))
        let count = model.navigation.history.entries.count
        for place in [WorkspaceLocation.chat("a", .chats), .chat("a", .overview), .overviewProject(project.id)] {
            model.goBack()
            #expect(await recorded(place))
        }
        #expect(model.mode == .overview && model.navigation.history.entries.count == count)
        model.goForward()
        #expect(await recorded(.chat("a", .overview)))
        // The deleted chat is stepped over, in both modes.
        model.openAttention()
        #expect(await recorded(.overview(.home)))
        model.state.chats.removeAll { $0.id == "a" }
        model.goBack()
        #expect(await recorded(.overviewProject(project.id)))
    }
}
