import AppKit
import ContextCore
import QuartzCore
import SwiftUI

/// Theme-aware native CoreAnimation activity spinner.
/// Replaces AppKit's spinning `NSProgressIndicator`, whose CoreUI petals ignore SwiftUI foreground/tint
/// styling and render dark or low-contrast over custom dark sidebar and selection fills.
public struct DeskSpinner: NSViewRepresentable {
    public var diameter: CGFloat
    private let theme = AppThemeStore.shared.theme
    private let increasedContrast = AppThemeStore.shared.increasedContrast

    public init(diameter: CGFloat = 14) {
        self.diameter = diameter
    }

    public func makeNSView(context: Context) -> DeskSpinnerView {
        DeskSpinnerView(diameter: diameter)
    }

    public func updateNSView(_ view: DeskSpinnerView, context: Context) {
        _ = theme
        _ = increasedContrast
        view.diameter = diameter
        view.updateColor()
        view.refreshAnimation()
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: DeskSpinnerView, context: Context) -> CGSize? {
        CGSize(width: diameter, height: diameter)
    }
}

/// Indeterminate `ProgressViewStyle` backed by `DeskSpinner` for crisp, high-contrast spinners in every theme.
/// Determinate progress views (`fractionCompleted != nil`) keep the native linear bar.
public struct DeskSpinnerProgressViewStyle: ProgressViewStyle {
    public var diameter: CGFloat?
    @Environment(\.controlSize) private var controlSize

    public init(diameter: CGFloat? = nil) {
        self.diameter = diameter
    }

    public func makeBody(configuration: Configuration) -> some View {
        if configuration.fractionCompleted != nil {
            ProgressView(configuration).progressViewStyle(.linear)
        } else {
            let size = resolvedDiameter
            HStack(spacing: .ui(6)) {
                DeskSpinner(diameter: size)
                    .frame(width: size, height: size)
                configuration.label
            }
        }
    }

    @MainActor private var resolvedDiameter: CGFloat {
        if let diameter { return diameter }
        let base: CGFloat = switch controlSize {
        case .mini: 11
        case .small: 14
        case .regular: 18
        case .large, .extraLarge: 24
        @unknown default: 14
        }
        return .ui(base)
    }
}

@MainActor public final class DeskSpinnerView: NSView {
    private let replicator = CAReplicatorLayer()
    private let tick = CALayer()
    private lazy var scrollObserver = ScrollVisibilityObserver { [weak self] in self?.refreshAnimation() }
    private static let tickCount = 8
    private static let cycleDuration: CFTimeInterval = 0.85

    public var diameter: CGFloat {
        didSet {
            if abs(oldValue - diameter) > 0.1 {
                invalidateIntrinsicContentSize()
                layoutTicks()
            }
        }
    }

    public var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    public var isAnimating: Bool { tick.animation(forKey: "spin") != nil }
    public var tickColor: CGColor? { tick.backgroundColor }
    public override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }

    public init(diameter: CGFloat = 14) {
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        replicator.instanceCount = Self.tickCount
        let angle = -(CGFloat.pi * 2) / CGFloat(Self.tickCount)
        replicator.instanceTransform = CATransform3DMakeRotation(angle, 0, 0, 1)
        replicator.instanceDelay = Self.cycleDuration / CFTimeInterval(Self.tickCount)
        replicator.addSublayer(tick)
        layer?.addSublayer(replicator)

        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel(L10n.text("Загрузка", "Loading"))

        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSApplication.didHideNotification,
                     NSApplication.didUnhideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshAnimation), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(themeChanged),
            name: AppThemeStore.didChangeNotification, object: nil
        )
        layoutTicks()
        updateColor()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    public override func layout() {
        super.layout()
        layoutTicks()
        scrollObserver.attach(to: self)
        refreshAnimation()
    }

    public override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        refreshAnimation()
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        scrollObserver.attach(to: self)
        refreshAnimation()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scrollObserver.attach(to: self)
        updateColor()
        refreshAnimation()
    }
    public override func viewDidHide() { super.viewDidHide(); refreshAnimation() }
    public override func viewDidUnhide() { super.viewDidUnhide(); refreshAnimation() }
    public override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColor() }

    private func layoutTicks() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let size = bounds.size.width > 0 ? min(bounds.size.width, bounds.size.height) : diameter
        replicator.frame = CGRect(
            x: (bounds.width - size) / 2,
            y: (bounds.height - size) / 2,
            width: size,
            height: size
        )
        let tickWidth = max(1.5, (size * 0.13).rounded(.toNearestOrAwayFromZero))
        let tickHeight = max(3.0, size * 0.28)
        tick.frame = CGRect(x: (size - tickWidth) / 2, y: size - tickHeight, width: tickWidth, height: tickHeight)
        tick.cornerRadius = tickWidth / 2
        CATransaction.commit()
    }

    @objc private func themeChanged() {
        updateColor()
    }

    @objc private func accessibilityOptionsChanged() {
        updateColor()
        refreshAnimation()
    }

    public func updateColor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tick.backgroundColor = DeskPalette.ns.spinner.cgColor
        CATransaction.commit()
    }

    @objc public func refreshAnimation() {
        let visible = window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
        let animate = visible && !NSApp.isHidden && !isHiddenOrHasHiddenAncestor
            && !visibleRect.intersection(bounds).isEmpty && !reduceMotion
        if animate {
            guard !isAnimating else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1.0
            fade.toValue = 0.22
            fade.duration = Self.cycleDuration
            fade.repeatCount = .infinity
            fade.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 30, preferred: 24)
            tick.opacity = 0.22
            tick.add(fade, forKey: "spin")
        } else {
            tick.removeAnimation(forKey: "spin")
            tick.opacity = 0.85
        }
    }
}

/// Observes enclosing scroll-view viewport and document-frame changes so visibility-gated
/// CoreAnimation indicators resume when scrolled or laid out into view and pause offscreen.
@MainActor final class ScrollVisibilityObserver {
    private weak var clipView: NSClipView?
    private weak var documentView: NSView?
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func attach(to view: NSView) {
        let nextClip = view.enclosingScrollView?.contentView
        let nextDocument = view.enclosingScrollView?.documentView
        guard nextClip !== clipView || nextDocument !== documentView else { return }
        NotificationCenter.default.removeObserver(self)
        clipView = nextClip
        documentView = nextDocument
        if let nextClip {
            nextClip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(handleChange),
                name: NSView.boundsDidChangeNotification, object: nextClip
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(handleChange),
                name: NSView.frameDidChangeNotification, object: nextClip
            )
        }
        if let nextDocument {
            NotificationCenter.default.addObserver(
                self, selector: #selector(handleChange),
                name: NSView.frameDidChangeNotification, object: nextDocument
            )
        }
    }

    @objc private func handleChange() {
        onChange()
    }
}
