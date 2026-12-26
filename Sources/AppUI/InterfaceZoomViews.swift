import AppCore
import AppTranscript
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
            AppLabeledSelect(
                title: L10n.text("Масштаб текста и интерфейса", "Text and interface scale"),
                selection: Binding(get: { zoom.scale }, set: { zoom.set($0) }),
                options: InterfaceZoom.steps.map { step in
                    AppSelectOption(value: step, title: step == 1 ? L10n.text("100% (стандарт)", "100% (default)") : "\(Int((step * 100).rounded()))%")
                }
            )
            Text(L10n.text("Горячие клавиши: ⌘= увеличить, ⌘− уменьшить, ⌘0 — вернуть 100%.",
                           "Shortcuts: ⌘= zoom in, ⌘− zoom out, ⌘0 reset to 100%."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
        }
    }
}

/// Single-line breadcrumb (`project / chat title`, or the page title alone) in the detail toolbar, then the chip of the chat's handoff plan.
/// The navigation title stays set for the Window menu and Mission Control.
struct ToolbarBreadcrumbTitle: ViewModifier {
    let project: String?
    let title: String
    let note: String?
    /// The room before the trailing buttons: a longer title would push them into the overflow menu.
    let maxWidth: CGFloat
    var plan: (model: WorkspaceModel, chat: Chat)?

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.toolbar(removing: .title).toolbar {
                ToolbarItem(placement: .navigation) { label }.keptVisible().sharedBackgroundVisibility(.hidden)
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
        let spacing = (6 * scale).rounded()
        let noteSize = (11.5 * scale).rounded()
        let noteText = note.flatMap { $0.isEmpty ? nil : "· " + $0 }
        let project = project.flatMap { $0.isEmpty ? nil : $0 }
        func width(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width) + 1
        }
        let chipWidth = plan.map { min(ToolbarPlanChip.naturalWidth($0.model, $0.chat, scale: scale), maxWidth * 0.42) } ?? 0
        let titleRoom = maxWidth - (chipWidth > 0 ? chipWidth + spacing * 2 : 0)
        let widths = ToolbarBreadcrumbLayout.widths(
            project: project.map { width($0, size) }, title: width(title, size, .semibold),
            separators: width("/", size) + spacing * 2,
            available: max(titleRoom - (noteText.map { width($0, noteSize) + spacing } ?? 0), titleRoom * ToolbarBreadcrumbLayout.titleShare))
        return WidthCap(width: maxWidth) { HStack(spacing: spacing * 2) { HStack(spacing: spacing) {
            if let project, let projectWidth = widths.project {
                Text(project)
                    .font(.system(size: size, weight: .regular))
                    .foregroundStyle(AppPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: projectWidth, alignment: .leading)
                Text("/")
                    .font(.system(size: size, weight: .regular))
                    .foregroundStyle(AppPalette.muted.opacity(0.55))
            }
            Text(title)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(AppPalette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: widths.title, alignment: .leading)
                .layoutPriority(1)
            if let noteText {
                Text(noteText)
                    .font(.system(size: noteSize))
                    .foregroundStyle(AppPalette.muted)
                    .lineLimit(1)
            }
        }
        .help(project.map { "\($0) / \(title)" } ?? title)
        .accessibilityElement(children: .combine)
            if let plan { ToolbarPlanChip(model: plan.model, chat: plan.chat, width: chipWidth, scale: scale).id(plan.chat.id) }
        } }
    }
}

extension ToolbarContent {
    /// Without the glass that macOS 26 draws behind an item.
    @ToolbarContentBuilder func plainItem() -> some ToolbarContent {
        if #available(macOS 26, *) { self.sharedBackgroundVisibility(.hidden) } else { self }
    }
    /// The last item to go to the overflow menu. An item there no longer updates, so a title that is too wide for a moment, after
    /// the window shrinks at once, would never come back.
    @ToolbarContentBuilder func keptVisible() -> some ToolbarContent {
        if #available(macOS 26.1, *) { self.visibilityPriority(.high) } else { self }
    }
    /// Hides the item but keeps it in the toolbar.
    @ToolbarContentBuilder func hiddenItem(_ hidden: Bool) -> some ToolbarContent {
        if #available(macOS 15, *) { self.hidden(hidden) } else if !hidden { self }
    }
}

/// Splits the breadcrumb's room between the project and the chat title; the title comes first.
enum ToolbarBreadcrumbLayout {
    /// The title's part of the room when both names are too long.
    static let titleShare: CGFloat = 0.62
    /// A project cut below this width says nothing, so it is hidden.
    static let minimumProjectWidth: CGFloat = 48

    /// `project` and `title` are full text widths; `separators` is the slash and the gaps, used only with a project.
    static func widths(project: CGFloat?, title: CGFloat, separators: CGFloat, available: CGFloat) -> (project: CGFloat?, title: CGFloat) {
        let alone = (project: CGFloat?.none, title: min(title, max(0, available)))
        guard let project else { return alone }
        let room = available - separators
        let titleWidth = min(title, max(room * titleShare, room - project))
        let projectWidth = min(project, room - titleWidth)
        guard projectWidth >= min(project, minimumProjectWidth) else { return alone }
        return (projectWidth, titleWidth)
    }
}

/// Its content at its own width, but not wider than `width`; toolbar items ask for the ideal size, which ignores `maxWidth`.
/// A flexible toolbar spacer takes all the room above an item's minimum size, so the minimum is the same capped ideal size.
struct WidthCap: Layout {
    let width: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposed = proposal.width.flatMap { $0 > 1 ? $0 : nil } ?? width
        return subviews.first?.sizeThatFits(ProposedViewSize(width: min(proposed, width), height: proposal.height)) ?? .zero
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Apply the fixed width to the native split item as well, including after restoring a window or changing zoom.
struct FixedSidebarWidth: NSViewRepresentable {
    let width: CGFloat
    /// A sidebar that comes back later gets the width with this change.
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
