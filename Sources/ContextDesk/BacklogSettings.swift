import AppKit
import SwiftUI
import ContextCore
import ContextTranscript

/// Settings → Advanced → Backlog: configures an optional central backlog hub (e.g. a personal wiki repository)
/// used by Switchboard's app-owned `list_backlog` / `add_backlog_item` / `close_backlog_item` tools alongside
/// automatic discovery of each project's local backlog (`BACKLOG.md`, `docs/backlog.md`, `TODO.md`).
struct BacklogSettingsView: View {
    @ObservedObject var model: DeskModel
    @State private var hubPath: String
    @State private var backlogFile: String
    @State private var inboxFolder: String
    @State private var feedback: String?
    @State private var isError = false

    init(model: DeskModel) {
        self.model = model
        let current = model.state.backlogHub
        _hubPath = State(initialValue: current?.hubPath ?? "")
        _backlogFile = State(initialValue: current?.backlogFile ?? BacklogHub.defaultBacklogFile)
        _inboxFolder = State(initialValue: current?.inboxFolder ?? "")
    }

    private var trimmedHubPath: String {
        hubPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasUnsavedChanges: Bool {
        let saved = model.state.backlogHub
        if trimmedHubPath.isEmpty { return saved != nil }
        let draftInbox = inboxFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedDraftInbox: String? = draftInbox.isEmpty ? nil : draftInbox
        return saved?.hubPath != SharedRoots.canonical(trimmedHubPath)
            || saved?.backlogFile != backlogFile.trimmingCharacters(in: .whitespacesAndNewlines)
            || saved?.inboxFolder != normalizedDraftInbox
    }

    var body: some View {
        DeskSettingsCard(L10n.text("Бэклог проектов", "Project backlog")) {
            Text(L10n.text(
                "Агенты в каждом чате получают встроенные инструменты `list_backlog`, `add_backlog_item` и `close_backlog_item`. Локальный бэклог внутри проекта (`BACKLOG.md`, `docs/backlog.md`, `TODO.md`) находится автоматически. Здесь можно указать общий репозиторий-хаб (например, личную вики) — доступ к нему идёт через инструмент приложения, без открытия папки всей песочнице.",
                "Agents in every chat receive built-in `list_backlog`, `add_backlog_item`, and `close_backlog_item` tools. Local project backlogs (`BACKLOG.md`, `docs/backlog.md`, `TODO.md`) are detected automatically. Configure an optional central hub repository here (for example a personal wiki) — Switchboard reads and writes it through the app-owned tool without opening the folder to the sandbox."
            ))
            .font(.ui(.callout)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: .ui(6)) {
                Text(L10n.text("Папка центрального хаба", "Central hub folder"))
                    .font(.ui(.callout).weight(.medium)).foregroundStyle(DeskPalette.ink)
                HStack(spacing: .ui(8)) {
                    Image(systemName: trimmedHubPath.isEmpty ? "folder" : "folder.fill")
                        .foregroundStyle(DeskPalette.muted).accessibilityHidden(true)
                    if trimmedHubPath.isEmpty {
                        Text(L10n.text("Не задана (используется только локальный бэклог проекта)",
                                       "Not set (only each project's local backlog is used)"))
                            .font(.ui(.callout)).foregroundStyle(DeskPalette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text((trimmedHubPath as NSString).abbreviatingWithTildeInPath)
                            .font(.ui(.callout)).foregroundStyle(DeskPalette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled).help(trimmedHubPath)
                    }
                    Spacer(minLength: .ui(8))
                    Button(L10n.text("Выбрать папку…", "Choose folder…")) { chooseHub() }
                        .buttonStyle(DeskButtonStyle(compact: true))
                    if !trimmedHubPath.isEmpty {
                        Button(L10n.text("Очистить", "Clear")) { clearHub() }
                            .buttonStyle(DeskButtonStyle(kind: .text, compact: true))
                    }
                }
                .padding(.horizontal, .ui(10)).padding(.vertical, .ui(8))
                .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
            }

            if !trimmedHubPath.isEmpty {
                VStack(alignment: .leading, spacing: .ui(10)) {
                    VStack(alignment: .leading, spacing: .ui(4)) {
                        Text(L10n.text("Файл бэклога (путь внутри хаба)", "Backlog file (relative path in hub)"))
                            .font(.ui(.callout).weight(.medium)).foregroundStyle(DeskPalette.ink)
                        TextField("wiki/backlog.md", text: $backlogFile)
                            .textFieldStyle(.roundedBorder)
                            .font(.ui(.callout))
                    }

                    VStack(alignment: .leading, spacing: .ui(4)) {
                        Text(L10n.text("Папка inbox (необязательно, путь внутри хаба)", "Inbox folder (optional, relative path in hub)"))
                            .font(.ui(.callout).weight(.medium)).foregroundStyle(DeskPalette.ink)
                        TextField("inbox", text: $inboxFolder)
                            .textFieldStyle(.roundedBorder)
                            .font(.ui(.callout))
                        Text(L10n.text(
                            "Если папка inbox задана и существует, чаты других проектов добавляют и закрывают задачи запиской `mode: send` в `<inbox>/<имя-хаба>/`, не правя основной файл напрямую. Оставь пустым для прямой правки.",
                            "When an inbox folder is set and exists, chats in other projects add or close items via a `mode: send` note in `<inbox>/<hub-name>/` instead of editing the hub file directly. Leave blank for direct edits."
                        ))
                        .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }

                    hubStatusSummary

                    HStack(spacing: .ui(8)) {
                        Button(L10n.text("Сохранить", "Save")) { saveHub() }
                            .buttonStyle(DeskButtonStyle(kind: .primary, compact: true))
                            .disabled(!hasUnsavedChanges)
                        if hasUnsavedChanges {
                            Text(L10n.text("Есть несохранённые изменения", "Unsaved changes"))
                                .font(.ui(.caption)).foregroundStyle(DeskPalette.attentionInk)
                        }
                    }
                }
            }

            if let feedback {
                Label(feedback, systemImage: isError ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.ui(.callout))
                    .foregroundStyle(isError ? DeskPalette.attentionInk : DeskPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func hubProbe() -> (hubExists: Bool, fileExists: Bool, inboxExists: Bool, cleanFile: String, cleanInbox: String, hubName: String) {
        let canonical = SharedRoots.canonical(trimmedHubPath)
        let manager = FileManager.default
        var isHubDir: ObjCBool = false
        let hubExists = manager.fileExists(atPath: canonical, isDirectory: &isHubDir) && isHubDir.boolValue
        let cleanFile = backlogFile.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileURL = URL(fileURLWithPath: canonical).appendingPathComponent(cleanFile)
        var isFileDir: ObjCBool = false
        let fileExists = hubExists && !cleanFile.isEmpty && manager.fileExists(atPath: fileURL.path, isDirectory: &isFileDir) && !isFileDir.boolValue
        let cleanInbox = inboxFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let inboxURL = URL(fileURLWithPath: canonical).appendingPathComponent(cleanInbox)
        var isInboxDir: ObjCBool = false
        let inboxExists = hubExists && !cleanInbox.isEmpty && manager.fileExists(atPath: inboxURL.path, isDirectory: &isInboxDir) && isInboxDir.boolValue
        let hubName = URL(fileURLWithPath: canonical).lastPathComponent
        return (hubExists, fileExists, inboxExists, cleanFile, cleanInbox, hubName)
    }

    @ViewBuilder private var hubStatusSummary: some View {
        let probe = hubProbe()
        VStack(alignment: .leading, spacing: .ui(4)) {
            if !probe.hubExists {
                Label(L10n.text("Папка хаба не найдена на диске.", "Hub folder not found on disk."), systemImage: "exclamationmark.triangle")
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.attentionInk)
            } else {
                Label(
                    probe.fileExists
                        ? L10n.text("Найден файл бэклога: `\(probe.cleanFile)`.", "Found backlog file: `\(probe.cleanFile)`.")
                        : L10n.text("Файл `\(probe.cleanFile)` пока не существует — будет создан при прямой записи.", "File `\(probe.cleanFile)` does not exist yet — it will be created on direct write."),
                    systemImage: probe.fileExists ? "checkmark.circle" : "info.circle"
                )
                .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)

                if !probe.cleanInbox.isEmpty {
                    Label(
                        probe.inboxExists
                            ? L10n.text("Режим inbox активен: записки пойдут в `\(probe.cleanInbox)/\(probe.hubName)/`.", "Inbox mode active: notes will be written to `\(probe.cleanInbox)/\(probe.hubName)/`.")
                            : L10n.text("Папка `\(probe.cleanInbox)` не найдена — при записи будет использоваться прямой режим.", "Folder `\(probe.cleanInbox)` not found — writes will fall back to direct mode."),
                        systemImage: probe.inboxExists ? "tray.and.arrow.down" : "exclamationmark.triangle"
                    )
                    .font(.ui(.caption)).foregroundStyle(probe.inboxExists ? DeskPalette.muted : DeskPalette.attentionInk)
                }
            }
        }
    }

    private func chooseHub() {
        guard let selected = FolderRootsEditor.chooseFolder() else { return }
        let detected = BacklogHub.detectDefaults(for: selected)
        hubPath = detected.hubPath
        backlogFile = detected.backlogFile
        inboxFolder = detected.inboxFolder ?? ""
        saveHub()
    }

    private func saveHub() {
        let draft = BacklogHubConfig(
            hubPath: trimmedHubPath,
            backlogFile: backlogFile,
            inboxFolder: inboxFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : inboxFolder
        )
        if let error = model.updateBacklogHub(draft) {
            feedback = error
            isError = true
        } else {
            if let saved = model.state.backlogHub {
                hubPath = saved.hubPath
                backlogFile = saved.backlogFile
                inboxFolder = saved.inboxFolder ?? ""
            }
            feedback = L10n.text("Настройки бэклога сохранены. Новые ходы подхватят их автоматически.",
                                 "Backlog settings saved. Upcoming turns will pick them up automatically.")
            isError = false
        }
    }

    private func clearHub() {
        hubPath = ""
        backlogFile = BacklogHub.defaultBacklogFile
        inboxFolder = ""
        model.updateBacklogHub(nil)
        feedback = L10n.text("Центральный хаб отключён. Агенты продолжат видеть локальный бэклог каждого проекта.",
                             "Central hub cleared. Agents will still see each project's local backlog.")
        isError = false
    }
}
