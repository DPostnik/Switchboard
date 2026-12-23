import AppKit
import SwiftUI

extension View {
    /// The hand cursor of a clickable control; a disabled control keeps the arrow.
    public func pointingHandCursor() -> some View {
        modifier(ControlPointerModifier())
    }
}

private struct ControlPointerModifier: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            // Let SwiftUI own cursor priority and restoration alongside its controls.
            content.pointerStyle(isEnabled ? .link : nil)
        } else {
            content.overlay(ControlCursorRegion())
        }
    }
}

private struct ControlCursorRegion: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> CursorView { CursorView() }

    func updateNSView(_ view: CursorView, context: Context) {
        guard view.isControlEnabled != isEnabled else { return }
        view.isControlEnabled = isEnabled
        view.window?.invalidateCursorRects(for: view)
    }

    final class CursorView: NSView {
        var isControlEnabled = true

        // The region supplies a cursor only; clicks still reach the SwiftUI control.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func resetCursorRects() {
            super.resetCursorRects()
            if isControlEnabled && !visibleRect.isEmpty {
                addCursorRect(visibleRect, cursor: .pointingHand)
            }
        }
    }
}
