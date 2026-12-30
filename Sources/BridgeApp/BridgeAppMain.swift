import AppKit
import BridgeCore
import Network
import ServiceManagement
import SwiftUI
import SwitchboardShared
import UserNotifications

@main struct BridgeAppMain: App {
    @State private var model = BridgeModel()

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

/// The state behind the menu.
@MainActor @Observable final class BridgeModel {
    let version = BridgeVersionInfo.current()
    private(set) var status = BridgeStatus()
    private(set) var isBusy = false
    /// The result of the last action, until the next one.
    private(set) var message: String?
    /// The port that waits for the user's confirmation.
    private(set) var portToApprove: UInt16?
    private(set) var loginItem = SMAppService.mainApp.status
    var language = L10n.language {
        didSet { language.save(); L10n.use(language); message = nil }
    }

    @ObservationIgnored private let engine = BridgeTunnelEngine(
        configuration: .init(deviceName: Host.current().localizedName ?? ProcessInfo.processInfo.hostName))
    @ObservationIgnored private let network = NWPathMonitor()
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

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
        default: status.refusals.values.contains(.tunnelLimit)
        }
    }

    // MARK: connection

    func start() {
        perform { [engine] in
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

    func forget() {
        perform { [engine] in
            do { try await engine.forget(); return nil } catch {
                return L10n.text("Не удалось удалить спаривание из Связки ключей.", "The pairing could not be removed from the Keychain.")
            }
        }
    }

    // MARK: ports

    func open(_ port: UInt16) { perform { [engine] in self.show(await engine.openPreview(port), port) } }
    func approve(_ port: UInt16) { perform { [engine] in self.show(await engine.approvePreview(port), port) } }
    func cancelApproval() { portToApprove = nil }
    func stopForwarding(_ port: UInt16) { perform { [engine] in await engine.stopForwarding(port); return nil } }
    func setReleased(_ port: UInt16, _ isReleased: Bool) { perform { [engine] in await engine.setReleased(port, isReleased); return nil } }

    private func show(_ result: BridgeOpenResult, _ port: UInt16) -> String? {
        switch result {
        case .opened(let mapping, let isNoticeDue):
            if let url = URL(string: "http://localhost:\(mapping.localPort)") { NSWorkspace.shared.open(url) }
            guard isNoticeDue else { return nil }
            let text = L10n.text("Порт \(port) занят: \(Self.owner(of: mapping)). Открыт порт \(mapping.localPort).",
                                 "Port \(port) is in use by \(Self.owner(of: mapping)). Opened port \(mapping.localPort) instead.")
            notify(text)
            return text
        case .approvalRequired:
            portToApprove = port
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
        }
    }

    private func perform(_ action: @escaping @MainActor () async -> String?) {
        guard !isBusy else { return }
        isBusy = true
        message = nil
        portToApprove = nil
        Task {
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
    static func text(_ version: DirectVersionStatus) -> String {
        version == .serverTooOld
            ? L10n.text("Обнови Switchboard на Mac Studio.", "Update Switchboard on the Mac Studio.")
            : L10n.text("Обнови Bridge на этом Mac: scripts/install-bridge-from-studio.sh", "Update the Bridge on this Mac: scripts/install-bridge-from-studio.sh")
    }
}
