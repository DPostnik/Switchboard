import AppCore
import AppKit
import AppTranscript
import DirectRemote
import SwiftUI
import SwitchboardShared

/// Settings → Advanced → Phone & web: the Direct Tailscale server for a MacBook.
struct DirectRemoteSettingsView: View {
    @ObservedObject var host: DirectRemoteHost
    /// nil: no unsaved choice; 443 stands for "automatic".
    @State private var draftPort: Int?
    @State private var copied: String?
    @State private var confirmingRevokeAll = false

    private static let recoveryCommand = "zsh scripts/direct-pair-code.sh"
    private static let webBuildCommands = "npm --prefix Web run build\nzsh scripts/build-app.sh"

    var body: some View {
        AppSettingsCard(L10n.text("Прямой Tailscale (MacBook)", "Direct Tailscale (MacBook)")) {
            Text(L10n.text("MacBook открывает Switchboard на этом Mac напрямую через Tailscale, без облака. Пока доступ включён и Mac подключён к сети питания, он не засыпает.",
                           "A MacBook opens Switchboard on this Mac directly over Tailscale, without the cloud. While access is on and the Mac has external power, it stays awake."))
                .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            statusRow
            if let endpoint = host.state.endpoint { address(endpoint) }
            stateBanner
            webDistBanner
            if let error = host.actionError {
                DirectRemoteBanner(text: error, isProblem: true) {
                    if host.needsRevokeAll { revokeAllButton }
                }
            }
            Toggle(L10n.text("Включать при запуске приложения", "Turn on when the app launches"),
                   isOn: Binding(get: { host.autoEnable }, set: { host.autoEnable = $0 }))
                .toggleStyle(.switch).pointingHandCursor()
            portPicker
            if host.isEnabled { Divider(); pairing }
            if !host.sessions.isEmpty { Divider(); devices }
            sshDetails
        }
        .task { await host.refreshDetails() }
        .task(id: host.isEnabled) {
            // A browser that has just paired appears here without a click.
            while !Task.isCancelled {
                await host.refreshSessions()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    // MARK: status

    private var statusRow: some View {
        HStack(spacing: .ui(8)) {
            Circle().fill(statusColor).frame(width: .ui(8), height: .ui(8)).accessibilityHidden(true)
            Text(Self.statusText(host.state)).font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink)
            Spacer(minLength: .ui(8))
            if host.isEnabled {
                Button(L10n.text("Выключить", "Turn off")) { Task { await host.turnOff() } }
                    .buttonStyle(AppButtonStyle(compact: true))
            } else {
                Button(L10n.text("Включить", "Turn on")) { Task { await host.enable() } }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
                    .disabled(host.state == .stopping)
            }
        }
    }
    private var statusColor: Color {
        switch host.state {
        case .running: AppPalette.positive
        case .bindFailed, .funnelBlocked: AppPalette.problem
        case .tailscaleConflict, .tailscaleUnavailable, .degraded, .bindRetry: AppPalette.attention
        case .stopped, .starting, .verifying, .sleeping, .stopping: AppPalette.muted
        }
    }
    static func statusText(_ state: DirectRemoteHostState, language: AppLanguage = L10n.language) -> String {
        switch state {
        case .stopped: L10n.text("Выключен", "Off", language: language)
        case .starting: L10n.text("Запускается…", "Starting…", language: language)
        case .bindRetry(let attempt, let maximum): L10n.text("Повтор запуска: \(attempt) из \(maximum)", "Starting again: \(attempt) of \(maximum)", language: language)
        case .bindFailed: L10n.text("Не запустился", "Did not start", language: language)
        case .tailscaleConflict(let port, _): L10n.text("Порт \(port) занят", "Port \(port) is in use", language: language)
        case .funnelBlocked: L10n.text("Остановлен: включён Funnel", "Stopped: Funnel is on", language: language)
        case .tailscaleUnavailable: L10n.text("Tailscale недоступен", "Tailscale is not available", language: language)
        case .verifying: L10n.text("Проверка адреса…", "Checking the address…", language: language)
        case .running: L10n.text("Работает", "Running", language: language)
        case .degraded: L10n.text("Адрес не отвечает, повторяем проверку", "The address does not answer, checking again", language: language)
        case .sleeping: L10n.text("Mac спит", "The Mac is asleep", language: language)
        case .stopping: L10n.text("Выключается…", "Turning off…", language: language)
        }
    }

    private func address(_ endpoint: DirectServeEndpoint) -> some View {
        HStack(spacing: .ui(8)) {
            Button { open(endpoint.origin) } label: {
                Text(endpoint.origin).lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(AppButtonStyle(kind: .text, compact: true))
            .help(L10n.text("Открыть в браузере", "Open in the browser"))
            copyButton(endpoint.origin)
        }
    }

    @ViewBuilder private var stateBanner: some View {
        switch host.state {
        case .tailscaleConflict(let port, let alternatives):
            DirectRemoteBanner(text: L10n.text("Порт HTTPS \(port) занят другим сервисом Tailscale. Switchboard никогда не заменяет чужой сервис. Выбери другой порт.",
                                               "Another Tailscale service uses HTTPS port \(port). Switchboard never replaces another service. Choose a different port.")) {
                ForEach(alternatives, id: \.self) { alternative in
                    Button(L10n.text("Порт \(String(alternative))", "Port \(String(alternative))")) { select(alternative) }
                        .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
                }
                retryButton
            }
        case .funnelBlocked(let port):
            DirectRemoteBanner(text: L10n.text("Для порта \(port) включён Tailscale Funnel (funnel_enabled). Он открыл бы Switchboard из интернета, поэтому доступ остановлен. Выключи Funnel для этого порта и нажми «Повторить».",
                                               "Tailscale Funnel is on for port \(port) (funnel_enabled). It would open Switchboard to the internet, so access is stopped. Turn Funnel off for this port and click Retry."),
                               isProblem: true) { retryButton }
        case .tailscaleUnavailable(let reason, let url):
            DirectRemoteBanner(text: Self.unavailableText(reason)) {
                if let url {
                    Button(L10n.text("Открыть страницу Tailscale", "Open the Tailscale page")) { open(url.absoluteString) }
                        .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
                }
                retryButton
            }
        case .bindRetry(let attempt, let maximum):
            DirectRemoteBanner(text: L10n.text("Локальный сервер не запустился. Автоматический повтор \(attempt) из \(maximum), всего до минуты.",
                                               "The local server did not start. Automatic attempt \(attempt) of \(maximum), up to a minute in total.")) { retryButton }
        case .bindFailed:
            DirectRemoteBanner(text: L10n.text("Локальный сервер не запустился после всех повторов.", "The local server did not start after all attempts."),
                               isProblem: true) { retryButton }
        case .degraded:
            DirectRemoteBanner(text: L10n.text("Адрес пока не отвечает. Первый сертификат HTTPS выпускается до 30 секунд; проверка повторяется сама.",
                                               "The address does not answer yet. The first HTTPS certificate takes up to 30 seconds; the check repeats by itself.")) { retryButton }
        case .stopped, .starting, .verifying, .running, .sleeping, .stopping: EmptyView()
        }
    }
    static func unavailableText(_ reason: TailscaleUnavailableReason, language: AppLanguage = L10n.language) -> String {
        switch reason {
        case .cliMissing: L10n.text("Tailscale не установлен. Установи приложение Tailscale и войди в него.",
                                    "Tailscale is not installed. Install the Tailscale app and sign in.", language: language)
        case .notRunning: L10n.text("Tailscale выключен, не отвечает или в нём не выполнен вход. Открой Tailscale и подключись.",
                                    "Tailscale is off, does not answer or is not signed in. Open Tailscale and connect.", language: language)
        case .httpsDisabled: L10n.text("В сети Tailscale выключены Serve или сертификаты HTTPS. Включи их на странице Tailscale.",
                                       "Serve or HTTPS certificates are off for your Tailscale network. Turn them on at the Tailscale page.", language: language)
        case .backendPortNotOwned: L10n.text("Локальный порт сервера принадлежит другому процессу, поэтому адрес не опубликован. Нажми «Повторить», чтобы взять новый порт.",
                                             "Another process owns the server's local port, so the address was not published. Click Retry to take a new port.", language: language)
        }
    }

    @ViewBuilder private var webDistBanner: some View {
        switch host.webDistStatus {
        case .ok: EmptyView()
        case .missing, .stale:
            DirectRemoteBanner(text: host.webDistStatus == .missing
                ? L10n.text("В этой сборке нет веб-приложения (web_dist_missing): MacBook увидит только служебную страницу. Собери Web и приложение заново в папке проекта:",
                            "This build has no web app (web_dist_missing): the MacBook sees only a status page. Build Web and the app again in the project folder:")
                : L10n.text("Веб-приложение в этой сборке старше исходного кода (web_dist_stale). Собери Web и приложение заново в папке проекта:",
                            "The web app in this build is older than its source code (web_dist_stale). Build Web and the app again in the project folder:"),
                command: Self.webBuildCommands) { copyButton(Self.webBuildCommands) }
        }
    }

    private var retryButton: some View {
        Button(L10n.text("Повторить", "Retry")) { Task { await host.retry() } }
            .buttonStyle(AppButtonStyle(compact: true))
    }

    // MARK: port

    private var portPicker: some View {
        let current = host.httpsPort ?? 443
        return VStack(alignment: .leading, spacing: .ui(8)) {
            AppLabeledSelect(title: L10n.text("Порт HTTPS", "HTTPS port"),
                             selection: Binding(get: { draftPort ?? current }, set: { port in
                                 if host.isEnabled { draftPort = port == current ? nil : port } else { select(port) }
                             }),
                             options: [AppSelectOption(value: 443, title: L10n.text("Авто (443)", "Auto (443)")),
                                       AppSelectOption(value: 8443, title: "8443"), AppSelectOption(value: 8444, title: "8444")])
            if let draftPort {
                HStack(spacing: .ui(8)) {
                    Button(L10n.text("Применить", "Apply")) { select(draftPort) }
                        .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
                    Text(L10n.text("Адрес изменится, браузеры нужно будет подключить заново.", "The address changes, and browsers must pair again."))
                        .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
    private func select(_ port: Int) {
        draftPort = nil
        Task { await host.selectPort(port) }
    }

    // MARK: pairing

    static func formatted(_ code: String) -> String { code.count == 8 ? code.prefix(4) + "-" + code.suffix(4) : code }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: .ui(8)) {
            Text(L10n.text("Подключить браузер или Bridge", "Pair a browser or Bridge")).font(.ui(.headline))
            if let code = host.activePairCode {
                HStack(spacing: .ui(10)) {
                    Text(Self.formatted(code.code)).font(.ui(.title2).monospaced().weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                    copyButton(Self.formatted(code.code))
                    Button(L10n.text("Отменить код", "Cancel code")) { Task { await host.clearPairingCode() } }
                        .buttonStyle(AppButtonStyle(compact: true))
                }
                Text(L10n.text("Действует один раз, до \(code.expiresAt.formatted(date: .omitted, time: .shortened)).",
                               "Works once, until \(code.expiresAt.formatted(date: .omitted, time: .shortened))."))
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            }
            Button(host.activePairCode == nil ? L10n.text("Создать код подключения", "Generate pairing code") : L10n.text("Создать новый код", "Generate a new code")) {
                Task { await host.mintPairingCode() }
            }
            .buttonStyle(AppButtonStyle(kind: host.activePairCode == nil ? .primary : .secondary, compact: true))
            Text(L10n.text("Нет доступа к этому экрану? Выполни на этом Mac по SSH, в папке проекта:", "Cannot reach this screen? Run this on this Mac over SSH, in the project folder:"))
                .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: .ui(8)) {
                Text(Self.recoveryCommand).font(.ui(.caption).monospaced()).textSelection(.enabled)
                copyButton(Self.recoveryCommand)
            }
        }
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: .ui(8)) {
            HStack {
                Text(L10n.text("Подключённые браузеры и Bridge", "Paired browsers and Bridges")).font(.ui(.headline))
                Spacer(minLength: .ui(8))
                // The error banner shows the same button with the same dialog.
                if !host.needsRevokeAll { revokeAllButton }
            }
            ForEach(host.sessions) { session in
                HStack(spacing: .ui(8)) {
                    Image(systemName: session.kind == .web ? "globe" : "laptopcomputer").foregroundStyle(AppPalette.inkSoft).frame(width: .ui(20))
                    VStack(alignment: .leading, spacing: .ui(2)) {
                        Text(session.deviceName.isEmpty ? L10n.text("Без имени", "Unnamed") : session.deviceName).font(.ui(.callout)).lineLimit(1).truncationMode(.middle)
                        Text((session.kind == .web ? L10n.text("Браузер", "Browser") : "Bridge") + " · "
                             + L10n.text("активность: \(Self.date(session.lastSeenAt))", "last seen: \(Self.date(session.lastSeenAt))"))
                            .font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: .ui(8))
                    Button(L10n.text("Отозвать", "Revoke")) { Task { await host.revokeSession(id: session.id) } }
                        .buttonStyle(AppButtonStyle(compact: true))
                        .accessibilityLabel(L10n.text("Отозвать: \(session.deviceName)", "Revoke: \(session.deviceName)"))
                }
            }
        }
    }
    private static func date(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

    private var revokeAllButton: some View {
        Button(L10n.text("Отозвать все", "Revoke all"), role: .destructive) { confirmingRevokeAll = true }
            .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.problem)
            .confirmationDialog(L10n.text("Отозвать доступ у всех браузеров и Bridge?", "Revoke access for all browsers and Bridges?"),
                                isPresented: $confirmingRevokeAll, titleVisibility: .visible) {
                Button(L10n.text("Отозвать все", "Revoke all"), role: .destructive) { Task { await host.revokeAll() } }
                Button(L10n.text("Отмена", "Cancel"), role: .cancel) {}
            }
    }

    // MARK: SSH

    private var sshDetails: some View {
        DisclosureGroup(L10n.text("Параметры SSH", "SSH details")) {
            VStack(alignment: .leading, spacing: .ui(8)) {
                Text(L10n.text("Bridge использует их, чтобы открыть терминал на этом Mac. Пустое поле - автоматическое значение.",
                               "Bridge uses them to open a terminal on this Mac. An empty field means the automatic value."))
                    .fixedSize(horizontal: false, vertical: true)
                field(L10n.text("Хост", "Host"), placeholder: host.effectiveSSHHost.isEmpty ? L10n.text("Имя в Tailscale", "Tailscale name") : host.effectiveSSHHost,
                      text: Binding(get: { host.sshHostOverride }, set: { host.sshHostOverride = $0 }))
                field(L10n.text("Пользователь", "User"), placeholder: host.effectiveSSHUser,
                      text: Binding(get: { host.sshUserOverride }, set: { host.sshUserOverride = $0 }))
                if let key = host.sshHostPublicKey {
                    Label(L10n.text("Ключ хоста ED25519 найден", "ED25519 host key found"), systemImage: "checkmark.circle.fill").foregroundStyle(AppPalette.positive)
                    Text(key).font(.ui(.caption).monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                } else {
                    Label(L10n.text("Ключ хоста ED25519 не найден. Включи «Удалённый вход» в Системных настройках.",
                                    "No ED25519 host key. Turn on Remote Login in System Settings."), systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, .ui(6))
        }
        .font(.ui(.caption)).foregroundStyle(.secondary)
    }
    private func field(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: .ui(8)) {
            Text(title).frame(width: .ui(100), alignment: .leading)
            TextField(title, text: text, prompt: Text(placeholder)).labelsHidden().textFieldStyle(.roundedBorder)
        }
    }

    // MARK: actions

    private func copyButton(_ text: String) -> some View {
        Button(copied == text ? L10n.text("Скопировано", "Copied") : L10n.text("Скопировать", "Copy")) {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            copied = text
            Task {
                try? await Task.sleep(for: .seconds(2))
                if copied == text { copied = nil }
            }
        }
        .buttonStyle(AppButtonStyle(compact: true))
    }
    private func open(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }
}

private struct DirectRemoteBanner<Actions: View>: View {
    let text: String
    var isProblem = false
    var command: String?
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(8)) {
            Label(text, systemImage: "exclamationmark.triangle.fill").font(.ui(.caption)).fixedSize(horizontal: false, vertical: true)
            if let command { Text(command).font(.ui(.caption).monospaced()).textSelection(.enabled) }
            HStack(spacing: .ui(8)) { actions }
        }
        .foregroundStyle(isProblem ? AppPalette.problemInk : AppPalette.attentionInk)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.ui(10))
        .background(isProblem ? AppPalette.problemWash : AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
    }
}
