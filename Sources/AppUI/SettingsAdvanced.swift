import AppKit
import SwiftUI
import AppCore
import AppTranscript

/// Settings → Advanced: rarely used groups behind a compact left list; each panel scrolls on its own.
struct AdvancedSettings: View {
    enum Panel: String, CaseIterable, Identifiable, Hashable, Sendable {
        case folders, backlog, memory, mail, mobile, permissions, system
        var id: String { rawValue }
        var title: String {
            switch self {
            case .folders: L10n.text("Папки для всех проектов", "Folders for all projects")
            case .backlog: L10n.text("Бэклог", "Backlog")
            case .memory: L10n.text("Семантическая память", "Semantic memory")
            case .mail: L10n.text("Почта (IMAP/SMTP)", "Mail (IMAP/SMTP)")
            case .mobile: L10n.text("Телефон и веб", "Phone & web")
            case .permissions: L10n.text("Журнал разрешений", "Permission log")
            case .system: L10n.text("Система и данные", "System & data")
            }
        }
        var icon: String {
            switch self {
            case .folders: "folder.badge.plus"
            case .backlog: "checklist"
            case .memory: "brain.head.profile"
            case .mail: "envelope"
            case .mobile: "iphone"
            case .permissions: "lock.shield"
            case .system: "internaldrive"
            }
        }
    }

    @ObservedObject var model: WorkspaceModel
    @Binding var panel: Panel
    var scrollTarget: String? = nil
    var scrollTrigger: Int = 0
    var highlightedAnchor: String? = nil
    @State private var sidebarHover = SidebarHover()

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Panel.allCases) { item in
                    AdvancedPanelRow(item: item, selected: item == panel, hover: sidebarHover) { panel = item }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(width: 220)
            .frame(maxHeight: .infinity)
            .background(AppPalette.sidebar)
            AppPalette.border.frame(width: 1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(AppPalette.canvas)
    }

    @ViewBuilder private var content: some View {
        switch panel {
        case .folders:
            AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                SharedRootsSettings(model: model)
                    .settingsAnchor("advanced.folders", highlighted: highlightedAnchor)
            }
        case .backlog:
            AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                BacklogSettingsView(model: model)
                    .settingsAnchor("advanced.backlog", highlighted: highlightedAnchor)
            }
        case .memory:
            AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                SemanticMemorySettingsView(model: model)
                    .settingsAnchor("advanced.memory", highlighted: highlightedAnchor)
            }
        case .mail:
            AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                MailSettingsView(model: model)
                    .settingsAnchor("advanced.mail", highlighted: highlightedAnchor)
            }
        case .mobile:
            AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                MobileRemoteSettings(host: model.mobileRemote, model: model)
                    .settingsAnchor("advanced.mobile", highlighted: highlightedAnchor)
                DirectRemoteSettingsView(host: model.directRemote)
                    .settingsAnchor("advanced.directRemote", highlighted: highlightedAnchor)
            }
        case .permissions:
            PermissionsLedgerView(model: model, scrollTo: scrollTarget, scrollTrigger: scrollTrigger, highlightedAnchor: highlightedAnchor)
        case .system:
            AppSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                DataSettings()
                    .settingsAnchor("advanced.data", highlighted: highlightedAnchor)
                BackupSettingsView(model: model)
                    .settingsAnchor("advanced.backups", highlighted: highlightedAnchor)
                OrphanProcessSettings(controller: model.orphanProcesses)
                    .settingsAnchor("advanced.processes", highlighted: highlightedAnchor)
                AboutSettings()
                    .settingsAnchor("advanced.about", highlighted: highlightedAnchor)
            }
        }
    }
}

private struct AdvancedPanelRow: View {
    let item: AdvancedSettings.Panel
    let selected: Bool
    let hover: SidebarHover
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text(item.title).foregroundStyle(AppPalette.ink).lineLimit(1)
            } icon: {
                Image(systemName: item.icon).foregroundStyle(selected ? AppPalette.accentDeep : AppPalette.inkSoft)
                    .frame(width: 20)
            }
            .font(.ui(.callout).weight(selected ? .semibold : .regular))
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SidebarRowBackground(hover: hover, rowID: item.id, base: selected ? AppPalette.selection : .clear))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hover.set(item.id, inside: $0) }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Settings → Advanced → Data. The archive opens from the sidebar.
struct DataSettings: View {
    var body: some View {
        AppSettingsCard(L10n.text("Данные", "Data")) {
            Text(L10n.text("Разговоры и настройки этого приложения хранятся отдельно от текущего Codex.", "This app’s conversations and settings are stored separately from your existing Codex setup."))
                .font(.ui(.callout)).foregroundStyle(.secondary)
            Button(L10n.text("Открыть папку данных", "Open data folder")) { NSWorkspace.shared.open(Locations.root) }
                .buttonStyle(AppButtonStyle(compact: true))
        }
    }
}
