import AppKit
import SwiftUI

/// Puts the mode switch in the title bar, in the middle of the window. A toolbar centers its item beside the sidebar, so
/// the switch moved whenever the sidebar came or went.
struct TitlebarModeSwitch: NSViewRepresentable {
    let model: DeskModel
    /// How far the switch leaves the middle of a window too narrow for the sidebar, its button and the switch.
    let offset: CGFloat

    func makeNSView(context: Context) -> Anchor { Anchor(model: model) }
    func updateNSView(_ view: Anchor, context: Context) { view.center?.constant = offset; view.offset = offset }

    final class Anchor: NSView {
        private let host: SwitchHost
        fileprivate var offset: CGFloat = 0
        fileprivate var center: NSLayoutConstraint?
        init(model: DeskModel) { host = SwitchHost(rootView: DeskModeSwitch(model: model)); super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            host.removeFromSuperview(); center = nil
            // The view of the window buttons is the title bar; it also moves with them in full screen.
            guard let bar = window?.standardWindowButton(.closeButton)?.superview else { return }
            host.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(host)
            let center = host.centerXAnchor.constraint(equalTo: bar.centerXAnchor, constant: offset)
            NSLayoutConstraint.activate([center, host.centerYAnchor.constraint(equalTo: bar.centerYAnchor)])
            self.center = center
        }
    }

    final class SwitchHost: NSHostingView<DeskModeSwitch> {
        required init(rootView: DeskModeSwitch) {
            super.init(rootView: rootView)
            safeAreaRegions = []
            sizingOptions = .intrinsicContentSize
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override var mouseDownCanMoveWindow: Bool { false }
    }
}

/// What fills the window beside the sidebar.
enum DeskPage: Hashable { case overview, project(UUID), schedule, archive, chat }

/// Softens a change of the page or the sidebar. The window is laid out once, at its final size, and Core Animation moves the
/// picture: an animated sidebar laid out the whole conversation again at every width, two or three frames in all.
struct DeskPageMotion: NSViewRepresentable {
    let page: DeskPage
    let sidebar: Bool
    let reduceMotion: Bool

    final class Coordinator { var page: DeskPage, sidebar: Bool; init(_ page: DeskPage, _ sidebar: Bool) { self.page = page; self.sidebar = sidebar } }
    func makeCoordinator() -> Coordinator { Coordinator(page, sidebar) }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let old = context.coordinator, oldPage = old.page, oldSidebar = old.sidebar
        old.page = page; old.sidebar = sidebar
        guard oldPage != page || oldSidebar != sidebar, !reduceMotion, let content = view.window?.contentView?.layer else { return }
        let samePage = oldPage == page
        let fade = CATransition()
        fade.type = .fade; fade.duration = samePage ? 0.1 : 0.2; fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        content.add(fade, forKey: "deskPage")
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
        detail.add(slide, forKey: "deskSidebar")
    }
}
