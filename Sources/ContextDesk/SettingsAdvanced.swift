import AppKit
import SwiftUI
import ContextCore
import ContextTranscript

/// Settings → Advanced: rarely used groups behind a compact left list; each panel scrolls on its own.
struct AdvancedSettings: View {
    enum Panel: String, CaseIterable, Identifiable, Hashable, Sendable {
        case folders, backlog, mail, mobile, permissions, plugins, system
        var id: String { rawValue }
        var title: String {
            switch self {
            case .folders: L10n.text("Папки для всех проектов", "Folders for all projects")
            case .backlog: L10n.text("Бэклог", "Backlog")
            case .mail: L10n.text("Почта (IMAP/SMTP)", "Mail (IMAP/SMTP)")
            case .mobile: L10n.text("Телефон и веб", "Phone & web")
            case .permissions: L10n.text("Журнал разрешений", "Permission log")
            case .plugins: L10n.text("Плагины", "Plugins")
            case .system: L10n.text("Система и данные", "System & data")
            }
        }
        var icon: String {
            switch self {
            case .folders: "folder.badge.plus"
            case .backlog: "checklist"
            case .mail: "envelope"
            case .mobile: "iphone"
            case .permissions: "lock.shield"
            case .plugins: "puzzlepiece.extension"
            case .system: "internaldrive"
            }
        }
    }

    @ObservedObject var model: DeskModel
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
            .background(DeskPalette.sidebar)
            DeskPalette.border.frame(width: 1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DeskPalette.canvas)
    }

    @ViewBuilder private var content: some View {
        switch panel {
        case .folders:
            DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                SharedRootsSettings(model: model)
                    .settingsAnchor("advanced.folders", highlighted: highlightedAnchor)
            }
        case .backlog:
            DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                BacklogSettingsView(model: model)
                    .settingsAnchor("advanced.backlog", highlighted: highlightedAnchor)
            }
        case .mail:
            DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                MailSettingsView(model: model)
                    .settingsAnchor("advanced.mail", highlighted: highlightedAnchor)
            }
        case .mobile:
            DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                MobileRemoteSettings(host: model.mobileRemote, model: model)
                    .settingsAnchor("advanced.mobile", highlighted: highlightedAnchor)
            }
        case .permissions:
            PermissionsLedgerView(model: model, scrollTo: scrollTarget, scrollTrigger: scrollTrigger, highlightedAnchor: highlightedAnchor)
        case .plugins:
            DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                PluginSettings(model: model)
                    .settingsAnchor("advanced.plugins", highlighted: highlightedAnchor)
            }
        case .system:
            DeskSettingsPage(scrollTo: scrollTarget, scrollTrigger: scrollTrigger) {
                DataSettings()
                    .settingsAnchor("advanced.data", highlighted: highlightedAnchor)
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
                Text(item.title).foregroundStyle(DeskPalette.ink).lineLimit(1)
            } icon: {
                Image(systemName: item.icon).foregroundStyle(selected ? DeskPalette.accentDeep : DeskPalette.inkSoft)
                    .frame(width: 20)
            }
            .font(.ui(.callout).weight(selected ? .semibold : .regular))
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SidebarRowBackground(hover: hover, rowID: item.id, base: selected ? DeskPalette.selection : .clear))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hover.set(item.id, inside: $0) }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Settings → Advanced → Plugins.
struct PluginSettings: View {
    @ObservedObject var model: DeskModel
    var body: some View {
        DeskSettingsCard(L10n.text("Плагины", "Plugins")) {
            Text(L10n.text("Необязательные обработчики запросов для Codex. Если они не нужны, оставь «Без плагина».", "Optional request processors for Codex. Leave No plugin selected if you don’t need them."))
                .font(.ui(.callout)).foregroundStyle(.secondary)
            DeskLabeledSelect(
                title: L10n.text("Для новых чатов", "For new chats"),
                selection: Binding(get: { model.defaultRoute }, set: { model.selectDefaultRoute($0) }),
                options: model.availableRoutes.map { route in
                    DeskSelectOption(value: route, title: model.routeTitle(route), disabled: model.routeCompatibilityIssue(route) != nil)
                }
            )
            Text(model.routeMessage(model.defaultRoute)).font(.ui(.callout)).foregroundStyle(.secondary)
            Button(model.connecting ? L10n.text("Подключение…", "Connecting…") : L10n.text("Применить выбор", "Apply selection")) {
                Task { if let host = model.optimizerHost { await model.connect(host) } }
            }
            .buttonStyle(DeskButtonStyle(compact: true))
            .disabled(model.anyBusy || model.connecting)
            Text(L10n.text("Переподключает Codex, чтобы запустить выбранные плагины. Дождись завершения текущих задач. Существующие чаты сохраняют свой выбор плагина.", "Reconnects Codex to start the selected plugins. Wait for current tasks to finish. Existing chats keep their plugin selection."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            if model.plugins.isEmpty {
                Text(L10n.text("Плагины пока не установлены. Codex может работать без них.", "No plugins installed yet. Codex can work without them."))
                    .font(.ui(.callout)).foregroundStyle(.secondary)
            }
            ForEach(model.plugins) { plugin in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(plugin.manifest.localizedTitle()) · \(plugin.manifest.version)").font(.ui(.headline))
                    if let description = plugin.manifest.descriptionTranslations {
                        Text(description.text()).font(.ui(.callout)).foregroundStyle(.secondary)
                    }
                    Text(model.routeMessage(plugin.route)).font(.ui(.caption)).foregroundStyle(.secondary)
                    ForEach(model.agentIDs, id: \.self) { id in
                        Text((model.profile(id)?.productName ?? model.agentName(id)) + ": " + OptimizerCompatibility.summary(agent: id.agent, requirements: plugin.manifest.requirements))
                            .font(.ui(.caption)).foregroundStyle(model.traits(id).contains(.optimizerPlugins) ? .primary : .secondary)
                    }
                    PluginMetricsList(metrics: model.pluginMetrics, pluginID: plugin.id)
                }
            }
            ForEach(model.pluginIssues, id: \.self) { Text($0).font(.ui(.caption)).foregroundStyle(DeskPalette.attention) }
            HStack(spacing: .ui(8)) {
                Button(L10n.text("Обновить список", "Refresh list")) { model.refreshPlugins() }
                    .buttonStyle(DeskButtonStyle(compact: true))
                    .disabled(model.anyBusy || model.connecting)
                Button(L10n.text("Открыть папку плагинов", "Open plugins folder")) {
                    do {
                        try FileManager.default.createDirectory(at: model.pluginDirectory, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(model.pluginDirectory)
                    } catch { model.error = error.localizedDescription }
                }
                .buttonStyle(DeskButtonStyle(compact: true))
            }
            Text(L10n.text("Установи плагин с помощью его установщика, затем нажми «Обновить список».", "Use the plugin's installer, then click Refresh list."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
        }
    }
}

/// Settings → Advanced → Data. The archive opens from the sidebar.
struct DataSettings: View {
    var body: some View {
        DeskSettingsCard(L10n.text("Данные", "Data")) {
            Text(L10n.text("Разговоры и настройки этого приложения хранятся отдельно от текущего Codex.", "This app’s conversations and settings are stored separately from your existing Codex setup."))
                .font(.ui(.callout)).foregroundStyle(.secondary)
            Button(L10n.text("Открыть папку данных", "Open data folder")) { NSWorkspace.shared.open(Locations.root) }
                .buttonStyle(DeskButtonStyle(compact: true))
        }
    }
}

/// A plugin's counters; it observes them alone, so their ticks do not redraw the rest of Settings or the window.
private struct PluginMetricsList: View {
    @ObservedObject var metrics: PluginMetricsState
    let pluginID: String
    var body: some View {
        ForEach(metrics.metrics[pluginID] ?? []) { metric in
            LabeledContent(metric.localizedTitle(), value: String(metric.value))
        }
    }
}
