import AppKit
import AppCore
import SwiftUI

/// Puts the mode switch in the title bar, right after the window buttons. In the middle it was under the screen's notch, where
/// Fringe opens over it; a toolbar item would move whenever the sidebar came or went.
struct TitlebarModeSwitch: NSViewRepresentable {
    let model: WorkspaceModel
    /// Room for the switch where no sidebar is under it.
    @MainActor static var width: CGFloat { 228 * min(InterfaceZoom.shared.scale, 1.25) }
    static let gap: CGFloat = 12

    func makeNSView(context: Context) -> Anchor { Anchor(model: model) }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        private let host: SwitchHost
        init(model: WorkspaceModel) { host = SwitchHost(rootView: WorkspaceModeSwitch(model: model)); super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            host.removeFromSuperview()
            // The view of the window buttons is the title bar; it also moves with them in full screen.
            guard let last = window?.standardWindowButton(.zoomButton), let bar = last.superview else { return }
            host.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(host)
            NSLayoutConstraint.activate([host.leadingAnchor.constraint(equalTo: last.trailingAnchor, constant: TitlebarModeSwitch.gap),
                                         host.centerYAnchor.constraint(equalTo: bar.centerYAnchor)])
        }
    }

    final class SwitchHost: NSHostingView<WorkspaceModeSwitch> {
        required init(rootView: WorkspaceModeSwitch) {
            super.init(rootView: rootView)
            safeAreaRegions = []
            sizingOptions = .intrinsicContentSize
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override var mouseDownCanMoveWindow: Bool { false }
    }
}

/// What fills the window beside the sidebar.
enum WorkspacePage: Hashable { case overview, project(UUID), planArchive(UUID), schedule, archive, chat }

/// Softens a change of the page or the sidebar. The window is laid out once, at its final size, and Core Animation moves the
/// picture: an animated sidebar laid out the whole conversation again at every width, two or three frames in all.
struct WorkspacePageMotion: NSViewRepresentable {
    let page: WorkspacePage
    let sidebar: Bool
    let reduceMotion: Bool

    final class Coordinator { var page: WorkspacePage, sidebar: Bool; init(_ page: WorkspacePage, _ sidebar: Bool) { self.page = page; self.sidebar = sidebar } }
    func makeCoordinator() -> Coordinator { Coordinator(page, sidebar) }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let old = context.coordinator, oldPage = old.page, oldSidebar = old.sidebar
        old.page = page; old.sidebar = sidebar
        guard oldPage != page || oldSidebar != sidebar, !reduceMotion, let content = view.window?.contentView?.layer else { return }
        let samePage = oldPage == page
        let fade = CATransition()
        fade.type = .fade; fade.duration = samePage ? 0.1 : 0.2; fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        content.add(fade, forKey: "workspacePage")
        var ancestor = view.superview
        while let current = ancestor, !(current is NSSplitView) { ancestor = current.superview }
        guard samePage, let split = ancestor as? NSSplitView, split.arrangedSubviews.count > 1,
              let detail = split.arrangedSubviews.last?.layer else { return }
        // The page is centered beside the sidebar, so it moves by half of the sidebar's width.
        let shift = split.arrangedSubviews[0].frame.width / 2
        let slide = CAKeyframeAnimation(keyPath: "transform.translation.x")
        // The page waits where it was until the sidebar has faded: moving under the fade, its text would show twice. The wait
        // is a part of the animation, because a begin time set here would pass before the layout is finished.
        let start = sidebar ? -shift : shift
        slide.values = [start, start, 0]; slide.keyTimes = [0, 0.3, 1]
        slide.timingFunctions = [CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeInEaseOut)]
        slide.duration = 0.32
        detail.add(slide, forKey: "workspaceSidebar")
    }
}
