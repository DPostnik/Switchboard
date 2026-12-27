import AgentContract
import AppKit
import AppCore
import SwiftUI
import Testing
@testable import AppUI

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
        let model = WorkspaceModel(summaryResources: nil)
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

    private func worker(_ id: String, _ status: CodingWorkerStatus, turn: Int = 3) -> CodingWorkerState {
        CodingWorkerState(id: id, goal: "Refactor the routing layer", model: "claude-opus-5-6", effort: "medium", maxTurns: 25,
                          timeoutSeconds: 60, status: status, currentTurn: turn, activity: "Running Bash…")
    }

    @Test func workerSummaryCountsEveryOutcome() {
        #expect(SubagentsBar.summary([], workers: [worker("a", .running, turn: 40)])
            == L10n.text("Кодеры: работает 1 (шаг 25/25)", "Coding workers: 1 running (turn 25/25)"))
        #expect(SubagentsBar.summary([], workers: [worker("a", .completed), worker("b", .timedOut), worker("c", .failed), worker("d", .cancelled)])
            == L10n.text("Кодеры: готово 1 не завершено 2 остановлено 1", "Coding workers: 1 done 2 not completed 1 stopped"))
    }

    @Test func workerBarFitsTheColumnAndThePanelRendersEveryState() {
        let model = WorkspaceModel(summaryResources: nil)
        var chat = Chat(id: "worker-layout", projectID: UUID(), title: "Layout", model: "")
        chat.codingWorkerHistory = [worker("b", .completed), worker("c", .failed), worker("d", .cancelled)]
        chat.codingWorker = worker("a", .running)
        model.state.chats = [chat]
        let columnWidth: CGFloat = 720
        let bar = NSHostingController(rootView: SubagentsBar(model: model, chatID: chat.id, columnWidth: columnWidth))
            .sizeThatFits(in: CGSize(width: 1400, height: 60))
        #expect(bar.height > 0 && bar.width > 0 && bar.width <= columnWidth + 48, "bar size \(bar)")
        for current in chat.allCodingWorkers {
            model.state.chats[0].codingWorker = current
            let panel = NSHostingController(rootView: SubagentsPanel(model: model, chatID: chat.id))
            panel.view.layoutSubtreeIfNeeded()
            #expect(panel.view.fittingSize.width == 880)
        }
    }

    @Test func codingWorkerTimelineCacheAndExpandedFileReadStayBounded() {
        SubagentBlockCache.clearForTesting()
        let longFile = (1...120).map { "line \($0): let value\($0) = computeSomething(with: \(String(repeating: "x", count: 40)))" }
            .joined(separator: "\n")
        let readCall = AgentToolCall(id: "r1", kind: .read, status: .completed, title: "Read Tokens.swift",
                                     locations: [.init(path: "/tmp/Tokens.swift", line: 1)])
        let editDiff = AgentToolCall.Diff(path: "/tmp/Tokens.swift",
                                          oldText: (1...60).map { "old line \($0)" }.joined(separator: "\n"),
                                          newText: (1...60).map { "new line \($0)" }.joined(separator: "\n"))
        let editCall = AgentToolCall(id: "e1", kind: .edit, status: .completed, title: "Edit Tokens.swift",
                                     locations: [.init(path: "/tmp/Tokens.swift", line: 1)], content: [.diff(editDiff)])
        let steps: [AgentSubagent.Step] = [
            .init(id: "r1", kind: .tool, text: "Read: /tmp/Tokens.swift", toolCall: readCall),
            .init(id: "r1:result", kind: .result, text: longFile),
            .init(id: "e1", kind: .tool, text: "Edit: /tmp/Tokens.swift", toolCall: editCall),
            .init(id: "e1:result", kind: .result, text: "Updated /tmp/Tokens.swift"),
        ]
        let timeline = CodingWorkerTimeline(CodingWorkerProgress(turn: 4, activity: "Reading Tokens.swift",
                                                                 steps: steps, droppedSteps: 0, pendingTools: []))

        let first = SubagentBlockCache.codingWorkerTimeline(id: "w1", timeline: timeline, isActive: true)
        let second = SubagentBlockCache.codingWorkerTimeline(id: "w1", timeline: timeline, isActive: true)
        #expect(first == second)
        #expect(first.count == 1)

        // Expanded Read and Edit rows must bound their height under both normal and zero-width probes.
        if case .toolGroup(_, let entries) = first[0] {
            for entry in entries {
                let row = NSHostingController(rootView: SubagentToolRow(entry: entry, isExpanded: .constant(true)))
                let fitted = row.sizeThatFits(in: CGSize(width: 580, height: 10_000))
                #expect(fitted.height > 40 && fitted.height < 600, "expanded row height \(Int(fitted.height)) must stay bounded")
                let zeroWidth = row.sizeThatFits(in: CGSize(width: 0, height: 10_000))
                #expect(zeroWidth.height < 200, "zero-width probe height \(Int(zeroWidth.height)) must stay bounded")
            }
        } else {
            Issue.record("Expected a grouped tool block")
        }

        // Hosting the full SubagentsPanel with a running coding worker and live timeline updates lays out cleanly.
        let model = WorkspaceModel(summaryResources: nil)
        var chat = Chat(id: "worker-live-read", projectID: UUID(), title: "Live", model: "")
        chat.codingWorker = worker("w1", .running, turn: 4)
        model.state.chats = [chat]
        model.activity.setCodingWorkerTimeline(timeline, for: chat.id, worker: "w1")
        let panel = NSHostingController(rootView: SubagentsPanel(model: model, chatID: chat.id))
        panel.view.frame = NSRect(x: 0, y: 0, width: 880, height: 600)
        panel.view.layoutSubtreeIfNeeded()
        #expect(panel.view.fittingSize.width == 880)
        #expect(panel.view.fittingSize.height == 600)

        let updated = CodingWorkerTimeline(CodingWorkerProgress(turn: 5, activity: "Editing Tokens.swift",
                                                                steps: steps, droppedSteps: 5, pendingTools: []))
        model.activity.setCodingWorkerTimeline(updated, for: chat.id, worker: "w1")
        panel.view.layoutSubtreeIfNeeded()
        #expect(panel.view.fittingSize.width == 880)
    }

    private func sampleServer(port: UInt16, command: String) -> AgentServer {
        let record = ProcessRecord(pid: Int32(1000 + port), parent: 1, started: Date(timeIntervalSince1970: 1_700_000_000),
                                   path: "/usr/bin/node", command: command,
                                   chat: "s1", instance: "test", labelsRead: true)
        return AgentServer(record: record, ports: [port], directory: "/tmp/switchboard")
    }

    @Test func serversBarMatchesCenteredComposerColumnAcrossWidths() {
        let columnWidth: CGFloat = 760
        let outerHorizontalPadding = CGFloat.ui(24) * 2
        let expectedWideWidth = columnWidth + outerHorizontalPadding

        let single = [sampleServer(port: 3000, command: "node /tmp/node_modules/.bin/next dev")]
        let many = (0..<6).map { index in
            sampleServer(port: UInt16(3000 + index), command: "node /tmp/node_modules/.bin/vite --port \(3000 + index)")
        }

        for servers in [single, many] {
            let controller = NSHostingController(rootView: ChatServersBar(label: "s1", folder: "/tmp/switchboard",
                                                                          columnWidth: columnWidth, serversOverride: servers))
            let wide = controller.sizeThatFits(in: CGSize(width: 1400, height: 60))
            #expect(abs(wide.width - expectedWideWidth) < 1,
                    "wide servers bar width \(wide.width) must match composer column + padding (\(expectedWideWidth))")
            #expect(wide.height > 0 && wide.height < (servers.count == 1 ? 60 : 120), "servers bar height \(wide.height)")

            let narrow = controller.sizeThatFits(in: CGSize(width: 500, height: 60))
            #expect(abs(narrow.width - 500) < 1,
                    "narrow servers bar width \(narrow.width) must fill pane width (500)")
            if servers.count == 1 {
                #expect(narrow.height > 0 && narrow.height < 60, "narrow servers bar height \(narrow.height)")
            } else {
                // Every server stays visible: the chips wrap instead of scrolling sideways.
                #expect(narrow.height > 60 && narrow.height < 240, "wrapped servers bar height \(narrow.height)")
            }
        }

        let emptyController = NSHostingController(rootView: ChatServersBar(label: "s1", folder: "/tmp/switchboard",
                                                                           columnWidth: columnWidth, serversOverride: []))
        let empty = emptyController.sizeThatFits(in: CGSize(width: 1400, height: 60))
        #expect(empty.height == 0, "empty servers bar should collapse to zero height")
    }
}
