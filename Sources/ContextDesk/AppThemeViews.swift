import ContextCore
import ContextTranscript
import SwiftUI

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
                    .overlay(Circle().strokeBorder(DeskPalette.borderStrong, lineWidth: 1))
            }
        }
        .accessibilityHidden(true)
    }
}

/// View menu submenu for switching between the three themes.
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
                    .foregroundStyle(DeskPalette.muted)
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
            .preferredColorScheme(store.theme.colorScheme)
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
                        .foregroundStyle(DeskPalette.ink)
                    Text(theme.summary)
                        .font(.ui(.caption2))
                        .foregroundStyle(DeskPalette.muted)
                }
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(DeskPalette.accentDeep)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? DeskPalette.accentWash : hovering ? DeskPalette.rowHover : .clear,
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
        Section(L10n.text("Тема оформления", "Appearance")) {
            HStack(spacing: 10) {
                ForEach(AppTheme.allCases) { theme in
                    ThemeChoiceCard(theme: theme, selected: store.theme == theme) {
                        store.set(theme)
                    }
                }
            }
            .padding(.vertical, 2)
            Text(L10n.text("Переключается сразу без перезапуска приложения. Можно также менять кнопкой внизу боковой панели или через ⌘K.",
                           "Applies immediately without restarting the app. You can also switch from the sidebar dock or ⌘K."))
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
                            .foregroundStyle(DeskPalette.accentDeep)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(theme.title)
                        .font(.ui(.callout).weight(.semibold))
                        .foregroundStyle(DeskPalette.ink)
                    Text(theme.summary)
                        .font(.ui(.caption2))
                        .foregroundStyle(DeskPalette.muted)
                        .lineLimit(1)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? DeskPalette.accentWash : hovering ? DeskPalette.rowHover : DeskPalette.subtle,
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? DeskPalette.accent : DeskPalette.border, lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
