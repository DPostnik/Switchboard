import ContextCore
import ContextTranscript
import AppKit
import SwiftUI

/// Applies the interface zoom to text that has no explicit style and to standard controls.
struct InterfaceZoomed: ViewModifier {
    func body(content: Content) -> some View {
        let scale = InterfaceZoom.shared.scale
        content.font(.ui(.body)).controlSize(scale >= 1.25 ? .large : .regular)
    }
}

/// View menu commands, as in Safari and Xcode: ⌘= zooms in, ⌘− zooms out, ⌘0 returns to actual size.
struct InterfaceZoomMenu: View {
    private let zoom = InterfaceZoom.shared
    var body: some View {
        Button(L10n.text("Увеличить", "Zoom In")) { zoom.zoomIn() }
            .keyboardShortcut("=", modifiers: .command).disabled(!zoom.canZoomIn)
        Button(L10n.text("Уменьшить", "Zoom Out")) { zoom.zoomOut() }
            .keyboardShortcut("-", modifiers: .command).disabled(!zoom.canZoomOut)
        Button(L10n.text("Фактический размер (\(zoom.percent)%)", "Actual Size (\(zoom.percent)%)")) { zoom.reset() }
            .keyboardShortcut("0", modifiers: .command).disabled(zoom.isActualSize)
    }
}

/// Settings row for the same zoom; changes apply immediately.
struct InterfaceZoomSettings: View {
    private let zoom = InterfaceZoom.shared
    var body: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            DeskLabeledSelect(
                title: L10n.text("Масштаб текста и интерфейса", "Text and interface scale"),
                selection: Binding(get: { zoom.scale }, set: { zoom.set($0) }),
                options: InterfaceZoom.steps.map { step in
                    DeskSelectOption(value: step, title: step == 1 ? L10n.text("100% (стандарт)", "100% (default)") : "\(Int((step * 100).rounded()))%")
                }
            )
            Text(L10n.text("Горячие клавиши: ⌘= увеличить, ⌘− уменьшить, ⌘0 — вернуть 100%.",
                           "Shortcuts: ⌘= zoom in, ⌘− zoom out, ⌘0 reset to 100%."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
        }
    }
}

/// Single-line breadcrumb (`project / chat title`, or the page title alone) in the detail toolbar; an empty title shows nothing.
/// The navigation title stays set for the Window menu and Mission Control.
struct ToolbarBreadcrumbTitle: ViewModifier {
    let project: String?
    let title: String
    let note: String?
    /// The room before the trailing buttons: a longer title would push them into the overflow menu.
    let maxWidth: CGFloat

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.toolbar(removing: .title).toolbar {
                ToolbarItem(placement: .navigation) { label }.sharedBackgroundVisibility(.hidden)
                // The system title stretched across the toolbar; keep the actions at the trailing edge.
                ToolbarSpacer(.flexible)
            }
        } else if #available(macOS 15, *) {
            content.toolbar(removing: .title).toolbar { ToolbarItem(placement: .navigation) { label } }
        } else {
            content
        }
    }

    private var label: some View {
        // The toolbar height is fixed, so the title stops growing at 140%.
        let scale = min(InterfaceZoom.shared.scale, 1.4)
        let size = (13 * scale).rounded()
        return WidthCap(width: maxWidth) { HStack(spacing: (6 * scale).rounded()) {
            if let project, !project.isEmpty, maxWidth >= 320 {
                Image(systemName: "folder")
                    .font(.system(size: (11.5 * scale).rounded(), weight: .regular))
                    .foregroundStyle(DeskPalette.muted)
                Text(project)
                    .font(.system(size: size, weight: .regular))
                    .foregroundStyle(DeskPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("/")
                    .font(.system(size: size, weight: .regular))
                    .foregroundStyle(DeskPalette.muted.opacity(0.55))
            }
            Text(title)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(DeskPalette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            if let note, !note.isEmpty {
                Text("· " + note)
                    .font(.system(size: (11.5 * scale).rounded()))
                    .foregroundStyle(DeskPalette.muted)
                    .lineLimit(1)
            }
        } }
        .help(title)
        .accessibilityElement(children: .combine)
        .accessibilityHidden(title.isEmpty)
    }
}

extension ToolbarContent {
    /// Without the glass that macOS 26 draws behind an item.
    @ToolbarContentBuilder func plainItem() -> some ToolbarContent {
        if #available(macOS 26, *) { self.sharedBackgroundVisibility(.hidden) } else { self }
    }
    /// Hides the item but keeps it in the toolbar.
    @ToolbarContentBuilder func hiddenItem(_ hidden: Bool) -> some ToolbarContent {
        if #available(macOS 15, *) { self.hidden(hidden) } else if !hidden { self }
    }
}

/// Its content at its own width, but not wider than `width`; toolbar items ask for the ideal size, which ignores `maxWidth`.
struct WidthCap: Layout {
    let width: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? width, width), height: proposal.height)) ?? .zero
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Apply the fixed width to the native split item as well, including after restoring a window or changing zoom.
struct FixedSidebarWidth: NSViewRepresentable {
    let width: CGFloat
    /// A window that starts in Overview gets its sidebar only later; the change applies the width then.
    let shown: Bool
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let width = width
        // The view joins the split view only after SwiftUI attaches it to the window.
        DispatchQueue.main.async {
            var ancestor = view.superview
            while let current = ancestor, !(current is NSSplitView) { ancestor = current.superview }
            guard let split = ancestor as? NSSplitView, let controller = split.delegate as? NSSplitViewController,
                  let item = controller.splitViewItems.first else { return }
            guard item.minimumThickness != width || item.maximumThickness != width else { return }
            // Widen the allowed range first when the new width is above the current maximum.
            if width > item.maximumThickness { item.maximumThickness = width }
            item.minimumThickness = width
            item.maximumThickness = width
            // Moving the divider would show a hidden sidebar.
            if !item.isCollapsed { split.setPosition(width, ofDividerAt: 0) }
        }
    }
}
