import ContextTranscript
import Observation
import SwiftUI

/// Hovered sidebar rows. Scrolling moves rows under a still pointer, so hover changes many times a second;
/// only the row-local views below read it, which keeps those changes from re-rendering the whole window.
@MainActor @Observable final class SidebarHover {
    private(set) var rows: Set<String> = []

    func set(_ rowID: String, inside: Bool) {
        guard rows.contains(rowID) != inside else { return }
        if inside { rows.insert(rowID) } else { rows.remove(rowID) }
    }

    /// The row itself or its trailing tools (`rowID#tools`) is under the pointer.
    func isHovered(_ rowID: String) -> Bool { rows.contains(rowID) || rows.contains(rowID + "#tools") }
}

/// Row fill: an `elevated` active chat renders as a crisp surface card with a 1 pt border and soft shadow;
/// otherwise a non-clear `base` (selection, open menu) wins, falling back to `rowHover` while hovered.
struct SidebarRowBackground: View {
    let hover: SidebarHover
    let rowID: String
    let base: Color
    var elevated = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        if elevated {
            shape.fill(DeskPalette.surface)
                .overlay(shape.strokeBorder(DeskPalette.border, lineWidth: 1))
                .shadow(color: DeskPalette.shadow.opacity(DeskPalette.isDark ? 0.55 : 0.7), radius: 2, y: 1)
        } else {
            shape.fill(base == .clear && hover.isHovered(rowID) ? DeskPalette.rowHover : base)
        }
    }
}

/// Hides a project row's trailing metadata (branch/PR) while the row is hovered or its menu is open,
/// making room for the hover-only trailing project actions.
struct SidebarHideOnHover<Content: View>: View {
    let hover: SidebarHover
    let rowID: String
    let forceHidden: Bool
    @ViewBuilder var content: Content

    var body: some View {
        content.opacity(forceHidden || hover.isHovered(rowID) ? 0 : 1)
    }
}

/// Shows a project row's trailing action buttons (`•••`, new chat) only while hovered or while its menu is open.
struct SidebarShowOnHover<Content: View>: View {
    let hover: SidebarHover
    let rowID: String
    let forceShown: Bool
    let backdrop: Color
    @ViewBuilder var content: Content

    var body: some View {
        if forceShown || hover.isHovered(rowID) {
            content
                .padding(.leading, .ui(6))
                .background(
                    LinearGradient(stops: [
                        .init(color: backdrop.opacity(0), location: 0),
                        .init(color: backdrop, location: 0.25),
                        .init(color: backdrop, location: 1)
                    ], startPoint: .leading, endPoint: .trailing)
                )
        }
    }
}
