import AppKit
import ContextCore
import ContextTranscript
import SwiftUI
import IOKit.pwr_mgt
import IOKit.ps

/// One process-owned assertion, automatically paused on battery power and system sleep to avoid overnight drain.
@MainActor final class KeepAwake: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var onBattery = false
    @Published private(set) var error: String?
    private(set) var assertionID: IOPMAssertionID?
    private let file: URL
    private let isOnAC: () -> Bool
    private var sleeping = false
    private let observers = ObserverBox()

    private final class ObserverBox: @unchecked Sendable {
        var powerSource: CFRunLoopSource?
        var workspace: [NSObjectProtocol] = []
        func clear() {
            workspace.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
            workspace = []
            if let powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes) }
            powerSource = nil
        }
        deinit { clear() }
    }

    init(file: URL = Locations.root.appendingPathComponent("keep-awake.json"),
         observeSystem: Bool = Bundle.main.bundleURL.pathExtension == "app",
         isOnAC: @escaping () -> Bool = KeepAwake.isOnACPower) {
        self.file = file
        self.isOnAC = isOnAC
        self.onBattery = !isOnAC()
        do {
            if FileManager.default.fileExists(atPath: file.path) {
                enabled = try JSONDecoder().decode(Bool.self, from: Data(contentsOf: file))
            }
            try syncAssertion()
        } catch { self.error = Self.failure(error) }
        if observeSystem { observePowerAndSleep() }
    }

    func setEnabled(_ value: Bool) {
        do {
            let previous = enabled
            enabled = value
            onBattery = !isOnAC()
            // Apply before saving so failed activation never looks successful.
            do { try syncAssertion() } catch { enabled = previous; throw error }
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(value).write(to: file, options: .atomic)
            } catch {
                enabled = previous
                try? syncAssertion()
                throw error
            }
            error = nil
        } catch { self.error = Self.failure(error) }
    }

    func refreshPowerState() {
        onBattery = !isOnAC()
        do { try syncAssertion(); error = nil }
        catch { self.error = Self.failure(error) }
    }

    func stop() {
        removeObservers()
        do { try release() } catch { self.error = Self.failure(error) }
    }

    private func syncAssertion() throws {
        if enabled && !onBattery && !sleeping {
            try acquire()
        } else {
            try release()
        }
    }

    private func observePowerAndSleep() {
        let center = NSWorkspace.shared.notificationCenter
        observers.workspace.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.sleeping = true
                try? self.syncAssertion()
            }
        })
        observers.workspace.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.sleeping = false
                self.refreshPowerState()
            }
        })
        observers.powerSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let controller = Unmanaged<KeepAwake>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor [weak controller] in controller?.refreshPowerState() }
        }, Unmanaged.passUnretained(self).toOpaque()).takeRetainedValue()
        if let source = observers.powerSource { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    private func removeObservers() {
        observers.clear()
    }

    nonisolated static func isOnACPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return true }
        let source = IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String
        return source == kIOPSACPowerValue
    }

    private func acquire() throws {
        guard assertionID == nil else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            L10n.text("Switchboard: запрет автоматического сна", "Switchboard: prevent automatic sleep") as CFString,
            &id)
        guard result == kIOReturnSuccess else { throw PowerError(code: result) }
        assertionID = id
    }

    private func release() throws {
        guard let id = assertionID else { return }
        let result = IOPMAssertionRelease(id)
        guard result == kIOReturnSuccess else { throw PowerError(code: result) }
        assertionID = nil
    }

    private struct PowerError: Error { let code: IOReturn }
    private static func failure(_ error: Error) -> String {
        let detail = (error as? PowerError).map { String($0.code) } ?? String((error as NSError).code)
        return L10n.text("Не удалось применить настройку сна. Код ошибки: \(detail).", "Could not apply the sleep setting. Error code: \(detail).")
    }

    deinit {
        if let assertionID { IOPMAssertionRelease(assertionID) }
    }
}

struct KeepAwakeSettings: View {
    @ObservedObject var controller: KeepAwake
    var body: some View {
        DeskSettingsCard(L10n.text("Сон Mac", "Mac sleep")) {
            Toggle(L10n.text("Не давать Mac засыпать", "Keep Mac awake"),
                   isOn: Binding(get: { controller.enabled }, set: { controller.setEnabled($0) }))
                .toggleStyle(.switch)
            Text(L10n.text(
                "Пока Switchboard запущен и Mac подключён к питанию от сети, он не засыпает от бездействия, даже если окно закрыто. На батарее защита автоматически приостанавливается, чтобы не разряжать ноутбук. Экран может гаснуть; закрытие крышки и ручной сон по-прежнему работают.",
                "While Switchboard is running on external power, your Mac stays awake when idle, even with the window closed. On battery power, sleep prevention pauses automatically to avoid battery drain. The display can sleep; closing the lid and manual sleep still work."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            if let error = controller.error {
                Text(error).font(.ui(.caption)).foregroundStyle(DeskPalette.problem)
                Button(L10n.text("Повторить", "Retry")) { controller.setEnabled(controller.enabled) }
                    .buttonStyle(DeskButtonStyle(compact: true))
            } else if controller.enabled && controller.onBattery {
                Text(L10n.text("Приостановлено на батарее", "Paused on battery"))
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            } else if controller.assertionID != nil {
                Text(L10n.text("Защита от автоматического сна активна", "Automatic sleep prevention is active"))
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            }
        }
    }
}
