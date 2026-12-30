import AppKit
import AppCore
import AppTranscript
import SwiftUI

/// Keeps the enclosing `NSWindow`'s background colour and AppKit appearance aligned with the active theme,
/// preventing system grey/charcoal from bleeding into titlebars, sheets, and overscroll margins.
struct AppWindowBackground: NSViewRepresentable {
    let theme = AppThemeStore.shared.theme
    let increasedContrast = AppThemeStore.shared.increasedContrast
    var color: NSColor? = nil

    func makeNSView(context: Context) -> NSView {
        let view = ObserverView()
        let targetColor = color ?? AppPalette.ns.canvas
        let appearance = theme.nsAppearance(increasedContrast: increasedContrast)
        view.apply = { [appearance, targetColor] window in
            Self.apply(to: window, appearance: appearance, color: targetColor)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let targetColor = color ?? AppPalette.ns.canvas
        let appearance = theme.nsAppearance(increasedContrast: increasedContrast)
        if let observer = nsView as? ObserverView {
            observer.apply = { [appearance, targetColor] window in
                Self.apply(to: window, appearance: appearance, color: targetColor)
            }
        }
        if let window = nsView.window {
            Self.apply(to: window, appearance: appearance, color: targetColor)
        }
    }

    @MainActor private static func apply(to window: NSWindow, appearance: NSAppearance?, color: NSColor) {
        if window.appearance != appearance { window.appearance = appearance }
        if window.backgroundColor != color { window.backgroundColor = color }
    }

    private final class ObserverView: NSView {
        var apply: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { apply?(window) }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Applies the active theme's colour scheme, accent tint, and elevated surface background to a popover.
struct AppPopoverSurface: ViewModifier {
    var background: Color? = nil

    func body(content: Content) -> some View {
        let fill = background ?? AppPalette.surface
        content
            .background(fill)
            .presentationBackground(fill)
            .progressViewStyle(AppSpinnerProgressViewStyle())
            .tint(AppPalette.accent)
            .preferredColorScheme(AppThemeStore.shared.theme.colorScheme)
            .environment(\.locale, L10n.locale)
    }
}

/// Applies the active theme's colour scheme, accent tint, canvas background, and sheet window chrome to a sheet.
struct AppSheetSurface: ViewModifier {
    var background: Color? = nil

    func body(content: Content) -> some View {
        let fill = background ?? AppPalette.canvas
        content
            .background(fill)
            .background(AppWindowBackground())
            .progressViewStyle(AppSpinnerProgressViewStyle())
            .tint(AppPalette.accent)
            .preferredColorScheme(AppThemeStore.shared.theme.colorScheme)
            .environment(\.locale, L10n.locale)
    }
}

extension View {
    func appPopoverSurface(background: Color? = nil) -> some View {
        modifier(AppPopoverSurface(background: background))
    }

    func appSheetSurface(background: Color? = nil) -> some View {
        modifier(AppSheetSurface(background: background))
    }
}

/// One choice inside `AppSelect`.
struct AppSelectOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    /// Shown by `AppSegmentedControl` instead of the title, which then only names the segment for VoiceOver.
    var symbol: String?
    var disabled: Bool = false
    /// Entries that wait for the user; shown by `AppSegmentedControl`.
    var badge = 0
    var help = ""
    var accessibilityLabel: String?

    var id: Value { value }
}

/// Themed dropdown select replacing native `Picker(.menu)` / `NSPopUpButton` and `NSMenu`, which ignore
/// dynamic per-theme palettes and tint hover highlights with the static bundle accent colour.
struct AppSelect<Selection: Hashable>: View {
    let title: String
    @Binding var selection: Selection
    let options: [AppSelectOption<Selection>]
    var fullWidth: Bool = false
    /// The closed control reads "title: choice", for places without a label beside it.
    var showsTitle = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false
    @State private var showing = false

    private var currentTitle: String {
        options.first { $0.value == selection }?.title ?? ""
    }

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            HStack(spacing: .ui(6)) {
                Text(showsTitle ? "\(title): \(currentTitle)" : currentTitle)
                    .font(.ui(.callout))
                    .foregroundStyle(isEnabled ? AppPalette.ink : AppPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if fullWidth { Spacer(minLength: .ui(6)) }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(showing ? AppPalette.accentDeep : AppPalette.muted)
            }
            .padding(.horizontal, .ui(10))
            .frame(minHeight: .ui(28))
            .frame(maxWidth: fullWidth ? .infinity : nil, alignment: .leading)
            .background((hovering || showing) && isEnabled ? AppPalette.rowHover : AppPalette.surface,
                        in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: .ui(8), style: .continuous)
                .strokeBorder(showing && isEnabled ? AppPalette.accent : (hovering && isEnabled ? AppPalette.borderStrong : AppPalette.border), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: false, vertical: true)
        .onHover { hovering = $0 }
        .pointingHandCursor()
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            popoverList
                .padding(.ui(6))
                .frame(minWidth: .ui(168), maxWidth: .ui(320))
                .appPopoverSurface()
        }
        .accessibilityLabel(title)
        .accessibilityValue(currentTitle)
    }

    @ViewBuilder private var popoverList: some View {
        let rows = VStack(alignment: .leading, spacing: .ui(2)) {
            ForEach(options) { option in
                AppSelectRow(
                    title: option.title,
                    selected: option.value == selection,
                    disabled: option.disabled
                ) {
                    selection = option.value
                    showing = false
                }
                .help(option.help)
            }
        }
        if options.count > 9 {
            ScrollView { rows }
                .frame(maxHeight: .ui(280))
        } else {
            rows
        }
    }
}

private struct AppSelectRow: View {
    let title: String
    let selected: Bool
    let disabled: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: .ui(8)) {
                Image(systemName: "checkmark")
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(AppPalette.accentDeep)
                    .frame(width: .ui(13))
                    .opacity(selected ? 1 : 0)
                Text(title)
                    .font(.ui(.callout).weight(selected ? .semibold : .regular))
                    .foregroundStyle(disabled ? AppPalette.muted : AppPalette.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: .ui(6))
            }
            .padding(.horizontal, .ui(8))
            .padding(.vertical, .ui(5))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                disabled ? .clear : selected ? AppPalette.accentWash : hovering ? AppPalette.rowHover : .clear,
                in: RoundedRectangle(cornerRadius: .ui(7), style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: .ui(7), style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
        .onHover { hovering = $0 }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Settings/form row pairing a leading label with a right-aligned themed `AppSelect`.
struct AppLabeledSelect<Selection: Hashable>: View {
    let title: String
    @Binding var selection: Selection
    let options: [AppSelectOption<Selection>]
    var selectWidth: CGFloat? = nil

    var body: some View {
        HStack(alignment: .center, spacing: .ui(12)) {
            Text(title)
                .font(.ui(.body))
                .foregroundStyle(AppPalette.ink)
            Spacer(minLength: .ui(12))
            AppSelect(title: title, selection: $selection, options: options, fullWidth: selectWidth != nil)
                .frame(width: selectWidth)
        }
    }
}

/// Themed segmented control replacing native `Picker(.segmented)` / `NSSegmentedControl`.
struct AppSegmentedControl<Selection: Hashable>: View {
    let title: String
    @Binding var selection: Selection
    let options: [AppSelectOption<Selection>]
    /// Larger than in a form, and it stops growing with the interface zoom where the fixed toolbar height ends. Its thumb
    /// moves in Core Animation (`SlidingThumb`), because the choice lays out the whole window.
    var inToolbar = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var thumb
    private func px(_ value: CGFloat) -> CGFloat { (value * min(InterfaceZoom.shared.scale, inToolbar ? 1.25 : .infinity)).rounded() }

    var body: some View {
        HStack(spacing: px(2)) {
            ForEach(options) { option in
                let selected = option.value == selection
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.85)) {
                        selection = option.value
                    }
                } label: {
                    HStack(spacing: px(inToolbar ? 5 : 6)) {
                        if let symbol = option.symbol {
                            Image(systemName: symbol).font(.system(size: px(inToolbar ? 12 : 13), weight: .medium))
                                .foregroundStyle(selected ? AppPalette.ink : AppPalette.muted).frame(width: px(16))
                        } else {
                            Text(option.title)
                                .font(.system(size: px(inToolbar ? 13 : 12), weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? AppPalette.ink : AppPalette.muted)
                                .lineLimit(1)
                                // As wide as when selected, so the segments keep their places.
                                .frame(minWidth: inToolbar ? selectedWidth(option.title) : nil)
                        }
                        if option.badge > 0 {
                            Text("\(option.badge)").font(.system(size: px(10), weight: .semibold)).monospacedDigit()
                                .foregroundStyle(AppPalette.attentionBadgeText)
                                .padding(.horizontal, px(5)).padding(.vertical, px(1))
                                .background(AppPalette.attention, in: Capsule())
                                .contentTransition(.numericText())
                        }
                    }
                        .padding(.horizontal, px(inToolbar ? (option.symbol == nil ? 20 : 8) : 10))
                        .frame(height: px(inToolbar ? 22 : 26))
                        .frame(maxWidth: .infinity)
                        .background {
                            if selected, !inToolbar {
                                RoundedRectangle(cornerRadius: px(6), style: .continuous)
                                    .fill(AppPalette.surface)
                                    .overlay(RoundedRectangle(cornerRadius: px(6), style: .continuous)
                                        .strokeBorder(AppPalette.border, lineWidth: 1))
                                    .shadow(color: AppPalette.shadow, radius: 1.5, y: 0.5)
                                    .matchedGeometryEffect(id: "thumb", in: thumb)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: px(inToolbar ? 5 : 6), style: .continuous))
                }
                .buttonStyle(PointerButtonStyle(base: .plain))
                .anchorPreference(key: ThumbBounds.self, value: .bounds) { selected && inToolbar ? $0 : nil }
                .disabled(option.disabled)
                .help(option.help)
                .accessibilityLabel(option.accessibilityLabel ?? option.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .backgroundPreferenceValue(ThumbBounds.self) { bounds in
            if let bounds {
                GeometryReader { proxy in
                    SlidingThumb(frame: proxy[bounds], radius: px(inToolbar ? 5 : 6), fill: AppPalette.surface, border: AppPalette.border,
                                 shadow: AppPalette.shadow, animated: !reduceMotion)
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .padding(px(inToolbar ? 2 : 3))
        .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: px(inToolbar ? 7 : 8), style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func selectedWidth(_ title: String) -> CGFloat {
        (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: px(13), weight: .semibold)]).width.rounded(.up)
    }
}

private struct ThumbBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// The selected segment's background. Core Animation moves it outside the app, so it keeps moving while the main thread is busy.
struct SlidingThumb: NSViewRepresentable {
    let frame: CGRect
    let radius: CGFloat
    let fill: Color, border: Color, shadow: Color
    let animated: Bool

    func makeNSView(context: Context) -> ThumbView { ThumbView() }
    func updateNSView(_ view: ThumbView, context: Context) { view.show(self) }

    final class ThumbView: NSView {
        let thumb = CALayer()
        private var shown: SlidingThumb?
        init() {
            super.init(frame: .zero)
            wantsLayer = true
            thumb.cornerCurve = .continuous; thumb.borderWidth = 1
            thumb.shadowOpacity = 1; thumb.shadowRadius = 1.5; thumb.shadowOffset = .zero
            layer?.masksToBounds = false; layer?.addSublayer(thumb)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var isFlipped: Bool { true }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); shown.map(paint) }

        func show(_ next: SlidingThumb) {
            let old = shown?.frame
            shown = next
            CATransaction.begin(); CATransaction.setDisableActions(true)
            thumb.frame = next.frame; thumb.cornerRadius = next.radius
            paint(next)
            CATransaction.commit()
            guard next.animated, let old, abs(old.minX - next.frame.minX) > 1 else { return }
            // From where it is on screen, also in the middle of an earlier move.
            let from = thumb.animation(forKey: "slide") == nil ? nil : thumb.presentation()
            let position = CABasicAnimation(keyPath: "position"), bounds = CABasicAnimation(keyPath: "bounds")
            position.fromValue = from?.position ?? CGPoint(x: old.midX, y: old.midY); position.toValue = thumb.position
            bounds.fromValue = from?.bounds ?? CGRect(origin: .zero, size: old.size); bounds.toValue = thumb.bounds
            let slide = CAAnimationGroup()
            slide.animations = [position, bounds]; slide.duration = 0.24
            slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.8, 0.3, 1)
            thumb.add(slide, forKey: "slide")
        }

        private func paint(_ style: SlidingThumb) {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                thumb.backgroundColor = NSColor(style.fill).cgColor; thumb.borderColor = NSColor(style.border).cgColor
                thumb.shadowColor = NSColor(style.shadow).cgColor
            }
        }
    }
}

/// Themed section card used across Settings and modal forms in place of system-grey `Form.formStyle(.grouped)` and `GroupBox`.
struct AppSettingsCard<Header: View, Content: View>: View {
    private let header: Header
    private let hasHeader: Bool
    private let content: Content

    init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header) {
        self.header = header()
        self.hasHeader = true
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(8)) {
            if hasHeader {
                header
                    .font(.ui(.callout).weight(.semibold))
                    .foregroundStyle(AppPalette.inkSoft)
                    .padding(.horizontal, .ui(4))
            }
            VStack(alignment: .leading, spacing: .ui(10)) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.ui(14))
            .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: .ui(12), style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: .ui(12), style: .continuous)
                .strokeBorder(AppPalette.border, lineWidth: 1))
        }
    }
}

extension AppSettingsCard where Header == Text {
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.header = Text(title)
        self.hasHeader = !title.isEmpty
        self.content = content()
    }
}

extension AppSettingsCard where Header == EmptyView {
    init(@ViewBuilder content: () -> Content) {
        self.header = EmptyView()
        self.hasHeader = false
        self.content = content()
    }
}

/// Scrollable Settings page container on `AppPalette.canvas`, optionally scrolling to an anchor from search.
struct AppSettingsPage<Content: View>: View {
    var scrollTo: String? = nil
    var scrollTrigger: Int = 0
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: .ui(16)) {
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.ui(20))
            }
            .background(AppPalette.canvas)
            .onAppear { performScroll(proxy) }
            .onChange(of: scrollTrigger) { _, _ in performScroll(proxy) }
        }
    }

    private func performScroll(_ proxy: ScrollViewProxy) {
        guard let target = scrollTo else { return }
        DispatchQueue.main.async {
            if reduceMotion {
                proxy.scrollTo(target, anchor: .top)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
        }
    }
}

/// Three small palette circles (canvas, sidebar, primary action) identifying a theme at a glance.
struct AppThemeSwatches: View {
    let theme: AppTheme
    var size: CGFloat = 11

    var body: some View {
        HStack(spacing: -3) {
            ForEach(Array(theme.previewSwatches.enumerated()), id: \.offset) { _, color in
                Circle()
                    .fill(color)
                    .frame(width: size, height: size)
                    .overlay(Circle().strokeBorder(AppPalette.borderStrong, lineWidth: 1))
            }
        }
        .accessibilityHidden(true)
    }
}

/// View menu submenu for switching between the themes.
struct AppThemeMenu: View {
    private let store = AppThemeStore.shared

    var body: some View {
        Menu(L10n.text("Тема оформления", "Appearance")) {
            ForEach(AppTheme.allCases) { theme in
                Button {
                    store.set(theme)
                } label: {
                    if store.theme == theme {
                        Label(theme.title, systemImage: "checkmark")
                    } else {
                        Text(theme.title)
                    }
                }
            }
            Divider()
            Button(L10n.text("Следующая тема", "Next Theme")) { store.cycle() }
        }
    }
}

/// Compact theme toggle in the sidebar footer dock: opens a quick 1-click theme popover.
struct SidebarThemeButton: View {
    private let store = AppThemeStore.shared
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: store.theme.isDark ? "moon.fill" : "sun.max")
        }
        .buttonStyle(SidebarIconButtonStyle(selected: showing))
        .help(L10n.text("Тема оформления: \(store.theme.title)", "Appearance: \(store.theme.title)"))
        .accessibilityLabel(L10n.text("Тема оформления: \(store.theme.title)", "Appearance: \(store.theme.title)"))
        .popover(isPresented: $showing, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("Тема оформления", "Appearance"))
                    .font(.ui(.caption).weight(.semibold))
                    .foregroundStyle(AppPalette.muted)
                    .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
                ForEach(AppTheme.allCases) { theme in
                    SidebarThemeRow(theme: theme, selected: store.theme == theme) {
                        store.set(theme)
                        showing = false
                    }
                }
            }
            .padding(8)
            .frame(width: 240)
            .appPopoverSurface()
        }
    }
}

private struct SidebarThemeRow: View {
    let theme: AppTheme
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                AppThemeSwatches(theme: theme, size: 12)
                VStack(alignment: .leading, spacing: 1) {
                    Text(theme.title)
                        .font(.ui(.callout).weight(selected ? .semibold : .regular))
                        .foregroundStyle(AppPalette.ink)
                    Text(theme.summary)
                        .font(.ui(.caption2))
                        .foregroundStyle(AppPalette.muted)
                }
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(AppPalette.accentDeep)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? AppPalette.accentWash : hovering ? AppPalette.rowHover : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Settings → General section for picking the active colour theme with immediate live preview.
struct AppThemeSettings: View {
    private let store = AppThemeStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(8)) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(AppTheme.allCases) { theme in
                    ThemeChoiceCard(theme: theme, selected: store.theme == theme) {
                        store.set(theme)
                    }
                }
            }
            .padding(.vertical, 2)
            Text(L10n.text("Переключается сразу. Также доступно внизу боковой панели и через ⌘K.",
                           "Applies immediately. Also available in the sidebar dock or via ⌘K."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
        }
    }
}

private struct ThemeChoiceCard: View {
    let theme: AppTheme
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    AppThemeSwatches(theme: theme, size: 13)
                    Spacer(minLength: 4)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.ui(size: 13))
                            .foregroundStyle(AppPalette.accentDeep)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(theme.title)
                        .font(.ui(.callout).weight(.semibold))
                        .foregroundStyle(AppPalette.ink)
                    Text(theme.summary)
                        .font(.ui(.caption2))
                        .foregroundStyle(AppPalette.muted)
                        .lineLimit(1)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? AppPalette.accentWash : hovering ? AppPalette.rowHover : AppPalette.subtle,
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? AppPalette.accent : AppPalette.border, lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
