import AgentContract
import AppKit
import ContextCore
import SwiftUI
import Testing
@testable import ContextDesk

/// The sub-agent bar's chips hug their titles: a short name ("test 1") must not stretch to the old 180 pt maximum when
/// the bar offers more room (seen 2026-11-13 in a Codex chat with two sub-agents).
@Suite(.serialized) @MainActor
struct SubagentChipLayoutTests {
    private func width(_ title: String) -> CGFloat {
        let controller = NSHostingController(rootView: SubagentChip(title: title, icon: Image(systemName: "checkmark.circle.fill")))
        return controller.sizeThatFits(in: CGSize(width: 900, height: 40)).width
    }

    @Test func shortTitlesStayNarrowAndLongOnesAreCut() {
        let short = width("test 1")
        let long = width(String(repeating: "Review the routing layer ", count: 8))
        #expect(short > 20 && short < 110, "short chip width \(short)")
        #expect(long > short && long < 260, "long chip width \(long)")
    }

    @Test func subagentsBarStaysWithinComposerColumnWidth() async throws {
        let model = DeskModel(summaryResources: nil)
        let project = Project(path: "/tmp/switchboard")
        let chat = Chat(id: "chat-layout", projectID: project.id, title: "Layout", model: "")
        model.state.projects = [project]
        model.state.chats = [chat]
        let session = try #require(chat.nativeSession)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        await model.receive(.init(session: session, payload: .backgroundTasks([
            AgentBackgroundTask(id: "t1", kind: .shell, title: "Search attribution and derived files", status: .completed, startedAt: now),
            AgentBackgroundTask(id: "t2", kind: .shell, title: "Run integration tests across modules", status: .running, startedAt: now),
            AgentBackgroundTask(id: "t3", kind: .shell, title: "Build release archive", status: .completed, startedAt: now),
            AgentBackgroundTask(id: "t4", kind: .shell, title: "Verify snapshots", status: .completed, startedAt: now),
        ])))
        let columnWidth: CGFloat = 720
        let controller = NSHostingController(rootView: SubagentsBar(model: model, chatID: chat.id, columnWidth: columnWidth))
        let fitted = controller.sizeThatFits(in: CGSize(width: 1400, height: 60))
        #expect(fitted.width > 0 && fitted.width <= columnWidth + 48, "bar width \(fitted.width) exceeded composer column \(columnWidth) + padding")
    }
}
