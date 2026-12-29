import SwiftUI
import AppCore
import AppTranscript

/// Settings → Advanced → Mail (IMAP/SMTP).
/// Configures the app-owned `switchboard_mail` MCP connector shared across Antigravity (Gemini), Codex, and Claude.
/// The App Password is stored only in macOS Keychain (`Switchboard.Mail.v1`) and never exposed to agent sandboxes.
struct MailSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    @State private var config: MailAccountConfig = MailAccountConfig()
    @State private var passwordInput = ""
    @State private var hasStoredPassword = false
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var isTesting = false
    @State private var passwordCheckTask: Task<Void, Never>?

    var body: some View {
        AppSettingsCard(L10n.text("Почтовый коннектор (IMAP/SMTP)", "Mail connector (IMAP/SMTP)")) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text(
                    "Подключает почту ко всем чатам с включённой опцией «Почта и коннекторы» (Antigravity, Codex и Claude). Пароль приложения хранится в Связке ключей macOS и недоступен агентам; отправка писем и сохранение черновиков всегда требуют подтверждения.",
                    "Connects mail to every chat with the \"Mail and connectors\" add-on enabled (Antigravity, Codex, and Claude). The App Password stays in macOS Keychain outside agent sandboxes; sending mail and saving drafts always ask for confirmation."
                ))
                .font(.ui(.caption))
                .foregroundStyle(AppPalette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)

                Toggle(L10n.text("Включить почтовый коннектор", "Enable mail connector"), isOn: $config.enabled).pointingHandCursor()

                Picker(L10n.text("Провайдер", "Provider"), selection: Binding(
                    get: { config.preset },
                    set: { next in config.applyPreset(next) }
                )) {
                    ForEach(MailAccountConfig.Preset.allCases, id: \.self) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .pickerStyle(.segmented).pointingHandCursor()

                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("Адрес почты", "Email address"))
                        .font(.ui(.caption).weight(.medium))
                    TextField("name@gmail.com", text: $config.email)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.text("Пароль приложения", "App password"))
                            .font(.ui(.caption).weight(.medium))
                        Spacer()
                        if hasStoredPassword {
                            Text(L10n.text("Сохранён в Связке ключей", "Saved in Keychain"))
                                .font(.ui(.caption2))
                                .foregroundStyle(.secondary)
                        }
                    }
                    SecureField(
                        hasStoredPassword
                            ? L10n.text("Оставь пустым, чтобы сохранить текущий пароль", "Leave empty to keep the saved password")
                            : L10n.text("16-символьный пароль приложения", "16-character App Password"),
                        text: $passwordInput
                    )
                    .textFieldStyle(.roundedBorder)
                    if config.preset == .gmail {
                        Text(L10n.text(
                            "Для Gmail создай пароль приложения в Google Account → Безопасность → Пароли приложений (myaccount.google.com/apppasswords).",
                            "For Gmail, create an App Password in Google Account → Security → App passwords (myaccount.google.com/apppasswords)."
                        ))
                        .font(.ui(.caption2))
                        .foregroundStyle(AppPalette.inkSoft)
                    }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("IMAP")
                            .font(.ui(.caption).weight(.medium))
                        HStack(spacing: 6) {
                            TextField("imap.gmail.com", text: $config.imapHost)
                                .textFieldStyle(.roundedBorder)
                            TextField("993", value: $config.imapPort, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 68)
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SMTP")
                            .font(.ui(.caption).weight(.medium))
                        HStack(spacing: 6) {
                            TextField("smtp.gmail.com", text: $config.smtpHost)
                                .textFieldStyle(.roundedBorder)
                            TextField("465", value: $config.smtpPort, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 68)
                        }
                    }
                }

                HStack(spacing: 10) {
                    Button(L10n.text("Сохранить", "Save")) {
                        Task { await save() }
                    }
                    .buttonStyle(PointerButtonStyle(base: .borderedProminent))

                    Button(isTesting ? L10n.text("Проверка…", "Testing…") : L10n.text("Проверить подключение", "Test connection")) {
                        Task { await testConnection() }
                    }
                    .disabled(isTesting || !config.isComplete || (!hasStoredPassword && passwordInput.isEmpty))

                    if hasStoredPassword {
                        Button(L10n.text("Удалить пароль", "Remove password"), role: .destructive) {
                            Task { await removePassword() }
                        }
                    }
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(.ui(.caption))
                        .foregroundStyle(statusIsError ? Color.red : Color.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { loadFromModel() }
        .onDisappear { passwordCheckTask?.cancel() }
        .onChange(of: config.email) { _, newValue in
            refreshStoredPassword(for: newValue)
        }
    }

    private func loadFromModel() {
        config = model.state.mailAccount ?? MailAccountConfig()
        refreshStoredPassword(for: config.normalizedEmail)
    }

    private func refreshStoredPassword(for email: String) {
        passwordCheckTask?.cancel()
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            hasStoredPassword = false
            return
        }
        passwordCheckTask = Task {
            let stored = await MailKeychain.isStoredAsync(account: normalized)
            guard !Task.isCancelled, config.normalizedEmail == normalized else { return }
            hasStoredPassword = stored
        }
    }

    private func save() async {
        let trimmedPassword = passwordInput.trimmingCharacters(in: .whitespacesAndNewlines)
        await model.saveMailAccount(config, password: trimmedPassword.isEmpty ? nil : trimmedPassword)
        passwordInput = ""
        hasStoredPassword = await MailKeychain.isStoredAsync(account: config.normalizedEmail)
        statusIsError = false
        statusMessage = L10n.text("Настройки почты сохранены.", "Mail settings saved.")
    }

    private func removePassword() async {
        await model.removeMailPassword(for: config.normalizedEmail)
        hasStoredPassword = false
        passwordInput = ""
        statusIsError = false
        statusMessage = L10n.text("Пароль удалён из Связки ключей.", "Password removed from Keychain.")
    }

    private func testConnection() async {
        isTesting = true
        defer { isTesting = false }
        await save()
        do {
            try await MailBroker.shared.testConnection(resources: Bundle.main.resourceURL)
            statusIsError = false
            statusMessage = L10n.text("Подключение к IMAP и SMTP прошло успешно.", "IMAP and SMTP connection succeeded.")
        } catch {
            statusIsError = true
            statusMessage = error.localizedDescription
        }
    }
}
