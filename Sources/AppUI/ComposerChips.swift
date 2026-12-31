import SwiftUI
import AppTranscript
import AppCore

/// Quiet text-first button style for the context bar under the composer card.
struct QuietFooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { QuietBody(configuration: configuration) }

    private struct QuietBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.ui(.caption))
                .foregroundStyle(hovering && isEnabled ? AppPalette.ink : AppPalette.muted)
                .padding(.horizontal, .ui(5)).frame(height: .ui(22))
                .background(configuration.isPressed ? AppPalette.selection : hovering && isEnabled ? AppPalette.subtle : .clear,
                            in: RoundedRectangle(cornerRadius: .ui(6)))
                .contentShape(RoundedRectangle(cornerRadius: .ui(6)))
                .onHover { hovering = $0 }
        }
    }
}

/// Quiet menu control for the context bar below the composer.
struct QuietFooterMenu<Content: View>: View {
    let title: String
    var systemImage: String? = nil
    var badges: [String] = []
    @ViewBuilder var content: Content

    var body: some View {
        Menu { content } label: {
            HStack(spacing: .ui(4)) {
                if let systemImage { Image(systemName: systemImage).font(.ui(size: 10.5, weight: .medium)) }
                Text(title).lineLimit(1)
                ForEach(badges, id: \.self) { Image(systemName: $0).font(.ui(size: 10, weight: .medium)) }
            }
        }
        .menuStyle(.button).buttonStyle(QuietFooterButtonStyle()).menuIndicator(.hidden).fixedSize()
        .pointingHandCursor()
    }
}

/// Shared role & add-on menu content used by the composer override pill, the quiet footer role label, and the model popover.
struct ChatRoleMenuContent: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        Picker(L10n.text("Роль", "Role"), selection: Binding(get: { model.roleSelection }, set: { model.selectRole($0) })) {
            Text(model.projectRoleTitle).tag(Optional<String>.none)
            ForEach(model.roleCatalog.interactive) { role in Text(role.title).tag(Optional(role.id)) }
        }.pickerStyle(.inline).labelsHidden()
        Section(L10n.text("Добавить к роли", "Add to the role")) {
            ForEach(RoleAddOn.allCases) { addOn in
                let isOn = addOn == .ssh ? model.isSSHAddOnOn : model.currentAddOns.contains(addOn)
                // A native menu shows no tooltips, so the reason is a line of its own.
                let unavailable = addOn == .ssh && !isOn ? model.sshAddOnUnavailableReason : nil
                Toggle(isOn: Binding(get: { isOn }, set: { _ in model.toggleAddOn(addOn) })) {
                    Label(addOn.title, systemImage: addOn.symbol)
                }.help(addOn.summary).disabled(unavailable != nil)
                if let unavailable { Text(unavailable).font(.ui(.caption)).foregroundStyle(.secondary) }
            }
        }
    }
}

/// Tooltip copy for role controls: role summary, context-specific note, and any provider approximation notice.
@MainActor enum ChatRoleHelp {
    static func text(for model: WorkspaceModel, suffix: String) -> String {
        var lines = [model.currentRole.summary + " " + suffix]
        if !model.roleApproximations.isEmpty { lines.append(model.roleApproximationNotice) }
        return lines.joined(separator: "\n")
    }
}

/// Shown on the left inside the composer card only when the chat's role (or its add-ons) differs from the project default.
struct OverriddenRoleChip: View {
    @ObservedObject var model: WorkspaceModel
    @State private var hovering = false

    private var elevated: Bool { model.accessMode == .fullAccess }
    private var title: String { model.roleSelection.flatMap { model.roleCatalog.role($0)?.title } ?? model.projectRoleTitle }
    private var badges: [String] { RoleAddOn.allCases.filter(model.currentAddOns.contains).map(\.symbol) }

    var body: some View {
        Menu { ChatRoleMenuContent(model: model) } label: {
            HStack(spacing: .ui(5)) {
                Image(systemName: elevated ? "lock.open" : "lock").font(.ui(size: 11, weight: .medium))
                Text(title).lineLimit(1).fontWeight(.medium)
                ForEach(badges, id: \.self) { Image(systemName: $0).font(.ui(size: 10.5, weight: .medium)) }
            }
            .font(.ui(.caption))
            .foregroundStyle(elevated ? AppPalette.attentionInk : AppPalette.ink)
            .padding(.horizontal, .ui(9)).frame(height: .ui(26))
            .background(elevated ? AppPalette.attentionWash : (hovering ? AppPalette.selection : AppPalette.subtle),
                        in: RoundedRectangle(cornerRadius: .ui(8)))
            .overlay(RoundedRectangle(cornerRadius: .ui(8))
                .strokeBorder(elevated ? AppPalette.attentionBorder : AppPalette.border, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: .ui(8)))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .onHover { hovering = $0 }
        .pointingHandCursor()
        .disabled(model.busy || model.sending)
        .help(ChatRoleHelp.text(for: model,
                                suffix: L10n.text("Роль этого чата отличается от роли проекта по умолчанию; применяется со следующего сообщения.",
                                                  "This chat’s role overrides the project default; applies from the next message.")))
    }
}

/// Context use as a quiet text indicator in the footer below the composer; an amber dot marks a prompt cache
/// that expired or is about to. A click opens the "Context and tokens" details.
struct ContextRing: View {
    let usage: UsageSnapshot?
    /// The chat's agent, named until its first answer brings metrics.
    let agentName: String
    /// One-click compaction action when the open chat can compact right now.
    var onCompact: (() -> Void)? = nil
    @State private var showingDetails = false

    /// True once occupied context crosses the soft compaction suggestion threshold.
    static func shouldSuggestCompact(_ usage: UsageSnapshot?) -> Bool { ContextUsageThresholds.shouldSuggestCompact(usage) }

    /// Short summary for the tooltip and VoiceOver: the context share (or "no data") and the cache time.
    static func summary(_ usage: UsageSnapshot?, cache: PromptCacheState?, language: AppLanguage = L10n.language) -> String {
        var parts = [UsageDetail.footer(usage, language: language)]
        if let cache { parts.append(UsageDetail.cacheBadge(cache, language: language)) }
        return parts.joined(separator: " · ")
    }

    /// The summary plus, while the dot is shown, why an expired cache costs more.
    static func help(_ usage: UsageSnapshot?, cache: PromptCacheState?) -> String {
        let summary = summary(usage, cache: cache)
        return cache?.needsAttention == true ? summary + "\n\n" + UsageDetail.cacheHelp : summary
    }

    var body: some View {
        HStack(spacing: .ui(6)) {
            if Self.shouldSuggestCompact(usage), let onCompact {
                let high = ContextUsageThresholds.isHigh(usage)
                Button(action: onCompact) {
                    HStack(spacing: .ui(3)) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left").font(.ui(.caption2))
                        Text(L10n.text("Сжать", "Compact")).lineLimit(1)
                    }.foregroundStyle(high ? AppPalette.attention : AppPalette.accent)
                }
                .buttonStyle(QuietFooterButtonStyle())
                .pointingHandCursor()
                .help(L10n.text("Сжать контекст разговора (/compact)", "Compact conversation context (/compact)"))
                .accessibilityLabel(L10n.text("Сжать контекст", "Compact context"))
            }
            // The cache state depends on the clock, so it is re-read every 30 seconds, as the footer badge did.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                let cache = usage?.cacheState(now: context.date)
                Button { showingDetails.toggle() } label: { label(cache: cache) }
                    .buttonStyle(QuietFooterButtonStyle())
                    .pointingHandCursor()
                    .help(Self.help(usage, cache: cache))
                    .accessibilityLabel(Self.summary(usage, cache: cache))
            }
            .popover(isPresented: $showingDetails) {
                UsageDetail(usage: usage, agentName: agentName, onCompact: onCompact.map { compact in
                    { showingDetails = false; compact() }
                }).padding(20).frame(width: 330).appPopoverSurface()
            }
        }
    }

    /// Percentage text ("6%"), as in the details; nil until the window is known.
    static func percent(_ usage: UsageSnapshot?) -> String? {
        ContextUsageThresholds.percent(usage).map { "\($0)%" }
    }

    private func label(cache: PromptCacheState?) -> some View {
        let high = ContextUsageThresholds.isHigh(usage)
        let text: String = if let percent = Self.percent(usage) {
            L10n.text("Контекст \(percent)", "Context \(percent)")
        } else if let last = usage?.last {
            L10n.text("Контекст \(UsageDetail.tokens(last))", "Context \(UsageDetail.tokens(last))")
        } else {
            L10n.text("Контекст", "Context")
        }
        return HStack(spacing: .ui(4)) {
            Text(text).monospacedDigit().lineLimit(1)
                .foregroundStyle(high ? AppPalette.attention : AppPalette.muted)
            if cache?.needsAttention == true {
                Circle().fill(AppPalette.attention).frame(width: .ui(5), height: .ui(5))
            }
        }
    }
}

struct ChipButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { ChipBody(configuration: configuration) }

    private struct ChipBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.ui(.callout)).foregroundStyle(isEnabled ? .primary : .secondary)
                .padding(.horizontal, .ui(9)).frame(height: .ui(28))
                .background(configuration.isPressed ? AppPalette.selection : hovering && isEnabled ? AppPalette.subtle : .clear,
                            in: Capsule())
                .contentShape(Capsule())
                .onHover { hovering = $0 }
        }
    }
}
