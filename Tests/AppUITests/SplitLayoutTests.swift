import AgentContract
import AppKit
import Foundation
import QuartzCore
import SwiftUI
import Testing
import AppTranscript
@testable import AppCore
@testable import AppUI

@Suite(.serialized) @MainActor struct SplitLayoutTests {
    /// The narrowest main window (900 points) with the sidebar open: the row under the message field must not widen the composer.
    @Test func theComposerFitsANarrowWindowWithEveryAddOn() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(agents: [], store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                                   capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                                   summaryHome: root.appendingPathComponent("codex"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        var project = Project(path: root.appendingPathComponent("project").path)
        project.chatRoleID = AgentRoleID.developer
        project.sshTargets = [.init(host: "build.example.com", user: "ci", keyName: "id_ed25519")]
        var chat = Chat(session: .init(connection: .appClaude, nativeID: "a"), projectID: project.id, title: "Chat", model: "claude")
        chat.id = "a"; chat.inheritsProjectAccess = true
        model.state.projects = [project]; model.state.chats = [chat]; model.projectID = project.id
        await model.openChat(chat); model.showMode(.chats)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620), styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: WorkspaceView(model: model).transaction { $0.disablesAnimations = true })
        host.sceneBridgingOptions = .all
        window.contentView = host
        func field(in view: NSView) -> ComposerTextView? {
            if let hit = view as? ComposerTextView, hit.isEditable { return hit }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        func flushLayout() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            CATransaction.flush(); window.layoutIfNeeded(); host.layoutSubtreeIfNeeded()
        }
        func settledFrame() async throws -> NSRect {
            window.setContentSize(NSSize(width: 900, height: 620))
            for _ in 0..<40 {
                flushLayout()
                try await Task.sleep(for: .milliseconds(10))
            }
            let composer = try #require(field(in: host))
            return composer.convert(composer.bounds, to: host)
        }

        let plain = try await settledFrame()
        model.state.chats[0].roleAddOns = RoleAddOn.allCases.map(\.rawValue)
        #expect(model.currentAddOns == Set(RoleAddOn.allCases))
        let full = try await settledFrame()
        #expect(host.bounds.width == 900 && host.bounds.contains(full), "\(full) in \(host.bounds)")
        #expect(abs(full.width - plain.width) < 1 && abs(full.minX - plain.minX) < 1, "\(full), without add-ons \(plain)")

        // The chip and the model button share one row with the send button.
        let chip = NSHostingView(rootView: OverriddenRoleChip(model: model)).fittingSize.width
        let modelChip = NSHostingView(rootView: ModelChip(model: model)).fittingSize.width
        #expect(chip > 0 && modelChip > 0 && chip + modelChip + 80 < full.width, "\(chip) + \(modelChip) in \(full.width)")
    }
}
