import AppKit
import BridgeCore
import Network
import ServiceManagement
import SwiftUI
import SwitchboardShared
import UserNotifications

@main struct BridgeAppMain: App {
    @NSApplicationDelegateAdaptor(BridgeAppDelegate.self) private var delegate
    private var model: BridgeModel { delegate.model }

    var body: some Scene {
        MenuBarExtra {
            BridgeMenuBarView(model: model)
        } label: {
            Image(systemName: model.needsAttention ? "exclamationmark.triangle" : "point.3.connected.trianglepath.dotted")
                .accessibilityLabel("Switchboard Bridge")
        }
        .menuBarExtraStyle(.window)
    }
}

/// Takes `switchboard://` links: `onOpenURL` of a menu works only after the user has opened the menu.
@MainActor final class BridgeAppDelegate: NSObject, NSApplicationDelegate {
    let model = BridgeModel()
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { model.open(url) }
    }
}

/// The state behind the menu.
@MainActor @Observable final class BridgeModel {
    struct PairingProposal: Equatable { let address: BridgeServerAddress, code: String }
    private static let terminalKey = "terminalApp"
    /// Longer than this, and a link that nobody answered could be confirmed by mistake.
    private static let proposalLifetime: Duration = .seconds(30)
    /// A browser waits 3 seconds for the answer.
    private static let relayedPreflightTimeout: Duration = .milliseconds(2500)

    let version = BridgeVersionInfo.current()
    private(set) var status = BridgeStatus()
    private(set) var isBusy = false
    /// The result of the last action, until the next one.
    private(set) var message: String?
    /// The port that waits for the user's confirmation.
    private(set) var portToApprove: UInt16?
    /// From a link; nothing happens until the user confirms it.
    private(set) var proposal: PairingProposal?
    let terminals = SSHTerminalLauncher().installed
    var terminal = BridgeModel.savedTerminal() {
        didSet { UserDefaults.standard.set(terminal.rawValue, forKey: Self.terminalKey) }
    }
    private(set) var loginItem = SMAppService.mainApp.status
    var language = L10n.language {
        didSet { language.save(); L10n.use(language); message = nil }
    }

    @ObservationIgnored private let engine = BridgeTunnelEngine(
        configuration: .init(deviceName: Host.current().localizedName ?? ProcessInfo.processInfo.hostName))
    @ObservationIgnored private let network = NWPathMonitor()
    @ObservationIgnored private let launcher = SSHTerminalLauncher()
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var launch: Task<Void, Never>?
    /// The page of `portToApprove`.
    @ObservationIgnored private var pathToApprove: String?
    @ObservationIgnored private var proposalPanel: NSPanel?
    @ObservationIgnored private var proposalTimer: Task<Void, Never>?

    init() {
        let engine = engine, network = network
        tasks.append(Task { [weak self] in
            for await event in engine.events { self?.receive(event) }
        })
        tasks.append(Task {
            for await path in network where path.status == .satisfied { await engine.retry(byUser: false) }
        })
        tasks.append(Task {
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification).map({ _ in () }) { await engine.wake() }
        })
        start()
    }

    var needsAttention: Bool {
        switch status.state {
        case .challengeFailed, .authRevoked, .updateRequired: true
        default: portToApprove != nil || status.refusals.values.contains(.tunnelLimit)
        }
    }

    // MARK: connection

    func start() {
        launch = perform { [engine] in
            do { try await engine.start(); return nil } catch {
                return L10n.text("Не удалось прочитать спаривание из Связки ключей. Нажми «Повторить».", "The pairing could not be read from the Keychain. Click Retry.")
            }
        }
    }

    func retry() {
        if status.state == .unpaired { start() } else { perform { [engine] in await engine.retry(); return nil } }
    }

    func pair(address: String, code: String) {
        guard let address = BridgeServerAddress(address) else {
            message = L10n.text("Проверь адрес. Пример: mac-studio.example.ts.net", "Check the address. Example: mac-studio.example.ts.net")
            return
        }
        perform { [engine] in
            do throws(BridgePairError) { try await engine.pair(address: address, code: code); return nil } catch { return Self.text(error) }
        }
    }

    // MARK: links

    func open(_ url: URL) {
        Task {
            // A link can start the app; the stored pairing is read first.
            await launch?.value
            let current = await engine.status
            do throws(BridgeURLError) {
                switch try BridgeURLRouter.action(for: url, isPaired: current.server != nil && current.state != .authRevoked) {
                case .wake: await engine.retry(byUser: false)
                case .pair(let address, let code): propose(PairingProposal(address: address, code: code))
                case .terminal(let chat):
                    guard let target = await engine.terminalTarget(chat: chat) else {
                        report(L10n.text("Не удалось открыть терминал: Mac Studio не отвечает или не показывает этот чат.",
                                         "The terminal could not be opened: the Mac Studio does not answer or does not share this chat."))
                        return
                    }
                    _ = await openTerminal(target, preflightTimeout: .seconds(10))
                }
            } catch {
                report(error == .notPaired ? L10n.text("Сначала спарь Bridge с Mac Studio.", "Pair the Bridge with a Mac Studio first.")
                    : L10n.text("Ссылка switchboard:// отклонена: формат неверный.", "The switchboard:// link was refused: its format is not valid."))
            }
        }
    }

    /// A second link must not replace the text under the user's click.
    private func propose(_ new: PairingProposal) {
        guard proposal == nil else { return }
        proposal = new
        let panel = NSPanel(contentViewController: NSHostingController(rootView: BridgePairConfirmation(model: self, proposal: new)))
        panel.styleMask = [.titled]
        panel.title = "Switchboard Bridge"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.center()
        proposalPanel = panel
        NSApplication.shared.activate()
        panel.makeKeyAndOrderFront(nil)
        proposalTimer = Task { if (try? await Task.sleep(for: Self.proposalLifetime)) != nil { closeProposal() } }
    }
    func confirmProposal() {
        guard let proposal, !isBusy else { return }
        closeProposal()
        perform { [engine] in
            do throws(BridgePairError) { try await engine.pair(address: proposal.address, code: proposal.code); return nil } catch {
                let text = Self.text(error)
                self.notify(text)
                return text
            }
        }
    }
    func closeProposal() {
        proposal = nil
        proposalTimer?.cancel(); proposalTimer = nil
        proposalPanel?.close(); proposalPanel = nil
    }

    // MARK: requests of a browser

    private func answer(_ command: DirectBridgeOpenCommand) async -> DirectBridgeOpenAck {
        func ack(_ status: DirectBridgeOpenStatus, _ ssh: DirectSSHPreflightStatus? = nil) -> DirectBridgeOpenAck {
            DirectBridgeOpenAck(requestId: command.requestId, status: status, sshStatus: ssh)
        }
        switch command.kind {
        case .preview:
            guard let port = command.port else { return ack(.denied) }
            let result = await engine.openPreview(port)
            message = show(result, port, path: command.path)
            switch result {
            case .opened: return ack(.opened)
            case .approvalRequired:
                notify(L10n.text("Порт \(String(port)) ждёт подтверждения. Открой меню Bridge.", "Port \(String(port)) needs your confirmation. Open the Bridge menu."))
                return ack(.approvalRequired)
            case .denied, .failed: return ack(.denied)
            }
        case .terminal:
            guard let ssh = command.ssh, let cwd = command.path else { return ack(.denied) }
            switch await openTerminal(DirectBridgeTerminalTarget(ssh: ssh, cwd: cwd, command: command.command), preflightTimeout: Self.relayedPreflightTimeout) {
            case .opened: return DirectBridgeOpenAck(requestId: command.requestId, status: .opened, hasCommand: command.command == nil ? nil : true)
            case .appNotFound: return ack(.appNotFound)
            case .sshFailed(let status): return ack(.sshFailed, status)
            case .denied: return ack(.denied)
            }
        case .editor:
            guard let ssh = command.ssh, let editor = command.editor, let path = command.path,
                  let url = BridgeLinks.editor(editor, ssh: ssh, path: path, line: command.line, col: command.col) else { return ack(.denied) }
            guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil, NSWorkspace.shared.open(url) else { return ack(.appNotFound) }
            return ack(.opened)
        }
    }

    /// The user's choice while that app is installed.
    private static func savedTerminal() -> BridgeTerminalApp {
        let saved = UserDefaults.standard.string(forKey: terminalKey).flatMap { BridgeTerminalApp(rawValue: $0) }
        return saved.flatMap { SSHTerminalLauncher().installed.contains($0) ? $0 : nil } ?? .terminal
    }

    private func openTerminal(_ target: DirectBridgeTerminalTarget, preflightTimeout: Duration) async -> SSHTerminalResult {
        let result = await launcher.open(target, in: terminal, preflightTimeout: preflightTimeout)
        switch result {
        case .opened: break
        case .appNotFound: report(L10n.text("Не удалось запустить \(terminal.name).", "\(terminal.name) could not be started."))
        case .sshFailed(let status): report(Self.text(status, host: target.ssh.host))
        case .denied: report(L10n.text("Терминал не открыт: адрес или папка содержат недопустимые символы.", "The terminal was not opened: the address or the folder has characters that are not allowed."))
        }
        return result
    }

    /// The menu may be closed.
    private func report(_ text: String) { message = text; notify(text) }

    func forget() {
        perform { [engine] in
            do { try await engine.forget(); return nil } catch {
                return L10n.text("Не удалось удалить спаривание из Связки ключей.", "The pairing could not be removed from the Keychain.")
            }
        }
    }

    // MARK: ports

    func open(_ port: UInt16) { perform { [engine] in self.show(await engine.openPreview(port), port, path: nil) } }
    func approve(_ port: UInt16) {
        let path = pathToApprove
        perform { [engine] in self.show(await engine.approvePreview(port), port, path: path) }
    }
    func cancelApproval() { portToApprove = nil }
    func stopForwarding(_ port: UInt16) { perform { [engine] in await engine.stopForwarding(port); return nil } }
    func setReleased(_ port: UInt16, _ isReleased: Bool) { perform { [engine] in await engine.setReleased(port, isReleased); return nil } }

    private func show(_ result: BridgeOpenResult, _ port: UInt16, path: String?) -> String? {
        switch result {
        case .opened(let mapping, let isNoticeDue):
            if let url = BridgeLinks.preview(localPort: mapping.localPort, path: path) { NSWorkspace.shared.open(url) }
            guard isNoticeDue else { return nil }
            let text = L10n.text("Порт \(port) занят: \(Self.owner(of: mapping)). Открыт порт \(mapping.localPort).",
                                 "Port \(port) is in use by \(Self.owner(of: mapping)). Opened port \(mapping.localPort) instead.")
            notify(text)
            return text
        case .approvalRequired:
            portToApprove = port; pathToApprove = path
            return nil
        case .denied: return L10n.text("Порт \(port) нельзя открыть: он служебный.", "Port \(port) cannot be opened: it is reserved.")
        case .failed: return L10n.text("Не удалось открыть порт \(port).", "Port \(port) could not be opened.")
        }
    }

    /// The program that holds the port on this Mac.
    static func owner(of mapping: DirectBridgePortMapping) -> String {
        guard mapping.conflictOwner == .sameUser, let pid = mapping.conflictPid else {
            return L10n.text("другой пользователь или системная служба", "another local user or system service")
        }
        return "\(mapping.conflictName ?? "?") (PID \(pid))"
    }

    // MARK: launch at login

    func refreshLoginItem() { loginItem = SMAppService.mainApp.status }
    func setLaunchAtLogin(_ isOn: Bool) {
        do {
            if isOn { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            message = L10n.text("Не удалось изменить запуск при входе: \(error.localizedDescription)", "Launch at login could not be changed: \(error.localizedDescription)")
        }
        refreshLoginItem()
        if loginItem == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    // MARK: events

    private func receive(_ event: BridgeEvent) {
        switch event {
        case .status(let new):
            status = new
            if new.state != .connected { portToApprove = nil }
        case .challengeFailed:
            notify(L10n.text("Mac Studio не подтвердил спаривание. Порты закрыты.", "The Mac Studio did not prove the pairing. The ports are closed."))
        case .open(let command): Task { await engine.acknowledge(await answer(command)) }
        }
    }

    @discardableResult private func perform(_ action: @escaping @MainActor () async -> String?) -> Task<Void, Never>? {
        guard !isBusy else { return nil }
        isBusy = true
        message = nil
        portToApprove = nil
        return Task {
            message = await action()
            isBusy = false
        }
    }

    /// The menu shows the same text, so a refused permission loses nothing.
    private func notify(_ text: String) {
        // The notification center stops a program that has no bundle.
        guard Bundle.main.bundleIdentifier != nil else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = "Switchboard Bridge"
            content.body = text
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private static func text(_ error: BridgePairError) -> String {
        switch error {
        case .wrongCode: L10n.text("Код неверный или истёк. Создай новый в Switchboard на Mac Studio.", "The code is wrong or expired. Create a new one in Switchboard on the Mac Studio.")
        case .unreachable: L10n.text("Mac Studio не отвечает. Проверь адрес и Tailscale.", "The Mac Studio does not answer. Check the address and Tailscale.")
        case .updateRequired(let version): text(version)
        case .storage: L10n.text("Не удалось сохранить спаривание в Связке ключей.", "The pairing could not be saved in the Keychain.")
        }
    }
    private static func text(_ status: DirectSSHPreflightStatus, host: String) -> String {
        switch status {
        case .connectionRefused:
            L10n.text("\(host) не принимает SSH. Включи «Удалённый вход» в Системных настройках Mac Studio.", "\(host) refuses SSH. Turn on Remote Login in System Settings on the Mac Studio.")
        case .hostKeyUnknown:
            L10n.text("Ключ SSH-сервера \(host) не подтверждён. Терминал не открыт.", "The SSH host key of \(host) could not be confirmed. The terminal was not opened.")
        case .authFailed:
            L10n.text("\(host) не принял SSH-ключ этого Mac. Добавь его в ~/.ssh/authorized_keys на Mac Studio.", "\(host) did not accept the SSH key of this Mac. Add it to ~/.ssh/authorized_keys on the Mac Studio.")
        case .timeout: L10n.text("\(host) не ответил по SSH вовремя. Проверь Tailscale.", "\(host) did not answer over SSH in time. Check Tailscale.")
        case .ok, .error: L10n.text("Не удалось подключиться к \(host) по SSH.", "The SSH connection to \(host) failed.")
        }
    }
    static func text(_ version: DirectVersionStatus) -> String {
        version == .serverTooOld
            ? L10n.text("Обнови Switchboard на Mac Studio.", "Update Switchboard on the Mac Studio.")
            : L10n.text("Обнови Bridge на этом Mac: scripts/install-bridge-from-studio.sh", "Update the Bridge on this Mac: scripts/install-bridge-from-studio.sh")
    }
}
