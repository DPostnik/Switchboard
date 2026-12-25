import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import AppCore
@testable import AppUI

struct PopoverPlacementTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test func staysBesideAnchorWithRoomAboveAndBelow() {
        let placement = PopoverPlacement.choose(anchor: CGRect(x: 20, y: 430, width: 240, height: 30), visible: screen)
        #expect(placement == PopoverPlacement(edge: .trailing, listHeight: PopoverPlacement.preferredListHeight))
    }

    @Test func opensAboveAnchorNearScreenBottom() {
        let placement = PopoverPlacement.choose(anchor: CGRect(x: 20, y: 90, width: 240, height: 30), visible: screen)
        #expect(placement == PopoverPlacement(edge: .top, listHeight: PopoverPlacement.preferredListHeight))
    }

    @Test func opensBelowAnchorNearScreenTop() {
        let placement = PopoverPlacement.choose(anchor: CGRect(x: 20, y: 800, width: 240, height: 30), visible: screen)
        #expect(placement == PopoverPlacement(edge: .bottom, listHeight: PopoverPlacement.preferredListHeight))
    }

    @Test func shrinksListOnShortScreen() {
        let short = CGRect(x: 0, y: 0, width: 1280, height: 560)
        let placement = PopoverPlacement.choose(anchor: CGRect(x: 20, y: 60, width: 240, height: 30), visible: short)
        #expect(placement.edge == .top)
        #expect(placement.listHeight == 560 - 90 - PopoverPlacement.chromeHeight)
    }
}

/// The limits popover keeps one height in every state, within the space `PopoverPlacement` reserves.
@Test @MainActor func limitsPopoverHeightIsStableAndFitsReservedSpace() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    func height(_ list: CGFloat) -> CGFloat {
        NSHostingView(rootView: AccountLimitsView(model: model, maxListHeight: list)).fittingSize.height
    }
    let full = height(PopoverPlacement.preferredListHeight)
    #expect(full - PopoverPlacement.preferredListHeight <= PopoverPlacement.chromeHeight)
    let short = height(PopoverPlacement.minimumListHeight)
    #expect(full - short == PopoverPlacement.preferredListHeight - PopoverPlacement.minimumListHeight)
}

@Test func compactPopoverOpensTowardTheRoomAndFitsIt() {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)
    // A composer chip near the screen bottom: above, capped to the room above minus the margin.
    let low = CompactPopoverPlacement.choose(anchor: CGRect(x: 600, y: 60, width: 120, height: 28), visible: screen)
    #expect(low == CompactPopoverPlacement(edge: .top, maxHeight: 944 - 88 - CompactPopoverPlacement.margin))
    // Near the top: below.
    let high = CompactPopoverPlacement.choose(anchor: CGRect(x: 600, y: 860, width: 120, height: 28), visible: screen)
    #expect(high.edge == .bottom && high.maxHeight == 860 - CompactPopoverPlacement.margin)
    // A tiny screen still leaves a usable height.
    let tiny = CompactPopoverPlacement.choose(anchor: CGRect(x: 0, y: 40, width: 100, height: 28), visible: CGRect(x: 0, y: 0, width: 400, height: 150))
    #expect(tiny.maxHeight == CompactPopoverPlacement.minimumHeight)
}

@MainActor @Test func fixedHeightPopoverMeasuresBeforeOpeningAndCaps() {
    let view = Color.clear.frame(width: 200, height: 300)
    #expect(FixedHeightPopover<EmptyView>.height(of: view, placement: CompactPopoverPlacement(edge: .top, maxHeight: 500)) == 300)
    #expect(FixedHeightPopover<EmptyView>.height(of: view, placement: CompactPopoverPlacement(edge: .top, maxHeight: 200)) == 200)
    // A zero measurement is not used as the popover's height.
    #expect(FixedHeightPopover<EmptyView>.height(of: Color.clear.frame(width: 200, height: 0), placement: CompactPopoverPlacement(edge: .top, maxHeight: 500)) == nil)
}

@MainActor @Test func pullRequestPopoverMeasuresItsContent() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let status = PullRequestStatus(number: 163, title: "Chat files tile", url: "https://github.com/o/r/pull/163", state: .open,
                                   checks: [PullRequestCheck(name: "test", outcome: .passed)], headRefName: "desktop", baseRefName: "main")
    let panel = PullRequestPopover(model: model, status: status, chatID: "chat").padding(16).frame(width: 320)
    let height = FixedHeightPopover<EmptyView>.height(of: panel, placement: CompactPopoverPlacement(edge: .top, maxHeight: 800))
    #expect((height ?? 0) > 120)
}

@MainActor @Test func overlayScrollersSwitchLegacyScrollViewToOverlay() {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
    scroll.scrollerStyle = .legacy
    let doc = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 400))
    let probe = OverlayScrollers.Probe(frame: .zero)
    doc.addSubview(probe)
    scroll.documentView = doc
    let window = NSWindow(contentRect: scroll.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = scroll
    #expect(scroll.scrollerStyle == .overlay)
    window.close()
}

@MainActor @Test func turnProgressPanelKeepsExplicitSizeAndCapsToPlacement() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let entry = TurnProgressEntry(currentStep: "Analyzing verification queue state",
                                  done: ["Read configuration", "Inspected active logs"],
                                  nextStep: "Run unit tests",
                                  elapsedSeconds: 95,
                                  model: "gemini-helium")
    model.activity.setTurnProgress(TurnProgressState(turnID: "turn-1", latest: entry, history: [entry]), for: "chat")

    let spacious = TurnProgressPanel.height(for: CompactPopoverPlacement(edge: .top, maxHeight: 800))
    #expect(spacious == TurnProgressPanel.preferredHeight)
    let cramped = TurnProgressPanel.height(for: CompactPopoverPlacement(edge: .top, maxHeight: 340))
    #expect(cramped == 340)

    let size = NSHostingView(rootView: TurnProgressPanel(model: model, chatID: "chat", height: spacious)).fittingSize
    #expect(size.width == TurnProgressPanel.width)
    #expect(size.height == TurnProgressPanel.preferredHeight)
}

@MainActor @Test func crossReviewPanelKeepsExplicitSizeAndCapsToPlacement() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    var chat = Chat(id: "chat", projectID: UUID(), title: "Review", model: "gemini-4-neon")
    chat.crossReview = CrossReviewState(task: "Verify popover sizing", totalRounds: 2,
                                        defaultReviewerModel: "claude-fable-5-2", defaultReviewerEffort: "high",
                                        rounds: [CrossReviewRound(number: 1)])
    model.state.chats.append(chat)

    let spacious = CrossReviewPanel.height(for: CompactPopoverPlacement(edge: .top, maxHeight: 800))
    #expect(spacious == CrossReviewPanel.preferredHeight)
    let cramped = CrossReviewPanel.height(for: CompactPopoverPlacement(edge: .top, maxHeight: 360))
    #expect(cramped == 360)

    let size = NSHostingView(rootView: CrossReviewPanel(model: model, chatID: "chat", height: spacious)).fittingSize
    #expect(size.width == CrossReviewPanel.width)
    #expect(size.height == CrossReviewPanel.preferredHeight)
}
