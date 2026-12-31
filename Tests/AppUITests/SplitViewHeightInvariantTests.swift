import AppKit
import SwiftUI
import Testing
@testable import AppUI

/// Cards in a split view are measured at zero width too, where wrapped text without a limit is thousands of points tall.
@Suite @MainActor struct SplitViewHeightInvariantTests {
    private static let longTitle = String(repeating: "A long chat title that wraps. ", count: 40)

    private func height(_ status: BatchPoolStatusSnapshot, width: CGFloat) -> CGFloat {
        let card = ReleasePoolCard(status: status, flush: { _ in .started }, confirmLive: {}, dismiss: { _ in })
        return NSHostingController(rootView: card).sizeThatFits(in: CGSize(width: width, height: 10_000)).height
    }

    @Test(arguments: BatchPoolPhaseCode.allCases) func theReleasePoolStaysCompactAtEveryWidth(phase: BatchPoolPhaseCode) {
        let status = BatchPoolStatusSnapshot(phaseCode: phase.rawValue, errorCode: String(repeating: "long_code_", count: 40), readyCount: 3, poolDigest: "x",
                                             blockingChatTitle: Self.longTitle, canFlush: true, failureID: "f")
        for width: CGFloat in [0, 1, 180, 260, 580] {
            let shown = height(status, width: width)
            #expect(shown > 0 && shown <= .ui(220), "\(phase) at \(width): \(shown)")
        }
    }

    @Test func theReleasePoolIsVisibleWhileSomethingWaitsOrRuns() {
        #expect(!BatchPoolStatusSnapshot.idle.isVisible)
        var status = BatchPoolStatusSnapshot.idle
        status.readyCount = 1
        #expect(status.isVisible)
        for phase in BatchPoolPhaseCode.allCases where phase != .idle {
            status = .idle; status.phaseCode = phase.rawValue
            #expect(status.isVisible, "\(phase)")
        }
    }
}
