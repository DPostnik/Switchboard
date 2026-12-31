import AppCore
import AppKit
import AppTranscript
import SwiftUI

/// Settings → Advanced → System & data: nightly backups, their cloud storage, and the recovery key, which never leaves this Mac.
struct BackupSettingsView: View {
    private enum Activity { case saving, backup, test, connect, export }
    private struct RecoveryKey: Identifiable { let id: String, base64: String }

    @ObservedObject var model: WorkspaceModel
    @State private var draft = SQLiteBackupConfig.default
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var showsClient = false
    @State private var activity: Activity?
    @State private var task: Task<Void, Never>?
    @State private var message: (text: String, isError: Bool)?
    @State private var recoveryKey: RecoveryKey?
    @State private var copied: String?

    private static let installCommand = "brew install rclone"
    private static let credentialsCommand = "/Applications/Switchboard.app/Contents/MacOS/Switchboard --backup-set-credentials"
    private static let clientHelp = URL(string: "https://rclone.org/drive/#making-your-own-client-id")!

    private var status: SQLiteBackupStatus? { model.sqliteBackupStatus }
    private var busy: Bool { activity != nil }
    private var dirty: Bool { draft != model.currentBackupConfig }

    var body: some View {
        AppSettingsCard(L10n.text("Резервные копии", "Backups")) {
            summary
            Divider()
            schedule
            Divider()
            if draft.remoteProvider == .googleDrive { googleDrive } else { s3 }
            HStack(spacing: .ui(8)) {
                Button(L10n.text("Сохранить", "Save")) { perform(.saving, done: L10n.text("Настройки сохранены.", "Settings saved.")) {} }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(busy || !dirty)
                if dirty { Text(L10n.text("Есть несохранённые изменения", "Unsaved changes")).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft) }
            }
            if let message { note(message.text, tone: message.isError ? AppPalette.problemInk : AppPalette.positive) }
            Divider()
            recovery
            Divider()
            storage
        }
        .onAppear { draft = model.currentBackupConfig }
        .onDisappear { if activity == .connect { task?.cancel() } }
        .onChange(of: model.currentBackupConfig) { old, new in
            // A change from the web client must not discard an edit here.
            if draft == old { draft = new } else { draft.keyExportConfirmedKeyID = new.keyExportConfirmedKeyID }
        }
        .task { await model.refreshBackupStatusNow() }
        .sheet(item: $recoveryKey) { key in recoverySheet(key).appSheetSurface() }
    }

    // MARK: status

    private var summary: some View {
        VStack(alignment: .leading, spacing: .ui(8)) {
            row(L10n.text("Последняя копия", "Last backup"),
                status?.running == true ? L10n.text("Выполняется…", "In progress…") : status?.lastBackupAt.map(Self.date) ?? L10n.text("Ещё нет", "None yet"),
                tone: status?.lastBackupAt == nil ? AppPalette.muted : AppPalette.positive)
            row(L10n.text("Облако", "Cloud"), remoteText, tone: remoteTone)
            if let error = status?.lastError { note(error, tone: AppPalette.problemInk) }
            HStack(spacing: .ui(8)) {
                Button(L10n.text("Создать копию сейчас", "Back up now")) { perform(.backup) { await model.runBackupNow() } }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
                    .disabled(busy || status?.running == true || !(draft.localEnabled || draft.remoteEnabled))
                Button(L10n.text("Проверить подключение", "Test connection")) {
                    perform(.test, done: L10n.text("Подключение работает: тестовый файл записан, прочитан и удалён.", "The connection works: a test file was written, read and removed.")) {
                        try await model.testBackupConnection()
                    }
                }
                .buttonStyle(AppButtonStyle(compact: true)).disabled(busy)
                if activity == .backup || activity == .test { ProgressView().controlSize(.small) }
            }
        }
    }
    private var remoteText: String {
        guard let status else { return L10n.text("Проверка…", "Checking…") }
        return switch status.remoteStatus {
        case .disabled: L10n.text("Выключено", "Off")
        case .notConfigured: L10n.text("Не подключено", "Not connected")
        case .uploading: L10n.text("Загрузка…", "Uploading…")
        case .ok: status.lastRemoteUploadAt.map { L10n.text("Загружено ", "Uploaded ") + Self.date($0) } ?? L10n.text("Готово к загрузке", "Ready to upload")
        case .error: L10n.text("Ошибка", "Error")
        }
    }
    private var remoteTone: Color {
        switch status?.remoteStatus {
        case .ok: AppPalette.positive
        case .error: AppPalette.problem
        case .notConfigured, .uploading: AppPalette.attention
        case .disabled, nil: AppPalette.muted
        }
    }

    // MARK: settings

    private var schedule: some View {
        VStack(alignment: .leading, spacing: .ui(10)) {
            Toggle(L10n.text("Ночные копии на этом Mac (5 ежедневных и 2 еженедельные)", "Nightly backups on this Mac (5 daily and 2 weekly)"), isOn: $draft.localEnabled).pointingHandCursor()
            Toggle(L10n.text("Зашифрованная загрузка в облако", "Encrypted cloud upload"), isOn: $draft.remoteEnabled).pointingHandCursor()
            AppLabeledSelect(title: L10n.text("Облачное хранилище", "Cloud storage"), selection: $draft.remoteProvider,
                             options: [.init(value: .googleDrive, title: "Google Drive (rclone)"), .init(value: .s3, title: "S3 / R2")])
            AppLabeledSelect(title: L10n.text("Час ночной копии", "Nightly hour"), selection: $draft.nightlyHour,
                             options: (0..<24).map { .init(value: $0, title: String(format: "%02d:00", $0)) })
        }
        .disabled(busy)
    }

    @ViewBuilder private var googleDrive: some View {
        let installed = status?.rcloneInstalled == true, connected = status?.googleDriveConfigured == true
        VStack(alignment: .leading, spacing: .ui(10)) {
            row("rclone", installed ? L10n.text("Установлен", "Installed") : L10n.text("Не найден", "Not found"), tone: installed ? AppPalette.positive : AppPalette.attention)
            if !installed {
                command(Self.installCommand)
                Button(L10n.text("Проверить снова", "Check again")) { Task { await model.refreshBackupStatusNow() } }
                    .buttonStyle(AppButtonStyle(compact: true))
            }
            row("Google Drive", connected ? L10n.text("Подключён", "Connected") : L10n.text("Не подключён", "Not connected"), tone: connected ? AppPalette.positive : AppPalette.attention)
            HStack(spacing: .ui(8)) {
                Button(connected ? L10n.text("Подключить Google Drive заново", "Reconnect Google Drive") : L10n.text("Подключить Google Drive", "Connect Google Drive")) { connect() }
                    .buttonStyle(AppButtonStyle(kind: connected ? .secondary : .primary, compact: true)).disabled(busy || !installed)
                if activity == .connect {
                    ProgressView().controlSize(.small)
                    Button(L10n.text("Отменить", "Cancel")) { task?.cancel() }.buttonStyle(AppButtonStyle(compact: true))
                }
            }
            if activity == .connect { note(L10n.text("Заверши вход в браузере.", "Finish the sign-in in the browser.")) }
            note(L10n.text("Google отключает общий Client ID rclone в течение 2026 года. Если вход не работает, создай свой Client ID.",
                           "Google is retiring the shared client ID of rclone during 2026. If the sign-in does not work, create your own client ID."))
            DisclosureGroup(L10n.text("Свой OAuth-клиент (необязательно)", "Custom OAuth client (optional)"), isExpanded: $showsClient) {
                VStack(alignment: .leading, spacing: .ui(8)) {
                    field("Client ID", text: $clientID)
                    VStack(alignment: .leading, spacing: .ui(4)) {
                        Text("Client Secret").font(.ui(.caption).weight(.medium))
                        SecureField("", text: $clientSecret).textFieldStyle(.roundedBorder).accessibilityLabel("Client Secret")
                    }
                    note(L10n.text("Пустые поля оставляют сохранённый клиент.", "Empty fields keep the saved client."))
                    Link(L10n.text("Как создать Client ID", "How to create a client ID"), destination: Self.clientHelp).font(.ui(.caption))
                }
                .padding(.top, .ui(6)).disabled(busy)
            }
            .font(.ui(.callout))
            Group {
                field(L10n.text("Папка Google Drive", "Google Drive folder"), text: $draft.googleDriveRootPath, prompt: SQLiteBackupConfig.defaultGoogleDriveRootPath)
                VStack(alignment: .leading, spacing: .ui(4)) {
                    Text(L10n.text("Срок хранения (дней)", "Retention (days)")).font(.ui(.caption).weight(.medium))
                    TextField(String(SQLiteBackupConfig.defaultRemoteRetentionDays), value: $draft.remoteRetentionDays, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).frame(width: .ui(90)).accessibilityLabel(L10n.text("Срок хранения (дней)", "Retention (days)"))
                }
            }
            .disabled(busy)
        }
    }

    private var s3: some View {
        VStack(alignment: .leading, spacing: .ui(10)) {
            Group {
                field(L10n.text("Адрес (endpoint)", "Endpoint"), text: $draft.endpoint, prompt: "https://<account>.r2.cloudflarestorage.com")
                field("Bucket", text: $draft.bucket, prompt: "my-backups")
                field(L10n.text("Регион", "Region"), text: $draft.region, prompt: SQLiteBackupConfig.defaultRegion)
                field(L10n.text("Префикс", "Prefix"), text: $draft.prefix, prompt: SQLiteBackupConfig.defaultPrefix)
            }
            .disabled(busy)
            let stored = status?.credentialsConfigured == true
            row(L10n.text("Ключи доступа", "Access keys"), stored ? L10n.text("В Связке ключей", "In the Keychain") : L10n.text("Не заданы", "Not set"),
                tone: stored ? AppPalette.positive : AppPalette.attention)
            note(L10n.text("Введи ключи доступа в Терминале. Они хранятся только в Связке ключей.", "Enter the access keys in Terminal. They stay only in the Keychain."))
            command(Self.credentialsCommand)
        }
    }

    // MARK: recovery key

    private var recovery: some View {
        let exists = status?.encryptionKeyConfigured == true, confirmed = status?.keyExportConfirmed == true
        return VStack(alignment: .leading, spacing: .ui(8)) {
            Text(L10n.text("Ключ восстановления", "Recovery key")).font(.ui(.callout).weight(.semibold)).foregroundStyle(AppPalette.ink)
            note(L10n.text("Облачные копии зашифрованы. Без этого ключа их нельзя открыть на другом Mac. Ключ не передаётся в веб-версию.",
                           "Cloud backups are encrypted. Without this key they cannot be opened on another Mac. The key is never sent to the web version."))
            row(L10n.text("Ключ", "Key"), exists ? L10n.text("В Связке ключей", "In the Keychain") : L10n.text("Ещё не создан", "Not created yet"), tone: exists ? AppPalette.positive : AppPalette.muted)
            row(L10n.text("Экспорт", "Export"), confirmed ? L10n.text("Сохранён тобой", "Saved by you") : L10n.text("Не подтверждён", "Not confirmed"), tone: confirmed ? AppPalette.positive : AppPalette.attention)
            HStack(spacing: .ui(8)) {
                Button(L10n.text("Экспортировать ключ восстановления…", "Export recovery key…")) {
                    perform(.export) {
                        let key = try await model.exportBackupRecoveryKey()
                        recoveryKey = RecoveryKey(id: key.keyID, base64: key.base64)
                    }
                }
                .buttonStyle(AppButtonStyle(compact: true)).disabled(busy)
                if activity == .export { ProgressView().controlSize(.small) }
            }
        }
    }
    private func recoverySheet(_ key: RecoveryKey) -> some View {
        VStack(alignment: .leading, spacing: .ui(14)) {
            Text(L10n.text("Экспорт ключа восстановления", "Export recovery key")).font(.ui(.title3).weight(.semibold))
            Text(L10n.text("Любой, у кого есть этот ключ и файлы копий, может прочитать твои данные. Храни его в менеджере паролей, отдельно от Google Drive и папок проектов.",
                           "Anyone with this key and the backup files can read your data. Keep it in a password manager, away from Google Drive and project folders."))
                .foregroundStyle(AppPalette.inkSoft).fixedSize(horizontal: false, vertical: true)
            Text(L10n.text("ID ключа: ", "Key ID: ") + key.id).font(.ui(.caption).monospaced()).textSelection(.enabled)
            HStack(spacing: .ui(8)) {
                Button(L10n.text("Отменить", "Cancel")) { recoveryKey = nil }.buttonStyle(AppButtonStyle(compact: true)).keyboardShortcut(.cancelAction)
                Spacer(minLength: .ui(8))
                Button(L10n.text("Скопировать", "Copy")) { copy(key) }.buttonStyle(AppButtonStyle(compact: true))
                Button(L10n.text("Сохранить в файл…", "Save to file…")) { save(key) }.buttonStyle(AppButtonStyle(kind: .primary, compact: true))
            }
        }
        .padding(.ui(20)).frame(width: .ui(440))
    }
    private func copy(_ key: RecoveryKey) {
        let item = NSPasteboardItem()
        guard item.setString(key.base64, forType: .string) else { return }
        // Clipboard managers do not keep an item with this mark.
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.writeObjects([item]) else { return }
        confirm(key, L10n.text("Ключ скопирован. Вставь его в менеджер паролей сейчас.", "The key is copied. Paste it into your password manager now."))
    }
    private func save(_ key: RecoveryKey) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "switchboard-recovery-key-\(key.id).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Self.writePrivate(key.base64 + "\n", to: url)
            confirm(key, L10n.text("Ключ сохранён в файл.", "The key is saved to the file."))
        } catch {
            recoveryKey = nil
            message = (error.localizedDescription, true)
        }
    }
    private func confirm(_ key: RecoveryKey, _ done: String) {
        recoveryKey = nil
        perform(.export, done: done, saving: false) { try await model.confirmBackupKeyExported(keyID: key.id) }
    }
    /// The file is private from the first byte, and an old one stays until the new one is complete.
    static func writePrivate(_ text: String, to url: URL) throws {
        let manager = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let file = try FileHandle(forWritingTo: temporary)
            defer { try? file.close() }
            try file.write(contentsOf: Data(text.utf8))
            try file.synchronize()
            guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }

    // MARK: old sessions

    private var storage: some View {
        let offload = model.coldOffloadStatus, allowed = model.canOffloadColdSessions(with: draft)
        let days = L10n.text("Дней без активности", "Days without activity")
        return VStack(alignment: .leading, spacing: .ui(10)) {
            Text(L10n.text("Выгрузка старых сессий", "Storage offload")).font(.ui(.callout).weight(.semibold)).foregroundStyle(AppPalette.ink)
            note(L10n.text("Файлы сессий старых чатов Claude переходят в Google Drive в зашифрованном виде. История чата остаётся на Mac, а сессия возвращается при отправке сообщения.",
                           "The session files of old Claude chats move to Google Drive, encrypted. The chat history stays on the Mac, and the session comes back when you send a message."))
            if !allowed {
                note(L10n.text("Нужны подключённый Google Drive и экспортированный ключ восстановления.", "This needs a connected Google Drive and an exported recovery key."), tone: AppPalette.attentionInk)
            }
            Toggle(L10n.text("Выгружать старые сессии каждую ночь", "Offload old sessions every night"), isOn: $draft.coldOffloadEnabled)
                .pointingHandCursor().disabled(busy || !(allowed || draft.coldOffloadEnabled))
            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(days).font(.ui(.caption).weight(.medium))
                TextField(String(SQLiteBackupConfig.defaultColdOffloadInactivityDays), value: $draft.coldOffloadInactivityDays, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder).frame(width: .ui(90)).accessibilityLabel(days)
            }
            .disabled(busy)
            row(L10n.text("Сессий в Google Drive", "Sessions in Google Drive"), String(offload.coldCount), tone: offload.coldCount > 0 ? AppPalette.positive : AppPalette.muted)
            row(L10n.text("Освобождено на Mac", "Freed on the Mac"), offload.freedBytes.formatted(.byteCount(style: .file).locale(Self.locale)),
                tone: offload.freedBytes > 0 ? AppPalette.positive : AppPalette.muted)
            HStack(spacing: .ui(8)) {
                if offload.running {
                    ProgressView().controlSize(.small)
                    Text("\(offload.completed) / \(offload.total)").font(.ui(.callout).monospacedDigit()).foregroundStyle(AppPalette.inkSoft)
                    Button(L10n.text("Отменить", "Cancel")) { Task { await model.cancelColdOffloadBatch() } }
                } else {
                    // Not part of the action: a run takes minutes and must not block the other settings.
                    Button(L10n.text("Выгрузить старые сейчас", "Offload old now") + " (\(offload.candidateCount))") {
                        perform(.saving) { Task { await model.runColdOffloadBatch(manual: true) } }
                    }
                    .disabled(busy || !allowed || offload.candidateCount == 0)
                }
                if offload.skippedCount > 0 {
                    Button(L10n.text("Сбросить пропущенные", "Reset skipped") + " (\(offload.skippedCount))") { perform(.saving) { try await model.resetSkippedColdSessions() } }
                        .disabled(busy || offload.running)
                }
            }
            .buttonStyle(AppButtonStyle(compact: true))
            if let code = offload.lastErrorCode { note(code.text, tone: AppPalette.problemInk) }
        }
    }

    // MARK: actions

    private func connect() {
        perform(.connect, done: L10n.text("Google Drive подключён и проверен.", "Google Drive is connected and checked.")) {
            try await model.connectGoogleDrive(clientID: clientID, clientSecret: clientSecret)
            clientID = ""; clientSecret = ""
        }
    }
    /// Saves the edits first: every action uses the stored settings.
    private func perform(_ kind: Activity, done: String? = nil, saving: Bool = true, _ work: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        activity = kind; message = nil
        task = Task {
            defer { activity = nil; task = nil }
            do {
                if saving, dirty {
                    try await model.updateBackupConfig { config in
                        let keyID = config.keyExportConfirmedKeyID
                        config = draft; config.keyExportConfirmedKeyID = keyID
                    }
                    draft = model.currentBackupConfig
                }
                try await work()
                message = done.map { ($0, false) }
            } catch is CancellationError {
                message = (L10n.text("Отменено.", "Cancelled."), false)
            } catch { message = (error.localizedDescription, true) }
        }
    }

    // MARK: parts

    private static var locale: Locale { Locale(identifier: L10n.language == .russian ? "ru_RU" : "en_US") }
    private static func date(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
    }
    private func row(_ title: String, _ value: String, tone: Color) -> some View {
        HStack(spacing: .ui(8)) {
            Text(title).foregroundStyle(AppPalette.ink)
            Spacer(minLength: .ui(8))
            Circle().fill(tone).frame(width: .ui(8), height: .ui(8)).accessibilityHidden(true)
            Text(value).foregroundStyle(AppPalette.inkSoft)
        }
        .font(.ui(.callout)).accessibilityElement(children: .combine)
    }
    private func note(_ text: String, tone: Color = AppPalette.inkSoft) -> some View {
        Text(text).font(.ui(.caption)).foregroundStyle(tone).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
    private func field(_ title: String, text: Binding<String>, prompt: String = "") -> some View {
        VStack(alignment: .leading, spacing: .ui(4)) {
            Text(title).font(.ui(.caption).weight(.medium))
            TextField(prompt, text: text).textFieldStyle(.roundedBorder).autocorrectionDisabled().accessibilityLabel(title)
        }
    }
    private func command(_ text: String) -> some View {
        HStack(spacing: .ui(8)) {
            Text(text).font(.ui(.caption).monospaced()).foregroundStyle(AppPalette.ink).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Button(copied == text ? L10n.text("Скопировано", "Copied") : L10n.text("Скопировать", "Copy")) {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                copied = text
            }
            .buttonStyle(AppButtonStyle(compact: true))
        }
    }
}
